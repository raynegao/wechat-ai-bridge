#!/bin/bash
# 一次性初始化：重签微信 → 重启微信 → 抓 passphrase → 解密 → 明文库归位
# 用法：sudo bash ~/tools/wechat-ai-bridge/first-extract.sh
# 只需要输入一次密码；脚本中途会提示你「退出登录 → 重新扫码登录」微信。
set -uo pipefail

# 跨机器可移植：从脚本位置与 sudo 属主推导
BRIDGE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -n "${SUDO_USER:-}" ]; then
  USER_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
else
  USER_HOME="$HOME"
fi
APP=/Applications/WeChat.app
DBROOT="$USER_HOME/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"

echo "== [1/4] 重签微信（去掉 Hardened Runtime，让 lldb 能附加）=="
codesign --force --deep --sign - "$APP"

echo "== [2/4] 重启微信使重签生效 =="
osascript -e 'quit app "WeChat"' 2>/dev/null || true
sleep 3
pkill -x WeChat 2>/dev/null || true
sleep 2
sudo -u "$SUDO_USER" open "$APP" 2>/dev/null || launchctl asuser "$(id -u "$SUDO_USER")" open "$APP" || true
for i in $(seq 1 30); do
  pgrep -x WeChat >/dev/null 2>&1 && break
  sleep 1
done
pgrep -x WeChat >/dev/null 2>&1 || echo "!! 微信似乎没启动，请手动打开 WeChat.app（登录状态保持即可）"
sleep 2

WXID_DB="$(ls -d "$DBROOT"/wxid_*/db_storage 2>/dev/null | head -1)"
[ -n "$WXID_DB" ] || { echo "!! 没找到微信数据目录"; exit 1; }

echo "== [3/4] 挂断点等待抓 passphrase（最多 600 秒）=="
echo "    → 现在去微信操作：设置 → 退出登录 → 重新扫码登录"
echo "    → 手机确认要快，在 10 分钟内完成扫码登录"
if env HOME="$USER_HOME" ${PYTHON_BIN:-"$USER_HOME/.local/bin/python3"} "$BRIDGE/tools/wcdb_key_tool_macos.py" \
     extract --decrypt --db-dir "$WXID_DB" --output "$BRIDGE/all_keys.json" --timeout 600; then
  echo "    ✓ passphrase 已捕获，密钥已派生，明文库已生成"
else
  echo "    ✗ 提取失败（常见：没在窗口内完成重登 / 微信没重启）。可重跑本脚本。"
fi

echo "== [4/4] 明文库归位 + 修复属主 =="
mkdir -p "$BRIDGE/plain"
for f in message/message_0.db contact/contact.db session/session.db; do
  [ -f "$BRIDGE/decrypted/$f" ] && cp "$BRIDGE/decrypted/$f" "$BRIDGE/plain/$(basename "$f")"
done
chown -R "$SUDO_USER":staff "$BRIDGE/plain" "$BRIDGE/decrypted" "$BRIDGE/work" "$BRIDGE/all_keys.json" "$USER_HOME/.wcdb-key-tool" 2>/dev/null || true
date "+%s" > "$BRIDGE/plain/.updated"

echo "== 完成。明文库在 $BRIDGE/plain/ =="
echo "下一步：bash $BRIDGE/sync.sh 验证同步；然后让 DSH 做最终联调（launchd 已装好会自动同步）。"
