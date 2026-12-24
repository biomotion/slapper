#!/bin/zsh
# run_pipeline_selftest.sh - drive usb-watch's USB pipeline (publish/match/enrich/coalesce/decide/learn/
# detach/replug suppression) with IOMedia objects from a 2 MB disk image instead of USB hardware.
#   t+2s attach | t+5s detach, immediate re-attach (replug path) | t+8s detach | SIGINT
set -u
D=${0:A:h}
cd "$D"
nap() { perl -e "select(undef,undef,undef,$1)"; }
BIN=usb-watch/.build/release/usb-watch
[[ -x $BIN ]] || { echo "build first: (cd usb-watch && swift build -c release)"; exit 1; }
[[ -f control/probe.dmg ]] || hdiutil create -quiet -size 2m -fs HFS+ -volname SlapProbe -layout NONE control/probe.dmg
mkdir -p control/mnt logs
att() { hdiutil attach control/probe.dmg -quiet -noverify -noautoopen -nobrowse -mountpoint "$D/control/mnt" 2>/dev/null; echo "attach rc=$?"; }
det() { hdiutil detach -quiet "$D/control/mnt" 2>/dev/null; echo "detach rc=$?"; }

$BIN --test-class IOMedia --quiet-baseline --grace 0.5 --duration 30 --out logs/usb-watch-pipeline > logs/usbwatch_pipeline.txt 2>&1 &
P=$!
nap 2;   att
nap 3;   det; att
nap 3;   det
nap 1.5; kill -INT $P; wait $P; echo "usb-watch exit=$?"
hdiutil info | grep -E 'image-path' || echo "(no images attached)"
pgrep -fl "$BIN" || echo "(usb-watch not running)"
