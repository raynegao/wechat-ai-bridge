#!/Users/rayne/.local/bin/python3
"""企业微信 (WeCom macOS) 数据库密钥提取器

从「企业微信」进程内存提取 wxSQLite3 AES-128-CBC 的 16 字节 raw key。
macOS 版移植自 wangk-ask/wecom-reader（Windows 版 WXWork.exe 扫描逻辑），
内存读取接口复用同目录 wcdb_key_tool_macos.py 的 mach_vm_read 实现。

扫描策略（与 wecom-reader key_extract.py 一致）:
  1. x'<hex>' SQL 模式: 内存中 SQL 文本形式的 16 字节 key
     (32hex=key, 64hex=key+salt, 96hex=key+salt+iv)
  2. cipher struct 堆扫描: wxSQLite3 codec 上下文对象，key 在 offset+8..+24

验证: 每个候选 key 用 wxSQLite3 AES-128 解密 message.db 的 page1，
通过即确认（见 wecom_decrypt.verify_key）。

用法:
  sudo python3 wecom_key_extract.py [--db-dir <Data目录>] [--output wecom_keys.json]
"""
import bisect
import ctypes
import ctypes.util
import json
import os
import re
import struct
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import wecom_decrypt as wd

KERN_SUCCESS = 0
VM_REGION_BASIC_INFO_64 = 9
VM_REGION_BASIC_INFO_COUNT_64 = 9
VM_PROT_READ = 0x01

_libSystem = ctypes.CDLL(ctypes.util.find_library("System"))
_libSystem.task_for_pid.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.POINTER(ctypes.c_uint32)]
_libSystem.task_for_pid.restype = ctypes.c_int
_libSystem.mach_task_self.restype = ctypes.c_uint32
_libSystem.mach_vm_region.argtypes = [ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint64),
                                      ctypes.POINTER(ctypes.c_uint64), ctypes.c_int,
                                      ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32),
                                      ctypes.POINTER(ctypes.c_uint32)]
_libSystem.mach_vm_region.restype = ctypes.c_int
_libSystem.mach_vm_read.argtypes = [ctypes.c_uint32, ctypes.c_uint64, ctypes.c_uint64,
                                    ctypes.POINTER(ctypes.c_uint64), ctypes.POINTER(ctypes.c_uint64)]
_libSystem.mach_vm_read.restype = ctypes.c_int
_libSystem.mach_vm_deallocate.argtypes = [ctypes.c_uint32, ctypes.c_uint64, ctypes.c_uint64]
_libSystem.mach_vm_deallocate.restype = ctypes.c_int


class vm_region_basic_info_64(ctypes.Structure):
    _fields_ = [
        ("protection", ctypes.c_int32), ("max_protection", ctypes.c_int32),
        ("inheritance", ctypes.c_uint32), ("shared", ctypes.c_uint32),
        ("reserved", ctypes.c_uint32), ("offset", ctypes.c_uint64),
        ("behavior", ctypes.c_int32), ("user_wired_count", ctypes.c_uint16),
    ]


def _find_pids():
    """企业微信进程名可能是 '企业微信' 或 'WXWork'，都试。"""
    pids = []
    for name in ("企业微信", "WXWork", "WeCom"):
        try:
            r = subprocess.run(["pgrep", "-x", name], capture_output=True, text=True)
            for p in r.stdout.strip().split():
                if p.strip().isdigit():
                    pids.append(int(p))
        except (FileNotFoundError, ValueError):
            pass
    # pgrep -x 对中文进程名可能不灵，用 ps + comm 兜底
    try:
        r = subprocess.run(["ps", "-axo", "pid=,comm="], capture_output=True, text=True)
        for line in r.stdout.splitlines():
            parts = line.strip().split(None, 1)
            if len(parts) == 2 and "WXWork" in parts[1]:
                pid = int(parts[0])
                if pid not in pids:
                    pids.append(pid)
    except Exception:
        pass
    return pids


def _task_for_pid(pid):
    task = ctypes.c_uint32(0)
    kr = _libSystem.task_for_pid(_libSystem.mach_task_self(), ctypes.c_int(pid), ctypes.byref(task))
    if kr != KERN_SUCCESS:
        raise PermissionError(f"task_for_pid failed for PID={pid} (kern_return={kr})")
    return task.value


def _enum_readable_regions(task):
    regions = []
    address = ctypes.c_uint64(0)
    size = ctypes.c_uint64(0)
    info = vm_region_basic_info_64()
    info_count = ctypes.c_uint32(VM_REGION_BASIC_INFO_COUNT_64)
    object_name = ctypes.c_uint32(0)
    while True:
        kr = _libSystem.mach_vm_region(
            ctypes.c_uint32(task), ctypes.byref(address), ctypes.byref(size),
            ctypes.c_int(VM_REGION_BASIC_INFO_64), ctypes.byref(info),
            ctypes.byref(info_count), ctypes.byref(object_name))
        if kr != KERN_SUCCESS:
            break
        if (info.protection & VM_PROT_READ) and 0 < size.value < 500 * 1024 * 1024:
            regions.append((address.value, size.value))
        nxt = address.value + size.value
        if nxt <= address.value:
            break
        address.value = nxt
    return regions


def _read_memory(task, address, size):
    data_ptr = ctypes.c_uint64(0)
    data_size = ctypes.c_uint64(0)
    kr = _libSystem.mach_vm_read(ctypes.c_uint32(task), ctypes.c_uint64(address),
                                 ctypes.c_uint64(size), ctypes.byref(data_ptr), ctypes.byref(data_size))
    if kr != KERN_SUCCESS:
        return None
    try:
        return ctypes.string_at(data_ptr.value, data_size.value)
    finally:
        _libSystem.mach_vm_deallocate(_libSystem.mach_task_self(), data_ptr, data_size)


def _auto_detect_db_dir():
    base = os.path.expanduser(
        "~/Library/Containers/com.tencent.WeWorkMac/Data/Library/Application Support/WXWork/Data")
    if not os.path.isdir(base):
        return None
    candidates = []
    for name in os.listdir(base):
        data_dir = os.path.join(base, name, "Data")
        if os.path.isdir(data_dir):
            candidates.append(data_dir)
    candidates.sort(key=os.path.getmtime, reverse=True)
    return candidates[0] if candidates else None


def _collect_db_files(db_dir):
    """(rel_path, abs_path, size, salt_hex, page1_bytes) 列表 + salt->rels 映射。
    企业微信加密库头: 8B magic + 8B per-db salt + 8B 明文 fragment，salt 在 offset 8..16。"""
    db_files, salt_to_dbs = [], {}
    for root, dirs, files in os.walk(db_dir):
        dirs[:] = [d for d in dirs if d not in ("-journal",)]
        for name in files:
            if not name.endswith(".db") or name.endswith(("-wal", "-shm")):
                continue
            path = os.path.join(root, name)
            if os.path.getsize(path) < 4096:
                continue
            with open(path, "rb") as f:
                page1 = f.read(4096)
            if page1[:16] == b"SQLite format 3\x00":
                continue
            salt = page1[8:16].hex()
            rel = os.path.relpath(path, db_dir)
            db_files.append((rel, path, os.path.getsize(path), salt, page1))
            salt_to_dbs.setdefault(salt, []).append(rel)
    return db_files, salt_to_dbs


def _verify(key16, salt_hex, db_files):
    for rel, _p, _sz, s, page1 in db_files:
        if s == salt_hex:
            return wd.verify_key(key16, page1)
    return False


def _read_u32(regions, starts, addr):
    idx = bisect.bisect_right(starts, addr) - 1
    if idx < 0:
        return None
    base, end, data = regions[idx]
    if base <= addr and addr + 4 <= end:
        return struct.unpack_from("<I", data, addr - base)[0]
    return None


def _valid_ptr(regions, starts, addr, length=4):
    idx = bisect.bisect_right(starts, addr) - 1
    if idx < 0:
        return False
    base, end, _ = regions[idx]
    return base <= addr and addr + length <= end


def extract_key(db_dir=None, timeout=120, verbose=True):
    db_dir = db_dir or _auto_detect_db_dir()
    if not db_dir or not os.path.isdir(db_dir):
        raise RuntimeError("未找到企业微信数据目录，请用 --db-dir 指定")
    db_files, salt_to_dbs = _collect_db_files(db_dir)
    if not db_files:
        raise RuntimeError(f"{db_dir} 下没有加密数据库")

    pids = _find_pids()
    if not pids:
        raise RuntimeError("企业微信进程未运行，请先启动并登录企业微信")

    key_map = {}
    remaining = set(salt_to_dbs.keys())
    hex_re = re.compile(rb"x'([0-9a-fA-F]{32,192})'")

    for pid in pids:
        if not remaining:
            break
        if verbose:
            print(f"[*] 扫描 PID={pid}")
        try:
            task = _task_for_pid(pid)
        except PermissionError as e:
            print(f"[WARN] {e}。若企业微信有 Hardened Runtime，先执行:\n"
                  f"  sudo codesign --force --deep --sign - /Applications/企业微信.app 后重启企业微信")
            continue
        regions = _enum_readable_regions(task)
        if verbose:
            print(f"  {len(regions)} 个区域, {sum(s for _, s in regions) / 1048576:.0f}MB")

        # 策略 1: x'...' SQL 模式
        for base, size in regions:
            if not remaining:
                break
            data = _read_memory(task, base, size)
            if not data:
                continue
            for m in hex_re.finditer(data):
                hs = m.group(1).decode()
                candidates = []
                if len(hs) == 32:
                    candidates.append((hs, None))
                elif len(hs) == 64:
                    candidates.append((hs[:32], hs[32:]))
                    candidates.append((hs, None))
                elif len(hs) == 96:
                    candidates.append((hs[:64], hs[64:]))
                    candidates.append((hs[:32], hs[-32:]))
                for key_hex, salt_hex in candidates:
                    if len(key_hex) not in (32, 64):
                        continue
                    key16 = bytes.fromhex(key_hex[:32])
                    targets = ([s for s in remaining if s == salt_hex] if salt_hex
                               else list(remaining))
                    for s in targets:
                        if _verify(key16, s, db_files):
                            key_map[s] = key_hex[:32]
                            remaining.discard(s)
                            print(f"  [FOUND] salt={s} key={key_hex[:32]}")
                if not remaining:
                    break

        # 策略 2: cipher struct 堆扫描
        if remaining:
            mem = []
            for base, size in regions:
                data = _read_memory(task, base, size)
                if data:
                    mem.append((base, base + len(data), data))
            mem.sort(key=lambda x: x[0])
            starts = [m[0] for m in mem]
            page_sizes = {512, 1024, 2048, 4096, 8192, 16384, 32768, 65536}
            t0 = time.time()
            for base, end, data in mem:
                if time.time() - t0 > timeout:
                    break
                max_off = len(data) - 0x40
                for off in range(0, max_off, 4):
                    flag0, flag4 = struct.unpack_from("<II", data, off)
                    if flag0 in (1, 2) and flag4 in (1, 2, 4096, 8192, 16384):
                        cipher_addr = base + off
                        ps_holder = _read_u32(mem, starts, cipher_addr + 0x30)
                        if ps_holder and _valid_ptr(mem, starts, ps_holder, 8):
                            ps_obj = _read_u32(mem, starts, ps_holder + 4)
                            if ps_obj and _valid_ptr(mem, starts, ps_obj + 0x24, 4):
                                page_size = _read_u32(mem, starts, ps_obj + 0x24)
                                if page_size in page_sizes:
                                    key16 = data[off + 8: off + 24]
                                    if key16 != b"\x00" * 16 and len(set(key16)) >= 6:
                                        for s in list(remaining):
                                            if _verify(key16, s, db_files):
                                                key_map[s] = key16.hex()
                                                remaining.discard(s)
                                                print(f"  [FOUND] salt={s} key={key16.hex()}")
                                if not remaining:
                                    break
                if not remaining:
                    break

    # 交叉验证: 已找到的 key 对其他 salt 再试一遍（企业微信常是全局同 key）
    if remaining and key_map:
        for s in list(remaining):
            for known_hex in set(key_map.values()):
                if _verify(bytes.fromhex(known_hex), s, db_files):
                    key_map[s] = known_hex
                    remaining.discard(s)
                    print(f"  [FOUND] 交叉验证 salt={s} key={known_hex}")
                    break

    if not key_map:
        raise RuntimeError("未能提取任何密钥。请确认企业微信已登录且能正常打开聊天记录")

    return {"keys": key_map, "_db_dir": db_dir, "missing_salts": sorted(remaining)}


def main():
    import argparse
    ap = argparse.ArgumentParser(description="企业微信数据库密钥提取器 (macOS)")
    ap.add_argument("--db-dir", help="企业微信 Data 目录（默认自动检测）")
    ap.add_argument("--output", default="wecom_keys.json")
    ap.add_argument("--timeout", type=int, default=120)
    args = ap.parse_args()

    result = extract_key(args.db_dir, args.timeout)
    with open(args.output, "w", encoding="utf-8") as f:
        json.dump(result, f, indent=2, ensure_ascii=False)
    print(f"\n密钥保存到: {args.output} ({len(result['keys'])} 个 salt)")
    if result.get("missing_salts"):
        print(f"未匹配 salt: {result['missing_salts']}")


if __name__ == "__main__":
    main()
