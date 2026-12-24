#!/bin/zsh
# run_eject_timing.sh - does a volume listener slow down ejects?
# Times `hdiutil detach` of the 2 MB control image with: no listener, step4 ws-only, da-only, both.
# Usage: ./run_eject_timing.sh [variants...]   (default: none ws da both)
set -u
D=${0:A:h}
cd "$D"
mkdir -p control/mnt logs
[[ -f control/probe.dmg ]] || hdiutil create -quiet -size 2m -fs HFS+ -volname SlapProbe -layout NONE control/probe.dmg
nap() { perl -e "select(undef,undef,undef,$1)"; }
ms() { perl -MTime::HiRes=time -e 'printf("%.0f\n", time()*1000)'; }

variants=(${@:-none ws da both})
for v in $variants; do
  P=""
  if [[ $v != none ]]; then
    ./bin/step4 25 runloop $v > logs/eject_step4_$v.txt 2>&1 &
    P=$!
    nap 1
  fi
  hdiutil attach control/probe.dmg -quiet -noverify -noautoopen -nobrowse -mountpoint "$D/control/mnt" 2>/dev/null; arc=$?
  nap 2
  a=$(ms); hdiutil detach -quiet "$D/control/mnt" 2>/dev/null; drc=$?; b=$(ms)
  echo "variant=$v attach_rc=$arc detach_rc=$drc detach_ms=$((b-a))"
  if [[ -n $P ]]; then kill -TERM $P 2>/dev/null; wait $P 2>/dev/null; fi
  nap 1
done
echo "## post: hdiutil info"; hdiutil info | grep -E 'image-path|/dev/disk' || echo "(no images attached)"
mount | grep -F "$D" || echo "(no mounts under probe dir)"
pgrep -fl "$D/bin/" || echo "(no probe processes running)"
