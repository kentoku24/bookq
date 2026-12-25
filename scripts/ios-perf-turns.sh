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
#       1 a run failed, or there was nothing to judge
#       2 the library is not the fixture
#       3 the Mac stayed too busy to measure
#
# The simulator is used as it is: never created, erased or shut down. The
# server is the script's own; it needs the port to be free.
# Env: BOOKQ_PERF_PORT (8080), DERIVED_DATA_PATH, CARGO_TARGET_DIR.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <library> <simulator UDID>" >&2
  exit 1
fi
# cargo and xcodebuild start elsewhere; resolve the path before the cd.
if ! LIBRARY="$(cd "$1" 2>/dev/null && pwd)"; then
  echo "no such library: $1" >&2
  exit 2
fi
UDID="$2"
cd "$(dirname "$0")/.."

RUNS=3
FORWARD=14
BACK=7
PAGE="8 / 24"
# A turn slides for about 0.4 s. Far fewer frames than that per turn would
# mean that the turns were not watched, and "no hitch" would mean nothing.
FRAMES_PER_TURN=10

uv run scripts/ios-perf-fixture.py --check "$LIBRARY" || exit 2

PORT="${BOOKQ_PERF_PORT:-8080}"
SERVER_URL="http://127.0.0.1:$PORT"
if curl -s -o /dev/null --max-time 2 "$SERVER_URL/"; then
  echo "port $PORT is taken: another server would be measured (BOOKQ_PERF_PORT)" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bookq-perf.XXXXXX")"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# --- build ---------------------------------------------------------------
# Optimised as shipped. DEBUG only brings back what the UI tests sign in and
# start over with (-testToken, -uitestReset); that is why these products keep
# to a DerivedData of their own, away from any real Release build.
TAG="$(pwd | shasum -a 256 | cut -c1-8)"
DD="${DERIVED_DATA_PATH:-$HOME/Library/Developer/Xcode/DerivedData/Bookq-perf-$TAG}"
XCODE=(-project ios/Bookq.xcodeproj -scheme Bookq -configuration Release
       -destination "platform=iOS Simulator,id=$UDID" -derivedDataPath "$DD")
echo "== build (Release)"
xcodebuild build-for-testing -quiet "${XCODE[@]}" \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG ENABLE_TESTABILITY=YES
cargo build --manifest-path rust/Cargo.toml -p viewer-rs
VIEWER="${CARGO_TARGET_DIR:-rust/target}/debug/viewer-rs"

# --- a quiet Mac ---------------------------------------------------------
# The simulator shares the CPU: on a busy Mac every number is the load's.
CORES="$(sysctl -n hw.ncpu)"
load() { sysctl -n vm.loadavg | awk '{ print $2 }'; }
quiet() { awk -v load="$(load)" -v cores="$CORES" 'BEGIN { exit !(load <= cores) }'; }
DEADLINE=$((SECONDS + 300))
until quiet; do
  if [ "$SECONDS" -ge "$DEADLINE" ]; then
    echo "load average $(load) on $CORES cores after 5 minutes: not measured" >&2
    exit 3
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
  echo "server did not become healthy" >&2
  cat "$WORK_DIR/server.log" >&2
  exit 1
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
  echo "FAIL: the measurement itself failed (xcodebuild $status)" >&2
  exit 1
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
