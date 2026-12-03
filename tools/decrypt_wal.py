#!/usr/bin/env python3
"""decrypt_wal.py — 解密微信加密 WAL 帧并把新页合并进明文 SQLite（手动 checkpoint）。

实测确认的微信(WCDB) WAL 结构：
  32B 明文头 + 重复 [24B 明文帧头 + 4096B 加密帧体]，每帧固定 4120 字节。
  帧头: pgno(4, BE) + db_size(4, BE) + salt1/salt2 + checksum1/2。
  帧体: 与加密 db 页同格式 —— 密文(4016) + IV(16) + HMAC-SHA512(64)；
        页1 帧体额外带 16B 明文 salt 头（密文仅 4000 字节）。
  注意：db_size=0 的 commit 帧同样占 4096B 帧体（不参与重放）。

用法:
  python3 decrypt_wal.py --keys all_keys.json --db-rel message/message_0.db \
      --wal <加密wal> --plain <明文db> [--backup]
"""
import argparse
import hashlib
import hmac
import json
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import wcdb_key_tool_macos as W  # 复用 aes_cbc_decrypt(CommonCrypto) 与常量

PAGE_SZ, SALT_SZ, RESERVE_SZ, IV_SZ, HMAC_SZ = W.PAGE_SZ, W.SALT_SZ, W.RESERVE_SZ, W.IV_SZ, W.HMAC_SZ

WAL_HDR_SZ = 32
FRAME_HDR_SZ = 24
FRAME_SZ = FRAME_HDR_SZ + PAGE_SZ  # 每帧固定 4120 字节


def page_hmac_ok(enc_key: bytes, salt: bytes, frame_body: bytes, pgno: int) -> bool:
    """SQLCipher4 每页 HMAC-SHA512 校验（非页1 公式已实测通过）。"""
    mac_salt = bytes(b ^ 0x3A for b in salt)
    mac_key = hashlib.pbkdf2_hmac("sha512", enc_key, mac_salt, 2, dklen=32)
    if pgno == 1:
        data = frame_body[SALT_SZ: PAGE_SZ - RESERVE_SZ + IV_SZ]
    else:
        data = frame_body[: PAGE_SZ - RESERVE_SZ + IV_SZ]
    stored = frame_body[PAGE_SZ - HMAC_SZ: PAGE_SZ]
    hm = hmac.new(mac_key, data, hashlib.sha512)
    hm.update(struct.pack("<I", pgno))
    return hmac.compare_digest(hm.digest(), stored)


def decrypt_frame_body(enc_key: bytes, frame_body: bytes, pgno: int) -> bytes:
    iv = frame_body[PAGE_SZ - RESERVE_SZ: PAGE_SZ - RESERVE_SZ + IV_SZ]
    if pgno == 1:
        enc = frame_body[SALT_SZ: PAGE_SZ - RESERVE_SZ]
        return bytes(W.SQLITE_HDR + W.aes_cbc_decrypt(enc_key, iv, enc) + b"\x00" * RESERVE_SZ)
    enc = frame_body[: PAGE_SZ - RESERVE_SZ]
    return W.aes_cbc_decrypt(enc_key, iv, enc) + b"\x00" * RESERVE_SZ


def looks_like_btree_page(p: bytes) -> bool:
    return len(p) >= 4 and p[0] in (0x02, 0x05, 0x0A, 0x0D)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--keys", required=True)
    ap.add_argument("--db-rel", required=True, help="all_keys.json 里的相对路径，如 message/message_0.db")
    ap.add_argument("--wal", required=True, help="加密 -wal 文件路径")
    ap.add_argument("--plain", required=True, help="明文 db（会被原地合并更新）")
    ap.add_argument("--backup", action="store_true", help="合并前备份 plain 到 plain.bak")
    args = ap.parse_args()

    with open(args.keys, encoding="utf-8") as f:
        keys = json.load(f)
    entry = keys.get(args.db_rel) or keys.get(os.path.basename(args.db_rel))
    if not entry:
        print(f"[ERROR] all_keys.json 中找不到 {args.db_rel}")
        return 2
    enc_key = bytes.fromhex(entry["enc_key"])
    salt = bytes.fromhex(entry["salt"])

    wal_size = os.path.getsize(args.wal)
    if wal_size <= WAL_HDR_SZ:
        print("[skip] WAL 为空，无需合并")
        return 0
    plain_size = os.path.getsize(args.plain)
    if plain_size < PAGE_SZ:
        print("[ERROR] 明文 db 不存在或太小")
        return 2
    if args.backup:
        bak = args.plain + ".bak"
        with open(args.plain, "rb") as src, open(bak, "wb") as dst:
            dst.write(src.read())
        print(f"[backup] {bak}")

    with open(args.wal, "rb") as f:
        hdr = f.read(WAL_HDR_SZ)
        if len(hdr) < WAL_HDR_SZ or hdr[:4] not in (b"\x37\x7f\x06\x82", b"\x37\x7f\x06\x83"):
            print(f"[ERROR] 不是 SQLite WAL 文件: magic={hdr[:4].hex()}")
            return 2
        page_size = struct.unpack(">I", hdr[8:12])[0]
        if page_size != PAGE_SZ:
            print(f"[WARN] WAL page_size={page_size} != {PAGE_SZ}")

        # 明文 db 头 24-32 字节 = 最近一次 checkpoint 的 WAL salt1/salt2（BE）。
        # 帧头 salt 与 db 头 salt 匹配才属于当前世代（可重放）；
        # 不匹配的是旧世代残留帧，跳过 —— 避免 rsync 快照 db/wal 不同步导致数据回退。
        with open(args.plain, "rb") as pdbf:
            db_hdr = pdbf.read(32)
        db_salt = db_hdr[24:32]

        merged = hmac_ok = hmac_fail = fallback = skipped = stale = 0
        dbf = open(args.plain, "r+b")
        try:
            while True:
                fh = f.read(FRAME_HDR_SZ)
                if len(fh) < FRAME_HDR_SZ:
                    break
                pgno, db_size = struct.unpack(">II", fh[:8])
                frame_salt = fh[8:16]
                body = f.read(PAGE_SZ)  # 帧体固定 4096B（commit 帧也有）
                if len(body) < PAGE_SZ:
                    break
                if db_size == 0 or pgno == 0:
                    continue  # commit 帧：仅事务提交标记，不重放
                if frame_salt != db_salt:
                    stale += 1
                    continue  # 旧世代残留帧

                plain_page = None
                if page_hmac_ok(enc_key, salt, body, pgno):
                    hmac_ok += 1
                    plain_page = decrypt_frame_body(enc_key, body, pgno)
                else:
                    hmac_fail += 1
                    try:
                        cand = decrypt_frame_body(enc_key, body, pgno)
                        if looks_like_btree_page(cand):
                            fallback += 1
                            plain_page = cand
                    except Exception:
                        pass
                if plain_page is None:
                    skipped += 1
                    continue

                off = (pgno - 1) * PAGE_SZ
                dbf.seek(0, os.SEEK_END)
                if dbf.tell() < off + PAGE_SZ:
                    dbf.seek(off + PAGE_SZ - 1)
                    dbf.write(b"\x00")
                dbf.seek(off)
                dbf.write(plain_page)
                merged += 1
        finally:
            dbf.close()

        print(f"[done] 合并 {merged} 页（HMAC 通过 {hmac_ok}，兜底 {fallback}，HMAC 失败 {hmac_fail}，旧世代跳过 {stale}，其他跳过 {skipped}）")
        return 0


if __name__ == "__main__":
    sys.exit(main())
