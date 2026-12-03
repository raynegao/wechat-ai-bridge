#!/bin/bash
# wechat-sync-loop.sh — 由 DSH 会话 nohup 拉起的前台同步循环（每 30 秒）。
# 依赖发起进程链的容器目录访问权限（DSH 进程链实测可读微信容器目录）。
# DSH 会话关闭后本循环随之结束；launchd system 域任务（/Library/LaunchDaemons）
# 与 DSH 定时任务作为兜底。
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIDGE="${WECHAT_BRIDGE_DIR:-$SCRIPT_DIR}"
LOG="/tmp/wechat-sync-loop.log"
echo "[$(date '+%F %T')] loop started (pid $$)" >>"$LOG"
while true; do
  bash "$BRIDGE/sync.sh" >>"$LOG" 2>&1
  sleep 30
done
