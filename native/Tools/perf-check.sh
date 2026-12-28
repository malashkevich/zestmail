#!/bin/zsh
# The performance check: builds the app with optimization and the debug scenarios, runs `-debug-perf` on a demo mailbox
# and prints the PERF lines (see ZestMail/Support/DebugPerformance.swift).
#
# The window of the check is all but transparent and takes neither the keyboard nor the pointer: the Mac stays usable.
# Time on the clock depends on what else the Mac is doing; "main cpu" and the counts are what to compare.
#
# usage: Tools/perf-check.sh [messages=300] [smart|newest] [more arguments for the app...]
set -e
cd "$(dirname "$0")/.."
COUNT=${1:-300}
MODE=${2:-smart}
shift 2 2>/dev/null || true

DERIVED=$PWD/DerivedData/perf-check
APP=$DERIVED/Build/Products/Release/ZestMail.app
# The system does not start the app with its output in a file on some volumes; the temporary folder always works.
LOG=$(getconf DARWIN_USER_TEMP_DIR)zestmail-perf-$$.log

xcodegen generate >/dev/null
# A fresh checkout has no folder for the build yet, and the build log goes next to it.
mkdir -p "$DERIVED"
# Optimized as a release is, with the scenarios of a debug build; outside the sandbox, under a name of its own and
# signed for this Mac only, whatever Local.xcconfig says: it touches nothing of the installed app.
if ! xcodebuild -project ZestMail.xcodeproj -scheme ZestMail -configuration Release -derivedDataPath "$DERIVED" \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG' CODE_SIGN_ENTITLEMENTS= \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
    PRODUCT_BUNDLE_IDENTIFIER=app.zestmail.check.perf build >"$DERIVED.build.log" 2>&1; then
    grep -E " error: |\*\* BUILD" "$DERIVED.build.log" | cut -c1-400
    echo "The build failed: $DERIVED.build.log"
    exit 1
fi

# One check at a time on this Mac: the demos share their settings, and two of them would also measure each other.
LOCK=$(getconf DARWIN_USER_TEMP_DIR)zestmail-perf.lock
until mkdir "$LOCK" 2>/dev/null; do
    # Left by a check that was killed.
    kill -0 "$(cat "$LOCK/pid" 2>/dev/null)" 2>/dev/null || { rm -rf "$LOCK"; continue; }
    sleep 5
done
echo $$ >"$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT

rm -f "$LOG"
open -g -n "$APP" --stderr "$LOG" --args -fake -fake-large "$COUNT" -debug-perf -perf-mode "$MODE" "$@"
sleep 2
PID=$(pgrep -f "$APP/Contents/MacOS/ZestMail" | head -1)
for _ in $(seq 1 300); do
    grep -q "\] DONE" "$LOG" 2>/dev/null && break
    kill -0 "$PID" 2>/dev/null || break
    sleep 2
done
kill "$PID" 2>/dev/null || true
rm -rf "$(getconf DARWIN_USER_TEMP_DIR)zestmail-perf-store-$PID"
grep -o "PERF.*" "$LOG"
grep -q "\] DONE" "$LOG" || { echo "The check did not finish: $LOG"; exit 1; }
rm -f "$LOG"
