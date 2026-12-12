#!/bin/bash
# Finder opens this script in Terminal. Paths may contain spaces and Chinese text.
ROOT="$(cd "$(dirname "$0")" && pwd -P)" || exit 1
/bin/bash "$ROOT/tools/install_mac.sh" "$@"
result=$?
if [ -t 0 ] && [ -t 1 ] && [ "$#" = 0 ]; then
  printf '\n按回车键结束。'
  IFS= read -r _ || true
fi
exit "$result"
