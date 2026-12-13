"""Exact WeChat file references, bounded hashing, and non-overwriting local exports."""

import ctypes
import errno
import hashlib
import os
import re
import secrets
import shutil
import stat
import sys
import time
import unicodedata
import xml.etree.ElementTree as ET
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path

FILE_TYPE = (6 << 32) | 49
FILE_TYPES = (FILE_TYPE, 49)
BLOCK = 1024 * 1024
MAX_UPLOAD = 1024 * BLOCK  # Bridge limit, not a promise about a particular WeChat version.
DEFAULT_FOLDER = "WeChat Files"
NOFOLLOW = os.O_NOFOLLOW | os.O_NONBLOCK | os.O_RDONLY
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
MONTH = re.compile(r"[0-9]{4}-(?:0[1-9]|1[0-2])")
BIDI = re.compile(r"[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]")


def safe_name(name):
    if (not isinstance(name, str) or not name or name.startswith(".") or name != name.strip()
            or any(c in "/\\:" or unicodedata.category(c) in ("Cc", "Cs", "Zl", "Zp") for c in name)
            or BIDI.search(name) or len(name.encode()) > 255):
        raise ValueError("unsafe_file_name")
    return unicodedata.normalize("NFC", name)


@dataclass(frozen=True)
class Reference:
    name: str
    size: int
    md5: str

    def summary(self):
        return {"file_name": self.name, "size_bytes": self.size, "md5": self.md5 or None}


def parse_reference(body, kind):
    """Only direct type-6 messages. Never follow links, quoted messages, DTDs or remote IDs."""
    if kind not in FILE_TYPES:
        raise ValueError("not_file_message")
    if not isinstance(body, str) or len(body) > 2 * BLOCK or re.search(r"<!\s*(?:DOCTYPE|ENTITY)", body, re.IGNORECASE):
        raise ValueError("invalid_file_message")
    xml = re.sub(r"^[\w.@-]+:\s*\n", "", body.strip(), count=1).strip()
    try:
        root = ET.fromstring(xml)
    except (ET.ParseError, ValueError):
        raise ValueError("invalid_file_message") from None
    if root.tag == "msg" and len(root.findall("appmsg")) == 1:
        root = root.find("appmsg")
    if root.tag != "appmsg" or len(root.findall("type")) != 1 or root.findtext("type", "").strip() != "6":
        raise ValueError("not_file_message")
    if (len(root.findall("title")) != 1 or len(root.find("title")) or len(root.findall("appattach")) != 1
            or len(root.findall("appattach/totallen")) != 1):
        raise ValueError("invalid_file_message")
    name = safe_name(root.findtext("title", ""))
    length = root.findtext("appattach/totallen", "").strip()
    if not re.fullmatch(r"[0-9]{1,18}", length) or int(length) == 0:
        raise ValueError("invalid_file_size")
    digests = {node.text.strip().lower() for tag in ("md5", "appattach/filemd5", "appattach/md5")
               for node in root.findall(tag) if node.text and node.text.strip()}
    if len(digests) > 1 or any(not re.fullmatch("[a-f0-9]{32}", s) for s in digests):
        raise ValueError("invalid_file_digest")
    return Reference(name, int(length), next(iter(digests), ""))


def _identity(st):
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def _read(fd, target=None):
    before = os.fstat(fd)
    if not stat.S_ISREG(before.st_mode):
        raise ValueError("not_regular_file")
    md5, sha = hashlib.md5(), hashlib.sha256()
    remaining = before.st_size
    while remaining:
        block = os.read(fd, min(BLOCK, remaining))
        if not block:
            raise ValueError("file_changed")
        md5.update(block)
        sha.update(block)
        if target is not None:
            target.write(block)
        remaining -= len(block)
    if _identity(os.fstat(fd)) != _identity(before):
        raise ValueError("file_changed")
    return md5.hexdigest(), sha.hexdigest()


def upload_summary(path):
    if (not os.path.isabs(path) or path.startswith("//") or ".." in Path(path).parts
            or path.endswith("/") or len(path.encode()) > 4096):
        raise ValueError("absolute_file_required")
    name = safe_name(Path(path).name)
    try:
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError("not_regular_file")
        if not 0 < st.st_size <= MAX_UPLOAD:
            raise ValueError("invalid_file_size")
        with os.fdopen(os.open(path, NOFOLLOW), "rb") as f:
            if _identity(os.fstat(f.fileno())) != _identity(st):
                raise ValueError("file_changed")
            md5, sha = _read(f.fileno())
            if _identity(os.lstat(path)) != _identity(st):
                raise ValueError("file_changed")
    except OSError:
        raise ValueError("file_unavailable") from None
    return {**Reference(name, st.st_size, md5).summary(), "sha256": sha}


def _family(name):
    stem, ext = os.path.splitext(unicodedata.normalize("NFC", name))
    return (re.sub(r"\s*[(（][0-9]{1,6}[)）]$", "", stem) + ext).casefold()


@dataclass(frozen=True)
class Candidate:
    root: Path
    month: str
    leaf: str
    identity: tuple

    @property
    def path(self):
        return self.root / self.month / self.leaf

    @contextmanager
    def open(self):
        # Descend relative to validated directory descriptors, never through an export symlink.
        root = os.open(self.root, DIRECTORY)
        try:
            month = os.open(self.month, DIRECTORY, dir_fd=root)
            try:
                fd = os.open(self.leaf, NOFOLLOW, dir_fd=month)
            finally:
                os.close(month)
        finally:
            os.close(root)
        try:
            if _identity(os.fstat(fd)) != self.identity:
                raise ValueError("file_changed")
            yield fd
        finally:
            os.close(fd)


@lru_cache(maxsize=256)
def _digest(item):
    # Keyed on inode, size, mtime and ctime. Exports always rehash the actual copied bytes.
    with item.open() as fd:
        return _read(fd)[0]


def _local_root(path):
    if sys.platform == "darwin" and path.is_absolute() and path.parts[1:2] in (("var",), ("tmp",)):
        return Path("/private", *path.parts[1:])
    return path


class Cache:
    """One index per query. Check both the exported and native month directories."""

    def __init__(self, roots):
        self.roots = tuple(_local_root(Path(root)) for root in roots if root)
        self.index = None

    def scan(self):
        files = {}
        for root in self.roots:
            try:
                if root.is_symlink() or not root.is_dir() or root != root.resolve():
                    continue
                with os.scandir(root) as items:
                    months = [d.name for d in items if MONTH.fullmatch(d.name) and d.is_dir(follow_symlinks=False)]
            except (OSError, RuntimeError):
                continue
            for month in sorted(months, reverse=True):
                with suppress(OSError), os.scandir(root / month) as folder:
                    for entry in folder:
                        if not entry.is_file(follow_symlinks=False):
                            continue
                        with suppress(OSError):
                            st = entry.stat(follow_symlinks=False)
                            if stat.S_ISREG(st.st_mode):
                                item = Candidate(root, month, entry.name, _identity(st))
                                files.setdefault(_family(entry.name), []).append(item)
        self.index = files

    def find(self, ref):
        if safe_name(ref.name) != ref.name:
            raise ValueError("unsafe_file_name")
        if not ref.md5 or ref.md5 == "0" * 32:
            return None, "file_digest_missing"
        if self.index is None:
            self.scan()
        matches = self.index.get(_family(ref.name), [])
        state = "not_downloaded"
        for item in matches:
            if item.identity[2] != ref.size:
                if state == "not_downloaded":
                    state = "file_size_mismatch"
                continue
            try:
                if _digest(item) == ref.md5 and _identity(item.path.lstat()) == item.identity:
                    return item, "verified"
                state = "file_digest_mismatch"
            except (OSError, ValueError):
                state = "file_changed"
        return None, state

    def destination(self, destination_dir):
        folder = Path(destination_dir) if destination_dir else Path.home() / "Downloads" / DEFAULT_FOLDER
        if not folder.is_absolute() or str(folder).startswith("//") or ".." in folder.parts:
            raise ValueError("absolute_directory_required")
        resolved = folder.resolve()
        for root in self.roots:
            if root.resolve() in (resolved, *resolved.parents):
                raise ValueError("destination_is_wechat_cache")
        return folder

    def check_download(self, ref, native, destination_dir):
        """Check both volumes and existing path components without creating anything."""
        folder = _local_root(self.destination(destination_dir))
        if native is None:
            raise ValueError("wechat_cache_unavailable")
        native = _local_root(Path(native))
        if native not in self.roots or native.resolve() != native:
            raise ValueError("wechat_cache_unavailable")
        devices = {}
        for path in (native, folder):
            if path != path.resolve():
                raise ValueError("unsafe_download_directory")
            while not path.exists():
                if path.is_symlink() or path.parent == path:
                    raise ValueError("unsafe_download_directory")
                path = path.parent
            if not path.is_dir() or not os.access(path, os.W_OK | os.X_OK):
                raise ValueError("download_directory_unavailable")
            device = path.stat().st_dev
            devices[device] = devices.get(device, 0) + ref.size
            if shutil.disk_usage(path).free < devices[device] + 8 * BLOCK:
                raise ValueError("insufficient_disk_space")

    def export(self, ref, destination_dir=None, wait_seconds=0):
        deadline = time.monotonic() + wait_seconds
        while True:
            item, state = self.find(ref)
            if item:
                break
            if state == "file_digest_missing" or time.monotonic() >= deadline:
                return {**ref.summary(), "saved": False, "error": state,
                        "hint": "未找到与消息大小和校验值一致的完整文件。可检查微信的下载状态。过期文件需请对方重发。"}
            time.sleep(min(0.75, max(0, deadline - time.monotonic())))
            self.index = None
        folder = self.destination(destination_dir)
        with item.open() as source, _directory(folder) as out:
            result = _save(source, out, ref)
        return {**ref.summary(), **result, "saved": True, "path": str(folder / result["saved_name"]),
                "source": "wechat_local", "verified": True}


@contextmanager
def _directory(folder):
    # /tmp and /var are system aliases on macOS. Reject links in user-controlled components.
    parts = _local_root(folder).parts[1:]
    fd = os.open("/", DIRECTORY)
    try:
        for part in parts:
            try:
                child = os.open(part, DIRECTORY, dir_fd=fd)
            except FileNotFoundError:
                with suppress(FileExistsError):
                    os.mkdir(part, 0o700, dir_fd=fd)
                child = os.open(part, DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def _preserve_quarantine(source, target):
    """macOS Python does not expose fgetxattr. Preserve this one attribute, never execute bits."""
    if sys.platform != "darwin":
        return
    lib = ctypes.CDLL(None, use_errno=True)
    tag = ctypes.create_string_buffer(65536)
    name = b"com.apple.quarantine"
    lib.fgetxattr.restype = ctypes.c_ssize_t
    size = lib.fgetxattr(source, name, tag, ctypes.c_size_t(len(tag)), 0, 0)
    if size < 0:
        if ctypes.get_errno() in (errno.ENOATTR, errno.ENOTSUP):
            return
        raise OSError("file_quarantine_unavailable")
    if size and lib.fsetxattr(target, name, tag, ctypes.c_size_t(size), 0, 0) != 0:
        raise OSError("file_quarantine_unavailable")


def _save(source, directory, ref):
    tmp = ".wechat-" + secrets.token_hex(16)
    fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600, dir_fd=directory)
    try:
        with os.fdopen(fd, "wb") as target:
            md5, sha = _read(source, target)
            if md5 != ref.md5 or target.tell() != ref.size:
                raise ValueError("file_changed")
            _preserve_quarantine(source, fd)
            target.flush()
            os.fsync(fd)
        stem, ext = os.path.splitext(ref.name)
        for i in range(1000):
            name = ref.name if not i else f"{stem} ({i}){ext}"
            try:
                # A hard link publishes a complete file exclusively, even with concurrent writers.
                os.link(tmp, name, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
                return {"saved_name": name, "sha256": sha, "reused": False}
            except FileExistsError:
                pass
            if _same_content(directory, name, ref.size, sha):
                return {"saved_name": name, "sha256": sha, "reused": True}
        raise ValueError("too_many_name_conflicts")
    finally:
        with suppress(FileNotFoundError):
            os.unlink(tmp, dir_fd=directory)

def _same_content(directory, name, size, sha):
    # A concurrent publisher unlinks its temporary name after creating the
    # final hard link. This advances ctime once. Verify again on that race.
    for _ in range(3):
        try:
            st = os.stat(name, dir_fd=directory, follow_symlinks=False)
            if not stat.S_ISREG(st.st_mode) or st.st_size != size:
                return False
            with os.fdopen(os.open(name, NOFOLLOW, dir_fd=directory), "rb") as f:
                if _read(f.fileno())[1] != sha:
                    return False
                if (_identity(st) == _identity(os.fstat(f.fileno()))
                        == _identity(os.stat(name, dir_fd=directory, follow_symlinks=False))):
                    return True
        except ValueError:
            continue
        except OSError:
            return False
    return False
