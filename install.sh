#!/bin/bash
# 微信 MCP for Mac
# 用法
#   bash install.sh                     # 默认原生窗口版，和双击安装相同
#   bash install.sh --mac --dry-run     # 校验下载内容与工具握手
#   bash install.sh --mac --check       # 验证已安装的程序和 Codex 注册
#   bash install.sh --mac --manual      # 安装并打印手动配置
#   bash install.sh --mac --build       # 使用本机 Swift 编译
#   bash install.sh --full              # Python 窗口版，可加 --history-dir "本人已有的静态快照目录"
#   bash install.sh --screen-only       # Python 只读版
# 默认无需管理员权限、Git 或编译器。详情请查看 README.md。
set -uo pipefail

# Default and double-click installations take the self-contained Mac path.
if [ "$#" = 0 ] || [ "${1:-}" = --mac ] || { [ "$#" = 1 ] && { [ "$1" = --dry-run ] || [ "$1" = --smoke ]; }; }; then
  if [ "${1:-}" = --mac ]; then shift; fi
  exec /bin/bash "$(cd "$(dirname "$0")" && pwd -P)/tools/install_mac.sh" "$@"
fi

NO_SUDO=0; SMOKE_ONLY=0; PREBUILT=0; DRY=0; WITH_KEY=0; SCREEN_ONLY=0; FULL=0
HISTORY_DIR_MARKED=0; HISTORY_DIR=""
while [ "$#" -gt 0 ]; do
  a="$1"; shift
  case "$a" in
    --full) FULL=1 ;;
    --history-dir)
      [ "$#" -gt 0 ] && [ -n "$1" ] && [[ "$1" != --* ]] || { echo "--history-dir 需要目录路径" >&2; exit 2; }
      HISTORY_DIR_MARKED=1; HISTORY_DIR="$1"; shift ;;
    --screen-only) SCREEN_ONLY=1 ;;
    --no-sudo) NO_SUDO=1 ;;
    --smoke) SMOKE_ONLY=1 ;;
    --prebuilt-cli) PREBUILT=1 ;;
    --with-key-extract) WITH_KEY=1 ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
    *) echo "未知选项 $a，请查看 bash install.sh --help" >&2; exit 2 ;;
  esac
done
if [ "$HISTORY_DIR_MARKED" = 1 ] && [ "$FULL" = 0 ]; then
  echo "--history-dir 仅用于 --full" >&2; exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIDGE="$SCRIPT_DIR"
HOME_DIR="${HOME:?HOME 未设置}"
CLI_DIR="${WECHAT_CLI_DIR:-$HOME_DIR/tools/wechat-cli}"
CLI="$CLI_DIR/wechat-cli4x"
CLI_SRC="$SCRIPT_DIR/wechat-cli/src/wx4x/main.swift"     # 自带源码优先（clone 直接能用）
[ -f "$CLI_SRC" ] || CLI_SRC="$CLI_DIR/src/wx4x/main.swift"  # 兼容旧布局
LABEL="com.wechat-bridge.sync"
LABEL_DAEMON="com.wechat-bridge.sync.daemon"
PY3="$(command -v python3 || true)"
[ -z "$PY3" ] && PY3=/usr/bin/python3

say()  { printf '\033[1;36m[install]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[install]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[install]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[install]\033[0m %s\n' "$*"; }
dry()  { [ "$DRY" = 1 ] && { printf '  \033[2m[dry-run]\033[0m %s\n' "$*"; return 0; } || return 1; }
sys()  { dry "会执行：$*" || "$@"; }

# Both portable modes return before any legacy permission probes or launchd setup.
if [ "$SCREEN_ONLY" = 1 ] || [ "$FULL" = 1 ]; then
  [ "$((SCREEN_ONLY + FULL))" = 1 ] && [ "$WITH_KEY" = 0 ] || { fail "安装模式冲突，请只选一种"; exit 2; }
  [ "$(uname -s)" = Darwin ] || { fail "需要 macOS 13 或以上"; exit 1; }
  [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 13 ] || { fail "请使用 macOS 13 或以上"; exit 1; }
  "$PY3" -I -c 'import sys; sys.exit(sys.version_info < (3, 9))' || {
    fail "请先安装 Python 3.9 或以上，并确认 python3 --version 可用"; exit 1;
  }
  if [ "$FULL" = 1 ]; then
    exec "$PY3" -IB "$BRIDGE/tools/install_screen.py" "$DRY" "$SMOKE_ONLY" full "$HISTORY_DIR"
  fi
  exec "$PY3" -IB "$BRIDGE/tools/install_screen.py" "$DRY" "$SMOKE_ONLY"
fi

# A source ZIP does not contain legacy sync components. Fail before
# attempting any legacy setup, even when given a flag from an old guide.
if [ ! -f "$BRIDGE/launchd-agent.plist.template" ] || [ ! -f "$BRIDGE/sync.sh" ]; then
  fail "下载的 ZIP 仅支持 --mac、--full 或 --screen-only。请用 bash install.sh --help 查看用法。"
  exit 2
fi

# ---------- 1. 环境检查 ----------
say "1/7 环境检查"
SW_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
[ "$SW_MAJOR" -ge 13 ] || warn "macOS < 13，Vision OCR 可能不可用（CLI 发送功能会失效，读库不受影响）"

if [ -d /Applications/WeChat.app ]; then
  WXVER="$(defaults read /Applications/WeChat.app/Contents/Info CFBundleShortVersionString 2>/dev/null || echo 未知)"
  ok "微信已安装，版本 $WXVER"
  case "$WXVER" in
    4.*) ok "微信 4.x，与当前界面标定一致" ;;
    *) warn "微信不是 4.x（$WXVER），界面布局可能不同：装完跑 $CLI calibrate 重新标定" ;;
  esac
else
  fail "没有找到 /Applications/WeChat.app，请先安装微信桌面版并登录"; exit 1
fi

# ---------- 2. 编译/复制 CLI ----------
say "2/7 准备 UI 驱动 CLI（wechat-cli4x）"
if [ "$SMOKE_ONLY" = 0 ]; then
  sys mkdir -p "$CLI_DIR"
  if [ "$PREBUILT" = 1 ]; then
    if [ -x "$BRIDGE/bin/wechat-cli4x" ]; then
      sys cp "$BRIDGE/bin/wechat-cli4x" "$CLI" && sys chmod +x "$CLI"
      ok "已使用自带通用二进制（arm64+x86_64）"
    else
      fail "没有 $BRIDGE/bin/wechat-cli4x 预编译包"; exit 1
    fi
  elif command -v swiftc >/dev/null 2>&1; then
    if [ -f "$CLI_SRC" ]; then
      if dry "编译 $CLI_SRC → $CLI"; then :; elif swiftc -O "$(dirname "$CLI_SRC")"/*.swift -o "$CLI" 2>/tmp/wechat-cli-build.err; then
        ok "编译成功：$CLI"
      else
        fail "编译失败："; sed 's/^/    /' /tmp/wechat-cli-build.err | head -20; exit 1
      fi
    elif [ -x "$CLI" ]; then
      warn "没有源码（$CLI_SRC），沿用已有二进制"
    else
      fail "没有 CLI 源码也没有现成二进制（wechat-cli 目录要放在 $CLI_DIR，或复制 $CLI_SRC）"; exit 1
    fi
  else
    if [ -x "$BRIDGE/bin/wechat-cli4x" ]; then
      warn "没有 swiftc，改用自带通用二进制"
      sys cp "$BRIDGE/bin/wechat-cli4x" "$CLI" && sys chmod +x "$CLI"
    else
      fail "没有 swiftc（xcode-select --install），也没有预编译包"; exit 1
    fi
  fi
fi

if [ "$SMOKE_ONLY" = 1 ]; then
  say "仅冒烟模式"
  dry "检查 CLI 和窗口布局" && exit 0
  "$CLI" status || warn "CLI status 失败（微信可能没在运行，或窗口未打开）"
  "$CLI" calibrate 2>/dev/null | head -c 400; echo
  exit 0
fi

# ---------- 3. 安装 launchd 同步任务 ----------
say "3/7 安装库同步任务"
gen_plist() { sed -e "s|__LABEL__|$2|g" -e "s|__BRIDGE__|$BRIDGE|g" -e "s|__HOME__|$HOME_DIR|g" "$1" > "$3"; }
AGENT_PLIST="$HOME_DIR/Library/LaunchAgents/$LABEL.plist"
sys mkdir -p "$HOME_DIR/Library/LaunchAgents"
if ! dry "生成并加载 $AGENT_PLIST"; then
  gen_plist "$BRIDGE/launchd-agent.plist.template" "$LABEL" "$AGENT_PLIST"
  launchctl unload "$AGENT_PLIST" 2>/dev/null || true
  launchctl load "$AGENT_PLIST" && ok "用户域同步任务已加载（每 300s，开机自启）"
fi

DAEMON_PLIST="/Library/LaunchDaemons/$LABEL_DAEMON.plist"
if [ "$NO_SUDO" = 1 ]; then
  warn "跳过 30s 守护任务（--no-sudo），同步频率为 300s"
elif [ -w /Library/LaunchDaemons ] || sudo -n true 2>/dev/null; then
  if ! dry "生成并加载 $DAEMON_PLIST"; then
    gen_plist "$BRIDGE/launchd-daemon.plist.template" "$LABEL_DAEMON" "$BRIDGE/.daemon.tmp.plist"
    if sudo cp "$BRIDGE/.daemon.tmp.plist" "$DAEMON_PLIST" 2>/dev/null; then
      sudo launchctl unload "$DAEMON_PLIST" 2>/dev/null || true
      sudo launchctl load "$DAEMON_PLIST" && ok "系统域守护任务已加载（每 30s）"
    else
      warn "写入 /Library/LaunchDaemons 失败，只有 300s 用户域任务"
    fi
    rm -f "$BRIDGE/.daemon.tmp.plist"
  fi
else
  warn "无 sudo 权限，跳过 30s 守护；仅 300s 用户域任务"
fi

# ---------- 4. 权限 ----------
say "4/7 权限（发送功能必需，读库只需「完全磁盘访问」）"
if ! dry "检查辅助功能、屏幕录制和微信容器权限"; then
  MISSING=0
  if ! osascript -e 'tell application "System Events" to return UI elements enabled' >/dev/null 2>&1; then
    MISSING=1
    warn "「辅助功能」未授予运行本终端的程序 —— CLI 的点击键盘都靠它"
    dry "打开系统设置：辅助功能" || open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" 2>/dev/null || true
  fi
  if ! screencapture -x /tmp/wxb-probe.png 2>/dev/null; then
    MISSING=1
    warn "「屏幕录制」未授予 —— CLI 截图 OCR 靠它"
    dry "打开系统设置：屏幕录制" || open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture" 2>/dev/null || true
  else
    rm -f /tmp/wxb-probe.png
  fi
  if ! ls "$HOME_DIR/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files" >/dev/null 2>&1; then
    MISSING=1
    warn "读不到微信容器目录 —— 给运行 AI 的终端授予「完全磁盘访问权限」（首次密钥提取还需 sudo）"
    dry "打开系统设置：完全磁盘访问" || open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles" 2>/dev/null || true
  fi
  [ "$MISSING" = 0 ] && ok "权限检测通过"
fi

# ---------- 5. 冒烟 ----------
say "5/7 冒烟验证"
if ! dry "检查 CLI、MCP 工具和数据库同步"; then
  "$CLI" status || warn "CLI status 失败（微信没在运行或窗口没打开？）"
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"install","version":"0"}}}' '{"jsonrpc":"2.0","method":"notifications/initialized"}' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | "$PY3" "$BRIDGE/server.py" 2>/dev/null | tail -1 | "$PY3" -c "import json,sys; d=json.load(sys.stdin); ts=[t['name'] for t in d['result']['tools']]; print('  MCP 工具数:', len(ts))" || warn "bridge server 冒烟失败"
  if bash "$BRIDGE/sync.sh" >/tmp/wxb-sync.log 2>&1 &&
      [ -s "$BRIDGE/plain/message_0.db" ] && [ -s "$BRIDGE/plain/contact.db" ]; then
    ok "发现本地聊天库和联系人库。历史查询仍需用实际工具验证。"
  else
    warn "历史记录尚不可用。只需读取当前窗口时，可用 bash install.sh --screen-only。"
  fi
fi

# ---------- 6. 密钥提取（可选） ----------
say "6/7 密钥提取"
NEED_KEY=0
[ -f "$BRIDGE/all_keys.json" ] || [ -f "$HOME_DIR/.wcdb-key-tool/wechat-passphrase.json" ] || NEED_KEY=1
if [ "$WITH_KEY" = 1 ] && [ "$NEED_KEY" = 1 ]; then
  dry "sudo bash $BRIDGE/first-extract.sh" || sudo bash "$BRIDGE/first-extract.sh"
elif [ "$NEED_KEY" = 1 ]; then
  warn "还没提取过微信库密钥。读消息需要执行一次（会重签微信并引导重新扫码登录）："
  warn "    sudo bash $BRIDGE/first-extract.sh"
  warn "或者重跑本脚本加 --with-key-extract 自动做这一步"
else
  ok "密钥已就绪"
fi

# ---------- 7. 注册 MCP 到 AI 客户端 ----------
say "7/7 注册 MCP 到已安装的 AI 客户端"
REG_NOTE=""
register_claude_cli() {
  if command -v claude >/dev/null 2>&1; then
    if dry "claude mcp add --scope user wechat --env WECHAT_CLI=$CLI -- $PY3 $BRIDGE/server.py"; then :
    elif claude mcp add --scope user wechat --env "WECHAT_CLI=$CLI" -- "$PY3" "$BRIDGE/server.py" 2>/dev/null; then
      ok "Claude Code 已注册（mcp 名：wechat）"
    else
      warn "Claude Code 注册失败（可手动：claude mcp add --scope user wechat --env WECHAT_CLI=$CLI -- $PY3 $BRIDGE/server.py）"
    fi
  fi
}
register_codex() {
  if command -v codex >/dev/null 2>&1; then
    CFG="$HOME_DIR/.codex/config.toml"
    if ! dry "写入 Codex 配置 $CFG"; then
      mkdir -p "$(dirname "$CFG")"
      "$PY3" - "$CFG" "$BRIDGE" "$CLI" << 'PY'
import sys, os
cfg, bridge, cli = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(cfg).read() if os.path.exists(cfg) else ""
block = ('\n[mcp_servers.wechat]\n'
         f'command = "python3"\n'
         f'args = ["{bridge}/server.py"]\n'
         'env = { WECHAT_CLI = "' + cli + '" }\n')
if "[mcp_servers.wechat]" in s:
    print("  已存在，保留原配置")
else:
    open(cfg, "a").write(block)
    print("  已写入")
PY
      ok "Codex 已注册（~/.codex/config.toml）"
    fi
  fi
}
register_desktop() {
  CFG="$HOME_DIR/Library/Application Support/Claude/claude_desktop_config.json"
  if [ -d "$(dirname "$CFG")" ] && [ -f "$CFG" ] && grep -q '"wechat"' "$CFG" 2>/dev/null; then
    ok "Claude Desktop 已有 wechat 条目，跳过"
  elif [ -d "$(dirname "$CFG")" ]; then
    if ! dry "合并 Claude Desktop 配置 $CFG"; then
      "$PY3" - "$CFG" "$BRIDGE" "$CLI" << 'PY'
import json, os, sys
cfg, bridge, cli = sys.argv[1], sys.argv[2], sys.argv[3]
d = {}
if os.path.exists(cfg):
    try: d = json.load(open(cfg))
    except Exception: d = {}
d.setdefault("mcpServers", {})["wechat"] = {
    "command": "python3", "args": [bridge + "/server.py"],
    "env": {"WECHAT_CLI": cli}}
json.dump(d, open(cfg, "w"), ensure_ascii=False, indent=2)
print("  已写入")
PY
      ok "Claude Desktop 已注册（claude_desktop_config.json）"
    fi
  fi
}
register_dsh() {
  # Only an explicitly configured shared registry belongs to this user.
  LIST="${WECHAT_MCP_REGISTRY:-}"
  [ -n "$LIST" ] || return 0
  if [ -f "$LIST" ] && grep -q '"wechat"' "$LIST" 2>/dev/null; then
    ok "DSH 共享清单已有 wechat 条目，跳过"
  elif [ -f "$LIST" ]; then
    if ! dry "合并 DSH mcp清单.json 的 wechat 条目"; then
      "$PY3" - "$LIST" "$BRIDGE" "$CLI" << 'PY'
import json, sys
lst, bridge, cli = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(lst))
entry = {"name": "wechat", "command": "python3", "args": [bridge + "/server.py"],
         "env": {"WECHAT_CLI": cli},
         "targets": ["claude-code", "codex", "claude-desktop", "dsh"],
         "note": "读走本地解密库(launchd 同步)，发走 wechat-cli4x 界面驱动；需辅助功能+屏幕录制+完全磁盘访问权限"}
d.setdefault("servers", {})["wechat"] = entry
json.dump(d, open(lst, "w"), ensure_ascii=False, indent=2)
print("  已写入")
PY
      ok "DSH 共享清单已注册"
    fi
  fi
}
register_claude_cli; register_codex; register_desktop; register_dsh

ok "=== 手动接入参考（未自动注册的客户端用这个） ==="
if true; then
  cat << JSONEOF
{
  "mcpServers": {
    "wechat": {
      "command": "$PY3",
      "args": ["$BRIDGE/server.py"],
      "env": {"WECHAT_CLI": "$CLI"}
    }
  }
}
JSONEOF
fi

if [ "$DRY" = 1 ]; then
  ok "dry-run 结束：以上即实际会执行的动作。去掉 --dry-run 重新运行即正式安装。"
else
  say "安装步骤已结束。请看上方注册和同步结果。工具加载成功不代表可以查询历史。"
  ok "界面操作异常（换微信版本）时：$CLI calibrate 对照调整 $CLI_SRC 顶部 L 结构体后重编译。"
fi
