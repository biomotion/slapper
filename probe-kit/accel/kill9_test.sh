#!/bin/sh
# kill9_test.sh — does the sensor stay awake after the waking process is SIGKILLed (no restore possible)?
cd "$(dirname "$0")"
P=./spuprobe/spuprobe
n() { $P state | awk '/accel:/{for(i=1;i<=NF;i++) if($i ~ /^_num_events=/){split($i,a,"=");print a[2]}}'; }
pause() { perl -e "select(undef,undef,undef,$1)"; }
$P state | grep accel
$P stream 3 20 --wake 1250 --quiet --restore > logs/step5_child.log 2>&1 &
CHILD=$!
pause 2.0
echo "child pid=$CHILD alive: $(ps -o pid=,stat=,comm= -p $CHILD)"
kill -9 $CHILD; wait $CHILD 2>/dev/null; echo "child exit status=$?"
echo "after kill: pgrep spuprobe -> '$(pgrep -f 'spuprobe stream' | tr '\n' ' ')'"
a=$(n); pause 2.0; b=$(n)
echo "2 s after SIGKILL: _num_events $a -> $b  (delta=$((b-a)), ~$(( (b-a)/2 ))/s)"
ioreg -r -c AppleSPUHIDDriver -l -w0 | grep -A70 'id 0x100000acf' | grep -E '"ReportInterval"|SensorProperty|"DebugState" = \{"_num'
echo "--- restoring myself"
$P sleep 3 | grep -E '^sleep|after'
a=$(n); pause 1.5; b=$(n); echo "after restore: _num_events $a -> $b (delta=$((b-a)))"
cat logs/step5_child.log
