"""Regression tests for the original 18-tool profile. No personal data or WeChat needed."""

import fcntl
import hashlib
import json
import os
import random
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import server
from message_query import Source, cursor_for, newest, parse_cursor


def rpc(name, **args):
    return {"jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": {"name": name, "arguments": args}}


class LocalTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        home = Path(temp.name)
        root = home / "测试 # ? %"
        root.mkdir()
        self.root = root
        self.msg = root / "message_0.db"
        self.ct = root / "contact.db"
        self.log = root / "events.log"
        self.lock = root / "send.lock"
        self.params = patch.multiple(server, PLAIN_DIR=str(root), MSG_DB=str(self.msg),
                                     CONTACT_DB=str(self.ct), SEND_LOCK_FILE=str(self.lock),
                                     SYNC_SCRIPT=str(self.root / "no-real-sync.sh"),
                                     SEND_AUDIT_LOG=str(self.log), WECHAT_CLI=str(home / "unused"))
        self.params.start()
        self.addCleanup(self.params.stop)
        self.environment = patch.dict(os.environ, HOME=str(home))
        self.environment.start()
        self.addCleanup(self.environment.stop)
        # No test may trigger real UI events or syncs, even on failure.
        self.real_submit = server._submit_once
        for attr in ("_maybe_sync", "_maybe_wecom_sync", "_run_cli", "_submit_once"):
            m = patch.object(server, attr)
            setattr(self, attr, m.start())
            self.addCleanup(m.stop)
        self._run_cli.return_value = {"state": "ready", "wechat_running": True}
        self.execute(self.ct, [
            ("CREATE TABLE contact(username,remark,nick_name,alias,local_type,delete_flag)", ()),
            ("INSERT INTO contact VALUES(?,?,?,?,1,0)", ("a", "甲", "Alpha", "100%")),
            ("INSERT INTO contact VALUES(?,?,?,?,1,0)", ("b", "甲乙", "Beta", "a_b")),
            ("INSERT INTO contact VALUES(?,?,?,?,2,0)", ("g@chatroom", "群", "Group", "c")),
            ("INSERT INTO contact VALUES(?,?,?,?,1,0)", ("author", "作者", "匿名", "")),
        ])
        self.table = server.Store._table
        statements = [("CREATE TABLE Name2Id(user_name,is_session)", ())]
        for uid, name in [(3, "me"), (4, "a"), (5, "b"), (6, "g@chatroom"), (7, "author")]:
            statements.append(("INSERT INTO Name2Id(rowid,user_name,is_session) VALUES(?,?,?)",
                               (uid, name, 0 if uid in (3, 7) else 1)))
            if uid in (4, 5, 6):
                statements.append(((f'CREATE TABLE "{self.table(name)}"('
                                   'local_id INTEGER PRIMARY KEY,local_type,sort_seq,real_sender_id,'
                                   'create_time,message_content,packed_info_data)'), ()))
        self.execute(self.msg, statements)
        self.add("a", [(1, 200, "early"), (2, 300, "100% actual"), (3, 300, "Straße"),
                       (4, 300, "needle"), (5, 100, "older despite id")])
        self.add("b", [(2, 300, "NEEDLE"), (4, 300, "needle"), (5, 305, "A_B")])
        self.add("g@chatroom", [(4, 300, "author:\nneedle")], sender=7)
        server.Store._last_stats = (None, {})
        server.Store._hits.clear()

    @staticmethod
    def execute(path, statements):
        db = sqlite3.connect(path)
        try:
            with db:
                for sql, args in statements:
                    db.execute(sql, args)
        finally:
            db.close()

    def add(self, chat, entries, kind=1, sender=4, path=None):
        self.execute(path or self.msg, [
            (f'INSERT INTO "{self.table(chat)}" VALUES(?,?,?,?,?,?,NULL)',
             (ident, kind, ident * 1000, sender, ts, body)) for ident, ts, body in entries])

    def call(self, name, **args):
        result = server.handle(rpc(name, **args))["result"]
        data = json.loads(result["content"][0]["text"])
        self.assertFalse(result.get("isError"), data)
        return data

    @staticmethod
    def attachment_xml(name="report.pdf", data=b"abc"):
        return (f"<msg><appmsg><type>6</type><title><![CDATA[{name}]]></title>"
                f"<appattach><totallen>{len(data)}</totallen></appattach>"
                f"<md5>{hashlib.md5(data).hexdigest()}</md5></appmsg></msg>")

    def test_attachment_listing_ignores_links_and_uses_verified_cache(self):
        media = self.root / "media"
        month = media / "file/2026-03"
        month.mkdir(parents=True)
        (month / "report (1).pdf").write_bytes(b"abc")
        self.add("b", [(10, 410, self.attachment_xml())], kind=server.FILE_TYPE)
        self.add("b", [(11, 411, self.attachment_xml()), (12, 412, self.attachment_xml().replace(
            "<type>6", "<type>5"))], kind=49)
        with patch.object(server, "MEDIA_DIR", str(media)):
            page = self.call("chat_media", chat="Beta", type="file", limit=1)
            self._maybe_sync.assert_called_with(db_only=True)
            self.assertTrue(page["has_more"])
            self.assertEqual(page["media"][0]["state"], "verified")
            self.assertEqual(page["media"][0]["local_id"], 11)
            second = self.call("chat_media", chat="b", type="file", limit=1, cursor=page["next_cursor"])
            self.assertEqual([x["local_id"] for x in second["media"]], [10])
            info = self.call("get_media", chat="b", local_id=10)
            self.assertEqual(info["file_name"], "report.pdf")
            self.assertEqual(info["size_bytes"], 3)
            self.assertTrue(Path(info["path"]).samefile(month / "report (1).pdf"))
            saved = self.call("wechat_download_file", chat="Beta", local_id=10)
            self.assertEqual(Path(saved["path"]), Path.home() / "Downloads/WeChat Files/report.pdf")
            self.assertEqual(Path(saved["path"]).read_bytes(), b"abc")
            hist = self.call("chat_history", chat="b", limit=4)["messages"]
            self.assertEqual(hist[2]["local_id"], 10)
            self.assertEqual(hist[2]["md5"], info["md5"])
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()

    def test_download_rejects_partial_chat_nonfiles_and_unsafe_input(self):
        self.add("b", [(10, 401, self.attachment_xml("../bad.txt"))], kind=server.FILE_TYPE)
        for args, code in (({"chat": "Bet", "local_id": 10}, "exact_chat_required"),
                           ({"chat": "b", "local_id": 10}, "unsafe_file_name"),
                           ({"chat": "b", "local_id": 4}, "not_file_message"),
                           ({"chat": "b", "local_id": 99}, "message_not_found"),
                           ({"chat": "b", "local_id": 10, "wait_seconds": True}, "invalid_wait_seconds"),
                           ({"chat": "b", "local_id": 10, "url": "invalid"}, "unexpected_or_missing_argument")):
            result = server.call_tool("wechat_download_file", args)
            self.assertEqual(result["error"], code)
        self.assertEqual(server.call_tool("get_media", {"chat": "a", "local_id": 1})["error"], "not_media_message")
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()

    def missing_file(self):
        native = self.root / "msg/file"
        native.mkdir(parents=True, exist_ok=True)
        s = patch.object(server, "_source_file", return_value=self.root / "db_storage/message/message_0.db")
        s.start()
        self.addCleanup(s.stop)
        self.add("b", [(10, 401, self.attachment_xml())], kind=server.FILE_TYPE)
        return native / "2026-03"

    def test_auto_download_one_exact_file_then_reuse_the_verified_copy(self):
        month = self.missing_file()
        args = {"chat": "b", "local_id": 10}
        def fetch(ref, title, created):
            self.assertEqual((ref.name, ref.size, title, created), ("report.pdf", 3, "甲乙", 401))
            month.mkdir()
            (month / ref.name).write_bytes(b"abc")
            return {"state": "download_requested", "download_requested": True,
                    "window_cleanup": "closed", "focus_restored": True}
        with patch.object(server, "_request_download", side_effect=fetch) as native:
            result = self.call("wechat_download_file", **args)
            self.assertTrue(result["verified"] and result["saved"] and result["download_requested"])
            self.assertEqual(result["window_cleanup"], "closed")
            self.assertEqual(Path(result["path"]).read_bytes(), b"abc")
            self.assertEqual(result["source"], "wechat_download")
            self.assertEqual(result["sha256"], hashlib.sha256(b"abc").hexdigest())
            again = self.call("wechat_download_file", **args)
            self.assertTrue(again["reused"])
            self.assertEqual(again["source"], "wechat_local")
            native.assert_called_once()
        self._submit_once.assert_not_called()

    def test_no_ui_when_passive_or_invalid_or_ambiguous(self):
        month = self.missing_file()
        args = {"chat": "b", "local_id": 10}
        with patch.object(server, "_request_download") as native:
            for change, code in (
                    ({"auto_download": False}, "not_downloaded"),
                    ({"auto_download": "true"}, "invalid_auto_download"),
                    ({"auto_download": 1}, "invalid_auto_download"),
                    ({"destination_dir": "relative"}, "absolute_directory_required"),
                    ({"destination_dir": str(month)}, "destination_is_wechat_cache")):
                data = server.call_tool("wechat_download_file", {**args, **change})
                self.assertEqual(data["error"], code)
            with patch.object(server, "_send_busy", return_value=True):
                self.assertEqual(server.call_tool("wechat_download_file", args)["error"], "wechat_ui_busy")
            with patch.object(server, "_source_file", return_value=None):
                data = server.call_tool("wechat_download_file", args)
                self.assertEqual(data["error"], "wechat_cache_unavailable")
            self.add("b", [(11, 402, self.attachment_xml("report.pdf", b"xyz"))], kind=server.FILE_TYPE)
            self.assertEqual(server.call_tool("wechat_download_file", args)["error"], "file_name_ambiguous")
            native.assert_not_called()

    def test_ui_success_or_unknown_does_not_prove_a_download(self):
        month = self.missing_file()
        args = {"chat": "b", "local_id": 10, "wait_seconds": 0}
        for ui, code in (
                ({"state": "download_requested", "download_requested": True}, "download_pending"),
                ({"state": "download_pending", "download_requested": False}, "download_pending"),
                ({"error": "file_expired", "download_requested": False}, "file_expired"),
                ({"error": "file_search_not_unique", "download_requested": False}, "file_search_not_unique"),
                ({"error": "download_unverified", "download_requested": None}, "download_unverified")):
            with patch.object(server, "_request_download", return_value=ui) as click:
                reply = server.call_tool("wechat_download_file", args)
                self.assertEqual(reply["error"], code)
                self.assertFalse(reply["saved"] or reply["verified"] or reply["retry"])
                self.assertNotIn("path", reply)
                click.assert_called_once()
        month.mkdir()
        (month / "report.pdf").write_bytes(b"xyz")
        with patch.object(server, "_request_download", return_value={"download_requested": True}):
            reply = server.call_tool("wechat_download_file", args)
            self.assertEqual(reply["error"], "file_digest_mismatch")
            self.assertFalse(reply["saved"])
        self.assertFalse((Path.home() / "Downloads/WeChat Files").exists())

    def test_lost_ui_reply_uses_the_file_only_and_never_resubmits(self):
        month = self.missing_file()
        args = {"chat": "b", "local_id": 10, "wait_seconds": 0}
        def lost(*a, **kw):
            self.assertEqual(a[0], [server.BUNDLED_CLI, "portable"])
            self.assertEqual(set(json.loads(kw["input"])), {
                "file_name", "source_title", "create_time", "size_bytes", "action"})
            month.mkdir()
            (month / "report.pdf").write_bytes(b"abc")
            raise subprocess.TimeoutExpired("test", 0)
        with patch.object(subprocess, "run", side_effect=lost) as native:
            data = self.call("wechat_download_file", **args)
            self.assertTrue(data["verified"] and data["saved"])
            self.assertIsNone(data["download_requested"])
            native.assert_called_once()

    def test_expired_flag_skips_ui_but_never_hides_a_verified_local_copy(self):
        month = self.missing_file()
        table = self.table("b")
        self.execute(self.msg, [(f'ALTER TABLE "{table}" ADD COLUMN download_status INTEGER', ()),
                                (f'UPDATE "{table}" SET download_status=6 WHERE local_id=10', ())])
        args = {"chat": "b", "local_id": 10}
        with patch.object(server, "_request_download") as native:
            self.assertEqual(self.call("get_media", **args)["state"], "file_expired")
            self.assertEqual(server.call_tool("wechat_download_file", args)["error"], "file_expired")
            month.mkdir()
            (month / "report.pdf").write_bytes(b"abc")
            self.assertTrue(self.call("wechat_download_file", **args)["verified"])
            native.assert_not_called()

    def test_vanishing_remote_file_stops_wait_and_never_acts_twice(self):
        self.missing_file()
        ui = {"error": "file_expired", "download_requested": True, "window_cleanup": "closed"}
        with patch.object(server, "_request_download", return_value=ui) as click, \
                patch("attachments.time.sleep", side_effect=AssertionError):
            data = server.call_tool("wechat_download_file", {"chat": "b", "local_id": 10})
            self.assertEqual(data["error"], "file_expired")
            self.assertTrue(data["download_requested"])
            self.assertFalse(data["saved"])
            click.assert_called_once()

    def test_file_driver_end_to_end_with_delayed_native_cache(self):
        # A separate, synthetic CLI accepts exactly the production JSON and leaves
        # an incomplete native file. Complete it only after the first size check.
        month = self.missing_file()
        exe = self.root / "file-driver"
        exe.write_text(f"""#!{sys.executable}
import json, sys
from pathlib import Path
assert sys.argv[1:] == ["portable"]
data = json.load(sys.stdin)
assert data == {{"action":"fetch_file","file_name":"report.pdf","source_title":"甲乙",
                "size_bytes":3,"create_time":401}}
directory = Path({str(month)!r})
directory.mkdir(exist_ok=False)
(directory / "report (1).pdf").write_bytes(b"ab")
print(json.dumps({{"state":"download_requested","download_requested":True,"window_cleanup":"closed",
                  "focus_restored":True,"saved":True,"path":"/must-be-ignored","sha256":"wrong"}}))
""")
        exe.chmod(0o700)
        complete = []
        def finish(_delay):
            with (month / "report (1).pdf").open("ab") as writer:
                writer.write(b"c")
            complete.append(True)
        # Keep the CLI's subprocess timeout loop on the real clock. Patching
        # time.sleep globally can append additional bytes before the child exits.
        with patch.object(server, "BUNDLED_CLI", str(exe)), patch("attachments.time", wraps=time) as clock:
            clock.sleep.side_effect = finish
            data = self.call("wechat_download_file", chat="b", local_id=10, wait_seconds=4)
            clock.sleep.assert_called_once()
        self.assertEqual(complete, [True])
        self.assertEqual(data["source"], "wechat_download")
        self.assertTrue(data["verified"] and data["saved"] and data["focus_restored"])
        self.assertEqual(data["sha256"], hashlib.sha256(b"abc").hexdigest())
        self.assertEqual(Path(data["path"]).read_bytes(), b"abc")
        self.assertFalse(self.log.exists())

    def test_two_processes_coordinate_without_storing_a_name_or_digest(self):
        digest = hashlib.md5(b"fixture").hexdigest()
        script = ("from server import _download_lock\n"
                  f"with _download_lock({digest!r}) as acquired: print(acquired)")
        def second():
            return subprocess.check_output([sys.executable, "-B", "-c", script],
                                           cwd=Path(server.__file__).parent, text=True).strip()
        with server._download_lock(digest) as acquired:
            self.assertTrue(acquired)
            self.assertEqual(second(), "False")
        self.assertEqual(second(), "True")
        self.assertEqual((server.config_dir() / "downloads.lock").read_bytes(), b"")

    def test_unknown_download_receipt_never_injects_an_export(self):
        self.missing_file()
        for claimed in (None, {}, {"saved": True, "path": "/x"}, {"download_requested": 1},
                        {"state": "download_requested", "download_requested": False},
                        {"error": "secret text", "download_requested": True}):
            proc = subprocess.CompletedProcess([], 0, stdout=json.dumps(claimed))
            with patch.object(subprocess, "run", return_value=proc) as call:
                result = server.call_tool("wechat_download_file", {"chat": "b", "local_id": 10, "wait_seconds": 0})
                self.assertEqual(result["error"], "download_unverified")
                self.assertNotIn("path", result)
                self.assertFalse(result["saved"])
                call.assert_called_once()

    def test_download_conflict_waits_without_a_second_click(self):
        self.missing_file()
        with patch.object(server, "_download_lock") as lock, patch.object(server, "_request_download") as click:
            lock.return_value.__enter__.return_value = False
            data = server.call_tool("wechat_download_file", {"chat": "b", "local_id": 10, "wait_seconds": 0})
            self.assertEqual(data["error"], "download_pending")
            self.assertTrue(data["shared_transfer"])
            click.assert_not_called()

    def test_send_file_preflight_and_fingerprint_are_mandatory(self):
        path = self.root / "report.pdf"
        path.write_bytes(b"abc")
        digest = hashlib.sha256(b"abc").hexdigest()
        self._run_cli.return_value = {"state": "auto_open_available", "auto_open": True, "target_verified": False,
                                      "dry_run": True, "sent": False, "file_preflight": True, "file": {"sha256": digest}}
        args = {"to": "Beta", "path": str(path)}
        dry = self.call("wechat_send_file", **args)
        self.assertFalse(dry["sent"])
        self.assertTrue(dry["dry_run"])
        self.assertEqual(dry["file"]["sha256"], digest)
        self.assertEqual(dry["target"]["username"], "b")
        self.assertNotIn(str(path), str(self._run_cli.call_args.args))
        self.assertEqual(self._run_cli.call_args.kwargs["payload"]["action"], "send_file")
        self._maybe_sync.assert_not_called()
        for flags in ({"dry_run": 0}, {"dry_run": "false"}, {"dry_run": False},
                      {"dry_run": False, "sha256": "0"*64}, {"dry_run": False, "sha256": digest, "text": "extra"},
                      {"path": "relative"}, {"sha256": "x"*64}, {"to": "Bet"}):
            self.assertIn("error", server.call_tool("wechat_send_file", {**args, **flags}))
        path.write_bytes(b"xyz")
        changed = server.call_tool("wechat_send_file", {**args, "dry_run": False, "sha256": digest})
        self.assertEqual(changed["error"], "file_changed")
        self._submit_once.assert_not_called()
        self.assertFalse(self.log.exists())

    def test_file_driver_must_acknowledge_capability_and_digest(self):
        path = self.root / "file.txt"
        path.write_bytes(b"abc")
        for extra in ({}, {"file_preflight": True, "file": {"sha256": "a" * 64}}):
            self._run_cli.return_value = {"state": "preflight_ready", "target_verified": True,
                                          "dry_run": True, "sent": False, **extra}
            reply = server.call_tool("wechat_send_file", {"to": "b", "path": str(path)})
            self.assertIn(reply["error"], ("file_changed", "file_driver_update_required"))
        self._submit_once.assert_not_called()

    def test_only_exact_completed_fresh_outgoing_file_is_a_receipt(self):
        table = self.table("b")
        self.execute(self.msg, [(f"ALTER TABLE {table} ADD COLUMN {col}", ())
                                for col in ("status", "upload_status", "server_id")])
        query = (f'INSERT INTO "{table}"(local_id,local_type,real_sender_id,create_time,message_content,'
                 'status,upload_status,server_id) VALUES(?,?,?,?,?,?,?,?)')
        xml = self.attachment_xml()
        ref = server.parse_reference(xml, server.FILE_TYPE)
        bad = [(1, 3, 500, xml, 2, 2, 1),
               (server.FILE_TYPE, 4, 500, xml, 2, 2, 1),
               (server.FILE_TYPE, 3, 499, xml, 2, 2, 1),
               (server.FILE_TYPE, 3, 500, xml, 2, 0, 1),
               (server.FILE_TYPE, 3, 500, xml, 2, 2, 0),
               (server.FILE_TYPE, 3, 500, xml, 3, 2, 1),
               (server.FILE_TYPE, 3, 500, self.attachment_xml("other.pdf"), 2, 2, 1),
               (server.FILE_TYPE, 3, 500, self.attachment_xml(data=b"xyz"), 2, 2, 1)]
        self.execute(self.msg, [(query, (idx, *row)) for idx, row in enumerate(bad, 6)])
        self.assertIsNone(server._find_sent_file("b", ref, 500, 5))
        self.execute(self.msg, [(query, (55, server.FILE_TYPE, 3, 500, xml, 2, 2, 1))])
        self.assertIsNone(server._find_sent_file("b", ref, 500, 55))
        result = server._verify_sent("b", ref, 500, 1, 5)
        self.assertTrue(result["verified"] and result["upload_complete"])
        self.assertEqual(result["local_id"], 55)

    def test_file_send_unknown_never_retries_or_closes(self):
        path = self.root / "sample.docx"
        path.write_bytes(b"abc")
        digest = hashlib.sha256(b"abc").hexdigest()
        args = {"to": "b", "path": str(path), "sha256": digest, "dry_run": False}
        proc = object()
        reply = {"submitted": True, "result": "submitted", "route": "window_keyboard",
                 "file_verified": True, "draft_verified": True}
        for verified in (False, True):
            self._submit_once.reset_mock()
            self._submit_once.return_value = (reply, proc)
            with patch.object(server, "_verify_sent", return_value={"verified": verified}) as verify, \
                    patch.object(server, "_finish_send", return_value="closed" if verified else "not_confirmed") as finish:
                result = server.call_tool("wechat_send_file", args)
                self.assertIs(result["sent"], True if verified else None)
                self.assertIs(result["retry"], False)
                self._submit_once.assert_called_once()
                self.assertNotIn("text", self._submit_once.call_args.args[0])
                self.assertEqual(verify.call_args.args[1].name, path.name)
                finish.assert_called_once_with(proc, verified)
        self._submit_once.return_value = ({"submitted": False, "error": "existing_draft"}, None)
        with patch.object(server, "_verify_sent") as verify:
            self.assertFalse(server.call_tool("wechat_send_file", args)["sent"])
            verify.assert_not_called()
        self._submit_once.return_value = ({"result": "local_echo_confirmed"}, None)
        self.assertIsNone(server.call_tool("wechat_send_file", {**args, "verify_timeout": 0})["sent"])
        self.assertNotIn(digest, self.log.read_text())
        self.assertNotIn(path.name, self.log.read_text())
        self.assertNotIn("Beta", self.log.read_text())

    def test_literal_casefold_and_scoped_results(self):
        search = lambda q, **params: self.call("search_messages", query=q, **params)
        self.assertEqual([m["id"] for m in search("%")], [2])
        self.assertEqual([m["id"] for m in search("_")], [5])
        self.assertEqual([m["id"] for m in search("STRASSE")], [3])
        self.assertEqual([m["chat"] for m in search("needle", chat="Alpha")], ["a"])
        self.assertEqual([m["chat"] for m in search("needle", chat="甲")], ["a"])
        self.assertEqual(search("needle", since=300, before="301")[0]["sender"], "作者")
        self.assertEqual(search("needle", chat="群")[0]["content"], "needle")
        self.assertEqual(search("needle", before=300), [])
        self.assertEqual(search("needle", since=301), [])
        self.assertEqual([m["username"] for m in self.call("search_contacts", query="_")], ["b"])
        self.assertEqual(self.call("list_chats", order="recent")[0]["username"], "b")

    def test_compressed_text_long_match_and_reply(self):
        frame = bytes.fromhex("28b52ffd04586100007a7374643a6b6579776f72643da7d586")
        self.add("a", [(6, 401, frame), (7, 402, frame[:9]), (8, 403, "ß" * 2300 + "endMARK")])
        self.add("b", [(6, 404, "<appmsg><type>6</type><title>A&amp;B.zip</title></appmsg>")], kind=49)
        with patch.object(server, "decode_frame",
                          side_effect=lambda data: "zstd:keyword" if data == frame else None):
            page = self.call("search_messages", query="KEYWORD", paged=True)
            self.assertEqual(page["undecoded_scanned"], 1)
            self.assertEqual([r["id"] for r in page["messages"]], [6])
            found = self.call("search_messages", query="endmark")[0]["content"]
            self.assertIn("endMARK", found)
            self.assertLessEqual(len(found), server.MAX_TEXT_LEN)
            self.assertEqual(self.call("search_messages", query="A&B.zip")[0]["content"], "[文件] A&B.zip")
            self.assertEqual(self.call("chat_history", chat="a")["undecoded_scanned"], 1)

    def test_cursor_walk_all_ties(self):
        for name, args, expected in [
            ("recent_messages", {"paged": True}, 9),
            ("search_messages", {"query": "needle", "paged": True}, 4),
            ("chat_history", {"chat": "a"}, 5)
        ]:
            with self.subTest(tool=name):
                results = []
                for _ in range(10):
                    page = self.call(name, limit=1, **args)
                    self.assertEqual(page["has_more"], bool(page["next_cursor"]))
                    results.extend((m["ts"], m["id"], m["chat"]) for m in page["messages"])
                    if not page["has_more"]:
                        break
                    args["cursor"] = page["next_cursor"]
                self.assertEqual(len(results), expected)
                self.assertEqual(results, sorted(set(results), reverse=True))

    def test_media_pagination_and_history_context(self):
        self.add("a", [(7, 301, ""), (8, 301, ""), (9, 301, "")], kind=3)
        page = self.call("chat_media", chat="a", limit=2, type="image")
        self.assertEqual([m["local_id"] for m in page["media"]], [9, 8])
        more = self.call("chat_media", chat="a", limit=2, type="image", cursor=page["next_cursor"])
        self.assertEqual([m["local_id"] for m in more["media"]], [7])
        self.assertIsNone(more["next_cursor"])
        self.assertFalse(self.call("get_media", chat="a", local_id=7)["available"])
        window = self.call("chat_history", chat="a", limit=3, around_id=2)
        self.assertEqual([m["id"] for m in window["messages"]], [3, 2, 1])

    def test_search_cache_invalidated_on_atomic_replacement(self):
        self.assertEqual(self.call("search_messages", query="unique"), [])
        self.assertEqual(self.call("list_chats", order="recent")[0]["username"], "b")
        replacement = self.root / "next.db"
        replacement.write_bytes(self.msg.read_bytes())
        self.add("a", [(10, 500, "unique")], path=replacement)
        os.replace(replacement, self.msg)
        self.assertEqual(self.call("search_messages", query="unique")[0]["id"], 10)
        self.assertEqual(self.call("list_chats", order="recent")[0]["username"], "a")
        self.assertEqual(self.call("recent_messages", limit=1)[0]["ts"], 500)
        self.assertNotIn("unique", repr(server.Store._hits))

    def test_wal_changes_bypass_cache(self):
        db = sqlite3.connect(self.msg)
        try:
            db.execute("PRAGMA journal_mode=WAL")
            self.assertEqual(self.call("search_messages", query="unique"), [])
            self.add("a", [(7, 600, "unique")])
            self.assertEqual(self.call("search_messages", query="unique")[0]["id"], 7)
        finally:
            db.close()

    def test_narrow_output_and_reader_closure(self):
        with patch.object(server.Store, "render", autospec=True, side_effect=server.Store.render) as render:
            self.call("recent_messages", limit=2)
            self.assertEqual(render.call_count, 2)
            store = render.call_args.args[0]
            for db in (store.msg, store.ct):
                with self.assertRaises(sqlite3.ProgrammingError):
                    db.execute("SELECT 1")

    def test_invalid_args_rejected_before_io(self):
        for params in [{"limit": 0}, {"limit": -1}, {"limit": True}, {"limit": 501},
                       {"since": "last Friday"}, {"since": 5, "before": 5}, {"before": None},
                       {"cursor": "bogus"}, {"cursor": "WzEsMiwzLDRd"}, {"chat": "    "},
                       {"chat": "a", "around_id": 1, "before": 305}, {"unexpected": True}]:
            self.assertIn("error", server.call_tool("chat_history", {"chat": "a", **params}))
        invalid = [{"text": "test", "to": "Beta", "dry_run": v} for v in (0, "false", None)]
        for args in invalid:
            self.assertIn("error", server.call_tool("wechat_send_message", args))
        self.assertIn("error", server.call_tool("search_messages", {}))
        self._maybe_sync.assert_not_called()
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()

    def test_auto_open_preflight_is_not_window_verification(self):
        plan = {"state": "auto_open_available", "auto_open": True, "target_verified": False,
                "sent": False, "dry_run": True}
        self._run_cli.return_value = plan
        status = self.call("wechat_send_message", to="b", text="pretend")
        self.assertEqual(status["state"], "auto_open_available")
        self.assertTrue(status["auto_open"])
        self.assertFalse(status["target_verified"])
        self.assertFalse(status["sent"])
        self._maybe_sync.assert_not_called()
        self._submit_once.assert_not_called()
        self.assertFalse(self.log.exists())
        for change in ({"target_verified": True}, {"auto_open": 1}, {"sent": None}, {"dry_run": False}):
            self._run_cli.return_value = {**plan, **change}
            result = server.call_tool("wechat_send_message", {"to": "b", "text": "pretend"})
            self.assertIn("error", result)
            self.assertFalse(result["target_verified"])

    def test_open_only_accepts_one_target_and_never_submits(self):
        for args in ({"to": ""}, {"to": "Beta", "text": "hi"}, {"to": "Alpha", "dry_run": False}, {}):
            self.assertIn("error", server.call_tool("wechat_open_chat", args))
        self._maybe_sync.assert_not_called()
        self._run_cli.assert_not_called()
        for opened in (True, False):
            self._run_cli.return_value = {"state": "window_ready", "opened": opened,
                                          "sent": False, "target_verified": True}
            data = self.call("wechat_open_chat", to="Beta")
            self.assertIs(data["opened"], opened)
            self.assertIs(data["sent"], False)
            self.assertIs(data["target_verified"], True)
            self.assertEqual(self._run_cli.call_args.args[0], ["open-chat"])
            self.assertEqual(self._run_cli.call_args.kwargs["payload"],
                             {"chat": "甲乙", "target_token": hashlib.sha256(b"b").hexdigest()})
            self._maybe_sync.assert_called_with(window_only=True)
        self._submit_once.assert_not_called()
        self.assertFalse(self.log.exists())
        self.assertFalse(server.TOOL_SCHEMAS["wechat_open_chat"]["additionalProperties"])
        tool = next(t for t in server.TOOLS if t["name"] == "wechat_open_chat")
        self.assertIs(tool["annotations"]["readOnlyHint"], False)

    def test_new_window_does_not_require_reading_messages_or_exporting_media(self):
        self.msg.unlink()
        self._run_cli.return_value = {"state": "window_ready", "opened": True, "sent": False,
                                      "target_verified": True}
        result = self.call("wechat_open_chat", to="Beta")
        self.assertTrue(result["opened"])
        self.assertFalse(result["sent"])
        self._maybe_sync.assert_called_once_with(window_only=True)
        self._submit_once.assert_not_called()

    def test_untitled_group_does_not_use_member_count_or_guess_a_title(self):
        self.execute(self.ct, [("UPDATE contact SET remark='',nick_name='' WHERE username='g@chatroom'", ())])
        for name, args in [("wechat_open_chat", {"to": "g@chatroom"}),
                           ("wechat_send_message", {"to": "g@chatroom", "text": "test", "dry_run": False})]:
            data = server.call_tool(name, args)
            self.assertEqual(data["error"], "missing_group_title")
            self.assertFalse(data["sent"])
            self.assertFalse(data["retry"])
            self.assertIn("唯一备注", data["hint"])
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()

    def test_open_only_rejects_pending_send_collision_and_bad_evidence(self):
        with self.lock.open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertEqual(server.call_tool("wechat_open_chat", {"to": "Beta"})["error"], "wechat_ui_busy")
        self._run_cli.assert_not_called()
        ready = {"state": "window_ready", "opened": True, "sent": False, "target_verified": True}
        for change in ({"sent": True}, {"target_verified": None}, {"opened": 1}, {"error": "selection_not_verified"}):
            self._run_cli.return_value = {**ready, **change}
            result = server.call_tool("wechat_open_chat", {"to": "Beta"})
            self.assertIn("error", result)
            self.assertFalse(result["target_verified"])
            self.assertFalse(result["retry"])
        self.execute(self.ct, [("INSERT INTO contact VALUES(?,?,?,?,1,0)", ("other", "甲乙", "Other", "42"))])
        self._run_cli.reset_mock()
        self.assertIn("conflicts", server.call_tool("wechat_open_chat", {"to": "b"}))
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()

    def session_index(self):
        path = self.root / "session.db"
        self.execute(path, [
            ("CREATE TABLE SessionTable(username,sort_timestamp,is_hidden,draft)", ()),
            ("CREATE TABLE SessionDraft(username,draft_data)", ()),
            ("INSERT INTO SessionTable VALUES('a',90,0,NULL)", ()),
            ("INSERT INTO SessionTable VALUES('b',60,0,NULL)", ()),
            ("INSERT INTO SessionTable VALUES('hidden',200,1,NULL)", ()),
        ])
        return path

    def test_open_order_is_bound_to_the_same_account_and_current_top_session(self):
        path = self.session_index()
        request = {"title": "甲乙", "phase": "plan"}
        with patch.object(server, "_refresh_database") as refresh, patch.object(server.time, "time", return_value=101):
            plan = server._window_order(request)
            self.assertTrue(plan["ready"])
            self.assertFalse(plan["first"])
            self.assertNotIn("username", plan)
            refresh.assert_not_called()
            selected = {**request, **plan, "phase": "selected", "selected_ms": 100350}
            for invalid in ({"selected_ms": 0}, {"selected_ms": True}, {"token": "wrong"}, {"title": "甲"}):
                self.assertIn("error", server._window_order({**selected, **invalid}))
            refresh.assert_not_called()
            self.execute(path, [("UPDATE SessionTable SET sort_timestamp=100 WHERE username='b'", ())])
            self.assertTrue(server._window_order(selected)["selected"])
            refresh.assert_not_called()
            for newer in (100, 101):
                self.execute(path, [("UPDATE SessionTable SET sort_timestamp=? WHERE username='a'", (newer,))])
                self.assertEqual(server._window_order(selected)["error"], "selection_not_verified")
            self.execute(path, [("UPDATE SessionTable SET is_hidden=1 WHERE username='b'", ())])
            self.assertIn("error", server._window_order(selected))
            self._submit_once.assert_not_called()

    def test_delayed_index_is_rechecked_without_opening_a_second_window(self):
        path = self.session_index()
        request = {"title": "甲乙", "phase": "plan"}
        plan = server._window_order(request)
        selected = {**request, **plan, "phase": "selected", "selected_ms": 100350}
        visits = []

        def refresh(timeout, *, window_only):
            self.assertTrue(window_only)
            visits.append(timeout)
            if len(visits) == 2:
                self.execute(path, [("UPDATE SessionTable SET sort_timestamp=100 WHERE username='b'", ())])
            return True

        with patch.object(server, "_refresh_database", side_effect=refresh), \
                patch.object(server.time, "sleep"), patch.object(server.time, "time", return_value=101):
            self.assertTrue(server._window_order(selected)["selected"])
            self.assertEqual(len(visits), 2)
            visits.clear()
            self.execute(path, [("UPDATE SessionTable SET sort_timestamp=101 WHERE username='a'", ())])
            self.assertIn("error", server._window_order(selected))
            self.assertFalse(visits)
            self.assertIn("error", server._window_order({**selected, "text": "never pass a message"}))
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()

    def test_session_wait_ends_on_change_and_is_bounded(self):
        path = self.session_index()
        revision = server._revision(path)
        self.assertIsNotNone(revision)
        with patch.object(server.time, "sleep", side_effect=lambda _: os.utime(path, (100, 100))) as delay:
            server._wait_for_session(path, revision, server.time.monotonic() + 10)
            delay.assert_called_once()
            self.assertLessEqual(delay.call_args.args[0], 0.2)
        with patch.object(server.time, "sleep") as delay:
            server._wait_for_session(path, server._revision(path), 0)
            delay.assert_not_called()
        self.assertIsNone(server._revision(path.with_suffix(".missing")))
        self.assertIsNone(server._source_file("session/session.db"))
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()

    def test_timestamp_change_cannot_authorize_an_old_or_conflicting_row(self):
        path = self.session_index()
        plan = server._window_order({"title": "甲乙", "phase": "plan"})
        selected = {**plan, "title": "甲乙", "phase": "selected", "selected_ms": 100350}
        with patch.object(server, "_refresh_database", return_value=True) as refresh, \
                patch.object(server.time, "time", return_value=101), \
                patch.object(server, "_wait_for_session") as wait:
            wait.side_effect = lambda *_: os.utime(path, (101, 101))
            self.assertEqual(server._window_order(selected), {"error": "selection_not_verified"})
            self.assertEqual(refresh.call_count, 2)
            wait.assert_called_once()
            wait.reset_mock()
            self.execute(path, [("UPDATE SessionTable SET sort_timestamp=101 WHERE username='a'", ())])
            self.assertIn("error", server._window_order(selected))
            wait.assert_not_called()
        self._submit_once.assert_not_called()

    def test_delayed_outgoing_checkpoint_only_rechecks_the_database(self):
        with patch.object(server, "_source_file", return_value=self.msg), \
                patch.object(server, "_revision", side_effect=[(1, 1), (1, 2)]), \
                patch.object(server, "_find_sent", side_effect=[None, None, {"local_id": 25}]), \
                patch.object(server, "_refresh_database", return_value=True) as refresh:
            self.assertTrue(server._verify_sent("b", "test", 0, 60)["verified"])
            self.assertEqual(refresh.call_count, 2)
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()

    def test_text_sync_does_not_delay_or_suppress_media_sync(self):
        self.call("list_chats")
        self._maybe_sync.assert_called_with(db_only=True)
        self.call("chat_media", chat="Beta")
        self._maybe_sync.assert_called_with(db_only=False)

    def test_open_rejects_drafts_before_and_after_search(self):
        path = self.session_index()
        request = {"title": "甲乙", "phase": "plan"}
        plan = server._window_order(request)
        self.execute(path, [("UPDATE SessionTable SET draft='existing draft' WHERE username='b'", ())])
        self.assertEqual(server._window_order(request), {"error": "existing_draft"})
        self.execute(path, [("UPDATE SessionTable SET draft=NULL WHERE username='b'", ()),
                            ("INSERT INTO SessionDraft VALUES('b',?)", (b"other draft",))])
        selected = {**request, **plan, "phase": "selected", "selected_ms": 100000}
        self.assertEqual(server._window_order(selected), {"error": "existing_draft"})
        for value in ("", "甲\n乙", "Beta", "not present", "甲乙 "):
            self.assertEqual(server._window_order({"phase": "plan", "title": value})["error"], "auto_open_ambiguous")

    def test_stale_session_index_and_contact_replacement_are_rejected(self):
        path = self.session_index()
        plan = server._window_order({"title": "甲", "phase": "plan"})
        selected = {**plan, "title": "甲", "phase": "selected", "selected_ms": 100123}
        os.utime(path, (100, 100))
        with patch.object(server.time, "time", return_value=101), \
                patch.object(server, "_refresh_database", return_value=False) as refresh:
            self.assertIn("error", server._window_order(selected))
            refresh.assert_called_once()
            refresh.return_value = True
            self.assertIn("error", server._window_order(selected))
            os.utime(path, (101, 101))
            self.assertTrue(server._window_order(selected)["selected"])
            self.assertIn("error", server._window_order({**selected, "stamp": 89}))

            def replace_account(_timeout, *, window_only):
                self.assertTrue(window_only)
                self.execute(self.ct, [("UPDATE contact SET username='changed' WHERE username='a'", ())])
                return True

            refresh.side_effect = replace_account
            self.assertIn("error", server._window_order(selected))

    def test_auto_open_live_once_keeps_the_existing_receipt_protocol(self):
        proc = object()
        self._submit_once.return_value = ({"result": "submitted", "submitted": True, "opened": True,
                                           "route": "window_keyboard", "draft_verified": True,
                                           "window_cleanup": "awaiting_receipt"}, proc)
        with patch.object(server, "_verify_sent", return_value={"verified": True}), \
                patch.object(server, "_finish_send", return_value="closed") as finish:
            result = self.call("wechat_send_message", to="Beta", text="example", dry_run=False)
        self._submit_once.assert_called_once()
        self._run_cli.assert_not_called()
        self.assertTrue(result["ui"]["opened"])
        self.assertEqual(result["window_cleanup"], "closed")
        self.assertEqual(result["state"], "verified_local")
        finish.assert_called_once_with(proc, True)

    def test_one_database_only_refresh_never_reposts_message(self):
        with patch.object(server, "_find_sent", side_effect=[None, {"local_id": 10}]), \
                patch.object(server, "_refresh_database", return_value=True) as refresh:
            verified = server._verify_sent("b", "test", 0, 15)
        self.assertTrue(verified["verified"])
        refresh.assert_called_once()
        self._submit_once.assert_not_called()
        self._run_cli.assert_not_called()
        with patch.object(server.os.path, "isfile", return_value=True), \
                patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("fake", 2)) as run:
            self.assertFalse(server._refresh_database(2))
            self.assertEqual(run.call_args.args[0], ["/bin/bash", server.SYNC_SCRIPT, "--db-only"])
            self.assertIs(run.call_args.kwargs["stdin"], subprocess.DEVNULL)

    def test_dry_run_default_and_lock_probe(self):
        self.lock.touch()
        self._run_cli.return_value = {"state": "preflight_ready", "dry_run": True, "sent": False,
                                      "target_verified": True, "route": "window_keyboard"}
        st = self.call("wechat_send_message", to="Beta", text="test")
        self.assertTrue(st["dry_run"])
        self._submit_once.assert_not_called()
        self.assertFalse(st["sent"])
        self.assertFalse(st["send_busy"])
        self.assertTrue(st["target_verified"])
        self.assertFalse(st["draft_checked"])
        self.assertEqual(st["route"], "window_keyboard")
        self._run_cli.assert_called_once_with(["send-request"], timeout=30,
                                              payload={"chat": "甲乙", "text": "test", "dry_run": True,
                                                       "target_token": hashlib.sha256(b"b").hexdigest()})
        self._maybe_sync.assert_not_called()
        with self.lock.open() as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertTrue(self.call("wechat_status")["send_busy"])
        self.assertFalse(self.call("wechat_status")["send_busy"])
        self.assertFalse(self.log.exists())

    def test_preflight_requires_evidence_of_the_requested_window(self):
        for ui in ({"state": "ready"}, {"state": "preflight_ready", "sent": False},
                   {"error": "open_detached_chat", "submitted": False}):
            self._run_cli.return_value = ui
            result = server.call_tool("wechat_send_message", {"to": "Beta", "text": "test"})
            self.assertFalse(result["sent"])
            self.assertFalse(result["target_verified"])
            self.assertIn("error", result)
            if ui.get("error"):
                self.assertIn("独立窗口", result["hint"])
        self.assertFalse(self.log.exists())

    def test_recipient_title_must_be_unique_not_a_substring_search(self):
        self._run_cli.return_value = {"state": "preflight_ready", "target_verified": True,
                                      "dry_run": True, "sent": False, "route": "window_keyboard"}
        # "甲" and "甲乙" are distinct window titles.
        self.assertTrue(self.call("wechat_send_message", to="a", text="test")["target_verified"])
        self.execute(self.ct, [
            ("INSERT INTO contact VALUES(?,?,?,?,1,0)", ("other", "甲", "Other", "42")),
        ])
        result = server.call_tool("wechat_send_message", {"to": "a", "text": "test", "dry_run": False})
        self.assertFalse(result["sent"])
        self.assertIn("conflicts", result)
        self._submit_once.assert_not_called()
        self.assertEqual(self._run_cli.call_count, 1)
        self.assertFalse(self.log.exists())

    def test_equivalent_window_titles_are_ambiguous_even_with_explicit_id(self):
        self.execute(self.ct, [
            ("INSERT INTO contact VALUES(?,?,?,?,1,0)", ("c1", "Café", "one", "99")),
            ("INSERT INTO contact VALUES(?,?,?,?,1,0)", ("c2", "Cafe\u0301", "two", "98")),
        ])
        result = server.call_tool("wechat_send_message", {"to": "c1", "text": "test", "dry_run": False})
        self.assertIn("conflicts", result)
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()

    def test_explicit_aborts_never_wait_resend_or_claim_success(self):
        with patch.object(server, "_verify_sent") as verify:
            for code in ("window_changed", "user_input_detected", "existing_draft", "clipboard_changed",
                         "draft_not_verified", "window_not_verified", "open_detached_chat",
                         "selection_not_verified", "search_layout_unknown", "auto_open_ambiguous"):
                self._submit_once.reset_mock()
                self._submit_once.return_value = ({"result": "failed", "error": code, "submitted": False}, None)
                r = server.call_tool("wechat_send_message", {"to": "Beta", "text": "hi", "dry_run": False})
                self.assertFalse(r["sent"])
                self.assertFalse(r["retry"])
                self.assertEqual(r["error"], code)
                self.assertTrue(r["hint"])
                self._submit_once.assert_called_once_with({"chat": "甲乙", "text": "hi", "dry_run": False,
                                                           "target_token": hashlib.sha256(b"b").hexdigest()})
                verify.assert_not_called()
        self.assertFalse(server._send_busy())

    def test_submission_verified_by_new_outgoing_plain_text_only(self):
        with patch.object(server.time, "time", return_value=500):
            def simulate_submit(*args, **kwargs):
                self.add("b", [(6, 500, "exact")])  # incoming
                self.add("b", [(7, 500, "exact")], kind=3, sender=server.SELF_SENDER_ID)
                self.add("b", [(8, 500, "exact ")], sender=server.SELF_SENDER_ID)
                self.add("a", [(9, 500, "exact")], sender=server.SELF_SENDER_ID)
                self.assertIsNone(server._find_sent("b", "exact", 500, 5))
                self.add("b", [(10, 500, "exact")], sender=server.SELF_SENDER_ID)
                return {"result": "submitted", "submitted": True, "sent": None, "draft_verified": True,
                        "state": "send_outcome_unknown", "route": "window_keyboard"}, None
            self._submit_once.side_effect = simulate_submit
            result = self.call("wechat_send_message", to="Beta", text="exact", dry_run=False, verify_timeout=1)
        self.assertTrue(result["sent"])
        self.assertTrue(result["verify"]["verified"])
        self.assertEqual(result["verify"]["local_id"], 10)
        self.assertEqual(result["state"], "verified_local")
        self.assertTrue(result["ui"]["draft_verified"])
        self.assertNotIn("send_outcome_unknown", json.dumps(result))
        self.assertFalse(result["delivery_verified"])
        self.assertFalse(result["retry"])
        self.assertEqual(self._submit_once.call_count, 1)
        self.assertIsNone(server._find_sent("b", "exact", 500, 10))

    def test_timeout_checks_receipt_without_resubmitting(self):
        self._submit_once.return_value = ({"error": "timeout"}, None)
        with patch.object(server, "_verify_sent", return_value={"verified": False}) as verify:
            res = server.call_tool("wechat_send_message", {"to": "Beta", "text": "hi", "dry_run": False})
        self.assertIsNone(res["sent"])
        self.assertFalse(res["retry"])
        self.assertEqual(res["state"], "send_outcome_unknown")
        self.assertEqual(self._submit_once.call_count, 1)
        self.assertEqual(verify.call_count, 1)
        self.assertEqual(verify.call_args.args[-1], 5)

    def test_unknown_echo_never_retries_and_redacts_audit(self):
        self._submit_once.return_value = ({"result": "failed", "detail": "no_echo"}, None)
        res = server.call_tool("wechat_send_message",
                               {"to": "Beta", "text": "sensitive", "dry_run": False, "verify_timeout": 0})
        self.assertIsNone(res["sent"])
        self.assertFalse(res["retry"])
        self.assertEqual(self._submit_once.call_count, 1)
        self.assertEqual(set(json.loads(self.log.read_text())), {"time", "chars", "sent"})
        self.assertEqual(self.log.stat().st_mode & 0o777, 0o600)
        self.assertIsNone(server._find_sent("b", "NEEDLE", 300, previous_id=2))

    def test_detached_session_only_closes_on_confirmed_outgoing_row(self):
        helper = self.root / "fake-window"
        marker = self.root / "finish"
        helper.write_text(f"""#!{sys.executable}
import json, sys
from pathlib import Path
assert sys.argv[1:] == ["send-session"]
p = json.loads(sys.stdin.buffer.readline())
assert p.pop("target_token") == "{hashlib.sha256(b"b").hexdigest()}"
assert p == {{"chat": "甲乙", "text": "a\\nb 😀", "dry_run": False}}
print(json.dumps({{"result": "submitted", "submitted": True, "route": "window_keyboard",
                  "draft_verified": True, "window_cleanup": "awaiting_receipt"}}), flush=True)
command = sys.stdin.buffer.read()
Path(__file__).with_name("finish").write_bytes(command)
if command == b"C": print(json.dumps({{"window_cleanup":"closed"}}))
""")
        helper.chmod(0o700)
        self._submit_once.side_effect = self.real_submit
        for verified, conflict, timeout in [(False, False, 1), (False, True, 1), (True, False, 0), (True, False, 1)]:
            marker.unlink(missing_ok=True)
            self._submit_once.reset_mock()

            def verify(*args, verified=verified, conflict=conflict):
                self.assertFalse(marker.exists())
                return {"verified": verified, "found_in_other_chats": conflict}

            with patch.object(server, "BUNDLED_CLI", str(helper)), patch.object(server, "_verify_sent", verify):
                result = server.call_tool("wechat_send_message",
                                          {"to": "Beta", "text": "a\nb 😀", "dry_run": False, "verify_timeout": timeout})
            approved = verified and timeout and not conflict
            self.assertEqual(marker.read_bytes(), b"C" if approved else b"")
            self.assertEqual(result["window_cleanup"], "closed" if approved else "not_confirmed")
            self.assertIs(result["sent"], True if approved else None)
            self.assertFalse(result["retry"])
            self._submit_once.assert_called_once()
            self.assertFalse(server._send_busy())

    def test_cleanup_failure_does_not_change_send_or_cause_retry(self):
        for state in ("user_active", "close_unconfirmed", "window_changed", "close_unavailable"):
            proc = object()
            self._submit_once.reset_mock()
            self._submit_once.return_value = ({"submitted": True, "result": "submitted", "route": "window_keyboard",
                                               "draft_verified": True, "window_cleanup": "awaiting_receipt"}, proc)
            with patch.object(server, "_verify_sent", return_value={"verified": True}), \
                    patch.object(server, "_finish_send", return_value=state) as finish:
                result = self.call("wechat_send_message", to="Beta", text="test", dry_run=False)
            self.assertIs(result["sent"], True)
            self.assertEqual(result["state"], "verified_local")
            self.assertEqual(result["window_cleanup"], state)
            self.assertFalse(result["retry"])
            self._submit_once.assert_called_once()
            finish.assert_called_once_with(proc, True)

    def test_unverified_editor_stays_open_after_receipt(self):
        self._submit_once.return_value = ({"result": "submitted", "submitted": True, "route": "window_keyboard",
                                           "draft_verified": True, "window_cleanup": "editor_unverified"}, None)
        with patch.object(server, "_verify_sent", return_value={"verified": True}), \
                patch.object(server, "_finish_send") as finish:
            result = self.call("wechat_send_message", to="Beta", text="test", dry_run=False)
        self.assertTrue(result["sent"])
        self.assertEqual(result["window_cleanup"], "editor_unverified")
        finish.assert_not_called()

    def test_receipt_exception_releases_window_without_approval(self):
        proc = object()
        self._submit_once.return_value = ({"result": "submitted", "submitted": True, "route": "window_keyboard",
                                           "window_cleanup": "awaiting_receipt"}, proc)
        with patch.object(server, "_verify_sent", side_effect=RuntimeError("test")), \
                patch.object(server, "_finish_send") as finish:
            server.call_tool("wechat_send_message", {"to": "Beta", "text": "test", "dry_run": False})
        finish.assert_called_once_with(proc, False)
        self.assertFalse(server._send_busy())

    def test_protocol_and_notifications(self):
        req = rpc("wechat_send_message", to="Beta", text="test", dry_run=False)
        del req["id"]
        self.assertIsNone(server.handle(req))
        self._run_cli.assert_not_called()
        self._submit_once.assert_not_called()
        self._maybe_sync.assert_not_called()
        for version in server.PROTOCOLS:
            hello = server.handle({"jsonrpc": "2.0", "id": 0, "method": "initialize",
                                   "params": {"protocolVersion": version}})
            self.assertEqual(hello["result"]["protocolVersion"], version)
        self.assertEqual(server.parse_time("2026-01-01T01:00:00+01:00"), server.parse_time("2026-01-01T00:00:00Z"))
        self.assertEqual(server.parse_time(1700000000123), 1700000000)
        self.assertEqual(server.parse_time("0"), 0)

    def test_wecom_missing_middle_table(self):
        path = self.root / "work.db"
        statements = []
        for n, tbl in enumerate(("message_table", "kf_message_tableV1"), start=1):
            statements.extend([
                ((f"CREATE TABLE {tbl}(message_id,server_id,sequence,sender_id,conversation_id,"
                  "content_type,send_time,flag,content)"), ()),
                (f"INSERT INTO {tbl} VALUES(?,1,?,1,'R:demo',1,100,0,'hello')", (n, n)),
            ])
        self.execute(path, statements)
        with patch.multiple(server, WECOM_MSG_DB=str(path), WECOM_USER_DB=str(self.root / "u"),
                            WECOM_SESSION_DB=str(self.root / "s")):
            self.assertEqual(self.call("wecom_list_chats")[0]["msg_count"], 2)
            self.assertEqual(self.call("wecom_recent_messages", limit=1)[0]["message_id"], 2)
            self.assertEqual(self.call("wecom_search_messages", query="hello")[0]["message_id"], 2)
            self.assertEqual(self.call("wecom_chat_history", conversation_id="R:demo")["count"], 2)

    def test_query_cache_is_bounded_and_generation_specific(self):
        with patch.object(server, "newest", wraps=server.newest) as measured:
            for i in range(10):
                self.call("search_messages", query=f"token-{i}")
            self.call("search_messages", query="token-9")
            self.assertEqual(measured.call_count, 10)
            self.assertLessEqual(len(server.Store._hits), 8)
            self.call("search_messages", query="token-0")
            self.assertEqual(measured.call_count, 11)
            self.call("search_messages", query="token-0", chat="a")
            self.assertEqual(measured.call_count, 12)

    def test_bad_line_does_not_break_stdio(self):
        data = 'bad\n[]\n{"jsonrpc":"2.0","method":"notifications/cancelled"}\n'
        data += '{"jsonrpc":"2.0","id":9,"method":"ping"}\n'
        r = subprocess.run([sys.executable, "-IB", server.__file__], text=True, capture_output=True,
                           input=data, timeout=5, check=True)
        a, b, pong = [json.loads(row) for row in r.stdout.splitlines()]
        self.assertEqual([a["error"]["code"], b["error"]["code"]], [-32700, -32600])
        self.assertEqual(pong["id"], 9)


class TopKTests(unittest.TestCase):
    def test_randomized_equivalence_with_naive_sort(self):
        rng = random.Random(12)
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        sources, all_rows = [], []
        for n in range(12):
            table, shard, chat = "t" + str(n), str(n % 3), "chat" + str(n // 3)
            db.execute(f"CREATE TABLE {table}(local_id INTEGER PRIMARY KEY,create_time,message_content,local_type)")
            rows = [(i, rng.randrange(10), rng.choice(["match", "skip"]), 1) for i in range(1, 36)]
            db.executemany(f"INSERT INTO {table} VALUES(?,?,?,?)", rows)
            sources.append(Source(db, table, chat, shard, max(x[1] for x in rows)))
            all_rows.extend(((ts, i, shard, chat), text) for i, ts, text, k in rows)
        for n in range(60):
            a, b = sorted(rng.sample(range(11), 2))
            limit = rng.randint(1, 25)
            boundary = rng.choice(all_rows)[0] if n % 2 else None
            if boundary:
                self.assertEqual(parse_cursor(cursor_for(boundary)), boundary)
            match = (lambda text, _: text == "match") if n % 3 else None
            expected = [k for k, text in all_rows if a <= k[0] < b
                        and (not boundary or k < boundary) and (not match or match(text, 1))]
            rng.shuffle(sources)
            self.assertEqual(newest(sources, limit, a, b, boundary, match),
                             sorted(expected, reverse=True)[:limit])
