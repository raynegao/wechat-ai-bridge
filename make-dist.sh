#!/bin/bash
# ============================================================
# make-dist.sh — 打包一个可分发、可一键安装的微信 AI 桥接压缩包
# 产出：wechat-bridge-dist-v<日期>.tar.gz
#   包含：bridge 工程（去掉本机数据与密钥）+ wechat-cli 源码 + 通用二进制
# 目标机用法：解压后 bash install.sh —— 装 CLI、装同步、注册 MCP、提取密钥、冒烟，全自动。
# ============================================================
set -uo pipefail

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
1. 解压本压缩包，进入 wechat-bridge 目录
2. 一条命令安装：

     bash install.sh

   可选参数：
     --prebuilt-cli   直接使用自带通用二进制（不编译）
     --no-sudo        跳过 30s 系统域同步守护（降级为 300s）
     --with-key-extract  安装时顺便做一次性密钥提取（需 sudo，会引导微信重登一次）
     --dry-run        只检查不落盘（看看会做什么）

4. 按屏幕提示授权三个系统权限（辅助功能 / 屏幕录制 / 完全磁盘访问）
5. 首次读消息前提取密钥：sudo bash first-extract.sh（install.sh --with-key-extract 已含此步）
6. 验证：让 AI 发一条消息给「文件传输助手」（AI 会先向你确认）

详细文档：移植适配.md
DOC

say "打包"
tar -C "$OUT" -czf "$BRIDGE/work/wechat-bridge-dist-$STAMP.tar.gz" wechat-bridge wechat-cli
ls -lh "$BRIDGE/work/wechat-bridge-dist-$STAMP.tar.gz"
say "完成。发给对方：解压 → bash wechat-bridge/install.sh"
