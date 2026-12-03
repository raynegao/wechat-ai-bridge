#!/bin/bash
# 一次性提取脚本（微信已在运行时的续跑版）。
# 与 first-extract.sh 的区别：不重签、不重启微信，直接 attach 提取。
# 用法：sudo bash ~/tools/wechat-ai-bridge/resume-extract.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIDGE="$SCRIPT_DIR"
DBROOT="$HOME/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"
WXID_DIR="$(ls -d "$DBROOT"/wxid_* 2>/dev/null | head -1 || true)"

if [ -z "$WXID_DIR" ]; then
  echo "没找到微信账号数据目录（或当前进程无容器访问权限）"
  exit 1
fi

# 确认微信主进程在运行（lldb 需要 attach 目标）
if ! pgrep -x WeChat >/dev/null; then
  echo "微信主进程未运行，请先用以下方式启动微信："
  echo "  nohup /Applications/WeChat.app/Contents/MacOS/WeChat > /tmp/wechat-direct.log 2>&1 &"
  exit 1
fi

echo "微信数据目录: $WXID_DIR/db_storage"
cd "$BRIDGE" || exit 1

echo ""
echo "接下来工具会附加到微信并等待你重新登录："
echo "  1. 工具打印操作指引后，到微信窗口里【设置 → 退出登录】"
echo "  2. 再重新扫码登录（手机确认）"
echo "  3. 工具会自动捕获 passphrase 并解密全部聊天库"
echo ""
env HOME="$HOME" python3 tools/wcdb_key_tool_macos.py extract --decrypt \
  --db-dir "$WXID_DIR/db_storage" --output all_keys.json --timeout 600
RC=$?
if [ $RC -ne 0 ]; then
  echo "提取未成功（rc=$RC）。常见原因：断点未命中（重登时机）、attach 失败。"
  exit $RC
fi

mkdir -p plain
for f in message/message_0.db contact/contact.db session/session.db; do
  if [ -f "decrypted/$f" ]; then
    cp "decrypted/$f" "plain/$f"
    echo "已拷贝 plain/$f"
  else
    echo "警告：decrypted/$f 不存在（该库可能未解密）"
  fi
done
chown -R "$(id -un):staff" plain decrypted all_keys.json 2>/dev/null || true
touch plain/.updated
echo "提取完成。之后 sync.sh 可自动用缓存 passphrase 增量解密。"
