"""Subprocess tests using only synthetic chats and an isolated home directory."""

import hashlib
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class FullTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.repo = self.home / "new Mac 中文"
        (self.repo / "bin").mkdir(parents=True)
        (self.repo / "tools").mkdir()
        for f in ("server.py", "attachments.py", "message_query.py", "full_mode.py", "history_source.py", "tools/install_screen.py", "install.sh"):
            shutil.copy2(ROOT / f, self.repo / f)
        self.env = {"HOME": str(self.home), "PATH": os.defpath, "LANG": "en_US.UTF-8"}
        self.cli = self.repo / "bin/wechat-cli4x"
        self.cli.write_text(f"""#!{sys.executable}
import json, os, sys
from pathlib import Path
assert sys.argv[1:]==['portable']
p=json.load(sys.stdin)
home=Path(os.environ['HOME'])
with (home/'calls').open('a') as f: print(json.dumps(p),file=f)
if (home/'bad-cli').exists(): sys.exit(12)
action=p['action']
if action=='status': out={{'state':'ready','accessibility':True}}
elif action=='open': out={{'state':'window_ready','opened':True,'target_verified':True,'sent':False}}
elif action=='download_file' and 'source_title' in p:
    out={{'saved':False,'state':'download_pending','download_requested':True,'retry':False}}
elif action=='download_file': out={{'saved':True}}
elif action in ('send','send_file'): out={{'state':'preflight_ready' if p['dry_run'] else 'cancelled','sent':False}}
elif (home/'blocked').exists(): out={{'error':'window_capture_blocked'}}
else: out={{'source':'ui','pages_read':2,'stop_reason':'page_limit','messages':[{{'text':'old on second page'}}]}}
print(json.dumps(out))
""")
        self.cli.chmod(0o700)
        self.snap = self.home / "A # ? % 快照"
        self.snap.mkdir()
        self.cfg = self.home / "Library/Application Support/wechat-ai-bridge/history.json"
        self.sql(self.snap / "contact.db", "CREATE TABLE contact(username,remark,nick_name);"
                 "INSERT INTO contact VALUES('a','甲','甲'),('b','乙','乙');")
        for n, uid, message, ts in [(0, "a", "上月车票", 100), (1, "b", "今天车票", 400),
                                    (2, "a", "去年订票", 10)]:
            tbl = "Msg_" + hashlib.md5(uid.encode()).hexdigest()
            self.sql(self.snap / f"message_{n}.db", f"CREATE TABLE Name2Id(user_name);"
                     f"INSERT INTO Name2Id VALUES('{uid}');"
                     f"CREATE TABLE {tbl}(local_id,create_time,message_content,local_type);"
                     f"INSERT INTO {tbl} VALUES(1,{ts},'{message}',1);")

    @staticmethod
    def sql(path, sql):
        db = sqlite3.connect(path)
        try:
            db.executescript(sql)
        finally:
            db.close()

    def run_cmd(self, cmd, data=None):
        return subprocess.run(cmd, cwd=self.repo, env=self.env, text=True, input=data, capture_output=True,
                              timeout=10, check=False)

    def bind(self, path=None):
        return self.run_cmd([sys.executable, "-IB", "tools/install_screen.py", "--bind-history",
                             str(path or self.snap)])

    def rpc(self, method, params=None):
        req = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}
        p = self.run_cmd([sys.executable, "-IB", "server.py", "--full"], json.dumps(req) + "\n")
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)["result"]

    def call(self, name, **args):
        result = self.rpc("tools/call", {"name": name, "arguments": args})
        data = json.loads(result["content"][0]["text"])
        self.assertEqual("error" in data, result.get("isError", False))
        return data

    def test_standalone_without_sync_or_credentials(self):
        self.assertEqual(len(self.rpc("tools/list")["tools"]), 9)
        self.assertEqual(self.call("wechat_status")["snapshot"]["state"], "not_configured")
        self.assertEqual(self.call("chat_history", chat="甲")["pages_read"], 2)
        self.assertFalse((self.repo / "plain").exists())
        self.assertFalse((self.home / ".wcdb-key-tool").exists())
        self.assertFalse((self.home / "Library/LaunchAgents").exists())

    def test_portable_open_takes_no_text_and_does_not_read_a_snapshot(self):
        for args in ({"to": "甲", "text": "never"}, {"to": "甲", "dry_run": False}, {"to": ""}, {}):
            self.assertIn("error", self.call("wechat_open_chat", **args))
        self.assertFalse((self.home / "calls").exists())
        self.assertEqual(self.call("wechat_open_chat", to="甲"), {
            "state": "window_ready", "target_verified": True, "opened": True, "sent": False})
        self.assertEqual(json.loads((self.home / "calls").read_text()), {"action": "open", "chat": "甲"})
        self.assertFalse((self.repo / "plain").exists())
        self.assertFalse(self.cfg.exists())

    def test_multi_shard_query_and_date_filter(self):
        self.assertEqual(self.bind().returncode, 0)
        self.assertEqual(self.call("wechat_status")["snapshot"], {"state": "ready", "shards": 3})
        found = self.call("search_messages", query="车票")
        self.assertEqual([r["display"] for r in found["messages"]], ["乙", "甲"])
        scoped = self.call("chat_history", chat="甲", since=10, before=100)
        self.assertEqual([r["text"] for r in scoped["messages"]], ["去年订票"])
        self.assertEqual(self.call("list_chats")["total_chats"], 2)
        self.assertEqual(self.cfg.stat().st_mode & 0o777, 0o600)
        self.assertFalse(list(self.snap.glob("*-shm")))

    def test_snapshot_cursor_handles_shard_ties_and_stays_off_ui(self):
        for index, user in enumerate(("a", "b", "a")):
            table = "Msg_" + hashlib.md5(user.encode()).hexdigest()
            self.sql(self.snap / f"message_{index}.db", f"UPDATE {table} SET create_time=99, message_content='同秒'")
        self.assertEqual(self.bind().returncode, 0)
        first = self.call("search_messages", query="同秒", limit=1)
        second = self.call("search_messages", query="同秒", limit=1, cursor=first["next_cursor"])
        last = self.call("search_messages", query="同秒", limit=1, cursor=second["next_cursor"])
        self.assertEqual([p["messages"][0]["shard"] for p in (first, second, last)],
                         ["message_2.db", "message_1.db", "message_0.db"])
        self.assertFalse(last["has_more"])
        self.assertIsNone(last["next_cursor"])
        result = self.call("chat_history", chat="甲", cursor=first["next_cursor"])
        self.assertEqual(result["source"], "snapshot")
        self.assertEqual([m["shard"] for m in result["messages"]], ["message_0.db"])
        self.assertIn("error", self.call("chat_history", chat="甲", cursor="bad"))
        self.assertIn("error", self.call("chat_history", chat="甲", before=10, since=10))
        self.assertFalse((self.home / "calls").exists())

    def test_prefers_ui_then_falls_back_to_bound_source(self):
        self.assertEqual(self.bind().returncode, 0)
        self.assertEqual(self.call("search_messages", query="车票", chat="甲")["source"], "ui")
        (self.home / "blocked").touch()
        result = self.call("search_messages", query="车票", chat="甲")
        self.assertEqual(result["source"], "snapshot")
        self.assertEqual(result["ui_attempt"]["error"], "window_capture_blocked")
        self.assertEqual(self.call("chat_history", chat="甲", source="ui")["error"], "window_capture_blocked")
        self.assertEqual(self.call("search_messages", query="车票", source="ui")["error"], "ui_requires_chat")

    def test_exact_window_download_does_not_read_snapshot_or_replay(self):
        params = {"file_name": "报告.pdf", "source_title": "示例群", "size_bytes": 12345}
        for args in ({"file_name": "a.txt", "size_bytes": 10}, {"source_title": "b"},
                     dict(params, destination_dir="/tmp"), dict(params, local_id=12),
                     dict(params, size_bytes=True), dict(params, size_bytes=-10)):
            self.assertIn("error", self.call("wechat_download_file", **args))
        self.assertFalse((self.home / "calls").exists())
        result = self.call("wechat_download_file", **params)
        self.assertTrue(result["download_requested"])
        self.assertFalse(result["saved"])
        (self.home / "bad-cli").touch()
        lost = self.call("wechat_download_file", **params)
        self.assertIsNone(lost["download_requested"])
        self.assertFalse(lost["retry"])
        calls = (self.home / "calls").read_text().splitlines()
        self.assertEqual([json.loads(i) for i in calls], [dict(params, action="download_file")] * 2)

    def test_portable_file_uses_preflight_confirmation_and_no_implicit_retry(self):
        args = {"to": "甲", "path": "/example/report.pdf"}
        self.assertEqual(self.call("wechat_send_file", **args)["state"], "preflight_ready")
        self.assertEqual(self.call("wechat_send_file", **args, dry_run=False)["error"], "file_preflight_required")
        self.assertEqual(self.call("wechat_send_file", **args, dry_run=0)["error"], "invalid_dry_run")
        digest = hashlib.sha256(b"abc").hexdigest()
        self.assertEqual(self.call("wechat_send_file", **args, sha256=digest, dry_run=False)["state"], "cancelled")
        self.assertTrue(self.call("wechat_download_file", file_name="test.txt")["saved"])
        self.assertIn("error", self.call("wechat_download_file", chat="b", file_name="a"))
        (self.home / "bad-cli").touch()
        reply = self.call("wechat_send_file", **args, sha256=digest, dry_run=False)
        self.assertIsNone(reply["sent"])
        self.assertFalse(reply["retry"])
        calls = [json.loads(line) for line in (self.home / "calls").read_text().splitlines()]
        self.assertEqual(len(calls), 4)
        self.assertEqual(calls[0]["action"], "send_file")
        self.assertTrue(calls[0]["dry_run"])

    def test_attachment_from_explicit_snapshot_binds_chat_shard_id_and_digest(self):
        self.assertEqual(self.bind().returncode, 0)
        table = "Msg_" + hashlib.md5(b"a").hexdigest()
        xml = ("<appmsg><type>6</type><title>demo.txt</title><appattach><totallen>3</totallen></appattach>"
               f"<md5>{hashlib.md5(b'abc').hexdigest()}</md5></appmsg>")
        self.sql(self.snap / "message_2.db", f"INSERT INTO {table} VALUES(2,500,'{xml}',25769803825);")
        folder = self.snap / "media/file/2026-03"
        folder.mkdir(parents=True)
        (folder / "demo.txt").write_bytes(b"abc")
        row = self.call("chat_history", chat="甲", source="snapshot")["messages"][0]
        self.assertEqual(row["file_name"], "demo.txt")
        args = {k: row[k] for k in ("chat", "shard", "local_id")}
        self.assertEqual(self.call("wechat_download_file", **{**args, "shard": "message_1.db"})["error"],
                         "snapshot_shard_mismatch")
        self.assertIn("error", self.call("wechat_download_file", **{**args, "shard": "../message_2.db"}))
        reply = self.call("wechat_download_file", **args)
        self.assertEqual(reply["source"], "snapshot")
        self.assertEqual(Path(reply["path"]).read_bytes(), b"abc")
        self.assertFalse((self.home / "calls").exists())

    def test_invalid_or_encrypted_sources_do_not_replace_selection(self):
        self.assertEqual(self.bind().returncode, 0)
        original = self.cfg.read_bytes()
        other = self.home / "invalid"
        other.mkdir()
        (other / "message_0.db").write_bytes(b"x" * 30)
        (other / "contact.db").write_bytes(b"x" * 30)
        self.assertNotEqual(self.bind(other).returncode, 0)
        self.assertEqual(self.cfg.read_bytes(), original)
        (self.snap / "message_0.db-wal").write_bytes(b"not a static snapshot")
        bad = self.call("wechat_status")
        self.assertEqual(bad["ui"]["state"], "ready")
        self.assertEqual(bad["snapshot"]["error"], "snapshot_not_static")

    def test_unsupported_schema_and_symlink_escape(self):
        (self.snap / "message_0.db").unlink()
        self.sql(self.snap / "message_0.db", "CREATE TABLE other(x)")
        self.assertNotEqual(self.bind().returncode, 0)
        external = self.home / "external.db"
        (self.snap / "message_0.db").rename(external)
        (self.snap / "message_0.db").symlink_to(external)
        self.assertIn("snapshot_path_outside_directory", self.bind().stderr)

    def test_search_entire_message_and_treat_percent_literally(self):
        tbl = "Msg_" + hashlib.md5(b"a").hexdigest()
        db = sqlite3.connect(self.snap / "message_0.db")
        try:
            db.execute(f"INSERT INTO {tbl} VALUES(2,110,?,1)", ("x" * 2100 + "%",))
            db.commit()
        finally:
            db.close()
        self.assertEqual(self.bind().returncode, 0)
        messages = self.call("search_messages", query="%")["messages"]
        self.assertEqual([r["id"] for r in messages], [2])
        self.assertIn("%", messages[0]["text"])

    def test_send_preflight_by_default_and_cancellation(self):
        args = {"to": "甲", "text": "never sent"}
        self.assertEqual(self.call("wechat_send_message", **args)["state"], "preflight_ready")
        self.assertEqual(self.call("wechat_send_message", dry_run=False, **args)["state"], "cancelled")
        self.assertEqual(self.call("wechat_send_message", dry_run="false", **args)["error"], "invalid_dry_run")
        (self.home / "bad-cli").touch()
        unknown = self.call("wechat_send_message", dry_run=False, **args)
        self.assertIsNone(unknown["sent"])
        self.assertFalse(unknown["retry"])
        history = [json.loads(s) for s in (self.home / "calls").read_text().splitlines()]
        self.assertEqual([q["dry_run"] for q in history], [True, False, False])

    def test_compressed_rows_are_searchable_or_disclosed(self):
        # A standard Zstandard frame for "zstd:keyword", plus one invalid frame.
        valid = bytes.fromhex("28b52ffd04586100007a7374643a6b6579776f72643da7d586")
        tbl = "Msg_" + hashlib.md5(b"a").hexdigest()
        db = sqlite3.connect(self.snap / "message_0.db")
        try:
            db.executemany(f"INSERT INTO {tbl} VALUES(?,200,?,1)", [(2, valid), (3, valid[:9])])
            db.commit()
        finally:
            db.close()
        self.assertEqual(self.bind().returncode, 0)
        found = self.call("search_messages", query="keyword")
        if found["messages"]:
            self.assertEqual(found["messages"][0]["text"], "zstd:keyword")
            self.assertEqual(found["undecoded_scanned"], 1)
        else:  # A fresh Mac can legitimately have no optional Zstandard decoder.
            self.assertEqual(found["undecoded_scanned"], 2)

    def test_nested_layout_and_ambiguous_contact_names(self):
        for folder in ("message", "contact"):
            (self.snap / folder).mkdir()
            for f in self.snap.glob(folder + "*.db"):
                f.rename(self.snap / folder / f.name)
        self.sql(self.snap / "contact/contact.db", "UPDATE contact SET remark='同名';")
        self.assertEqual(self.bind().returncode, 0)
        result = self.call("chat_history", chat="同名", source="snapshot")
        self.assertEqual(result["error"], "chat_ambiguous")
        self.assertEqual(self.call("chat_history", chat="b", source="snapshot")["messages"][0]["chat"], "b")

    def test_flags_and_nonpositive_limits(self):
        for args in (["--full", "--screen-only"], ["--full", "--with-key-extract"],
                     ["--history-dir", "example"], ["--full", "--history-dir"]):
            self.assertEqual(self.run_cmd(["/bin/bash", "install.sh", *args]).returncode, 2)
        self.assertIn("error", self.call("chat_history", chat="甲", pages=13))
        self.assertIn("error", self.call("chat_history", chat="甲", limit=False))
        self.assertFalse((self.home / "calls").exists())
