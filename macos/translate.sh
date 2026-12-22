#!/bin/bash
# DSH 划词翻译：把 macOS「服务」收到的选中文字交给正在运行的 DSH，并把译文显示在原生对话框里。
#
# 由 DSH 插件 @local/dsh-macos-selection-translate 在启动时写入 $DSH_HOME/selection-translate/，
# 请勿手工修改——插件下次启动会覆盖它。
#
# 环境变量：
#   DSH_SELECTION_TRANSLATE_NO_DIALOG=1  只把译文打印到标准输出（自动化测试用）。

set -u

DSH_HOME_DIR="${DSH_HOME:-$HOME/.dsh}"
BRIDGE="$DSH_HOME_DIR/selection-translate/bridge.json"
TITLE="DSH 划词翻译"
NO_DIALOG="${DSH_SELECTION_TRANSLATE_NO_DIALOG:-0}"

fail() {
  if [ "$NO_DIALOG" = "1" ]; then
    printf '%s\n' "$1" >&2
  else
    /usr/bin/osascript -e 'on run argv' -e 'display alert "DSH 划词翻译" message (item 1 of argv) as warning' -e 'end run' "$1" >/dev/null 2>&1
  fi
  exit 0
}

if [ "$#" -gt 0 ]; then
  TEXT="$*"
else
  TEXT="$(/bin/cat)"
fi

TEXT="$(/usr/bin/printf '%s' "$TEXT" | /usr/bin/sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

if [ -z "$TEXT" ]; then
  fail "没有收到选中的文字。"
fi

if [ ! -f "$BRIDGE" ]; then
  fail "DSH 没有在运行，或「划词翻译」插件尚未启用。"
fi

PORT="$(/usr/bin/plutil -extract port raw -o - "$BRIDGE" 2>/dev/null)"
TOKEN="$(/usr/bin/plutil -extract token raw -o - "$BRIDGE" 2>/dev/null)"

if [ -z "$PORT" ] || [ -z "$TOKEN" ]; then
  fail "读不到 DSH 划词翻译的桥接配置，请重启 DSH。"
fi

TMP="$(/usr/bin/mktemp -t dsh-selection-translate)"
HTTP_CODE="$(/usr/bin/printf '%s' "$TEXT" | /usr/bin/curl -sS --max-time 40 -o "$TMP" -w '%{http_code}' \
  -H "content-type: text/plain; charset=utf-8" \
  -H "x-dsh-selection-token: $TOKEN" \
  --data-binary @- "http://127.0.0.1:$PORT/translate" 2>/dev/null)" || HTTP_CODE="000"

if [ "$HTTP_CODE" != "200" ]; then
  MESSAGE="$(/bin/cat "$TMP" 2>/dev/null)"
  /bin/rm -f "$TMP"
  if [ "$HTTP_CODE" = "000" ]; then
    MESSAGE="连不上 DSH（端口 $PORT），请确认 DSH 正在运行。"
  elif [ -z "$MESSAGE" ]; then
    MESSAGE="翻译失败（HTTP $HTTP_CODE）。"
  fi
  fail "$MESSAGE"
fi

TRANSLATION="$(/bin/cat "$TMP")"
/bin/rm -f "$TMP"

if [ "$NO_DIALOG" = "1" ]; then
  /usr/bin/printf '%s\n' "$TRANSLATION"
  exit 0
fi

/usr/bin/osascript -e 'on run argv' \
  -e 'set translated to item 1 of argv' \
  -e 'set shown to translated' \
  -e 'if (count of characters of translated) > 1400 then set shown to (characters 1 thru 1400 of translated as text) & "…"' \
  -e 'set answer to display dialog shown with title "DSH 划词翻译" buttons {"复制译文", "关闭"} default button "关闭"' \
  -e 'if button returned of answer is "复制译文" then' \
  -e 'set the clipboard to translated' \
  -e 'display notification "译文已复制到剪贴板" with title "DSH 划词翻译"' \
  -e 'end if' \
  -e 'end run' "$TRANSLATION" >/dev/null 2>&1
