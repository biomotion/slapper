#!/bin/zsh
# run_control.sh - live positive control without USB hardware.
# Attaches/detaches a 2 MB self-created disk image (inside this directory) while step1 (IOMedia as the
# control class, same code path as IOUSBHostDevice) and step4 (NSWorkspace + DiskArbitration) listen.
# Cycle A mounts with -nobrowse, cycle B without it; both use a mountpoint inside this directory.
# Usage: ./run_control.sh [runloop|nsapp]
set -u
D=${0:A:h}
MODE=${1:-runloop}
cd "$D"
mkdir -p control logs
nap() { perl -e "select(undef,undef,undef,$1)"; }
ms() { perl -MTime::HiRes=time -e 'printf("%.0f\n", time()*1000)'; }

[[ -f control/probe.dmg ]] || hdiutil create -quiet -size 2m -fs HFS+ -volname SlapProbe -layout NONE control/probe.dmg
echo "## pre: hdiutil info"; hdiutil info | grep -E 'image-path|/dev/disk' || echo "(no images attached)"

./bin/step1 24 IOMedia > logs/control_step1_iomedia_${MODE}.txt 2>&1 &
P1=$!
./bin/step4 24 $MODE > logs/control_step4_${MODE}.txt 2>&1 &
P4=$!
nap 1.5

for cycle in A B; do
  mkdir -p control/mnt
  if [[ $cycle == A ]]; then opts=(-nobrowse); else opts=(); fi
  echo "## cycle $cycle attach ${opts[*]:-browsable} at $(date +%T.%N 2>/dev/null || date +%T)"
  hdiutil attach control/probe.dmg -quiet -noverify -noautoopen $opts -mountpoint "$D/control/mnt" 2>/dev/null; echo "attach rc=$?"
  nap 3
  echo "## cycle $cycle detach"
  a=$(ms); hdiutil detach -quiet "$D/control/mnt" 2>/dev/null; rc=$?; b=$(ms); echo "detach rc=$rc detach_ms=$((b-a))"
  nap 2.5
done

wait $P1; echo "step1 exit=$?"
wait $P4; echo "step4 exit=$?"
echo "## post: hdiutil info"; hdiutil info | grep -E 'image-path|/dev/disk' || echo "(no images attached)"
echo "## post: mounts under probe dir"; mount | grep -F "$D" || echo "(none)"
pgrep -fl "$D/bin/" || echo "(no probe processes running)"
