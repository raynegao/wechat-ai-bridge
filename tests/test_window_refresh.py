"""Exercise the actual sync entry with a scratch HOME, synthetic SQLite and a stub importer."""
import os
import sqlite3
import subprocess
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

import server

SCRIPT = Path(__file__).resolve().parents[1] / "sync.sh"


class WindowRefreshTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name)
        self.root = home / "测试 bridge"
        self.plain = self.root / "plain"
        self.plain.mkdir(parents=True)
        self.env = {"HOME": str(home), "PATH": os.defpath, "WECHAT_BRIDGE_DIR": str(self.root),
                    "PYTHONUTF8": "1"}
        self.accounts = home / "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"
        self.input = self.accounts / "wxid_demo/db_storage"
        (self.root / "tools").mkdir()
        (self.root / "all_keys.json").write_text("{}")
        (self.root / "tools/wcdb_key_tool_macos.py").write_text("""
import shutil, sys
from pathlib import Path
assert sys.argv[1] == "decrypt"
source = Path(sys.argv[sys.argv.index("--db-dir") + 1])
dest = Path(sys.argv[sys.argv.index("--output") + 1])
for path in source.glob("*/*.db"):
    copy = dest / path.relative_to(source)
    copy.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(path, copy)
""")
        (self.root / "tools/decrypt_media.py").write_text('open("unexpected-export", "w").close()')
        self.db("contact/contact.db")
        self.db("session/session.db")

    def db(self, rel):
        path = self.input / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(path)) as db:
            db.execute("CREATE TABLE sample(id INTEGER)")
            db.commit()

    def refresh(self, mode, success=True):
        proc = subprocess.run(["/bin/bash", str(SCRIPT), mode], cwd=self.root, env=self.env, check=False,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=15)
        self.assertEqual(proc.returncode == 0, success)
        self.assertEqual(list(self.plain.glob(".sync.*")), [])
        self.assertEqual(list(self.plain.glob("*.db.tmp.*")), [])
        self.assertFalse((self.root / "unexpected-export").exists())
        self.assertFalse((self.plain / ".media-updated").exists())

    def test_chat_index_alone_cannot_mark_messages_fresh(self):
        self.refresh("--window-index")
        self.assertEqual({p.name for p in self.plain.iterdir()}, {"contact.db", "session.db"})
        self.db("message/message_0.db")
        self.refresh("--db-only")
        self.assertTrue((self.plain / ".updated").is_file())
        self.assertTrue((self.plain / "message_0.db").is_file())

    def test_bad_snapshot_never_replaces_valid_index(self):
        self.refresh("--window-index")
        before = {p.name: p.stat().st_ino for p in self.plain.iterdir()}
        (self.input / "session/session.db").write_bytes(b"corrupt")
        self.refresh("--window-index", success=False)
        self.assertEqual(before, {p.name: p.stat().st_ino for p in self.plain.iterdir()})

    def test_multiple_account_roots_do_not_select_a_recipient(self):
        other = self.accounts / "wxid_other/db_storage/session/session.db"
        other.parent.mkdir(parents=True)
        other.touch()
        self.refresh("--window-index", success=False)
        self.assertEqual(list(self.plain.iterdir()), [])

    def test_independent_refresh_clocks(self):
        with patch.object(server, "PLAIN_DIR", str(self.plain)), \
                patch.object(server, "CONTACT_DB", str(self.plain / "contact.db")), \
                patch.object(server, "SYNC_SCRIPT", str(SCRIPT)), \
                patch.object(server, "SYNC_MAX_AGE", 60), \
                patch.object(server.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as run:
            self.assertTrue(server._maybe_sync(window_only=True))
            self.assertEqual(run.call_args.args[0][-1], "--window-index")
            for name in ("contact.db", "session.db"):
                (self.plain / name).touch()
            self.assertIsNone(server._maybe_sync(window_only=True))
            self.assertTrue(server._maybe_sync(db_only=True))
            self.assertEqual(run.call_args.args[0][-1], "--db-only")
            (self.plain / ".updated").touch()
            self.assertIsNone(server._maybe_sync(db_only=True))
            self.assertTrue(server._maybe_sync())
            self.assertEqual(run.call_args.args[0], ["/bin/bash", str(SCRIPT)])
            self.assertEqual(run.call_count, 3)
