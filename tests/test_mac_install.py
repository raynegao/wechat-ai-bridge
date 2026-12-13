"""Fresh ZIP-like installs. No real user settings, applications or chats."""
import fcntl
import hashlib
import json
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "bin/wechat-cli4x"
LAUNCHER = "安装微信MCP.command"
TOOLS = {"wechat_status", "wechat_read_screen", "wechat_send_message", "wechat_open_chat",
         "list_chats", "search_messages", "chat_history", "wechat_send_file", "wechat_download_file"}


class DistributionTests(unittest.TestCase):
    def test_driver_digest_and_intel_arm64_slices(self):
        blob = APP.read_bytes()
        self.assertEqual(hashlib.sha256(blob).hexdigest(), (ROOT / "bin/wechat-cli4x.sha256").read_text().strip())
        self.assertEqual(struct.unpack_from(">II", blob), (0xCAFEBABE, 2))
        arch = set()
        for i in range(2):
            cpu, _, offset, size, _ = struct.unpack_from(">IIIII", blob, 8 + i * 20)
            arch.add(cpu)
            self.assertLessEqual(offset + size, len(blob))
            self.assertEqual(blob[offset:offset+4], b"\xcf\xfa\xed\xfe")
        self.assertEqual(arch, {0x01000007, 0x0100000C})
        for name in (APP, ROOT / LAUNCHER):
            self.assertTrue(name.stat().st_mode & stat.S_IXUSR)

    def test_shell_syntax(self):
        for name in ("install.sh", LAUNCHER, "tools/install_mac.sh"):
            subprocess.run(["/bin/bash", "-n", str(ROOT / name)], check=True)
        for flags in (["--mac", "--with-key-extract"], ["--mac", "--full"], ["--mac", "--smoke", "--manual"]):
            result = subprocess.run(["/bin/bash", str(ROOT / "install.sh"), *flags],
                                    capture_output=True, timeout=5, check=False)
            self.assertEqual(result.returncode, 2)


@unittest.skipUnless(sys.platform == "darwin", "native Mac driver")
class StandaloneMacTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="wechat-mac-test-")
        self.addCleanup(temp.cleanup)
        base = Path(temp.name)
        self.home = base / "用户 New Mac"
        self.root = self.home / "Downloads/测试 GitHub ZIP"
        self.destination = self.home / "Library/Application Support/wechat-ai-bridge/mac/wechat-cli4x"
        cli = base / "bin/codex"
        cli.parent.mkdir()
        self.env = {"HOME": str(self.home), "CODEX_HOME": str(self.home / ".codex"),
                    "PATH": f"{cli.parent}:/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": str(base),
                    "LANG": "en_US.UTF-8"}
        for path in (LAUNCHER, "install.sh", "tools/install_mac.sh", "bin/wechat-cli4x",
                     "bin/wechat-cli4x.sha256"):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / path, self.root / path)
        (self.root / LAUNCHER).chmod(0o700)
        (self.root / "bin/wechat-cli4x").chmod(0o600)  # Simulate lost execute bit.
        cli.write_text("""#!/bin/bash
set -eu
[ "$1" = "mcp" ] && [ "$3" = "wechat_mac" ] || exit 4
cfg="$HOME/fake-config"
case "$2" in
  get)
    [ "$4" = "--json" ] || exit 6
    [ ! -e "$HOME/unreadable" ] || { echo 'config error' >&2; exit 1; }
    [ -f "$cfg" ] || { echo "No MCP server named 'wechat_mac' found" >&2; exit 1; }
    cat "$cfg" ;;
  add)
    [ ! -e "$cfg" ] && [ "$4" = "--" ] && [ "$6" = "mcp" ] && [ -x "$5" ] || exit 7
    printf '{"enabled":true,"transport":{"type":"stdio","command":"%s","args":["mcp"]}}' "$5" > "$cfg"
    touch "$HOME/registered" ;;
  *) exit 5 ;;
esac
""")
        cli.chmod(0o700)
        for name in ("python", "python3", "git", "swiftc", "sudo", "launchctl", "curl"):
            stub = cli.parent / name
            stub.write_text('#!/bin/sh\ntouch "$HOME/unexpected-dependency"\nexit 9\n')
            stub.chmod(0o700)

    def action(self, *args, launch=False, ok=True):
        cmd = [str(self.root / LAUNCHER)] if launch else ["/bin/bash", str(self.root / "install.sh")]
        proc = subprocess.run(cmd + list(args), cwd=self.home, env=self.env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=30, check=False)
        self.assertEqual(proc.returncode == 0, ok, proc.stdout + proc.stderr)
        self.assertFalse((self.home / "unexpected-dependency").exists())
        self.assertFalse((self.home / "Library/LaunchAgents").exists())
        return proc.stdout

    def rpc(self, lines):
        proc = subprocess.run([str(self.destination), "mcp"], env=self.env, cwd=self.home,
                              input="\n".join(lines)+"\n", capture_output=True, text=True, check=True, timeout=15)
        return [json.loads(line) for line in proc.stdout.splitlines()]

    def test_install_move_reinstall_and_handshake(self):
        self.action("--mac", "--dry-run")
        self.assertFalse(self.destination.exists())
        self.action(launch=True)
        self.assertTrue((self.home / "registered").exists())
        (self.home / "registered").unlink()
        self.action()
        self.assertFalse((self.home / "registered").exists())
        self.action("--mac", "--check")
        shutil.rmtree(self.root)

        def request(rid, method):
            return json.dumps({"jsonrpc": "2.0", "id": rid, "method": method})

        messages = self.rpc([request(1, "initialize"), '{"jsonrpc":"2.0","method":"notifications/initialized"}',
                             request(2, "tools/list"), request(3, "ping")])
        self.assertEqual(messages[0]["result"]["serverInfo"]["version"], "3.7.0")
        available = {t["name"]: t for t in messages[1]["result"]["tools"]}
        self.assertEqual(set(available), TOOLS)
        self.assertIs(available["wechat_send_message"]["inputSchema"]["properties"]["dry_run"]["default"], True)
        self.assertIs(available["wechat_send_file"]["inputSchema"]["properties"]["dry_run"]["default"], True)
        for tool in ("wechat_send_file", "wechat_download_file"):
            self.assertFalse(available[tool]["annotations"]["readOnlyHint"])
        download = available["wechat_download_file"]["inputSchema"]
        self.assertEqual(set(download["properties"]), {"file_name", "source_title", "size_bytes"})
        self.assertEqual(download["required"], ["file_name"])
        self.assertEqual(set(available["wechat_open_chat"]["inputSchema"]["properties"]), {"to"})
        self.assertEqual(messages[2]["result"], {})

    def test_legacy_switches_stop_in_source_zip(self):
        for flags in (["--prebuilt-cli"], ["--no-sudo"], ["--with-key-extract"]):
            self.action(*flags, ok=False)
        self.assertFalse(self.destination.exists())

    def test_shared_ui_lock_stops_a_second_client(self):
        self.action("--mac", "--manual")
        lock = self.destination.parent.parent / "ui.lock"
        with lock.open("w") as stream:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            request = {"jsonrpc": "2.0", "id": 10, "method": "tools/call",
                       "params": {"name": "wechat_send_message",
                                  "arguments": {"to": "示例", "text": "仅预检"}}}
            reply, = self.rpc([json.dumps(request)])
        result = json.loads(reply["result"]["content"][0]["text"])
        self.assertEqual(result["error"], "wechat_ui_busy")
        self.assertIs(result["sent"], False)

    def test_notification_and_invalid_flags_do_not_reach_ui(self):
        self.action("--mac", "--manual")
        base = {"jsonrpc": "2.0", "method": "tools/call"}
        lines = [json.dumps({**base, "params": {"name": "wechat_status"}}), "invalid"]
        for i, (tool, args) in enumerate((
            ("wechat_send_file", {"dry_run": 0, "to": "a", "path": "/test"}),
            ("wechat_send_file", {"dry_run": False, "to": "a", "path": "/test"}),
            ("wechat_send_file", {"dry_run": "false", "to": "a", "path": "/test"}),
            ("wechat_send_file", {"to": "a", "path": "/test", "text": "extra"}),
            ("wechat_download_file", {"file_name": "demo", "path": "/test"}),
            ("wechat_download_file", {"file_name": "demo", "size_bytes": 1}),
            ("wechat_download_file", {"file_name": "demo", "source_title": "", "size_bytes": 1}),
            ("wechat_download_file", {"file_name": "demo", "source_title": "A", "size_bytes": False}),
            ("wechat_download_file", {"file_name": "demo", "source_title": "A", "size_bytes": 1.5}),
            ("wechat_download_file", {"file_name": "demo", "source_title": "A", "size_bytes": 0}),
            ("wechat_send_message", {"dry_run": 0, "to": "a", "text": "test"}),
            ("wechat_send_message", {"dry_run": "false", "to": "a", "text": "test"}),
            ("wechat_open_chat", {"to": "a", "text": "test"}),
            ("wechat_open_chat", {"to": "a", "dry_run": False}),
            ("wechat_open_chat", {"to": ""}),
            ("wechat_read_screen", {"limit": True}),
            ("chat_history", {"chat": "a", "pages": 13}),
            ("search_messages", {"query": "q"}),
        )):
            lines.append(json.dumps({**base, "id": i, "params": {"name": tool, "arguments": args}}))
        result = self.rpc(lines)
        self.assertEqual(len(result), len(lines)-1)
        self.assertEqual(result[0]["error"]["code"], -32700)
        for item in result[1:]:
            self.assertTrue(item["result"]["isError"])
            self.assertIs(json.loads(item["result"]["content"][0]["text"])["sent"], False)
        self.assertFalse((self.destination.parent.parent / "ui.lock").exists())

    def test_config_error_or_conflict_preserves_existing_entries(self):
        (self.home / "unreadable").touch()
        self.action("--mac", ok=False)
        self.assertFalse(self.destination.exists())
        (self.home / "unreadable").unlink()
        for edit in ({"enabled": False}, {"enabled_tools": ["wechat_status"]},
                     {"disabled_tools": ["wechat_open_chat"]}, {"transport": {"type": "http"}}):
            record = {"enabled": True, "transport": {"type": "stdio", "command": str(self.destination),
                                                     "args": ["mcp"]}, **edit}
            path = self.home / "fake-config"
            path.write_text(json.dumps(record))
            self.action("--mac", ok=False)
            self.assertEqual(json.loads(path.read_text()), record)
            self.assertFalse(self.destination.exists())

    def test_incomplete_or_damaged_zip_is_rejected(self):
        mac = self.root / "bin/wechat-cli4x"
        mac.write_bytes(b"not the distributed binary")
        self.action("--mac", ok=False)
        self.assertFalse(self.destination.exists())
        mac.unlink()
        self.action("--mac", ok=False)
        self.assertFalse(self.destination.exists())

    def test_manual_install_and_foreign_file_protection(self):
        self.destination.parent.mkdir(parents=True)
        self.destination.write_bytes(b"other")
        self.action("--mac", "--manual", ok=False)
        self.assertEqual(self.destination.read_bytes(), b"other")
        self.destination.unlink()
        info = self.action("--mac", "--manual")
        self.assertIn("[mcp_servers.wechat_mac]", info)
        self.assertIn("command = " + json.dumps(str(self.destination), ensure_ascii=False), info)
        self.assertFalse((self.home / "registered").exists())
