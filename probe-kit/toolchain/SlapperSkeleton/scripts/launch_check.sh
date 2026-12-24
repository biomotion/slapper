#!/bin/bash
# Launches the bundle through LaunchServices (`open`), checks that it stays up >= 5 s, prints the app's
# startup log (bundle id, SMAppService status [query only], activation policy, code signature, resources),
# then terminates it and confirms that no process is left.
#
# Usage: scripts/launch_check.sh [path/to/Slapper.app] [log-dir] [--unregister]
#   --unregister  afterwards remove the bundle from the LaunchServices database (lsregister -u)
set -u
APP="${1:-dist/Slapper.app}"
LOG_DIR="${2:-$(cd "$(dirname "$APP")" && pwd)}"
UNREGISTER=0; [ "${3:-}" = "--unregister" ] && UNREGISTER=1
APP_ABS="$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
EXE="$APP_ABS/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_ABS/Contents/Info.plist")"
LOG="$LOG_DIR/slapper-startup.log"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister

echo "== Gatekeeper / xattrs (informational: ad-hoc builds are 'rejected' but run locally without quarantine)"
spctl -a -vv "$APP_ABS" 2>&1; echo "spctl rc=$?"
xattr -p com.apple.quarantine "$APP_ABS" >/dev/null 2>&1 && echo "QUARANTINED" || echo "no com.apple.quarantine xattr"

if pgrep -f "^$EXE$" >/dev/null; then echo "already running — stop it first (make stop)"; exit 1; fi
rm -f "$LOG"
echo "== open --env SLAPPER_LOG_DIR=$LOG_DIR $APP_ABS"
open --env SLAPPER_LOG_DIR="$LOG_DIR" "$APP_ABS"; echo "open rc=$?"

alive=0
for i in 1 2 3 4 5 6 7; do
  sleep 1
  pid=$(pgrep -f "^$EXE$")
  if [ -n "$pid" ]; then alive=$((alive + 1)); echo "t=${i}s pid=$pid $(ps -o etime=,rss= -p "$pid")"; else echo "t=${i}s NOT RUNNING"; fi
done
echo "== alive in $alive/7 one-second samples"
echo "== $LOG"; cat "$LOG" 2>/dev/null || echo "(no log written)"

echo "== stopping"
pkill -TERM -f "^$EXE$"; echo "pkill rc=$?"
for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "^$EXE$" >/dev/null || break; sleep 0.3; done
if pgrep -f "^$EXE$" >/dev/null; then echo "STILL RUNNING -> SIGKILL"; pkill -KILL -f "^$EXE$"; sleep 0.5; fi
pgrep -lf "^$EXE$" && echo "FAIL: process left" || echo "OK: no process left"

if [ $UNREGISTER = 1 ]; then
  "$LSREGISTER" -u "$APP_ABS"; echo "lsregister -u rc=$?"
fi
[ $alive -ge 5 ] && exit 0 || exit 2
