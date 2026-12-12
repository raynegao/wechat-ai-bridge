"""Check the send boundary without obtaining permissions or driving any real application."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import server
from full_mode import FullMode

ROOT = Path(__file__).resolve().parents[1]


class SendBoundaryTests(unittest.TestCase):
    def test_only_bundled_helper_gets_the_payload_on_stdin(self):
        with tempfile.TemporaryDirectory() as tmp:
            helper = Path(tmp) / "helper"
            helper.write_text(f"""#!{sys.executable}
import json, sys
assert sys.argv[1:] == ["send-request"]
p = json.load(sys.stdin)
assert p["dry_run"] is True
print(json.dumps({{"received": p}}))
""")
            helper.chmod(0o700)
            payload = {"chat": "模拟窗口", "text": "a\nb --text 😀", "dry_run": True}
            with patch.object(server, "WECHAT_CLI", str(helper) + "-outdated"), \
                    patch.object(server, "BUNDLED_CLI", str(helper)):
                result = server._run_cli(["send-request"], payload=payload, timeout=5)
            self.assertEqual(result, {"received": payload})

    def test_malformed_helper_output_does_not_expose_text(self):
        failure = subprocess.CompletedProcess([], 1, stdout="sample private draft", stderr="sample private title")
        with patch.object(subprocess, "run", return_value=failure) as call:
            result = server._run_cli(["send-request"], payload={"dry_run": True})
            self.assertEqual(result, {"error": "invalid_window_tool_response"})
            call.assert_called_once()

    def test_blocked_capture_still_allows_targeted_preflight(self):
        with patch.object(server, "_run_cli", return_value={
                "state": "window_capture_blocked", "wechat_running": True, "keyboard_send": True}), \
                patch.object(server, "_send_busy", return_value=False), \
                patch.object(server, "PLAIN_DIR", "/nonexistent"), \
                patch.object(server, "MSG_DB", "/nonexistent"), patch.object(server, "CONTACT_DB", "/nonexistent"):
            status = server.wechat_status()
        self.assertEqual(status["state"], "window_capture_blocked")
        self.assertIn("独立窗口", status["hint"])
        self.assertTrue(status["keyboard_send"])
        self.assertNotIn("target_verified", status)

    def test_untrusted_or_other_window_results_cannot_arm_close(self):
        base = {"result": "submitted", "submitted": True, "draft_verified": True, "route": "window_keyboard",
                "window_cleanup": "awaiting_receipt"}
        for change in ({"route": "main_keyboard"}, {"submitted": False}, {"draft_verified": False},
                       {"result": "local_echo_confirmed"}, {"error": "failed"}, {"window_cleanup": None}):
            with patch.object(subprocess, "Popen") as start, \
                    patch.object(server, "_read_submission", return_value={**base, **change}), \
                    patch.object(server, "_finish_send") as finish:
                _, pending = server._submit_once({"dry_run": False})
            self.assertIsNone(pending)
            finish.assert_called_once_with(start.return_value, False)
            start.assert_called_once()

    def test_failed_or_malformed_close_reply_is_never_retried(self):
        with patch.object(subprocess, "Popen") as start:
            proc = start.return_value
            proc.returncode = 0
            proc.communicate.return_value = (b'{"window_cleanup": "anything"}', None)
            self.assertEqual(server._finish_send(proc, True), "close_unconfirmed")
            proc.communicate.assert_called_once()
            proc.communicate.reset_mock()
            proc.poll.return_value = None
            proc.communicate.side_effect = subprocess.TimeoutExpired("fake", 4)
            self.assertEqual(server._finish_send(proc, True), "close_unconfirmed")
            proc.communicate.assert_called_once()
            proc.kill.assert_called_once()

    def test_portable_keyboard_submission_without_receipt_is_unknown(self):
        response = {"result": "submitted", "state": "send_outcome_unknown", "sent": None,
                    "submitted": True, "route": "window_keyboard", "retry": False}
        proc = subprocess.CompletedProcess([], 0, stdout=json.dumps(response))
        with patch.object(subprocess, "run", return_value=proc) as call:
            result = FullMode("fake", None).native({"action": "send", "dry_run": False})
        self.assertIsNone(result["sent"])
        self.assertFalse(result["retry"])
        self.assertIn("不要自动重发", result["hint"])
        call.assert_called_once()


class NativeInputTests(unittest.TestCase):
    # The CI runner has no Mac GUI. Also check the native source for high-risk
    # regressions that the fake helper cannot observe: global events and clicks.
    source = (ROOT / "wechat-cli/src/wx4x/main.swift").read_text(encoding="utf-8")

    def test_no_global_events_or_pointer_operations_when_sending(self):
        for token in (".post(tap:", ".cghidEventTap", "CGWarpMouseCursorPosition", "CGDisplayMoveCursorToPoint"):
            self.assertNotIn(token, self.source)
        send = self.source.split("struct ChatWindow {", 1)[1].split("func portableCommand(", 1)[0]
        self.assertIn(".postToPid(app.processIdentifier)", send)
        for token in ("mouseEventSource:", "targetClick(", "ensureChat(", "screenPoint(", "scrollWheelEvent2Source:"):
            self.assertNotIn(token, send)

    def test_window_draft_and_input_checks_precede_single_return(self):
        keyboard = self.source.split("func keyboardSend(", 1)[1].split("func guardedSend(", 1)[0]
        self.assertEqual(keyboard.count("target.key(36,"), 1)
        before = keyboard.split("target.key(36,", 1)[0]
        self.assertLess(before.index('UIProblem("existing_draft")'), before.index("clip.set(text)"))
        self.assertLess(before.index("target.key(8,"), before.index("draft == text"))
        self.assertIn("copiedVersion != ownedVersion", before)
        self.assertIn("board.changeCount == ownedVersion", before)
        key = self.source.split("func key(_ code:", 1)[1].split("func editorActions(", 1)[0]
        self.assertLess(key.index("try verify(input)"), key.index("try processKey("))
        verify = self.source.split("func verify(_ input:", 1)[1].split("func key(_ code:", 1)[0]
        for token in ("AXFocusedWindow", "AXMainWindow", "matchingIDs", "hardwareInput() == input"):
            self.assertIn(token, verify)

    def test_close_only_uses_the_retained_window_button_after_ack(self):
        native = self.source.split("final class PendingClose {", 1)[1].split("func keyboardSend(", 1)[0]
        self.assertEqual(native.count("AXUIElementPerformAction("), 1)
        for token in ("current.id == chat.id", "CFEqual(current.window, chat.window)", "AXCloseButton",
                      "CFEqual($0, button)", "AXSheets", "AXFullScreen", "hardwareInput() != input",
                      "read(STDIN_FILENO", "closeOriginal(chat)"):
            self.assertIn(token, native)
        close = native.split("private func closeOriginal", 1)[1]
        for token in ("processKey(", ".key(", "targetClick(", "clip.set("):
            self.assertNotIn(token, close)
        self.assertNotIn('case "close', self.source)

    def test_capture_is_private_unique_and_removed_even_on_failure(self):
        capture = self.source.split("func screenshot(", 1)[1].split("func ocr(", 1)[0]
        self.assertNotIn("/tmp/wechat4x-shot", capture)
        for token in ("UUID()", "0o700", "defer", "removeItem", "p.terminationStatus == 0"):
            self.assertIn(token, capture)
