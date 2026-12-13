"""Run with python3 -B -m unittest discover -s tests. No WeChat or private data required."""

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


def call(name, **args):
    return {"method": "tools/call", "params": {"name": name, "arguments": args}}


def body(response):
    return json.loads(response["content"][0]["text"])


class ScreenTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="wechat-test-")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.root = self.home / "测试 bridge"
        (self.root / "bin").mkdir(parents=True)
        self.cli = self.root / "bin/wechat-cli4x"
        self.cli.write_text("""#!/bin/sh
echo "$*" >> "$HOME/cli-ran"
case "$1" in
  status) echo '{"state":"ready","wechat_running":true}' ;;
  read) echo '{"chat":"demo","messages":[{"text":"测试"}]}' ;;
  *) exit 99 ;;
esac
""")
        self.cli.chmod(0o700)
        for name in ("server.py", "attachments.py", "message_query.py", "history_source.py", "full_mode.py"):
            shutil.copyfile(ROOT / name, self.root / name)
        for script in ("sync.sh", "sync-wecom.sh"):
            (self.root / script).write_text('touch "$HOME/sync-ran"\nexit 1\n')
        self.env = {"HOME": str(self.home), "PATH": os.defpath, "PYTHONUTF8": "1"}

    def rpc(self, *requests, screen=True):
        command = [sys.executable, "-IB", str(self.root / "server.py")]
        if screen:
            command.append("--screen-only")
        data = "".join(json.dumps(dict(r, jsonrpc="2.0", id=i)) + "\n"
                       for i, r in enumerate(requests))
        proc = subprocess.run(command, cwd=self.home, env=self.env, input=data,
                              capture_output=True, text=True, timeout=10, check=True)
        rows = [json.loads(line) for line in proc.stdout.splitlines()]
        self.assertEqual([r["id"] for r in rows], list(range(len(requests))))
        return [row["result"] for row in rows]

    def test_read_without_database_in_either_mode(self):
        for screen in (True, False):
            hello, listing, status, read = self.rpc(
                {"method": "initialize"}, {"method": "tools/list"},
                call("wechat_status"), call("wechat_read_screen", limit=1), screen=screen)
            self.assertEqual(hello["serverInfo"]["name"], "wechat-bridge")
            tools = {t["name"]: t for t in listing["tools"]}
            if screen:
                self.assertEqual(set(tools), {"wechat_status", "wechat_read_screen"})
                self.assertNotIn("chat", tools["wechat_read_screen"]["inputSchema"]["properties"])
                self.assertEqual(body(status)["mode"], "screen_only")
            else:
                self.assertEqual(len(tools), 18)
                self.assertIn("wechat_open_chat", tools)
                self.assertEqual(body(status)["db_missing"], ["message_0.db", "contact.db"])
            self.assertEqual(body(status)["state"], "ready")
            self.assertEqual(body(read)["messages"], [{"text": "测试"}])
        self.assertEqual((self.home / "cli-ran").read_text().splitlines(),
                         ["status", "read --limit 1"] * 2)
        self.assertFalse((self.home / "sync-ran").exists())
        self.assertFalse((self.root / "plain").exists())

    def test_direct_calls_cannot_bypass_read_only(self):
        (self.root / "wecom_keys.json").touch()
        requests = [call("wechat_send_message", to="demo", text="test"),
                    call("wechat_send_file", to="a", path="/example", dry_run=False),
                    call("wechat_download_file", chat="a", local_id=1),
                    call("list_chats"), call("wecom_list_chats"), call("wechat_open_chat", to="demo"),
                    call("wechat_read_screen", chat="demo"), call("wechat_status", debug=True)]
        for invalid in (False, 0, 51, "--chat", None):
            requests.append(call("wechat_read_screen", limit=invalid))
        self.assertTrue(all(r.get("isError") for r in self.rpc(*requests)))
        self.assertFalse((self.home / "cli-ran").exists())
        self.assertFalse((self.home / "sync-ran").exists())

    def test_missing_db_is_a_tool_error_and_session_survives(self):
        result, status = self.rpc(call("list_chats"), call("wechat_status"), screen=False)
        self.assertTrue(result["isError"])
        self.assertIn("message_0.db", body(result)["error"])
        self.assertEqual(body(status)["state"], "ready")

    def test_existing_database_still_works(self):
        db = self.root / "plain"
        db.mkdir()
        for name, sql in [
            ("message_0", "CREATE TABLE Name2Id(user_name, is_session);"),
            ("contact", ("CREATE TABLE contact(username, remark, nick_name, alias);"
                         "INSERT INTO contact VALUES ('demo', '测试', '', '');")),
        ]:
            con = sqlite3.connect(str(db / (name + ".db")))
            con.executescript(sql)
            con.close()
        (db / ".updated").touch()
        result, = self.rpc(call("search_contacts", query="demo"), screen=False)
        self.assertEqual(body(result)[0]["display"], "测试")

    def test_capture_failure_returns_actionable_error(self):
        self.cli.write_text("""#!/bin/sh
echo '{"error":"window_capture_blocked"}'
""")
        result, = self.rpc(call("wechat_read_screen"))
        self.assertTrue(result["isError"])
        self.assertEqual(body(result)["error"], "window_capture_blocked")
        self.assertIn("hint", body(result))

    def test_installer_rejects_conflicting_or_misspelled_options(self):
        for flags in (["--screen-only", "--with-key-extract"], ["--screen-onl"]):
            res = subprocess.run(["bash", str(ROOT / "install.sh"), *flags],
                                 cwd=self.home, env=self.env, capture_output=True, timeout=5, check=False)
            self.assertEqual(res.returncode, 2)
            self.assertFalse((self.home / "Library").exists())


if __name__ == "__main__":
    unittest.main()
