#!/bin/bash
# ============================================================
# make-dist.sh — 打包一个可分发、可一键安装的微信 AI 桥接压缩包
# 产出：wechat-bridge-dist-v<日期>.tar.gz
#   包含：bridge 工程（去掉本机数据与密钥）+ wechat-cli 源码 + 通用二进制
# 目标机用法见 README.md。窗口只读模式运行 bash install.sh --screen-only。
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIDGE="$SCRIPT_DIR"
CLI_DIR="${WECHAT_CLI_DIR:-$HOME/tools/wechat-cli}"
OUT="$BRIDGE/work/dist"
STAMP="$(date +%Y%m%d)"

rm -rf "$OUT" && mkdir -p "$OUT/wechat-bridge"

say() { printf '\033[1;36m[dist]\033[0m %s\n' "$*"; }

say "复制 bridge 工程（剔除本机数据）"
# 用 tar 排除清单拷贝：本机明文库/密钥/审计/锁/缓存一律不带
tar -C "$BRIDGE" \
  --exclude './.git' --exclude './AGENTS.md' --exclude './CLAUDE.md' \
  --exclude './plain' --exclude './plain_wecom' --exclude './decrypted' \
  --exclude './work' --exclude './media' --exclude './send' \
  --exclude './all_keys.json' --exclude './wecom_keys.json' \
  --exclude './send-audit.log' --exclude './.send.lock' \
  --exclude './__pycache__' --exclude './bin/wechat-cli4x-arm64' --exclude './bin/wechat-cli4x-x86_64' \
  --exclude './*.tar.gz' --exclude './.DS_Store' \
  -cf - . | tar -C "$OUT/wechat-bridge" -xf -

say "复制 wechat-cli 源码（并入 wechat-bridge/wechat-cli，clone/解压即用）"
if [ -d "$BRIDGE/wechat-cli" ]; then
  mkdir -p "$OUT/wechat-bridge/wechat-cli"
  tar -C "$BRIDGE/wechat-cli" --exclude './.DS_Store' -cf - . | tar -C "$OUT/wechat-bridge/wechat-cli" -xf -
else
  mkdir -p "$OUT/wechat-bridge/wechat-cli"
  tar -C "$CLI_DIR" --exclude './wechat-cli4x' --exclude './.DS_Store' -cf - . | tar -C "$OUT/wechat-bridge/wechat-cli" -xf -
fi

say "放入通用二进制（arm64+x86_64）"
cp "$BRIDGE/bin/wechat-cli4x" "$OUT/wechat-bridge/bin/wechat-cli4x" 2>/dev/null || {
  cp "$CLI_DIR/wechat-cli4x" "$OUT/wechat-bridge/bin/wechat-cli4x" && say "  用本机 arm64 二进制（未找到通用包）"
}

# 目标机解压后的安装入口：一个 README
cat > "$OUT/wechat-bridge/安装说明.txt" << 'DOC'
微信 AI 桥接 — 安装说明
========================
解压后进入 wechat-bridge 目录。需要查询历史并发送时运行

     bash install.sh --full

可在 README.md 开头复制给 Agent 安装完整模式的指令，按步骤分别验证历史来源和发送条件。
只需要读当前窗口时运行

     bash install.sh --screen-only

验证与排障见 README.md。窗口模式不需要下面的完整模式步骤。

仅核查服务握手可以加 --dry-run 或 --smoke，不会发消息。
已有可读快照时，可以给 --full 加 --history-dir 和本人选定的目录。
加载工具、查询历史和实际发送需要分别验证。

详细文档：移植适配.md
DOC

say "打包"
tar -C "$OUT" -czf "$BRIDGE/work/wechat-bridge-dist-$STAMP.tar.gz" wechat-bridge
ls -lh "$BRIDGE/work/wechat-bridge-dist-$STAMP.tar.gz"
say "完成。窗口只读安装命令为 bash wechat-bridge/install.sh --screen-only"
