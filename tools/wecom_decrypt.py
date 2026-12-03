#!/Users/rayne/.local/bin/python3
"""企业微信 (WeCom macOS) 数据库解密器 — wxSQLite3 AES-128-CBC

加密参数（与 wxSQLite3 SQLite3MultipleCiphers 一致，参考 wecom-reader/wechat-decrypt 实测）:
- 算法: AES-128-CBC，每页独立加密，无 HMAC、无 reserve 区
- 页 key: MD5(raw_key + page_no_le32 + b"sAlT")
- 页 IV:  MD5(modmult 伪随机 initkey)，_modmult(a=52774, b=40692, c=3791, m=2147483399)
- page1 特殊: data[16:24] 明文保留 SQLite 头 fragment，解密前先
  data[16:24] = data[8:16]，解密 data[16:]，验证解密后 data[16:24] == 原 fragment
- 加密库头: 8 字节 magic + 8 字节 per-db salt + 8 字节明文 fragment

用法:
  python3 wecom_decrypt.py --key <32hex> <加密.db> <输出.db>   # 解密整个库
  python3 wecom_decrypt.py --verify --key <32hex> <加密.db>     # 验证 key 对 page1 是否有效
"""
import hashlib
import os
import struct
import sys

from Crypto.Cipher import AES

PAGE_SZ = 4096
SQLITE_HDR = b"SQLite format 3\x00"
WXSQLITE3_SALT = b"sAlT"


def _modmult(a, b, c, m, s):
    """模乘法，匹配 sqlite3mcGenerateInitialVector 的伪随机序列"""
    q = s // a
    s = b * (s - a * q) - c * q
    if s < 0:
        s += m
    return s


def generate_initial_vector(page_no):
    z = page_no + 1
    initkey = bytearray(16)
    for idx in range(4):
        z = _modmult(52774, 40692, 3791, 2147483399, z)
        initkey[idx * 4: idx * 4 + 4] = struct.pack("<I", z & 0xFFFFFFFF)
    return hashlib.md5(initkey).digest()


def derive_page_key(raw_key, page_no):
    if len(raw_key) != 16:
        raise ValueError("raw key 必须 16 字节")
    return hashlib.md5(raw_key + struct.pack("<I", page_no) + WXSQLITE3_SALT).digest()


def has_plain_header_fragment(page):
    """加密页 16..23 应明文保留 SQLite 头 fragment（页大小 + 版本字节）"""
    if len(page) < 24:
        return False
    header = page[16:24]
    page_size = (header[0] << 8) | header[1]
    if page_size == 1:
        page_size = 65536
    return (512 <= page_size <= 65536
            and (page_size & (page_size - 1)) == 0
            and header[5] == 0x40 and header[6] == 0x20 and header[7] == 0x20)


def _decrypt_aes128_cbc(raw_key, page_no, data):
    page_key = derive_page_key(raw_key, page_no)
    iv = generate_initial_vector(page_no)
    return AES.new(page_key, AES.MODE_CBC, iv).decrypt(data)


def decrypt_page(raw_key, page_data, page_no):
    if len(page_data) != PAGE_SZ:
        raise ValueError("page 必须 4096 字节")
    data = bytearray(page_data)
    if page_no == 1 and has_plain_header_fragment(data):
        fragment = bytes(data[16:24])
        data[16:24] = data[8:16]
        tail = _decrypt_aes128_cbc(raw_key, page_no, bytes(data[16:]))
        data[16:] = tail
        if bytes(data[16:24]) != fragment:
            raise ValueError("key 校验失败: 解密后头 fragment 不匹配")
        data[:16] = SQLITE_HDR
        return bytes(data)
    return _decrypt_aes128_cbc(raw_key, page_no, bytes(data))


def looks_like_sqlite_page1(page):
    if page[: len(SQLITE_HDR)] != SQLITE_HDR or len(page) < 108:
        return False
    return page[100] in (0x02, 0x05, 0x0A, 0x0D)


def verify_key(raw_key, page1):
    """验证 raw_key 能否解密 page1（内存扫描候选 key 时用）"""
    if len(raw_key) != 16 or len(page1) < PAGE_SZ:
        return False
    try:
        return looks_like_sqlite_page1(decrypt_page(raw_key, page1[:PAGE_SZ], 1))
    except (ValueError, KeyError):
        return False


def decrypt_database(db_path, out_path, raw_key):
    size = os.path.getsize(db_path)
    total_pages = (size + PAGE_SZ - 1) // PAGE_SZ
    os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    with open(db_path, "rb") as fin, open(out_path, "wb") as fout:
        for page_no in range(1, total_pages + 1):
            page = fin.read(PAGE_SZ)
            if not page:
                break
            if len(page) < PAGE_SZ:
                page += b"\x00" * (PAGE_SZ - len(page))
            fout.write(decrypt_page(raw_key, page, page_no))
    return out_path


def main():
    args = sys.argv[1:]
    if "--verify" in args:
        i = args.index("--verify")
        key_hex = args[i + 2] if args[i + 1] == "--key" else args[i + 1].lstrip("--key=")
        db_path = args[-1]
        with open(db_path, "rb") as f:
            page1 = f.read(PAGE_SZ)
        ok = verify_key(bytes.fromhex(key_hex), page1)
        print("key 有效" if ok else "key 无效")
        return 0 if ok else 1
    if "--key" in args and len(args) >= 4:
        i = args.index("--key")
        key_hex = args[i + 1]
        db_path, out_path = args[i + 2], args[i + 3]
        decrypt_database(db_path, out_path, bytes.fromhex(key_hex))
        print(f"已解密 -> {out_path}")
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
