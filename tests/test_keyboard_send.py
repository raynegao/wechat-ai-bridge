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

    def test_no_global_events_or_pointer_operations_in_editor(self):
        for token in (".post(tap:", ".cghidEventTap", "CGWarpMouseCursorPosition", "CGDisplayMoveCursorToPoint"):
            self.assertNotIn(token, self.source)
        send = self.source.split("struct ChatWindow {", 1)[1].split("func portableCommand(", 1)[0]
        self.assertIn(".postToPid(app.processIdentifier)", send)
        for token in ("mouseEventSource:", "targetClick(", "ensureChat(", "screenPoint(", "scrollWheelEvent2Source:"):
            self.assertNotIn(token, send)

    def test_file_manager_never_posts_global_input_opens_a_document_or_sends(self):
        driver = (ROOT / "wechat-cli/src/wx4x/AttachmentDownload.swift").read_text(encoding="utf-8")
        for banned in (".post(tap:", ".cghidEventTap", "CGWarpMouseCursorPosition", "CGDisplayMoveCursorToPoint",
                       "NSPasteboard", "NSWorkspace.shared.open", "processKey(app,36", "pasteVerifiedFile",
                       "keyboardSend", "key(36", "targetClick(", "URLSession", "scrollWheelEvent2Source:"):
            self.assertNotIn(banned, driver)
        self.assertIn("event.postToPid(app.processIdentifier)", driver)
        self.assertIn("kCGWindowSharingState", driver)
        self.assertIn("CFEqual(current.window,chat.window)", driver)
        self.assertIn("AXCloseButton", driver)
        fetch = driver.split("private func fetch(", 1)[1].split("private func cleanup", 1)[0]
        self.assertEqual(fetch.count("post(popup,"), 1)
        self.assertLess(fetch.index("if inspect"), fetch.index("post(popup,"))
        self.assertLess(fetch.index("command(.download)"), fetch.index("post(popup,"))
        self.assertNotIn("processKey(", fetch)

    def test_attachments_require_a_single_exact_file_and_never_drive_the_pointer(self):
        swift = (ROOT / "wechat-cli/src/wx4x/FileTransfer.swift").read_text(encoding="utf-8")
        for token in ("mouseEvent", "postToPid", ".post(tap:", "targetClick(", "processKey(",
                      "CGWarpMouseCursorPosition", "CGDisplayMoveCursorToPoint", "NSWorkspace.shared.open"):
            self.assertNotIn(token, swift)
        paste = swift.split("func pasteVerifiedFile(", 1)[1].split("enum SelectedAttachment", 1)[0]
        self.assertEqual(paste.count("target.key(9,"), 1)
        self.assertEqual(paste.count("target.key(36,"), 1)
        before = paste.split("target.key(36,", 1)[0]
        self.assertLess(before.index("try target.verify(input)"), before.index("try clip.put(file)"))
        self.assertLess(before.index("target.key(8,"), before.index("try clip.verifyCopy(of:file)"))
        self.assertIn("try file.revalidate()", before.split("try clip.verifyCopy(of:file)", 1)[1])
        self.assertIn("defer { clip.restore() }", before)
        self.assertIn('"retry":false', paste)
        editor = self.source.split("func keyboardSend(", 1)[1].split("func portableOpen(", 1)[0]
        self.assertLess(editor.index('UIProblem("existing_draft")'), editor.index("try pasteVerifiedFile("))
        self.assertLess(editor.index("try pasteVerifiedFile("), editor.index("clip.set(text)"))
        self.assertNotIn("target.key(", swift.split("enum SelectedAttachment", 1)[1])
        self.assertIn('if file != nil { throw UIProblem("open_detached_chat") }', self.source)

    def test_auto_open_never_uses_global_mouse_input_or_return(self):
        opener = self.source.split("extension ChatSurface {", 1)[1].split("struct ChatWindow {", 1)[0]
        self.assertIn("NSEvent.mouseEvent(", opener)
        self.assertIn("native.windowNumber == Int(id)", opener)
        self.assertIn("event.location == point", opener)
        self.assertIn("try Self.windows(app).contains(self)", opener)
        self.assertIn("hardwareInput() == input", opener)
        surface, rest = opener.split("struct OrderCheck {", 1)
        self.assertEqual(surface.count(".postToPid(app.processIdentifier)"), 2)
        self.assertEqual(rest.count(".postToPid(app.processIdentifier)"), 1)
        self.assertIn("keyboardSetUnicodeString(", rest)
        for word in ("mouseEventSource:", ".mouseMoved", "mouseDragged", "targetClick(", "clip.set(text)",
                     "processKey(app,36", "queryKey(36", "targetKey(", "keyboardSend(", "cmdSend"):
            self.assertNotIn(word, opener)
        self.assertNotIn(".mouseMoved", self.source)
        self.assertEqual(self.source.count("NSEvent.mouseEvent("), 1)

    def test_auto_open_requires_query_order_and_a_distinct_exact_new_window(self):
        opener = self.source.split("struct ChatOpener {", 1)[1].split("struct ChatWindow {", 1)[0]
        search, opening = opener.split("func open(_ input:", 1)
        for check in ("AXFocusedWindow", "AXDialog", "ChatSurface.searchPanel(in:panels, original:original)", "AXMenuItemCmdChar", "search_layout_unknown",
                      "board.string(forType:.string) == title", "copy != saved", "clipboard_changed"):
            self.assertIn(check, search)
        self.assertLess(search.index("copy != saved"), search.index("try results.select("))
        self.assertLess(opening.index("try order.verify(selected)"), opening.index("try surface.select("))
        self.assertLess(opening.index("try chat.verifyIdentity(input,front:previous)"), opening.index("return chat"))
        for check in ("oldIDs", "ids.count == 1", "ids.contains(chat.id)", "!CFEqual(chat.window,main)",
                      "ChatWindow.locate(app,title:title)", "hardwareInput() == input"):
            self.assertIn(check, opening)
        self.assertEqual(opening.count("try surface.select("), 2)

    def test_open_releases_focus_before_sync_and_does_not_reactivate_to_detach(self):
        opener = self.source.split("struct ChatOpener {", 1)[1].split("struct ChatWindow {", 1)[0]
        live = opener.split("func open(_ input:", 1)[1]
        after = live.split("restoreFront(previous,from:app)", 1)[1]
        self.assertIn("try order.verify(selected)", after)
        self.assertIn("try checkMain(input,front:previous)", after)
        self.assertNotIn(".activate(", after)
        self.assertNotIn("activateMain(", after)
        self.assertNotIn("clip.set(", opener)
        self.assertIn("keyboardSetUnicodeString(", opener)
        self.assertIn("if board.changeCount == copy { clip.restore() }", opener)
        self.assertIn("event.postToPid(app.processIdentifier)", opener)
        self.assertIn("hardwareInput() == input", after)

    def test_auto_open_only_and_dry_run_have_no_submit_path(self):
        open_only = self.source.split("func cmdOpenChat()", 1)[1].split("func cmdSendRequest(", 1)[0]
        self.assertIn('Set(obj.keys).isSubset(of:["chat","target_token"])', open_only)
        for action in ("guardedSend(", "keyboardSend(", "processKey(", "target.key(", 'obj["text"]'):
            self.assertNotIn(action, open_only)
        send = self.source.split("func guardedSend(", 1)[1].split("func explicitlyLive(", 1)[0]
        attempt = send.split("let opener = try ChatOpener(", 1)[1].split("} catch let problem", 1)[0]
        self.assertIn('if !confirm {', send)
        self.assertLess(attempt.index('return ["state":"auto_open_available"'), attempt.index("try prepareFocus()"))
        self.assertLess(attempt.index("try opener.open("), attempt.index("try keyboardSend("))
        self.assertEqual(attempt.count("try keyboardSend("), 1)

    def test_portable_auto_open_is_separate_from_live_order_and_requires_local_approval(self):
        portable = self.source.split("func portableOpen(", 1)[1].split("func guardedSend(", 1)[0]
        self.assertLess(portable.index("if dry {"), portable.index("try opener.openPortable("))
        self.assertLess(portable.index("approvePortable("), portable.index("try keyboardSend("))
        self.assertLess(portable.index("guard let text = text"), portable.index("try keyboardSend("))
        self.assertLess(portable.index("try target.verifyIdentity("), portable.index("try keyboardSend("))
        self.assertIn("if !needsRowCheck && text == nil", portable)
        self.assertIn("guard order == nil", self.source)
        self.assertIn("guard let order = order", self.source)
        self.assertIn('guard Set(payload.keys) == Set(["action","chat"])', self.source)
        for word in ("--window-order", "server.py", "session.db", "target.key(36"):
            self.assertNotIn(word, portable)

    def test_automatic_open_and_history_respect_user_takeover(self):
        auto = self.source.split("func openPortable(", 1)[1].split("func open(_ input:", 1)[0]
        self.assertIn("if let approved = approval(!proven)", auto)
        self.assertIn("guard try idleInput() == atDecision", auto)
        self.assertNotIn("input = try idleInput()", auto)
        self.assertIn("if !needsRowCheck && text == nil { return nil }", self.source)
        history = self.source.split('if action == "history" {', 1)[1].split('if action == "send"', 1)[0]
        self.assertIn("defer { focus.restore() }", history)
        self.assertIn("try focus.verify()", history)
        self.assertNotIn("try bringFront(", history)
        self.assertIn("try focus.verify()", history.split("e.location = point", 1)[1].split("e.postToPid", 1)[0])

    def test_group_preview_dismissal_cannot_repeat_an_editor_action(self):
        query = self.source.split("func find(_ input:", 1)[1].split("private func firstRowVerified(", 1)[0]
        self.assertEqual(query.count("try results.select("), 2)
        between = query.split("try results.select(")[1]
        for word in ("if previewWasVisible", "previewWasVisible = false", "try checkMain(input)",
                     "== [results]", "try panel(input,initial) == results"):
            self.assertIn(word, between)
        self.assertNotIn("processKey(app,36", query)
        self.assertNotIn("keyboardSend(", query)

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
        verify = self.source.split("func verifyIdentity(_ input:", 1)[1].split("func key(_ code:", 1)[0]
        self.assertIn("guard app.isActive else", verify)
        self.assertIn("try verifyIdentity(input,front:app)", verify)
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
        self.assertLess(capture.index("guard !win.sharingDisabled"), capture.index("screencapture"))
        for token in ("UUID()", "0o700", "defer", "removeItem", "p.terminationStatus == 0"):
            self.assertIn(token, capture)
