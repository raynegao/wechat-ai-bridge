"""Read an explicitly selected, static WeChat 4.x SQLite snapshot. No discovery or sync."""

import ctypes
import ctypes.util
import hashlib
import json
import os
import re
import sqlite3
import tempfile
from contextlib import ExitStack, closing, suppress
from functools import lru_cache
from pathlib import Path

from attachments import FILE_TYPES, Cache, parse_reference
from message_query import Source, cursor_for, fetch_rows, newest, parse_cursor

try:
    import zstandard
except ImportError:
    zstandard = None


MAX_FRAME = 8 << 20
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"


@lru_cache(maxsize=1)
def _decoder():
    # The stdio server processes one request at a time.
    return zstandard.ZstdDecompressor(max_window_size=MAX_FRAME)


@lru_cache(maxsize=1)
def _zstd():
    # The Codex process often has a minimal PATH and no Python zstandard module.
    # An existing Homebrew libzstd works in-process on either Mac architecture.
    paths = [root + "/opt/zstd/lib/libzstd.1.dylib" for root in ("/opt/homebrew", "/usr/local")]
    system = ctypes.util.find_library("zstd")
    if system:
        paths.append(system)
    for path in paths:
        try:
            lib = ctypes.CDLL(path)
            ptr, size = ctypes.c_void_p, ctypes.c_size_t
            lib.ZSTD_getFrameContentSize.argtypes = [ptr, size]
            lib.ZSTD_getFrameContentSize.restype = ctypes.c_ulonglong
            lib.ZSTD_decompress.argtypes = [ptr, size, ptr, size]
            lib.ZSTD_decompress.restype = size
            lib.ZSTD_isError.argtypes = [size]
            lib.ZSTD_isError.restype = ctypes.c_uint
            return lib
        except (AttributeError, OSError):
            continue


def decode_frame(data):
    offset = data.find(ZSTD_MAGIC)
    if offset < 0:
        return None
    frame = data[offset:]
    if zstandard is not None:
        try:
            if zstandard.frame_content_size(frame) > MAX_FRAME:
                return None
            out = _decoder().decompress(frame, max_output_size=MAX_FRAME)
            return out.decode("utf8", "replace")
        except (ValueError, zstandard.ZstdError):
            return None
    lib = _zstd()
    if lib is None:
        try:
            from compression.zstd import ZstdDecompressor, ZstdError
        except ImportError:
            return None
        try:
            decoder = ZstdDecompressor()
            out = decoder.decompress(frame, max_length=MAX_FRAME + 1)
            if decoder.eof and len(out) <= MAX_FRAME:
                return out.decode("utf8", "replace")
        except (ValueError, OSError, ZstdError):
            pass
        return None
    cap = lib.ZSTD_getFrameContentSize(frame, len(frame))
    if cap == 2**64 - 1:
        cap = MAX_FRAME
    if cap > MAX_FRAME:
        return None
    out = ctypes.create_string_buffer(cap)
    n = lib.ZSTD_decompress(out, cap, frame, len(frame))
    if not lib.ZSTD_isError(n):
        return ctypes.string_at(out, n).decode("utf8", "replace")
    return None


def config_dir():
    return Path.home() / "Library" / "Application Support" / "wechat-ai-bridge"


def configured():
    try:
        value = json.loads((config_dir() / "history.json").read_text())["directory"]
        if not isinstance(value, str) or not Path(value).is_absolute():
            raise ValueError("历史来源配置无效")
        return Path(value)
    except FileNotFoundError:
        return None


def remember(root):
    root = Path(root).expanduser().resolve(strict=True)
    with Snapshot(root):
        pass
    cfg = config_dir()
    cfg.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=cfg, delete=False, encoding="utf-8") as tmp:
        name = Path(tmp.name)
        try:
            json.dump({"directory": str(root)}, tmp, ensure_ascii=False)
            tmp.flush()
            os.fsync(tmp.fileno())
            name.replace(cfg / "history.json")
        finally:
            name.unlink(missing_ok=True)


def snapshot_reference(raw, kind):
    if isinstance(raw, bytes):
        raw = decode_frame(raw) if ZSTD_MAGIC in raw else raw.decode("utf-8", "replace")
    return parse_reference(raw, kind)


class Snapshot:
    def __init__(self, root):
        if root is None:
            raise ValueError("snapshot_not_configured")
        self.root = Path(root).expanduser().resolve(strict=True)
        self.stack = ExitStack()

    def _open(self, p):
        if not p.resolve(strict=True).is_relative_to(self.root):
            raise ValueError("snapshot_path_outside_directory")
        with p.open("rb") as f:
            if f.read(16) != b"SQLite format 3\0":
                raise ValueError("snapshot_not_plain_sqlite")
        for ext in ("-wal", "-journal"):
            sidecar = Path(str(p) + ext)
            if sidecar.exists() and sidecar.stat().st_size:
                raise ValueError("snapshot_not_static")
        uri = p.resolve().as_uri() + "?mode=ro&immutable=1"
        db = self.stack.enter_context(closing(sqlite3.connect(uri, uri=True)))
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA temp_store=MEMORY")
        return db

    @staticmethod
    def _table(db, table, cols):
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone() is None:
            raise ValueError("snapshot_schema_unsupported")
        columns = {r[1] for r in db.execute(f'PRAGMA table_info("{table}")')}
        if not set(cols) <= columns:
            raise ValueError("snapshot_schema_unsupported")

    def __enter__(self):
        try:
            if not self.root.is_dir():
                raise ValueError("snapshot_directory_required")
            layouts = []
            for m, c in [(self.root, self.root / "contact.db"),
                         (self.root / "message", self.root / "contact" / "contact.db")]:
                parts = sorted((p for p in m.glob("message_*.db")
                                if re.fullmatch(r"message_[0-9]+\.db", p.name)),
                               key=lambda p: int(p.stem.split("_")[1]))
                if parts and c.is_file():
                    layouts.append((parts, c))
            if len(layouts) != 1:
                raise ValueError("snapshot_files_missing_or_ambiguous")
            parts, contacts = layouts[0]
            self.ct = self._open(contacts)
            self._table(self.ct, "contact", ("username", "remark", "nick_name"))
            self.parts = {}
            for p in parts:
                db = self._open(p)
                self._table(db, "Name2Id", ("user_name",))
                self.parts[p.name] = db
            return self
        except BaseException:
            self.stack.close()
            raise

    def __exit__(self, *exc):
        self.stack.close()

    def catalog(self):
        contacts = {u: (r or n or u) for u, r, n in
                    self.ct.execute("SELECT username, remark, nick_name FROM contact")}
        chats = {}
        for name, db in self.parts.items():
            tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table' AND name GLOB 'Msg_*'")}
            for u, in db.execute("SELECT user_name FROM Name2Id WHERE user_name IS NOT NULL"):
                if not isinstance(u, str):
                    continue
                tbl = "Msg_" + hashlib.md5(u.encode()).hexdigest()
                if tbl in tables:
                    chats.setdefault(u, (contacts.get(u, u), tbl, []))[2].append(name)
        return chats

    def download(self, chat, shard, local_id, destination_dir=None):
        # local_id is unique only within this account, table and shard.
        catalog = self.catalog()
        matches = [chat] if chat in catalog else [key for key, value in catalog.items() if value[0] == chat]
        if len(matches) != 1:
            raise ValueError("chat_ambiguous" if matches else "chat_not_found")
        _, table, parts = catalog[matches[0]]
        if shard not in parts:
            raise ValueError("snapshot_shard_mismatch")
        db = self.parts[shard]
        self._table(db, table, ("local_id", "message_content", "local_type"))
        rows = db.execute(f'SELECT message_content, local_type FROM "{table}" WHERE local_id=? LIMIT 2',
                          (local_id,)).fetchall()
        if len(rows) != 1:
            raise ValueError("message_not_found" if not rows else "ambiguous_file_message")
        ref = snapshot_reference(*rows[0])
        cache = Cache([self.root / "media/file", self.root / "msg/file"])
        data = cache.export(ref, destination_dir)
        return {**data, "source": "snapshot", "shard": shard, "local_id": local_id}

    def query(self, method, chat, query, limit, since, before, decode, cursor=None):
        chats = self.catalog()
        if method == "list_chats":
            rows = [{"chat": k, "display": v[0]} for k, v in sorted(chats.items())][:limit]
            return {"source": "snapshot", "chats": rows, "total_chats": len(chats)}
        if chat:
            matches = [chat] if chat in chats else [k for k, v in chats.items() if v[0] == chat]
            if len(matches) != 1:
                return {"error": "chat_ambiguous" if matches else "chat_not_found",
                        "candidates": matches[:10], "source": "snapshot"}
        else:
            matches = chats.keys()
        position = parse_cursor(cursor)
        if position and position[2] not in self.parts:
            raise ValueError("cursor_source_mismatch")
        if position and chat and position[3] != matches[0]:
            raise ValueError("cursor_chat_mismatch")
        sources = []
        for uid in matches:
            _, tbl, shards = chats[uid]
            for shard in shards:
                db = self.parts[shard]
                self._table(db, tbl, ("local_id", "create_time", "message_content", "local_type"))
                sources.append(Source(db, tbl, uid, shard))
        undecoded = 0
        needle = (query or "").casefold()

        def matches_text(raw, kind):
            nonlocal undecoded
            _, matched, decoded = decode(raw, kind, needle)
            undecoded += int(not decoded)
            return matched

        keys = newest(sources, limit + 1, since, before, position, matches_text if query else None)
        page = keys[:limit]
        messages = []
        rows = fetch_rows(sources, page, "message_content, local_type")
        for (ts, ident, shard, uid), (_, raw, kind) in zip(page, rows):
            text, _, decoded = decode(raw, kind, needle, render=True)
            if not query:
                undecoded += int(not decoded)
            info = {}
            if kind in FILE_TYPES:
                with suppress(ValueError):
                    info = {"local_id": ident, **snapshot_reference(raw, kind).summary()}
            messages.append({**info, "chat": uid, "display": chats[uid][0], "ts": ts, "id": ident,
                             "shard": shard, "text": text})
        return {"source": "snapshot", "shards": len(self.parts), "messages": messages,
                "undecoded_scanned": undecoded, "has_more": len(keys) > limit,
                "next_cursor": cursor_for(page[-1]) if len(keys) > limit else None}
