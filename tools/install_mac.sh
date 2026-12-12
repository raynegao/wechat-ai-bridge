#!/bin/bash
# The Download ZIP installation only needs macOS. Leave all legacy scripts,
# account data, app permissions and sync jobs alone.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
CLIENT=wechat_mac
BASE="${HOME:?请使用自己的 Mac 用户运行}/Library/Application Support/wechat-ai-bridge"
DEST="$BASE/mac"
APP="$DEST/wechat-cli4x"
DRY=0
BUILD=0
CHECK=0
MANUAL=0
fail() { printf '安装未完成。%s\n' "$*" >&2; exit 1; }
for flag in "$@"; do
  case "$flag" in
    --smoke|--dry-run) DRY=1 ;;
    --check) CHECK=1 ;;
    --manual) MANUAL=1 ;;
    --build) BUILD=1 ;;
    -h|--help)
      printf '%s\n' "bash install.sh --mac [--dry-run | --check | --manual] [--build]" \
        "默认给 Codex 安装独立的 wechat_mac。--manual 只安装程序并打印手动配置。" \
        "--dry-run 只检查下载内容，--check 核对已安装的程序和配置，--build 用本机 Swift 编译。"
      exit 0 ;;
    *) printf '不支持的 Mac 安装选项 %s\n' "$flag" >&2; exit 2 ;;
  esac
done
if [ "$((DRY + CHECK + MANUAL))" -gt 1 ] || [ "$((BUILD + CHECK))" -gt 1 ]; then
  printf '安装选项冲突，请运行 bash install.sh --mac --help\n' >&2
  exit 2
fi
[ "$(uname -s)" = Darwin ] || fail "此版本需要 macOS 13 或以上。"
[ "$(/usr/bin/sw_vers -productVersion | cut -d. -f1)" -ge 13 ] || fail "请使用 macOS 13 或以上。"
[ "$EUID" -ne 0 ] || fail "请在自己的 Mac 用户下运行，无需 sudo。"
case "$HOME" in /*) ;; *) fail "无法识别用户主目录。" ;; esac

find_codex() {
  local candidate folder app
  candidate="$(command -v codex 2>/dev/null || true)"
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
  for candidate in "$HOME/.local/bin/codex" /opt/homebrew/bin/codex /usr/local/bin/codex; do
    if [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
  done
  for folder in /Applications "$HOME/Applications"; do
    for app in Codex.app ChatGPT.app; do
      for candidate in "$folder/$app/Contents/Resources/codex" \
        "$folder/$app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
      done
    done
  done
}

handshake() {
  printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"mac-install-check","version":"1"}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | "$1" mcp | "$1" mac-check
}

CODEX="$(find_codex)"
if [ "$CHECK" = 1 ]; then
  [ -f "$APP" ] && [ -x "$APP" ] && [ ! -L "$APP" ] || fail "未找到本用户安装的 wechat_mac。"
  /usr/bin/codesign --verify --strict --all-architectures "$APP" || fail "已安装的程序无法通过完整性检查。"
  handshake "$APP" || fail "已安装的程序无法启动。"
  if [ -n "$CODEX" ] && "$CODEX" mcp get "$CLIENT" --json 2>/dev/null | "$APP" mac-config-check "$APP"; then
    echo "Codex 注册正常。请在新连接里调用 wechat_status 检查微信和权限。"
    exit 0
  fi
  "$APP" mac-config "$APP"
  fail "未核实 Codex 注册。手动配置的其他客户端请在客户端里检查 wechat_status。"
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/wechat-mac.XXXXXXXX")" || fail "无法创建临时目录。"
STAGE=""
clean() {
  if [ -n "$STAGE" ]; then rm -rf "$STAGE"; fi
  rm -rf "$TMP"
}
trap clean EXIT
trap 'exit 1' INT TERM HUP
BIN="$TMP/wechat-cli4x"
if [ "$BUILD" = 1 ]; then
  /usr/bin/xcode-select -p >/dev/null 2>&1 || fail "本机编译需要 Apple 命令行工具。也可使用自带的通用程序。"
  /usr/bin/swiftc -O -module-cache-path "$TMP/modules" "$ROOT"/wechat-cli/src/wx4x/*.swift -o "$BIN"
  /usr/bin/codesign --force --sign - --timestamp=none "$BIN"
else
  [ -f "$ROOT/bin/wechat-cli4x" ] && [ ! -L "$ROOT/bin/wechat-cli4x" ] && [ -f "$ROOT/bin/wechat-cli4x.sha256" ] \
    || fail "下载内容不完整，请从仓库重新下载 ZIP 并完整解压。"
  hash="$(/usr/bin/shasum -a 256 < "$ROOT/bin/wechat-cli4x" | awk '{print $1}')"
  [ "$hash" = "$(cat "$ROOT/bin/wechat-cli4x.sha256")" ] || fail "程序与仓库校验值不符，未执行。请重新下载。"
  /usr/bin/ditto "$ROOT/bin/wechat-cli4x" "$BIN"
fi
chmod 700 "$BIN"
/usr/bin/codesign --verify --strict --all-architectures "$BIN" || fail "程序签名验证失败，请重新下载。"
handshake "$BIN" || fail "macOS 未能启动窗口程序。请查看 README 中的 macOS 安装排查，或用 bash install.sh --mac --build 本机编译。"
if [ "$DRY" = 1 ]; then
  echo "仅检查下载内容，未安装或更改配置。"
  exit 0
fi

for directory in "$BASE" "$DEST"; do
  [ ! -L "$directory" ] || fail "安装目录是符号链接，已保留原状。"
  if [ -e "$directory" ]; then
    [ -d "$directory" ] && [ -O "$directory" ] && [ -w "$directory" ] || fail "当前用户无法管理安装目录。"
  fi
done
[ ! -L "$APP" ] && [ ! -L "$DEST/.managed" ] || fail "已有程序或安装标记是符号链接，已保留原状。"
if [ -e "$APP" ]; then
  [ -f "$APP" ] && [ -O "$APP" ] && [ -f "$DEST/.managed" ] \
    && [ "$(cat "$DEST/.managed")" = "wechat-mac-v1" ] || fail "安装位置已有非本安装器管理的文件，未覆盖。"
fi

REGISTER=0
if [ "$MANUAL" = 0 ] && [ -n "$CODEX" ]; then
  if "$CODEX" mcp get "$CLIENT" --json >"$TMP/cfg" 2>"$TMP/err"; then
    "$BIN" mac-config-check "$APP" <"$TMP/cfg" || fail "已有 wechat_mac 的路径或权限不同，未覆盖。请核对 codex mcp get wechat_mac。"
  elif grep -Fq "No MCP server named '$CLIENT' found" "$TMP/err"; then
    REGISTER=1
  else
    fail "Codex 无法读取已有配置，未修改。请先核对 codex mcp get wechat_mac。"
  fi
fi

mkdir -p "$DEST"
STAGE="$(mktemp -d "$DEST/.install.XXXXXXXX")"
printf 'wechat-mac-v1\n' >"$STAGE/.managed"
/usr/bin/ditto "$BIN" "$STAGE/wechat-cli4x"
chmod 700 "$STAGE/wechat-cli4x"
mv -f "$STAGE/.managed" "$DEST/.managed"
mv -f "$STAGE/wechat-cli4x" "$APP"
handshake "$APP" >/dev/null || fail "固定位置的程序连接检查未通过。"
printf '程序已安装到 %s。安装结束后可以移走下载目录。\n' "$DEST"
if [ "$MANUAL" = 1 ] || [ -z "$CODEX" ]; then
  if [ -z "$CODEX" ]; then echo "未检测到 Codex。请按下列示例手动添加到你的 MCP 客户端。"; fi
  "$APP" mac-config "$APP"
  echo "尚未自动注册客户端。"
  exit 0
fi
if [ "$REGISTER" = 1 ]; then
  # The subsequent read is the authority even if a CLI returns an error after writing.
  "$CODEX" mcp add "$CLIENT" -- "$APP" mcp >"$TMP/add" 2>&1 || true
fi
if ! "$CODEX" mcp get "$CLIENT" --json 2>/dev/null | "$APP" mac-config-check "$APP"; then
  "$APP" mac-config "$APP"
  fail "本机程序可启动，但未确认 Codex 注册。请核对 wechat_mac 条目。"
fi
echo "Codex 已注册 wechat_mac。重开客户端后，先让它调用 wechat_status 检查权限。"
echo "发送需机主确认。安装和预检都不会发送消息。"
