"""Read an explicitly selected, static WeChat 4.x SQLite snapshot. No discovery or sync."""

from contextlib import ExitStack, closing
import ctypes
from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import tempfile


@lru_cache(maxsize=1)
def _zstd():
    # The Codex process often has a minimal PATH and no Python zstandard module.
    # An existing Homebrew libzstd works in-process on either Mac architecture.
    for prefix in ("/opt/homebrew", "/usr/local"):
        try:
            lib = ctypes.CDLL(prefix + "/opt/zstd/lib/libzstd.1.dylib")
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
    frame = data[data.index(b"\x28\xb5\x2f\xfd"):]
    lib = _zstd()
    if lib is None:
        budget = 8 << 20
        try:
            from compression.zstd import ZstdDecompressor
        except ImportError:
            try:
                import zstandard
            except ImportError:
                return None
            try:
                with zstandard.ZstdDecompressor().stream_reader(frame) as reader:
                    out = reader.read(budget + 1)
            except (ValueError, zstandard.ZstdError):
                return None
        else:
            try:
                decoder = ZstdDecompressor()
                out = decoder.decompress(frame, max_length=budget + 1)
                if not decoder.eof:
                    return None
            except (ValueError, OSError):
                return None
        return out.decode("utf8", "replace") if len(out) <= budget else None
    cap = lib.ZSTD_getFrameContentSize(frame, len(frame))
    if cap == 2**64 - 1:  # Unknown size; impose a bound also in this case.
        cap = 8 << 20
    if cap > 8 << 20:
        return None
    out = ctypes.create_string_buffer(cap)
    n = lib.ZSTD_decompress(out, cap, frame, len(frame))
    return None if lib.ZSTD_isError(n) else out.raw[:n].decode("utf8", "replace")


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

    def query(self, method, chat, query, limit, since, before, decode):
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
        results = []
        undecoded = 0
        needle = (query or "").casefold()
        for uid in matches:
            title, tbl, shards = chats[uid]
            for shard in shards:
                db = self.parts[shard]
                self._table(db, tbl, ("local_id", "create_time", "message_content", "local_type"))
                sql = f'SELECT local_id,create_time,message_content,local_type FROM "{tbl}"'
                args, filters = [], []
                if since is not None:
                    filters.append("create_time >= ?")
                    args.append(since)
                if before is not None:
                    filters.append("create_time < ?")
                    args.append(before)
                if filters:
                    sql += " WHERE " + " AND ".join(filters)
                sql += " ORDER BY create_time DESC, local_id DESC"
                if not query:
                    sql += " LIMIT ?"
                    args.append(limit)
                hits = 0
                for ident, ts, raw, kind in db.execute(sql, args):
                    text, matched, decoded = decode(raw, kind, needle)
                    undecoded += int(not decoded)
                    if not matched:
                        continue
                    results.append({"chat": uid, "display": title, "ts": ts, "id": ident,
                                    "shard": shard, "text": text})
                    hits += 1
                    if hits >= limit:
                        break
                results.sort(key=lambda r: (r["ts"], r["id"], r["shard"], r["chat"]), reverse=True)
                del results[limit:]
        return {"source": "snapshot", "shards": len(self.parts), "messages": results,
                "undecoded_scanned": undecoded}
