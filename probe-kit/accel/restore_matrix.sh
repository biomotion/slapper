#!/bin/sh
# restore_matrix.sh — which of the three driver keys actually starts/stops the accel stream?
# For each (ReportingState, PowerState, ReportInterval) combination: write it, wait 0.5 s,
# measure the driver's DebugState._num_events delta over 1 s, then write 0/0/0.
cd "$(dirname "$0")"
P=./spuprobe/spuprobe
n() { $P state | awk '/accel:/{for(i=1;i<=NF;i++) if($i ~ /^_num_events=/){split($i,a,"=");print a[2]}}'; }
pause() { perl -e "select(undef,undef,undef,$1)"; }
for combo in "1 1 1250" "0 0 1250" "1 0 1250" "0 1 1250" "1 1 0" "0 0 0"; do
  set -- $combo
  w=$($P set 3 $1 $2 $3 | grep '^set ')
  pause 0.5; a=$(n); pause 1.0; b=$(n)
  echo "RS=$1 PS=$2 RI=$3 -> events/s=$((b-a))   [$w]"
  $P sleep 3 >/dev/null; pause 0.3
done
echo "--- single-key writes starting from 0/0/0"
for kv in "ReportInterval 1250" "SensorPropertyPowerState 1" "SensorPropertyReportingState 1"; do
  set -- $kv
  w=$($P setkey 3 $1 $2 | grep '^setkey')
  pause 0.5; a=$(n); pause 1.0; b=$(n)
  echo "only $1=$2 -> events/s=$((b-a))   [$w]"
  $P sleep 3 >/dev/null; pause 0.3
done
echo "--- from awake 1/1/1250, zero one key at a time"
for k in ReportInterval SensorPropertyPowerState SensorPropertyReportingState; do
  $P wake 3 1250 >/dev/null; pause 0.5
  w=$($P setkey 3 $k 0 | grep '^setkey')
  pause 0.5; a=$(n); pause 1.0; b=$(n)
  echo "awake then $k=0 -> events/s=$((b-a))   [$w]"
  $P sleep 3 >/dev/null; pause 0.3
done
a=$(n); pause 1.0; b=$(n); echo "final (after 0/0/0) events/s=$((b-a))"
$P state
