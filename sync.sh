#!/bin/bash
# 把加密的微信库解密后同步到 ~/tools/wechat-ai-bridge/plain/
# 由 launchd 每 5 分钟触发一次；也可手动运行。
# passphrase 已缓存后：不需要微信在线、不需要 sudo（PBKDF2 派生约 30-60 秒）。
set -uo pipefail

# launchd 环境下 HOME 可能为空，兜底：从脚本自身位置/属主推导（跨机器可移植）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOME="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"

BRIDGE="${WECHAT_BRIDGE_DIR:-$SCRIPT_DIR}"
PLAIN="$BRIDGE/plain"
WORK="$BRIDGE/work"
TOOL="$BRIDGE/tools/wcdb_key_tool_macos.py"
DBROOT="$HOME/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"

# launchd 环境 PATH 极简，python3 用绝对路径兜底
PYTHON="$(command -v python3 || true)"
[ -z "$PYTHON" ] && [ -x "$HOME/.local/bin/python3" ] && PYTHON="$HOME/.local/bin/python3"
[ -z "$PYTHON" ] && PYTHON=/usr/bin/python3

WXID_DIR="$(ls -d "$DBROOT"/wxid_* 2>/dev/null | head -1 || true)"
mkdir -p "$PLAIN" "$WORK"
if [ -z "$WXID_DIR" ]; then
  echo "[sync] 没找到微信账号数据目录，或当前进程无访问权限（macOS 容器保护）。"
  echo "[sync] 权限方案：给 /bin/bash 开「完全磁盘访问权限」，或直接用 DSH 定时任务路径跑同步。"
  exit 1
fi

# 1) 按需刷新使用独立工作区，和常驻同步互不覆盖。开窗只需会话和联系人。
MODE="${1:-}"
DEC="$BRIDGE/decrypted"
WALMERGE="$BRIDGE/tools/decrypt_wal.py"
DB_PAIRS="message/message_0 contact/contact session/session"
TMPSUF="tmp.$$"
TEMP_SYNC=""
cleanup_sync() {
  rm -f "$PLAIN"/*.db."$TMPSUF"
  if [ -n "$TEMP_SYNC" ]; then
    rm -rf "$TEMP_SYNC"
  fi
}
trap cleanup_sync EXIT

HAVE_PASS="$HOME/.wcdb-key-tool/wechat-passphrase.json"
HAVE_KEYS="$BRIDGE/all_keys.json"
if [ "$MODE" = "--db-only" ] || [ "$MODE" = "--window-index" ]; then
  # 已配置的离线刷新。缺少配置或任一输入时不改动旧快照和更新时间。
  [ -f "$TOOL" ] && [ -f "$HAVE_KEYS" ] || exit 1
  if [ "$MODE" = "--window-index" ]; then
    accounts=("$DBROOT"/wxid_*/db_storage/session/session.db)
    [ "${#accounts[@]}" -eq 1 ] && [ "${accounts[0]}" = "$WXID_DIR/db_storage/session/session.db" ] || exit 1
  fi
  umask 077
  TEMP_SYNC="$(mktemp -d "$PLAIN/.sync.XXXXXXXX")" || exit 1
  WORK="$TEMP_SYNC/input"
  DEC="$TEMP_SYNC/output"
  [ "$MODE" != "--window-index" ] || DB_PAIRS="contact/contact session/session"
  for pair in $DB_PAIRS; do
    mkdir -p "$WORK/${pair%/*}" || exit 1
    src="$WXID_DIR/db_storage/$pair.db"
    cp -c "$src" "$WORK/$pair.db" 2>/dev/null || cp "$src" "$WORK/$pair.db" || exit 1
  done
  cd "$BRIDGE" || exit 1
  "$PYTHON" "$TOOL" decrypt --db-dir "$WORK" --keys "$BRIDGE/all_keys.json" --output "$DEC" >/dev/null 2>&1 || exit 1
  for pair in $DB_PAIRS; do
    [ -s "$DEC/$pair.db" ] || exit 1
  done
else
  # 2) 常驻任务沿用完整同步。尚未初始化时跳过。
  for sub in message contact session; do
    if [ -d "$WXID_DIR/db_storage/$sub" ]; then
      rsync -a --delete "$WXID_DIR/db_storage/$sub/" "$WORK/$sub/" || exit 1
    fi
  done
  if [ -f "$TOOL" ] && { [ -f "$HAVE_PASS" ] || [ -f "$HAVE_KEYS" ]; }; then
    cd "$BRIDGE" || exit 1
    "$PYTHON" "$TOOL" extract --decrypt --db-dir "$WORK" --output "$BRIDGE/all_keys.json" >/dev/null 2>&1 || true
  fi
fi

# 3) 明文库刷进 plain/：原子替换。
#    先在 plain/ 同目录生成临时文件 <名>.db.tmp.<pid>，WAL 合并和完整性校验都在临时文件上做，
#    最后 mv -f 覆盖目标（同一文件系统内 rename 是原子的）。server.py 的只读连接要么读到旧库、
#    要么读到新库，不会读到 cp 写到一半或 WAL 合并改到一半的文件（2026-11-30 修复并发读失败）。
#    临时文件名不以 .db 结尾，不会被末尾 chown 的 *.db 通配误伤。
# 上轮被强杀（如 server.py 超时）残留的临时文件，超过 15 分钟的清掉
find "$PLAIN" -maxdepth 1 -name '*.db.tmp.*' -mmin +15 -delete 2>/dev/null || true

# stage_db <目录/库名> <是否合并WAL 1|0>：生成 $PLAIN/<库名>.db.tmp.<pid>
stage_db() {
  local rel="${1%/*}" base="${1##*/}" merge="$2"
  local tmp="$PLAIN/${base}.db.$TMPSUF" src
  if [ -f "$DEC/$rel/${base}.db" ]; then
    src="$DEC/$rel/${base}.db"
  elif [ -f "$PLAIN/${base}.db" ]; then
    src="$PLAIN/${base}.db"   # 本轮没有解密结果：在现有明文库上合并 WAL（与旧逻辑一致）
  else
    return 1
  fi
  cp "$src" "$tmp" || { rm -f "$tmp"; return 1; }
  # 3.5) WAL 增量合并：把微信尚未 checkpoint 进主库的新页从加密 -wal 合并进临时库。
  #      帧 salt 与 db 头 salt 不匹配的旧世代帧会自动跳过，安全无回退。
  if [ "$merge" = 1 ] && [ -f "$WALMERGE" ] && [ -f "$BRIDGE/all_keys.json" ]; then
    local srcwal="$WXID_DIR/db_storage/$rel/${base}.db-wal"
    if [ -f "$srcwal" ]; then
      "$PYTHON" "$WALMERGE" --keys "$BRIDGE/all_keys.json" --db-rel "$rel/${base}.db" \
        --wal "$srcwal" --plain "$tmp" 2>&1 | sed 's/^/  [wal] /' || {
        [ -z "$TEMP_SYNC" ] || { rm -f "$tmp"; return 1; }
      }
    fi
  fi
  # root 执行时先把临时文件改回 rayne，mv 之后明文库属主始终是 rayne。
  # 用绝对路径：守护任务 plist 的 PATH 不含 /usr/sbin，裸 chown 会找不到命令
  /usr/sbin/chown rayne:staff "$tmp" 2>/dev/null || true
  return 0
}

staged=0
for pair in $DB_PAIRS; do
  stage_db "$pair" 1 && staged=1
done
if [ "$staged" = "0" ]; then
  [ -z "$TEMP_SYNC" ] || exit 1
  echo "[$(date '+%F %T')] 尚无明文库，等待先完成一次性提取（sudo bash $BRIDGE/first-extract.sh）"
  exit 0
fi

# 3.6) 完整性校验（在临时文件上做，通过才替换）：rsync 快照若与微信写入竞争，解密库可能出现坏页。
#      message_0 校验失败就重新解密一次，仍失败则不替换，保留现有明文库等下轮自愈。
#      临时文件是 WAL 模式库且没有 -wal/-shm，mode=ro 打不开，所以加 immutable=1（不加锁、不建旁文件）。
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
MSG_TMP="$PLAIN/message_0.db.$TMPSUF"
if [ -f "$MSG_TMP" ]; then
  if check_integrity "$MSG_TMP"; then
    echo "[check] message_0.db integrity ok"
  else
    [ -z "$TEMP_SYNC" ] || exit 1
    echo "[check] message_0.db 校验失败，重新解密一次"
    rm -f "$MSG_TMP"
    if [ -f "$BRIDGE/all_keys.json" ]; then
      "$PYTHON" "$TOOL" decrypt --db-dir "$WORK" --keys "$BRIDGE/all_keys.json" --output "$BRIDGE/decrypted" >/dev/null 2>&1
      stage_db message/message_0 0
    fi
    if [ -f "$MSG_TMP" ] && check_integrity "$MSG_TMP"; then
      echo "[check] 重新解密后 integrity ok"
    elif [ -f "$PLAIN/message_0.db" ]; then
      rm -f "$MSG_TMP"
      echo "[check] 仍损坏，不替换，保留现有 message_0.db 等待下轮自愈"
    else
      echo "[check] 仍损坏，且还没有旧库，先用本轮结果"
    fi
  fi
fi
# contact/session 同样先校验：并发同步共用 decrypted/，可能拷到别的进程正写着的文件
for base in contact session; do
  tmp="$PLAIN/${base}.db.$TMPSUF"
  if [ -f "$tmp" ] && ! check_integrity "$tmp"; then
    rm -f "$tmp"
    echo "[check] ${base}.db 校验失败，不替换，保留现有库"
  fi
done

if [ -n "$TEMP_SYNC" ]; then
  for pair in $DB_PAIRS; do
    [ -s "$PLAIN/${pair##*/}.db.$TMPSUF" ] || exit 1
  done
fi
# 3.7) 原子替换：校验全部结束后逐个 mv -f
for pair in $DB_PAIRS; do
  tmp="$PLAIN/${pair##*/}.db.$TMPSUF"
  if [ -f "$tmp" ]; then
    mv -f "$tmp" "$PLAIN/${pair##*/}.db" || exit 1
  fi
done

# 仅更新会话、联系人时不能把消息和媒体也标作最新。
[ "$MODE" != "--window-index" ] || exit 0

# 3.8) 媒体增量导出：新图片解密到 media/img，文件/视频建链接（已存在自动跳过）
# --db-only 只刷新消息、会话和联系人。常规后台同步仍导出媒体。
if [ "$MODE" != "--db-only" ] && [ -f "$BRIDGE/tools/decrypt_media.py" ]; then
  if "$PYTHON" "$BRIDGE/tools/decrypt_media.py" export --out "$BRIDGE/media" 2>/dev/null \
      | sed 's/^/  [media] /'; then
    date "+%s" > "$PLAIN/.media-updated"
  fi
fi

# 4) 数据新鲜度时间戳（必须在全部 mv 之后写）
date "+%s" > "$PLAIN/.updated"
echo "[$(date '+%F %T')] sync done → $PLAIN"
[ -z "$TEMP_SYNC" ] || exit 0

# root 执行时保持 plain/ 属主为 rayne，避免懒同步（rayne 身份）写不进去
/usr/sbin/chown rayne:staff "$PLAIN"/.updated "$PLAIN"/.media-updated "$PLAIN"/*.db "$BRIDGE"/all_keys.json 2>/dev/null || true
