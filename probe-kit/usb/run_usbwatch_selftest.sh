#!/bin/zsh
# run_usbwatch_selftest.sh - exercise usb-watch without USB hardware:
#   volume/disk path via a 2 MB disk image attach/detach, then SIGINT shutdown path.
set -u
D=${0:A:h}
cd "$D"
nap() { perl -e "select(undef,undef,undef,$1)"; }
BIN=usb-watch/.build/release/usb-watch
[[ -x $BIN ]] || { echo "build first: (cd usb-watch && swift build -c release)"; exit 1; }
[[ -f control/probe.dmg ]] || hdiutil create -quiet -size 2m -fs HFS+ -volname SlapProbe -layout NONE control/probe.dmg
mkdir -p control/mnt logs

$BIN --duration 30 --out logs/usb-watch-selftest > logs/usbwatch_selftest.txt 2>&1 &
P=$!
nap 2
hdiutil attach control/probe.dmg -quiet -noverify -noautoopen -nobrowse -mountpoint "$D/control/mnt" 2>/dev/null; echo "attach rc=$?"
nap 2
hdiutil detach -quiet "$D/control/mnt" 2>/dev/null; echo "detach rc=$?"
nap 1.5
kill -INT $P; wait $P; echo "usb-watch exit=$?"
hdiutil info | grep -E 'image-path' || echo "(no images attached)"
pgrep -fl "$BIN" || echo "(usb-watch not running)"
