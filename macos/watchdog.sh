#!/bin/bash
# 看门狗：DSH 正常停用插件时由插件直接结束助手；这个脚本只负责「DSH 崩溃/被强杀」时
# 桥接消失后把残留的助手 App 收掉，避免菜单栏留下一个不能用的「译」。
#
# 参数：$1 = 助手可执行文件路径
# 环境变量：DSH_WATCHDOG_INTERVAL（默认 10 秒）、DSH_WATCHDOG_FAILURES（默认 3 次）

set -u

DSH_HOME_DIR="${DSH_HOME:-$HOME/.dsh}"
BRIDGE="$DSH_HOME_DIR/selection-translate/bridge.json"
HELPER="${1:-}"
INTERVAL="${DSH_WATCHDOG_INTERVAL:-10}"
LIMIT="${DSH_WATCHDOG_FAILURES:-3}"

[ -z "$HELPER" ] && exit 1

failures=0
while true; do
  sleep "$INTERVAL"

  PORT="$(/usr/bin/plutil -extract port raw -o - "$BRIDGE" 2>/dev/null)"
  if [ -z "$PORT" ]; then
    failures=$((failures + 1))
  else
    CODE="$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$PORT/health" 2>/dev/null)"
    if [ "$CODE" = "200" ]; then
      failures=0
    else
      failures=$((failures + 1))
    fi
  fi

  if [ "$failures" -ge "$LIMIT" ]; then
    /usr/bin/pkill -f "^${HELPER}$" 2>/dev/null
    exit 0
  fi
done
