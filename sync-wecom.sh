#!/bin/bash
# 企业微信库解密后同步到 ~/tools/wechat-ai-bridge/plain_wecom/
# 依赖: wecom_keys.json（sudo python3 tools/wecom_key_extract.py 一次性提取）
# 由 launchd 定时触发或手动运行。企业微信未运行时也照常解密磁盘快照。
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOME="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"
BRIDGE="${WECHAT_BRIDGE_DIR:-$SCRIPT_DIR}"
PLAIN="$BRIDGE/plain_wecom"
WORK="$BRIDGE/work/wecom"
DEC_TOOL="$BRIDGE/tools/wecom_decrypt.py"
KEYS="$BRIDGE/wecom_keys.json"
WECOM_DATA="$HOME/Library/Containers/com.tencent.WeWorkMac/Data/Library/Application Support/WXWork/Data"

PYTHON=""
[ -x "$HOME/.local/bin/python3" ] && PYTHON="$HOME/.local/bin/python3"
[ -z "$PYTHON" ] && PYTHON="$(command -v python3 || true)"
[ -z "$PYTHON" ] && PYTHON=/usr/bin/python3

mkdir -p "$PLAIN" "$WORK"

if [ ! -f "$KEYS" ]; then
  echo "[wecom] 无 wecom_keys.json，等待一次性提取: sudo $PYTHON $BRIDGE/tools/wecom_key_extract.py --db-dir <Data目录> --output $KEYS"
  exit 0
fi

ACCT_DIR="$(ls -d "$WECOM_DATA"/*/Data 2>/dev/null | head -1 || true)"
if [ -z "$ACCT_DIR" ]; then
  echo "[wecom] 未找到企业微信账号数据目录"
  exit 0
fi

# 1) 拷贝加密库（含 -wal/-shm）
rsync -a --delete "$ACCT_DIR/" "$WORK/" 2>/dev/null || true

# 2) 按 salt -> key 解密主要库。key 通常全库通用（交叉验证已覆盖）。
DEC="$WORK/decrypted"
mkdir -p "$DEC"
decrypt_one() {
  rel="$1"
  [ -f "$WORK/$rel" ] || return 0
  "$PYTHON" "$DEC_TOOL" --key "$KEY_HEX" "$WORK/$rel" "$DEC/$rel" 2>/dev/null && return 0
  # 个别库 salt 不同: 从 keys.json 找对应 key
  local other
  other=$("$PYTHON" - "$KEYS" "$WORK/$rel" <<'PYEOF'
import json, sys
keys = json.load(open(sys.argv[1]))
salt = open(sys.argv[2], "rb").read(4096)[8:16].hex()
for k, v in keys.get("keys", {}).items():
    if k == salt:
        print(v)
        break
PYEOF
)
  [ -n "$other" ] && "$PYTHON" "$DEC_TOOL" --key "$other" "$WORK/$rel" "$DEC/$rel" 2>/dev/null
}
KEY_HEX="$("$PYTHON" -c "
import json
keys = json.load(open('$KEYS'))
vals = list({v for v in keys.get('keys', {}).values()})
print(vals[0] if vals else '')
" 2>/dev/null)"
if [ -n "$KEY_HEX" ]; then
  for rel in message.db user.db session.db user_extend.db; do
    decrypt_one "$rel" || true
  done
fi

# 3) 明文库先拷到 plain_wecom/ 同目录的临时文件 <名>.db.tmp.<pid>，校验后再 mv -f 原子替换
#    （同一文件系统内 rename 原子），server.py 的只读连接不会读到复制到一半的文件（2026-11-30 修复）。
TMPSUF="tmp.$$"
trap 'rm -f "$PLAIN"/*.db."$TMPSUF"' EXIT
# 上轮被强杀残留的临时文件，超过 15 分钟的清掉
find "$PLAIN" -maxdepth 1 -name '*.db.tmp.*' -mmin +15 -delete 2>/dev/null || true
copied=0
for f in message.db user.db session.db user_extend.db; do
  if [ -s "$DEC/$f" ]; then
    cp "$DEC/$f" "$PLAIN/$f.$TMPSUF" && copied=1
  fi
done
[ "$copied" = "0" ] && { echo "[wecom] 本轮没有解出明文库"; exit 0; }

# 4) 完整性校验（在临时文件上做）：失败且已有旧库就不替换，保留旧库等下一轮自愈。
#    临时文件是 WAL 模式库且没有 -wal/-shm，mode=ro 打不开，所以加 immutable=1（不加锁、不建旁文件）。
check_integrity() {
  "$PYTHON" - "$1" <<'PYEOF'
import sqlite3, sys
try:
    c = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro&immutable=1", uri=True)
    r = c.execute("PRAGMA integrity_check").fetchone()[0]
    sys.exit(0 if r == "ok" else 1)
except Exception:
    sys.exit(1)
PYEOF
}
for db in message user session; do
  tmp="$PLAIN/$db.db.$TMPSUF"
  [ -f "$tmp" ] || continue
  if check_integrity "$tmp"; then
    echo "[check] wecom $db.db integrity ok"
  elif [ -f "$PLAIN/$db.db" ]; then
    rm -f "$tmp"
    echo "[check] wecom $db.db 校验失败（加密快照不一致），不替换，保留现有库等下一轮自愈"
  else
    echo "[check] wecom $db.db 校验失败（加密快照不一致），还没有旧库，先用本轮结果"
  fi
done

# 5) 原子替换：校验结束后逐个 mv -f；.updated 必须在全部 mv 之后写
for f in message.db user.db session.db user_extend.db; do
  if [ -f "$PLAIN/$f.$TMPSUF" ]; then
    mv -f "$PLAIN/$f.$TMPSUF" "$PLAIN/$f"
  fi
done

date "+%s" > "$PLAIN/.updated"
echo "[$(date '+%F %T')] wecom sync done → $PLAIN"
chown "$(id -un)":staff "$PLAIN"/.updated "$PLAIN"/*.db 2>/dev/null || true
