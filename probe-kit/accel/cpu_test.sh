#!/bin/sh
# cpu_test.sh — CPU / energy cost of keeping the accelerometer awake.
# Phases: idle (sensor off) | 800 Hz (1250 us) | 100 Hz (10000 us).  Each phase: top -l 5 -s 5
# (first sample discarded = 4 valid 5-s samples; IDLEW in top -l is cumulative, so only its delta is shown) for our probe, WindowServer, kernel_task, HID-related
# daemons; plus the WindowServer accel event-queue NotificationCount rate (= WindowServer wakeups).
cd "$(dirname "$0")"
P=./spuprobe/spuprobe
OUT=logs/step7_cpu
mkdir -p $OUT
pause() { perl -e "select(undef,undef,undef,$1)"; }
wsnotif() { ioreg -r -c AppleSPUHIDDriver -l -w0 | awk '/"Product" = "accel"/{f=1} f&&/IOUserClientCreator" = "pid [0-9]+, WindowServer"/{w=1} f&&w&&/NotificationCount/{match($0,/"NotificationCount"=[0-9]+/); s=substr($0,RSTART,RLENGTH); split(s,a,"="); print a[2]; exit}'; }
wsenq() { ioreg -r -c AppleSPUHIDDriver -l -w0 | awk '/"Product" = "accel"/{f=1} f&&w==0&&/IOUserClientCreator" = "pid [0-9]+, WindowServer"/{w=1} f&&w&&/EnqueueEventCount/{match($0,/"EnqueueEventCount"=[0-9]+/); s=substr($0,RSTART,RLENGTH); split(s,a,"="); print a[2]; exit}'; }
summ() {  # $1 = top raw file, $2 = probe pid (or 0)
  awk -v probe="$2" '
    /^Processes:/ {sample++}
    sample>=2 && ($1==probe || $2 ~ /^(WindowServer|kernel_task|locationd|corebrightnes|com.apple.AppleU|spuprobe)/) {
      key=$2; if ($1==probe) key="PROBE(" $2 ")"
      w=$4; sub(/\+$/,"",w); if (!(key in w0)) w0[key]=w; w1[key]=w
      cpu[key]+=$3; pw[key]+=$5; n[key]++ }
    END { for (k in cpu) printf "    %-26s cpu%%=%6.2f power=%6.2f  IDLEW(cumulative) delta over phase=%d  (n=%d samples)\n", k, cpu[k]/n[k], pw[k]/n[k], w1[k]-w0[k], n[k] }' "$1" | sort
}
phase() {  # $1 = name, $2 = interval us or "off"
  name=$1; us=$2; probe=-1
  if [ "$us" != "off" ]; then
    ./tmo.sh 50 $P stream 3 30 --wake $us --quiet --restore > $OUT/$name.probe.log 2>&1 &
    pause 3; probe=$(pgrep -n -f "spuprobe stream 3 30 --wake $us")
  fi
  n0=$(wsnotif); e0=$(wsenq); t0=$(perl -MTime::HiRes=time -e 'print time')
  top -l 5 -s 5 -stats pid,command,cpu,idlew,power > $OUT/$name.top.txt 2>&1
  n1=$(wsnotif); e1=$(wsenq); t1=$(perl -MTime::HiRes=time -e 'print time')
  echo "== $name (probe pid=$probe)"
  perl -e "printf \"    WindowServer accel queue: EnqueueEventCount %.1f/s, NotificationCount %.1f/s\n\", ($e1-$e0)/($t1-$t0), ($n1-$n0)/($t1-$t0)"
  summ $OUT/$name.top.txt $probe
  if [ "$probe" != "-1" ]; then
    while pgrep -f "spuprobe stream 3 30 --wake $us" >/dev/null; do pause 0.5; done
    grep -E 'RESULT|CPU:|delivery|restore usage' $OUT/$name.probe.log | sed 's/^/    /' | cut -c1-200
  fi
}
$P state | grep accel
phase idle1 off
phase hz800 1250
phase idle2 off
phase hz100 10000
phase idle3 off
$P state | grep -E 'accel|gyro'
pgrep -fl spuprobe || echo "no spuprobe running"
