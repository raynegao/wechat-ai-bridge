"""Codex setup for the window-only MCP. Never starts the full installer."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
NAME = "wechat_screen"
COMMAND = [sys.executable, "-I", str(ROOT / "server.py"), "--screen-only"]
TOOLS = {"wechat_status", "wechat_read_screen"}


def codex_cli():
    cli = shutil.which("codex")
    if cli:
        return cli
    for base in (Path("/Applications"), Path.home() / "Applications"):
        for app in ("Codex.app", "ChatGPT.app"):
            for rel in ("codex", "codex-cli/CodexCLI.app/Contents/MacOS/codex"):
                path = base / app / "Contents/Resources" / rel
                if path.is_file() and os.access(path, os.X_OK):
                    return str(path)


def print_config():
    print("Codex 配置示例（相同条目只保留一份）")
    print(f"[mcp_servers.{NAME}]")
    print("command =", json.dumps(COMMAND[0], ensure_ascii=False))
    print("args =", json.dumps(COMMAND[1:], ensure_ascii=False))


def check_server():
    cli = ROOT / "bin/wechat-cli4x"
    if not cli.is_file() or not os.access(cli, os.X_OK):
        raise ValueError("bin/wechat-cli4x 缺失或不可执行，请检查仓库是否克隆完整。")
    requests = [
        {"id": 1, "method": "initialize", "params": {
            "protocolVersion": "2024-11-05", "capabilities": {},
            "clientInfo": {"name": "install", "version": "1"}}},
        {"method": "notifications/initialized"},
        {"id": 2, "method": "tools/list"},
    ]
    data = "".join(json.dumps(dict(req, jsonrpc="2.0")) + "\n" for req in requests)
    res = subprocess.run(COMMAND, input=data, capture_output=True, text=True, timeout=20, check=True)
    hello, listing = [json.loads(line) for line in res.stdout.splitlines()]
    names = [t["name"] for t in listing["result"]["tools"]]
    if hello["result"]["serverInfo"]["name"] != "wechat-bridge" or sorted(names) != sorted(TOOLS):
        raise ValueError("本地 MCP 未返回预期的两个只读工具，已停止安装。")
    print("本地 MCP 已列出 wechat_status 和 wechat_read_screen。尚未检查窗口或读取文字。")


def register(cli):
    def get():
        return subprocess.run(
            [cli, "mcp", "get", NAME, "--json"], capture_output=True, text=True, timeout=20)

    info = get()
    if info.returncode != 0:
        # Don't overwrite a pre-existing entry when Codex cannot read its config.
        if f"No MCP server named '{NAME}' found" not in info.stderr:
            raise ValueError("无法读取 Codex 配置，未写入。请先检查 codex mcp get wechat_screen。")
        subprocess.run([cli, "mcp", "add", NAME, "--", *COMMAND],
                       capture_output=True, text=True, timeout=20, check=True)
        info = get()
    info.check_returncode()
    cfg = json.loads(info.stdout)
    transport = cfg.get("transport", {})
    if (not cfg.get("enabled", True) or transport.get("type") != "stdio"
            or transport.get("command") != COMMAND[0] or transport.get("args") != COMMAND[1:]
            or (cfg.get("enabled_tools") is not None and not TOOLS.issubset(cfg["enabled_tools"]))
            or TOOLS.intersection(cfg.get("disabled_tools") or [])):
        raise ValueError("已有 wechat_screen 的路径或工具权限不匹配。未覆盖，请核对该条目。")
    print("已核对 Codex 的 wechat_screen 条目。原 wechat 配置保持不变。")
    print("重启 Codex 后，请打开微信会话，先检查 wechat_status，再按需读取当前窗口。")


def main(dry, smoke):
    check_server()
    if dry or smoke:
        print("仅检查，未写配置。")
        print_config()
        return 0
    cli = codex_cli()
    if not cli:
        print("未找到 Codex CLI，未自动注册。可将下面的条目合并到 Codex 的 config.toml。")
        print_config()
        return 1
    try:
        register(cli)
    except (OSError, ValueError, subprocess.SubprocessError):
        print_config()
        raise
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1] == "1", sys.argv[2] == "1"))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        sys.exit(f"安装未验证完成。{exc}")
