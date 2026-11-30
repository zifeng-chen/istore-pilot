#!/bin/bash
# 鸿蒙模拟器辅助（Mac 侧执行）。hdc 偶尔报 connect-key / Not match，这里统一重试。
#   ./hm.sh start          强杀 + 冷启动 App
#   ./hm.sh tap X Y        点击
#   ./hm.sh text X Y 文本   输入文本
#   ./hm.sh key CODE       按键
#   ./hm.sh shot 名字       截图并拉到 /tmp/hmshots
set -u
HDC=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc
KEY=127.0.0.1:10001
SHOT_DIR=/tmp/hmshots
mkdir -p "$SHOT_DIR"

hdc_() {
  local out i
  for i in 1 2 3 4 5 6 7 8; do
    out=$("$HDC" -t "$KEY" shell "$*" 2>&1)
    case "$out" in
      *connect-key*|*"Not match target"*)
        "$HDC" tconn "$KEY" >/dev/null 2>&1
        sleep 1
        continue
        ;;
    esac
    printf '%s' "$out"
    return 0
  done
  echo "HDC_FAIL"
  return 1
}

case "${1:-}" in
  start)
    hdc_ "aa force-stop com.izifeng.www.istorepilot" >/dev/null
    sleep 2
    hdc_ "aa start -a EntryAbility -b com.izifeng.www.istorepilot"
    sleep 8
    echo " started"
    ;;
  tap)
    hdc_ "uinput -T -c $2 $3" | tail -1
    ;;
  text)
    hdc_ "uitest uiInput inputText $2 $3 $4" | tail -1
    ;;
  key)
    hdc_ "uitest uiInput keyEvent $2" | tail -1
    ;;
  sh)
    shift
    hdc_ "$*" | tail -30
    ;;
  shot)
    hdc_ "snapshot_display -f /data/local/tmp/$2.jpeg" >/dev/null
    "$HDC" -t "$KEY" file recv "/data/local/tmp/$2.jpeg" "$SHOT_DIR/$2.jpeg" >/dev/null 2>&1
    ls -l "$SHOT_DIR/$2.jpeg"
    ;;
  *)
    echo "usage: hm.sh start|tap X Y|text X Y S|key C|shot NAME"
    ;;
esac
