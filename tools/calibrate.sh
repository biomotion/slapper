#!/bin/bash
# calibrate.sh — guided slap-recorder session for tuning the slap detector (protocol: tools/CALIBRATION.md).
#
#   tools/calibrate.sh [--dry-run] [--only LABEL[,LABEL...]] [--out DIR] [--list] [-h]
#
#   --dry-run   walk through every prompt non-interactively: no build, no recording, no sensor access
#   --only      record only these classes (comma- or space-separated), e.g. --only rest,lid_slap_hard
#   --out DIR   base folder for the session (default: <repo>/recordings); the session goes to DIR/<timestamp>/
#   --list      print the recording classes and exit
#
# For each class (probe-kit/accel/README.md) it explains what to do, waits for Enter and runs
#   probe-kit/accel/slap-recorder/slap-recorder <label> <seconds> --out <session dir>
# and finally replays the session on both detector engines: swift run -c release slapper-replay --engine both <session dir>/*.csv
#
# Sensor safety: slap-recorder restores the accelerometer itself on normal end, Ctrl-C, SIGTERM and its own
# hard timeout. On top of that, when this script exits after having started a recording it runs
# "slap-recorder --sleep-now" (skipped if another app was already streaming the sensor before the session,
# so that app's rate, which the recorder re-applied, is left alone). Real recordings refuse to start unless
# stdin is a terminal (a person has to be at the Mac); SLAPPER_RECORDER=<fake> lifts that, for testing only.
# Works with the macOS /bin/bash 3.2.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ACCEL="$ROOT/probe-kit/accel"
REC="${SLAPPER_RECORDER:-$ACCEL/slap-recorder/slap-recorder}"   # override only for testing this script
TMO="$ACCEL/tmo.sh"

# label|seconds|what to do
CLASSES=(
  "rest|20|不要碰 Mac，也不要碰桌子，正常呼吸即可。"
  "typing_normal|30|在編輯器（例如「文字編輯」）裡正常打一段文字。"
  "typing_hard|20|用力快速打字，包括猛敲空白鍵和 Return。"
  "trackpad_click|20|觸控板先正常按 10 下，再用力深按（Force Touch）10 下，每下間隔約 1 秒。"
  "palm_tap|30|用手掌在掌托上輕拍 10 下，每下間隔約 2 秒。"
  "lid_slap_light|30|在螢幕背面輕拍 10 下（張開手掌輕輕拍），每下間隔約 2 秒。"
  "lid_slap_hard|30|在螢幕背面用力拍 10 下，每下間隔約 2 秒。不要大力到可能傷到螢幕。"
  "side_slap|30|在機身左側或右側邊緣拍 10 下，每下間隔約 2 秒。"
  "table_knock|30|在離 Mac 約 10 公分的桌面敲 10 下，再到約 40 公分處敲 10 下。"
  "lid_open_close|40|做 5 次：把螢幕慢慢闔到約 20°（不要完全闔上）再打開；接著做 3 次較快的半闔。完全闔上可能讓 Mac 睡眠。"
  "carry|30|把 Mac 拿起來走幾步再放下，重複一次。"
  "mixed|60|打字一陣子，期間隨機拍 5 下（螢幕背面或機身），並記下大約是第幾秒拍的。這是誤判與漏判的綜合檢查。"
)

usage() {
  cat <<'USAGE'
用法：tools/calibrate.sh [--dry-run] [--only 類別[,類別...]] [--out 資料夾] [--list] [-h]

  --dry-run   只走一遍所有提示（不編譯、不錄製、不碰感測器），用來先看流程
  --only      只錄這些類別，用逗號或空白分隔，例如 --only rest,lid_slap_hard
  --out       錄製檔的上層資料夾（預設 <專案>/recordings），每次會建立 <時間戳記>/ 子資料夾
  --list      列出所有錄製類別後結束

說明文件：tools/CALIBRATION.md
USAGE
}

DRY=0
ONLY=""
ONLY_GIVEN=0
OUTBASE="$ROOT/recordings"
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --only) [ $# -ge 2 ] || { echo "calibrate.sh: --only 需要類別名稱" >&2; exit 64; }; ONLY="$ONLY $2"; ONLY_GIVEN=1; shift ;;
    --only=*) ONLY="$ONLY ${1#--only=}"; ONLY_GIVEN=1 ;;
    --out) [ $# -ge 2 ] || { echo "calibrate.sh: --out 需要資料夾" >&2; exit 64; }; OUTBASE="$2"; shift ;;
    --list)
      for c in "${CLASSES[@]}"; do IFS='|' read -r l s d <<<"$c"; printf '%-16s %3s 秒  %s\n' "$l" "$s" "$d"; done
      exit 0 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "calibrate.sh: 不認得的參數 $1" >&2; usage >&2; exit 64 ;;
  esac
  shift
done

# ------------------------------------------------------------------ class selection
ALL_LABELS=""
for c in "${CLASSES[@]}"; do ALL_LABELS="$ALL_LABELS ${c%%|*}"; done
ONLY="$(echo $(echo "$ONLY" | tr ',' ' '))"   # commas → spaces, trimmed
if [ "$ONLY_GIVEN" = 1 ] && [ -z "$ONLY" ]; then echo "calibrate.sh: --only 沒有指定任何類別" >&2; exit 64; fi
for want in $ONLY; do
  case " $ALL_LABELS " in
    *" $want "*) ;;
    *) echo "calibrate.sh: 沒有這個類別：${want}（可用：${ALL_LABELS}）" >&2; exit 64 ;;
  esac
done
SELECTED=()
for c in "${CLASSES[@]}"; do
  label="${c%%|*}"
  if [ -z "$ONLY" ]; then SELECTED+=("$c"); continue; fi
  case " $ONLY " in *" $label "*) SELECTED+=("$c") ;; esac
done
if [ ${#SELECTED[@]} -eq 0 ]; then echo "calibrate.sh: 沒有選到任何類別" >&2; exit 64; fi
case "$OUTBASE" in /*) ;; *) OUTBASE="$PWD/$OUTBASE" ;; esac

# Real recordings wake the sensor and need a person at the Mac: refuse to run them non-interactively.
if [ "$DRY" = 0 ] && [ ! -t 0 ] && [ -z "${SLAPPER_RECORDER:-}" ]; then
  echo "calibrate.sh: 實際錄製需要在終端機裡互動執行（標準輸入不是終端機）。只想看流程請加 --dry-run。" >&2
  exit 64
fi


# ------------------------------------------------------------------ helpers
say() { printf '%s\n' "$*"; }
hr() { say "------------------------------------------------------------------"; }

# Discards keystrokes typed while a recording ran (e.g. typing into this terminal), so they cannot
# answer the next prompt.
flush_input() {
  [ -t 0 ] || return 0
  python3 -c 'import sys, termios; termios.tcflush(sys.stdin, termios.TCIFLUSH)' 2>/dev/null \
    || while read -r -t 1 -n 1000 _; do :; done
}

# ask PROMPT -> sets ANSWER (lower-case). In --dry-run: prints the prompt and answers "" (Enter).
ask() {
  if [ "$DRY" = 1 ]; then
    say "$1（dry-run：自動按 Enter）"
    ANSWER=""
    return 0
  fi
  flush_input
  printf '%s' "$1"
  if ! read -r ANSWER; then ANSWER="q"; fi
  ANSWER="$(printf '%s' "$ANSWER" | tr '[:upper:]' '[:lower:]')"
}

run_or_show() {
  if [ "$DRY" = 1 ]; then say "  [dry-run] 會執行：$*"; return 0; fi
  "$@"
}

STARTED=0
SLEEP_ON_EXIT=1
cleanup() {
  if [ "$DRY" = 1 ] || [ "$STARTED" = 0 ]; then return 0; fi
  if [ "$SLEEP_ON_EXIT" = 1 ]; then
    say ""
    say "結束前再確認一次加速度計已關閉（slap-recorder --sleep-now）："
    "$TMO" 20 "$REC" --sleep-now || say "  警告：--sleep-now 失敗，請手動執行：$REC --sleep-now"
  else
    say ""
    say "開始前已有其他程式在使用加速度計，所以不執行 --sleep-now（slap-recorder 已把原本的速率還回去）。"
    say "如需手動關閉：$REC --sleep-now"
  fi
}
trap cleanup EXIT
trap 'say ""; say "已中斷。"; exit 130' INT TERM HUP

# ------------------------------------------------------------------ intro
STAMP="$(date +%Y%m%d-%H%M%S)"
DIR="$OUTBASE/$STAMP"
TOTAL=0
for c in "${SELECTED[@]}"; do IFS='|' read -r _ s _ <<<"$c"; TOTAL=$((TOTAL + s)); done

hr
say "Slapper 拍打偵測校正錄製"
[ "$DRY" = 1 ] && say "（dry-run 模式：只走一遍流程，不會編譯、不會錄製、不會碰到感測器）"
hr
say "共 ${#SELECTED[@]} 項，錄製時間合計約 $((TOTAL / 60)) 分 $((TOTAL % 60)) 秒（另加說明與準備時間）。"
say "錄製檔會存到：$DIR"
say ""
say "開始前請先確認："
say "  1. Mac 放在堅硬的桌面上，螢幕以平常的角度打開；記下目前是接電源還是用電池。"
say "  2. 關掉會發出聲音的 App，喇叭音量調低。"
say "  3. 結束 Slapper App（感測器是全系統共用的，兩邊會互相干擾）。"
say "  4. 每項開始後先等 1–2 秒再動作，每次動作之間間隔約 2 秒。"
say "  5. 打字類的項目請在另一個 App（例如「文字編輯」）裡打字，不要在這個終端機視窗裡打。"
say ""
say "隱私提醒：原始加速度資料可能洩漏打字內容，錄製檔只留在本機，不要上傳或分享。"
say "（recordings/ 已列在 .gitignore 中。）"
hr

if [ "$DRY" = 0 ]; then
  if pgrep -x Slapper >/dev/null 2>&1; then
    say "注意：Slapper App 正在執行。請先從選單列結束它，再繼續。"
    ask "結束 Slapper 後按 Enter 繼續（q = 離開）："
    [ "$ANSWER" = "q" ] && exit 0
  fi
fi

# ------------------------------------------------------------------ build the recorder if needed
if [ ! -x "$REC" ]; then
  say "找不到 slap-recorder，先編譯 probe-kit/accel（需要約 1 分鐘）……"
  if [ "$DRY" = 1 ]; then
    say "  [dry-run] 會執行：(cd $ACCEL && ./build.sh)"
  else
    (cd "$ACCEL" && ./build.sh) || { say "編譯失敗，請看上面的錯誤訊息。"; exit 1; }
  fi
else
  say "slap-recorder：$REC"
fi

# ------------------------------------------------------------------ pre-state
if [ "$DRY" = 1 ]; then
  say "  [dry-run] 會執行：$REC --status"
else
  STATUS="$("$TMO" 15 "$REC" --status 2>&1)"
  say "$STATUS"
  PRE_RATE="$(printf '%s\n' "$STATUS" | sed -n 's/.*accel streaming: \([0-9][0-9]*\).*/\1/p' | head -1)"
  if [ -n "$PRE_RATE" ] && [ "$PRE_RATE" -gt 5 ]; then
    SLEEP_ON_EXIT=0
    say ""
    say "注意：加速度計目前已經在運作（約 $PRE_RATE 次/秒），可能有其他 App 在使用。"
    say "建議先結束那個 App；若繼續，每次錄完 slap-recorder 會把原本的速率還回去。"
    ask "按 Enter 繼續（q = 離開）："
    [ "$ANSWER" = "q" ] && exit 0
  fi
fi
run_or_show mkdir -p "$DIR"

# ------------------------------------------------------------------ recordings
i=0
n=${#SELECTED[@]}
while [ $i -lt $n ]; do
  IFS='|' read -r label secs what <<<"${SELECTED[$i]}"
  say ""
  hr
  say "[$((i + 1))/$n] ${label}（${secs} 秒）"
  say "  做法：$what"
  case "$label" in
    typing_*|mixed) say "  提醒：按 Enter 後請馬上切到「文字編輯」等其他視窗打字，不要在這個終端機裡打字。" ;;
    lid_open_close) say "  提醒：不要完全闔上。錄製中若讓 Mac 睡眠，行為尚未測試；錄完會自動檢查感測器狀態。" ;;
  esac
  ask "按 Enter 開始錄製（s = 跳過，q = 結束錄製）："
  case "$ANSWER" in
    q) say "停止錄製。"; break ;;
    s) say "跳過 ${label}。"; i=$((i + 1)); continue ;;
  esac

  if [ "$DRY" = 1 ]; then
    say "  [dry-run] 會執行：$REC $label $secs --out $DIR"
    rc=0
  else
    STARTED=1
    say "錄製中……（$secs 秒，先等 1–2 秒再開始動作；Ctrl-C 可提前結束這一項）"
    # While recording, Ctrl-C belongs to slap-recorder (it restores the sensor and exits 130); the shell
    # ignores it so the session returns to the prompt. The recorder still sees SIGINT through its
    # dispatch signal source (kqueue records signals even when they are ignored).
    trap '' INT
    "$REC" "$label" "$secs" --out "$DIR"
    rc=$?
    trap 'say ""; say "已中斷。"; exit 130' INT
  fi
  # Lid motion may sleep the Mac (untested for the recorder): check the sensor right away.
  if [ "$label" = "lid_open_close" ] && [ "$DRY" = 0 ]; then
    after="$("$TMO" 15 "$REC" --status 2>&1 | sed -n 's/.*accel streaming: \([0-9][0-9]*\).*/\1/p' | head -1)"
    say "感測器狀態：${after:-?} 次/秒"
    if [ -n "$after" ] && [ "$after" -gt 5 ] && [ "$SLEEP_ON_EXIT" = 1 ]; then
      say "感測器仍在運作，執行 --sleep-now 關閉："
      "$TMO" 20 "$REC" --sleep-now
    fi
  elif [ "$label" = "lid_open_close" ]; then
    say "  [dry-run] 會執行：$REC --status（若仍在運作再執行 --sleep-now）"
  fi
  case $rc in
    0) if [ "$DRY" = 1 ]; then say "（dry-run，未錄製）$label"; else say "完成：$label"; fi ;;
    130) say "錄製被中斷（Ctrl-C）。slap-recorder 已自行把感測器還原。" ;;
    *) say "slap-recorder 結束代碼 ${rc}（2 = 喚醒失敗，3 = 開啟裝置失敗，4 = 逾時）。" ;;
  esac

  ask "Enter = 下一項，r = 重錄這一項（上一份移到 discarded/），q = 結束錄製："
  case "$ANSWER" in
    r)
      if [ "$DRY" = 1 ]; then
        say "  [dry-run] 會把 $DIR/${label}_*.csv 最新的一份移到 $DIR/discarded/"
      else
        last="$(ls -t "$DIR/${label}_"*.csv 2>/dev/null | head -1)"
        if [ -n "$last" ]; then mkdir -p "$DIR/discarded" && mv "$last" "$DIR/discarded/" && say "已移到 discarded/：$(basename "$last")"; fi
      fi
      continue ;;
    q) say "停止錄製。"; break ;;
  esac
  i=$((i + 1))
done

# ------------------------------------------------------------------ replay
say ""
hr
say "錄製結束。用 slapper-replay 回放所有錄製檔，比較兩種偵測引擎（jerk／vote）在各靈敏度的結果："
if [ "$DRY" = 1 ]; then
  say "  [dry-run] 會執行：(cd $ROOT && swift run -c release slapper-replay --engine both $DIR/*.csv | tee $DIR/replay.txt)"
  say ""
  say "怎麼看結果：請參考 tools/CALIBRATION.md。"
  say "dry-run 結束，沒有錄製任何資料。"
  exit 0
fi
set -- "$DIR"/*.csv
if [ ! -e "$1" ]; then
  say "這次沒有任何錄製檔，略過回放。"
  exit 0
fi
(cd "$ROOT" && swift run -c release slapper-replay --engine both "$@") | tee "$DIR/replay.txt"
say ""
say "回放結果已存到：$DIR/replay.txt"
say "之後可再執行：(cd $ROOT && swift run -c release slapper-replay --engine both $DIR/*.csv)"
say "怎麼看結果：請參考 tools/CALIBRATION.md。"
