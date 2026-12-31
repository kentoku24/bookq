#!/usr/bin/env bash
# ios-perf-turns.sh — do page turns drop frames on this simulator?
#
#   scripts/ios-perf-turns.sh <library> <simulator UDID>
#
# <library> is the tree of scripts/ios-perf-fixture.py. A Release build of
# the app opens 長編/第1巻 (24 pages) three times and turns 14 pages forward
# and 7 back, half a second apart (PerfUITests/testFrameDropsWhileTurning).
# Every run has to count all 21 turns, end on page 8 and drop no frame
# between a turn's input and its landing.
#
# Exit: 0 every run passed
#       1 a run failed, or there was nothing to judge (a build that broke, a
#         tool that is missing, …)
#       2 the library is not the fixture
#       3 the Mac stayed too busy to measure
#
# The simulator is used as it is: booted if need be, never created, erased or
# shut down. The Bookq on it is replaced, though, and starts over: its sign-in,
# server, settings and downloads are gone afterwards. The server is the
# script's own; it needs the port to be free.
# Env: BOOKQ_PERF_PORT (8080), DERIVED_DATA_PATH, CARGO_TARGET_DIR.
set -euo pipefail

# Tools have exit codes of their own (xcodebuild 65, cargo 101, uv 2): only
# `quit` may end this with anything but 0 or 1.
CODE=1
WORK_DIR=""
SERVER_PID=""
cleanup() {
  local status=$?
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  if [ -n "$WORK_DIR" ]; then rm -rf "$WORK_DIR"; fi
  if [ "$status" -ne 0 ]; then exit "$CODE"; fi
}
trap cleanup EXIT
quit() {
  CODE="$1"
  echo "$2" >&2
  exit "$1"
}

if [ "$#" -ne 2 ]; then quit 1 "usage: $0 <library> <simulator UDID>"; fi
# cargo and xcodebuild start elsewhere; resolve the path before the cd.
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
LIBRARY="$(cd "$1" 2>/dev/null && pwd)" || quit 2 "no such library: $1"
UDID="$2"
cd "$(dirname "$0")/.."

# #797: measurement is the lease system's exclusive mode. Enter before
# fixture validation, builds, server startup and simulator use so the whole
# measurement is protected, not just xcodebuild's test action. In GitHub
# Actions mac_lease.py is a pass-through.
TAG="$(pwd | shasum -a 256 | cut -c1-8)"
DD="${DERIVED_DATA_PATH:-$HOME/Library/Developer/Xcode/DerivedData/Bookq-perf-$TAG}"
if [ -z "${BOOKQ_MAC_LEASE_ID:-}" ] || \
   [ "${BOOKQ_MAC_LEASE_CHILD_PID:-}" != "$PPID" ]; then
  exec python3 scripts/mac_lease.py run --measure \
    --device "$UDID" \
    --derived-data "$DD" \
    --label ios-perf-turns \
    -- "$SCRIPT_PATH" "$LIBRARY" "$UDID"
fi

RUNS=3
FORWARD=14
BACK=7
PAGE="8 / 24"
# A turn slides for about 0.4 s. Far fewer frames than that per turn would
# mean that the turns were not watched, and "no hitch" would mean nothing.
FRAMES_PER_TURN=10

# The check says 2 for another tree. So does uv when it cannot run it: that
# shows in --help first.
uv run scripts/ios-perf-fixture.py --help > /dev/null
check=0
uv run scripts/ios-perf-fixture.py --check "$LIBRARY" || check=$?
case "$check" in
  0) ;;
  2) quit 2 "not the perf fixture: $LIBRARY" ;;
  *) quit 1 "the library could not be checked" ;;
esac

PORT="${BOOKQ_PERF_PORT:-8080}"
SERVER_URL="http://127.0.0.1:$PORT"
if curl -s -o /dev/null --max-time 2 "$SERVER_URL/"; then
  quit 1 "port $PORT is taken: another server would be measured (BOOKQ_PERF_PORT)"
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bookq-perf.XXXXXX")"

# --- build ---------------------------------------------------------------
# Optimised as shipped. DEBUG only brings back what the UI tests sign in and
# start over with (-testToken, -uitestReset); that is why these products keep
# to a DerivedData of their own, away from any real Release build.
XCODE=(-project ios/Bookq.xcodeproj -scheme Bookq -configuration Release
       -destination "platform=iOS Simulator,id=$UDID" -derivedDataPath "$DD")
echo "== build (Release)"
xcodebuild build-for-testing -quiet "${XCODE[@]}" \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG ENABLE_TESTABILITY=YES
cargo build --manifest-path rust/Cargo.toml -p viewer-rs
VIEWER="${CARGO_TARGET_DIR:-rust/target}/debug/viewer-rs"

# --- a quiet Mac ---------------------------------------------------------
# The simulator shares the CPU: on a busy Mac every number is the load's. Its
# own start is part of that, so it is up before the wait.
xcrun simctl bootstatus "$UDID" -b > /dev/null
CORES="$(sysctl -n hw.ncpu)"
load() { sysctl -n vm.loadavg | awk '{ print $2 }'; }
quiet() { awk -v load="$(load)" -v cores="$CORES" 'BEGIN { exit !(load <= cores) }'; }
DEADLINE=$((SECONDS + 300))
until quiet; do
  if [ "$SECONDS" -ge "$DEADLINE" ]; then
    quit 3 "load average $(load) on $CORES cores after 5 minutes: not measured"
  fi
  sleep 5
done
echo "== load average $(load) on $CORES cores"

# --- server --------------------------------------------------------------
mkdir "$WORK_DIR/state"
BOOKQ_TEST_MODE=true BOOKQ_STATE_DIR="$WORK_DIR/state" LIBRARY_DIR="$LIBRARY" \
  BOOKQ_WEB_DIR="$PWD/web" BOOKQ_BIND="127.0.0.1:$PORT" \
  "$VIEWER" > "$WORK_DIR/server.log" 2>&1 &
SERVER_PID=$!
healthy=""
for _ in $(seq 1 60); do
  kill -0 "$SERVER_PID" 2>/dev/null || break
  if curl -sf -o /dev/null "$SERVER_URL/api/v1/health"; then
    healthy=1
    break
  fi
  sleep 1
done
if [ -z "$healthy" ]; then
  cat "$WORK_DIR/server.log" >&2
  quit 1 "server did not become healthy"
fi

# --- measure -------------------------------------------------------------
echo "== $RUNS runs on $UDID"
status=0
TEST_RUNNER_BOOKQ_UI_TEST_SERVER_URL="$SERVER_URL" \
TEST_RUNNER_BOOKQ_PERF_TURN_RUNS="$RUNS" \
TEST_RUNNER_BOOKQ_PERF_WORK="長編/第1巻" \
TEST_RUNNER_BOOKQ_PERF_FORWARD="$FORWARD" TEST_RUNNER_BOOKQ_PERF_BACK="$BACK" \
  xcodebuild test-without-building "${XCODE[@]}" -parallel-testing-enabled NO \
    -only-testing:BookqUITests/PerfUITests/testFrameDropsWhileTurning \
    > "$WORK_DIR/test.log" 2>&1 || status=$?
if [ "$status" -ne 0 ]; then
  tail -40 "$WORK_DIR/test.log" >&2
  quit 1 "FAIL: the measurement itself failed (xcodebuild $status)"
fi

# --- judge ---------------------------------------------------------------
# PERF_TURNS n=21 drop=0 turning=0 turnFrames=520 page=8 / 24
{ grep '^PERF_TURNS ' "$WORK_DIR/test.log" || true; } | awk \
  -v runs="$RUNS" -v turns="$((FORWARD + BACK))" -v page="$PAGE" \
  -v frames="$(((FORWARD + BACK) * FRAMES_PER_TURN))" '
  {
    line = $0
    got = line; sub(/.* page=/, "", got)
    split("", f)
    for (i = 2; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
    ok = f["n"] + f["drop"] == turns && f["turning"] == "0" \
      && f["turnFrames"] + 0 >= frames && got == page
    print (ok ? "pass  " : "FAIL  ") line
    if (ok) passed++
  }
  END {
    if (NR != runs) print "FAIL: " NR " of " runs " runs were measured"
    exit !(NR == runs && passed == runs)
  }'
