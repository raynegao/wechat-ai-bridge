"""Bounded chronological queries shared by both SQLite-backed MCP modes."""

from __future__ import annotations

import base64
import binascii
import heapq
import json
import sqlite3
from typing import NamedTuple


class Source(NamedTuple):
    db: sqlite3.Connection
    table: str  # Always constructed from a username digest, never supplied by the caller.
    chat: str
    shard: str
    latest: int | None = None


def cursor_for(key):
    # The complete tie break matters even within one second, including across shards.
    data = json.dumps(key, separators=(",", ":"), ensure_ascii=False).encode()
    return base64.urlsafe_b64encode(data).decode()


def parse_cursor(token):
    if token is None:
        return None
    try:
        if not isinstance(token, str) or not 1 <= len(token) <= 2048:
            raise ValueError()
        key = json.loads(base64.b64decode(token, altchars=b"-_", validate=True))
        if (not isinstance(key, list) or len(key) != 4
                or not all(type(v) is int and -(2**63) <= v < 2**63 for v in key[:2])
                or not all(isinstance(v, str) for v in key[2:])):
            raise ValueError()
        return tuple(key)
    except (ValueError, binascii.Error, RecursionError):
        raise ValueError("invalid_cursor") from None


def time_filter(src, since, before, cursor, floor=None):
    """SQL bounds for a single source, ordered by (time, id, shard, chat) DESC."""
    filters, args = [], []
    if floor is not None:
        since = floor if since is None else max(since, floor)
    if since is not None:
        filters.append("create_time >= ?")
        args.append(since)
    if before is not None:
        filters.append("create_time < ?")
        args.append(before)
    if cursor:
        op = "<=" if (src.shard, src.chat) < cursor[2:] else "<"
        filters.append(f"(create_time, local_id) {op} (?, ?)")
        args.extend(cursor[:2])
    return (" WHERE " + " AND ".join(filters) if filters else ""), args


def newest(sources, limit, since=None, before=None, cursor=None, match=None):
    """Keep only the winning keys. No SQL sorts of message bodies or global row pools."""
    heap = []
    for src in sources:
        floor = heap[0][0] if len(heap) == limit else None
        if src.latest is not None and ((floor is not None and src.latest < floor)
                                       or (since is not None and src.latest < since)):
            continue
        where, args = time_filter(src, since, before, cursor, floor)
        if match is None:
            sql = (f'SELECT create_time, local_id FROM "{src.table}"{where}'
                   ' ORDER BY create_time DESC, local_id DESC LIMIT ?')
            args.append(limit)
        else:
            # Descending IDs often find fresh hits early. IDs are NOT guaranteed to
            # follow timestamps, so keep comparing every candidate by its actual key.
            sql = (f'SELECT create_time, local_id, message_content, local_type'
                   f' FROM "{src.table}"{where} ORDER BY local_id DESC')
        for row in src.db.execute(sql, args):
            key = (row[0], row[1], src.shard, src.chat)
            if len(heap) == limit and key <= heap[0]:
                if match is None:
                    break
                continue
            if match is not None and not match(row[2], row[3]):
                continue
            if len(heap) == limit:
                heapq.heapreplace(heap, key)
            else:
                heapq.heappush(heap, key)
    return sorted(heap, reverse=True)


def fetch_rows(sources, keys, columns):
    """Read the selected bodies in one small batch per chat, restoring output order."""
    lookup = {(s.shard, s.chat): s for s in sources}
    batches = {}
    for ts, ident, shard, chat in keys:
        batches.setdefault((shard, chat), []).append(ident)
    rows = {}
    for pair, ids in batches.items():
        src = lookup[pair]
        marks = ",".join("?" for _ in ids)
        sql = f'SELECT local_id, {columns} FROM "{src.table}" WHERE local_id IN ({marks})'
        for row in src.db.execute(sql, ids):
            rows[pair + (row[0],)] = row
    for ts, ident, shard, chat in keys:
        yield rows[shard, chat, ident]
