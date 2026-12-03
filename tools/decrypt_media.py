#!/usr/bin/env python3
"""微信 Mac 4.x 媒体解密/导出工具（V2 图片容器 + 明文文件/视频/语音）。

V2 .dat 结构（社区逆向，本机实测验证）：
  头6  签名  07 08 56 32 08 07
  @6   aes_size   uint32 LE
  @10  xor_size   uint32 LE
  @14  padding    1 字节
  @15  AES-128-ECB 密文 aligned_aes_size 字节（PKCS7，对齐: size%16? size+16-size%16 : size+16）
  中间 raw 明文
  尾部 xor_size 字节单字节 XOR(xor_key)

密钥派生（macOS 4.x，无需读进程内存）：
  uin        ← kvcomm 文件名 key_<uin>_*.statistic（本机 2037732916）
  xor_key    = uin & 0xFF
  aes_key    = MD5(str(uin) + normalized_wxid).hexdigest()[:16]  （ASCII 16 字节）

用法:
  decrypt_media.py keys            # 只打印派生出的 (uin, xor_key, aes_key)
  decrypt_media.py decrypt --dat <file> --out <out>   # 解单个 V2 .dat
  decrypt_media.py export --out <media_dir>           # 全量导出图片到 media_dir
  decrypt_media.py files --out <media_dir>            # 列出/链接明文文件与视频清单
"""
import hashlib
import os
import re
import struct
import glob
import sys

try:
    from Crypto.Cipher import AES
    from Crypto.Util import Padding
except ImportError:
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    try:
        from Crypto.Cipher import AES
        from Crypto.Util import Padding
    except ImportError as e:
        print(f"缺少 pycryptodome: {e}", file=sys.stderr)
        print("安装: python3 -m pip install pycryptodome", file=sys.stderr)
        sys.exit(2)

_DOCS = os.path.join(os.path.expanduser("~"),
                    "Library/Containers/com.tencent.xinWeChat/Data/Documents")
WXID_DIR = None
for _d in sorted(glob.glob(os.path.join(_DOCS, "xwechat_files", "wxid_*"))):
    WXID_DIR = _d
KVCOMM_DIR = os.path.join(_DOCS, "app_data", "net", "kvcomm")
V2_MAGIC_FULL = b"\x07\x08V2\x08\x07"
IMAGE_MAGIC = {
    "jpg": [0xFF, 0xD8, 0xFF],
    "png": [0x89, 0x50, 0x4E, 0x47],
    "gif": [0x47, 0x49, 0x46, 0x38],
    "webp": [0x52, 0x49, 0x46, 0x46],
    "tif": [0x49, 0x49, 0x2A, 0x00],
    "bmp": [0x42, 0x4D],
    "hevc": list(b"wxgf"),
}


def normalize_wxid(account_id):
    m = re.match(r"^(wxid_[^_]+)", account_id or "")
    return m.group(1) if m else (account_id or "")


def find_uin(kvcomm_dir=KVCOMM_DIR):
    """从 kvcomm 缓存文件名 key_<uin>_* 提取 uin。"""
    best = None
    if os.path.isdir(kvcomm_dir):
        for fn in os.listdir(kvcomm_dir):
            m = re.match(r"^key_(\d+)_", fn)
            if m and fn.endswith("_input.statistic"):
                best = m.group(1)
                break
    if best is None:
        # fallback: wxid 目录后缀 _xxxx = md5(str(uin))[:4]，暴力枚举
        suffix = os.path.basename(WXID_DIR).split("_")[-1]
        print(f"[fallback] kvcomm 无缓存，按目录后缀 {suffix} 枚举 uin（约 7 秒）...")
        import multiprocessing
        from concurrent.futures import ProcessPoolExecutor
        xor_from_dat = vote_xor_key()
        lo, hi = 0, 1 << 32
        hits = []
        def scan(rng):
            s, e = rng
            out = []
            for u in range(s, e):
                if (u & 0xFF) == xor_from_dat and hashlib.md5(str(u).encode()).hexdigest()[:4] == suffix:
                    out.append(u)
                    if len(out) > 8:
                        break
            return out
        with ProcessPoolExecutor() as ex:
            step = (hi - lo) // os.cpu_count()
            for r in ex.map(scan, [(i, min(i + step, hi)) for i in range(lo, hi, step)]):
                hits.extend(r)
        for u in hits:
            if verify_keys(u):
                best = str(u)
                break
    return best


def vote_xor_key(attach_root=None):
    """从 _t.dat 末尾两字节投票反推 xor_key（JPEG EOI FF D9 假设）。"""
    root = attach_root or os.path.join(WXID_DIR, "msg", "attach")
    votes = {}
    n = 0
    for dirpath, _, files in os.walk(root):
        for fn in files:
            if fn.endswith("_t.dat"):
                try:
                    with open(os.path.join(dirpath, fn), "rb") as f:
                        f.seek(-2, os.SEEK_END)
                        tail = f.read(2)
                except OSError:
                    continue
                if len(tail) == 2:
                    k = tail[0] ^ 0xFF
                    if k == (tail[1] ^ 0xD9):
                        votes[k] = votes.get(k, 0) + 1
                n += 1
                if n > 64:
                    break
        if n > 64:
            break
    if votes:
        return max(votes, key=votes.get)
    return None


def derive_keys(uin):
    wxid = normalize_wxid(os.path.basename(WXID_DIR))
    xor_key = int(uin) & 0xFF
    aes_key = hashlib.md5(f"{uin}{wxid}".encode("utf-8")).hexdigest()[:16]
    return xor_key, aes_key


def verify_keys(uin, samples=3):
    xor_key, aes_key = derive_keys(uin)
    root = os.path.join(WXID_DIR, "msg", "attach")
    ok = 0
    for dirpath, _, files in os.walk(root):
        for fn in files:
            if fn.endswith("_t.dat"):
                p = os.path.join(dirpath, fn)
                try:
                    dec, fmt = decrypt_v2(p, aes_key, xor_key)
                except Exception:
                    continue
                if fmt:
                    ok += 1
                    if ok >= samples:
                        return True
    return ok >= 1


def aligned_aes_block_size(aes_size):
    if aes_size % 16:
        return aes_size + (16 - aes_size % 16)
    return aes_size + 16


def decrypt_v2(dat_path, aes_key, xor_key):
    """解密 V2 .dat → (bytes, fmt)。"""
    if isinstance(aes_key, str):
        aes_key = aes_key.encode("ascii")[:16]
    with open(dat_path, "rb") as f:
        data = f.read()
    if len(data) < 15 or data[:6] != V2_MAGIC_FULL:
        return None, None
    aes_size, xor_size = struct.unpack_from("<LL", data, 6)
    aligned = aligned_aes_block_size(aes_size)
    off = 15
    if off + aligned > len(data):
        return None, None
    cipher = AES.new(aes_key[:16], AES.MODE_ECB)
    try:
        dec_aes = Padding.unpad(cipher.decrypt(data[off:off + aligned]), AES.block_size)
    except ValueError:
        return None, None
    off += aligned
    raw_end = len(data) - xor_size
    raw = data[off:raw_end] if off < raw_end else b""
    dec_xor = bytes(b ^ xor_key for b in data[raw_end:])
    dec = dec_aes + raw + dec_xor
    fmt = detect_format(dec[:16])
    return dec, fmt


def detect_format(head):
    for name, magic in IMAGE_MAGIC.items():
        if bytes(head[:len(magic)]) == bytes(magic):
            return name
    return None


def cmd_keys():
    uin = find_uin()
    if not uin:
        print("未找到 uin", file=sys.stderr)
        sys.exit(1)
    xor_key, aes_key = derive_keys(uin)
    print(f"uin      = {uin}")
    print(f"wxid     = {normalize_wxid(os.path.basename(WXID_DIR))}")
    print(f"xor_key  = 0x{xor_key:02X} ({xor_key})")
    print(f"aes_key  = {aes_key}")
    if verify_keys(uin):
        print("验证     通过（抽样 _t.dat 解密出图片 magic）")
    else:
        print("验证     失败！密钥可能不对", file=sys.stderr)
        sys.exit(1)


def cmd_decrypt(dat, out):
    uin = find_uin()
    xor_key, aes_key = derive_keys(uin)
    dec, fmt = decrypt_v2(dat, aes_key, xor_key)
    if not dec:
        print("解密失败", file=sys.stderr)
        sys.exit(1)
    if not out:
        out = os.path.splitext(dat)[0] + "." + fmt
    with open(out, "wb") as f:
        f.write(dec)
    print(f"{dat} → {out} ({fmt}, {len(dec)}B)")


def cmd_export(out_dir):
    uin = find_uin()
    xor_key, aes_key = derive_keys(uin)
    root = os.path.join(WXID_DIR, "msg", "attach")
    done = fail = 0
    for dirpath, _, files in os.walk(root):
        for fn in files:
            if not fn.endswith(".dat"):
                continue
            src = os.path.join(dirpath, fn)
            try:
                dec, fmt = decrypt_v2(src, aes_key, xor_key)
            except Exception:
                dec = None
            if not dec:
                fail += 1
                continue
            # 路径: attach/<md5会话>/<年月>/Img/<hash>.dat → media/img/<会话md5>/<文件名>.<fmt>
            rel = os.path.relpath(src, root)
            dst = os.path.join(out_dir, "img", rel.replace(".dat", "." + fmt))
            if os.path.exists(dst) and os.path.getsize(dst) > 0:
                done += 1
                continue
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(dst, "wb") as f:
                f.write(dec)
            done += 1
    print(f"图片导出: 成功 {done}, 失败 {fail} → {out_dir}/img")
    # 明文文件 + 视频：直接链接（不复制，省空间）
    for sub, tag in (("file", "file"), ("video", "video")):
        src_root = os.path.join(WXID_DIR, "msg", sub)
        n = 0
        for dirpath, _, files in os.walk(src_root):
            for fn in files:
                if fn.endswith("_thumb.jpg") or fn.endswith("_t.dat"):
                    continue
                src = os.path.join(dirpath, fn)
                rel = os.path.relpath(src, src_root)
                dst = os.path.join(out_dir, tag, rel)
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                if not os.path.exists(dst):
                    try:
                        os.symlink(src, dst)
                    except OSError:
                        try:
                            os.link(src, dst)
                        except OSError:
                            pass
                n += 1
        print(f"{tag} 清单: {n} 个 → {out_dir}/{tag}")


if __name__ == "__main__":
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        sys.exit(0)
    if args[0] == "keys":
        cmd_keys()
    elif args[0] == "decrypt" and len(args) >= 3:
        cmd_decrypt(args[args.index("--dat") + 1], args[args.index("--out") + 1] if "--out" in args else None)
    elif args[0] == "export":
        cmd_export(args[args.index("--out") + 1] if "--out" in args else "media")
    else:
        print(__doc__)
        sys.exit(1)
