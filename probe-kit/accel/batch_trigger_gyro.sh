#!/bin/sh
# batch_trigger_gyro.sh — find what switches an SPU IMU sensor from per-sample delivery to 8-sample
# batches.  Uses the GYRO (fresh, unbatched) so the accel stays untouched.  Ends with gyro at 0/0/0.
cd "$(dirname "$0")"
P=./spuprobe/spuprobe
pause() { perl -e "select(undef,undef,undef,$1)"; }
mode() { ./tmo.sh 15 $P stream 9 1.5 --quiet | awk '/^delivery:/{split($2,a,"/"); printf "tight=%s/%s ", a[1], a[2]} /^RESULT/{printf "%s ", $3}'; echo; }
echo "T1 fresh wake 1/1/1250:            $($P wake 9 1250 >/dev/null; pause 0.3; mode)"; $P sleep 9 >/dev/null; pause 0.3
echo "T1b wake again 1/1/1250:           $($P wake 9 1250 >/dev/null; pause 0.3; mode)"; $P sleep 9 >/dev/null; pause 0.3
echo "T2 start with 0/0/1250:            $($P set 9 0 0 1250 >/dev/null; pause 0.3; mode)"; $P sleep 9 >/dev/null; pause 0.3
echo "T2b then wake 1/1/1250:            $($P wake 9 1250 >/dev/null; pause 0.3; mode)"
echo "T3 RS=0 while running:             $($P setkey 9 SensorPropertyReportingState 0 >/dev/null; pause 0.3; mode)"
echo "T3b PS=0 while running:            $($P setkey 9 SensorPropertyPowerState 0 >/dev/null; pause 0.3; mode)"
$P sleep 9 >/dev/null; pause 0.3
echo "T3c wake 1/1/1250 after T3:        $($P wake 9 1250 >/dev/null; pause 0.3; mode)"
echo "T4 rate 10000 then 1250 (no open): $($P setkey 9 ReportInterval 10000 >/dev/null; pause 0.5; $P setkey 9 ReportInterval 1250 >/dev/null; pause 0.3; mode)"
# T5: rate change while a reader is open
./tmo.sh 15 $P stream 9 3 --quiet > logs/step8b_T5_reader.log 2>&1 &
pause 1.0; $P setkey 9 ReportInterval 10000 >/dev/null; pause 0.7; $P setkey 9 ReportInterval 1250 >/dev/null
while pgrep -f 'spuprobe stream 9 3' >/dev/null; do pause 0.3; done
echo "T5 rate change during open read:   $(mode)"
# T6: restore to 0 while a reader is open (what the two-client test did to accel)
./tmo.sh 15 $P stream 9 2.5 --quiet > logs/step8b_T6_reader.log 2>&1 &
pause 1.0; $P sleep 9 >/dev/null
while pgrep -f 'spuprobe stream 9 2.5' >/dev/null; do pause 0.3; done
echo "T6 sleep while reader open, rewake:$($P wake 9 1250 >/dev/null; pause 0.3; mode)"
# T7: SIGKILL a reader
$P stream 9 10 --quiet > logs/step8b_T7_reader.log 2>&1 &
K=$!; pause 1.0; kill -9 $K; wait $K 2>/dev/null
echo "T7 after SIGKILL of reader:        $(mode)"
$P sleep 9 | grep -E '^sleep'
pause 1.0; $P state | grep -E 'accel|gyro'
pgrep -fl spuprobe || echo "no spuprobe running"
