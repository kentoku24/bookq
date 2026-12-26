#!/usr/bin/env bash
# ios-perf-turns.sh — measure main-thread hitches while turning pages
# (issue #766, C10).
#
# Usage: scripts/ios-perf-turns.sh <library-directory> <simulator-udid>
#
# Runs the deterministic fixture check, builds the Release-simulator app
# with DEBUG's test hooks (so UI tests can sign in) under a measurement-
# only bundle identifier and container, waits for the Mac's 1-minute load
# average to drop to the core count (at most 5 minutes), starts its own
# TEST_MODE viewer-rs, and runs three fresh measurements of 21 taps on
# 長編/第1巻 through PerfUITests.
#
# Exit codes:
#   0  all three runs met C10
#   1  measurement failed / no measurement line
#   2  library check failed (scripts/ios-perf-fixture.py --check)
#   3  load average did not fall to the core count within 5 minutes
set -u
set -o pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "$#" -ne 2 ]; then
  echo "usage: $0 <library-directory> <simulator-udid>" >&2
  exit 2
fi
LIBRARY="$1"
UDID="$2"
PORT="${BOOKQ_PERF_PORT:-8080}"
# The measurement launches with `-uitestReset`, which deliberately wipes
# the app's reading positions and Documents. Never run that build over the
# normal Bookq bundle identifier: the suffix below is expanded only by the
# app target (`BOOKQ_BUNDLE_ID_SUFFIX` in project.pbxproj), not by the two
# xctest bundles, and gives the measurement its own simulator container.
PERF_BUNDLE_ID_SUFFIX=".perf"
PERF_BUNDLE_ID="dev.bookq.reader${PERF_BUNDLE_ID_SUFFIX}"

# 1. The library must be the pinned deterministic fixture.
if ! (cd "$ROOT" && uv run scripts/ios-perf-fixture.py --check "$LIBRARY"); then
  echo "ERROR: library is not the pinned fixture: $LIBRARY" >&2
  exit 2
fi

# 4. Only the supplied simulator (never create or erase one).
if ! xcrun simctl list devices -j | python3 -c '
import json, sys
udid = sys.argv[1]
d = json.load(sys.stdin)
found = any(x.get("udid") == udid for ds in d.get("devices", {}).values() for x in ds)
sys.exit(0 if found else 1)
' "$UDID"; then
  echo "ERROR: no simulator with UDID $UDID" >&2
  exit 1
fi

DD="${DERIVED_DATA_PATH:-$ROOT/ios/build/ios-perf-turns}"
mkdir -p "$DD"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/bookq-perf-turns.XXXXXX")"
SERVER_PID=""
STATE=""
BOOTED_US=0
SERVER_LOG="$TMP/viewer-rs.log"
BUILD_LOG="$TMP/build.log"
RUN_LOG="$TMP/tests.log"
RUN_XCTESTRUN=""

cleanup() {
  if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  if [ "$BOOTED_US" = 1 ]; then
    xcrun simctl shutdown "$UDID" 2>/dev/null || true
  fi
  if [ -n "$RUN_XCTESTRUN" ]; then rm -f "$RUN_XCTESTRUN"; fi
  rm -rf "$TMP"
  if [ -n "$STATE" ]; then rm -rf "$STATE"; fi
}
trap cleanup EXIT

# Boot the supplied simulator before building so its startup load is
# part of the load-average wait below, not the measurement window.
# Never create or erase it.
SIM_STATE="$(xcrun simctl list devices -j | python3 -c '
import json, sys
udid = sys.argv[1]
d = json.load(sys.stdin)
for ds in d.get("devices", {}).values():
    for x in ds:
        if x.get("udid") == udid:
            print(x.get("state", ""))
            sys.exit(0)
' "$UDID")"
if [ "$SIM_STATE" = "Shutdown" ]; then
  xcrun simctl boot "$UDID" 2>/dev/null || true
  BOOTED_US=1
fi
xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1 || true

# 2. Build app and server before judging host load.
echo "== build app (Release + DEBUG test hooks)"
if ! xcodebuild build-for-testing \
    -project "$ROOT/ios/Bookq.xcodeproj" -scheme Bookq \
    -configuration Release \
    -destination "platform=iOS Simulator,id=$UDID" \
    -derivedDataPath "$DD" \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG ENABLE_TESTABILITY=YES \
    BOOKQ_BUNDLE_ID_SUFFIX="$PERF_BUNDLE_ID_SUFFIX" \
    > "$BUILD_LOG" 2>&1; then
  tail -80 "$BUILD_LOG" >&2
  echo "ERROR: app build failed" >&2
  exit 1
fi

# Refuse to run unless the built product really is the isolated perf
# variant. xcodebuild build-setting overrides are easy to lose in a project
# edit; continuing then would install over dev.bookq.reader and wipe the
# simulator's real reading positions/downloads at test launch.
APP="$DD/Build/Products/Release-iphonesimulator/Bookq.app"
ACTUAL_BUNDLE_ID=""
if [ -f "$APP/Info.plist" ]; then
  ACTUAL_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
    "$APP/Info.plist" 2>/dev/null || true)"
fi
if [ "$ACTUAL_BUNDLE_ID" != "$PERF_BUNDLE_ID" ]; then
  echo "ERROR: perf app bundle identifier is ${ACTUAL_BUNDLE_ID:-<unreadable>}, expected $PERF_BUNDLE_ID" >&2
  echo "refusing to run the resetting measurement build" >&2
  exit 1
fi

echo "== build viewer-rs"
CARGO_TARGET="${CARGO_TARGET_DIR:-$ROOT/rust/target}"
if ! cargo build --manifest-path "$ROOT/rust/Cargo.toml" -p viewer-rs > "$TMP/cargo.log" 2>&1; then
  tail -80 "$TMP/cargo.log" >&2
  echo "ERROR: viewer-rs build failed" >&2
  exit 1
fi
VIEWER_RS="$CARGO_TARGET/debug/viewer-rs"
if [ ! -x "$VIEWER_RS" ]; then
  echo "ERROR: viewer-rs binary missing: $VIEWER_RS" >&2
  exit 1
fi

echo "== wait for host load average <= core count (up to 5 min)"
CORES="$(sysctl -n hw.ncpu)"
DEADLINE=$(( $(date +%s) + 300 ))
while :; do
  LOAD="$(sysctl -n vm.loadavg | awk '{print $2}')"
  if awk -v l="$LOAD" -v c="$CORES" 'BEGIN { exit !(l <= c) }'; then
    echo "load $LOAD <= $CORES cores"
    break
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    echo "ERROR: load $LOAD stayed above $CORES cores for 5 minutes" >&2
    exit 3
  fi
  sleep 5
done

# 3. Start our own TEST_MODE viewer-rs (never touch another server).
if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t >/dev/null 2>&1; then
  echo "ERROR: port $PORT is already in use; refusing to stop another server" >&2
  exit 1
fi
STATE="$(mktemp -d "${TMPDIR:-/tmp}/bookq-perf-state.XXXXXX")"
BOOKQ_TEST_MODE=true BOOKQ_STATE_DIR="$STATE" LIBRARY_DIR="$LIBRARY" \
  BOOKQ_WEB_DIR="$ROOT/web" BOOKQ_BIND="127.0.0.1:$PORT" \
  "$VIEWER_RS" > "$SERVER_LOG" 2>&1 &
SERVER_PID=$!
HEALTH="http://127.0.0.1:$PORT/api/v1/health"
STARTED=0
for _ in $(seq 1 60); do
  if curl -sf "$HEALTH" >/dev/null; then
    STARTED=1
    break
  fi
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    break
  fi
  sleep 1
done
if [ "$STARTED" != 1 ]; then
  cat "$SERVER_LOG" >&2
  echo "ERROR: viewer-rs did not become healthy" >&2
  exit 1
fi

# Point the UI test runner at our server and enable the measurement test.
XCTESTRUN="$(ls -t "$DD"/Build/Products/*.xctestrun 2>/dev/null | head -1)"
if [ -z "$XCTESTRUN" ]; then
  echo "ERROR: no .xctestrun under $DD/Build/Products" >&2
  exit 1
fi
# __TESTROOT__ resolves relative to the xctestrun's own directory, so the
# patched copy stays beside the built products.
RUN_XCTESTRUN="$(dirname "$XCTESTRUN")/Bookq-perf-turns-$$.xctestrun"
cp "$XCTESTRUN" "$RUN_XCTESTRUN"
PB=/usr/libexec/PlistBuddy
PATCHED=0
for cfg in 0 1 2 3; do
  $PB -c "Print :TestConfigurations:$cfg" "$RUN_XCTESTRUN" >/dev/null 2>&1 || break
  for t in 0 1 2 3 4; do
    bn=$($PB -c "Print :TestConfigurations:$cfg:TestTargets:$t:BlueprintName" "$RUN_XCTESTRUN" 2>/dev/null) || break
    [ "$bn" = "BookqUITests" ] || continue
    envp=":TestConfigurations:$cfg:TestTargets:$t:EnvironmentVariables"
    $PB -c "Add $envp dict" "$RUN_XCTESTRUN" 2>/dev/null || true
    for kv in "BOOKQ_UI_TEST_SERVER_URL http://127.0.0.1:$PORT" \
      "BOOKQ_PERF_TURN_HITCHES 1" "BOOKQ_PERF_APP_BUNDLE_ID $PERF_BUNDLE_ID"; do
      key="${kv%% *}"
      val="${kv#* }"
      $PB -c "Add $envp:$key string $val" "$RUN_XCTESTRUN" 2>/dev/null \
        || $PB -c "Set $envp:$key $val" "$RUN_XCTESTRUN" 2>/dev/null || true
    done
    PATCHED=1
  done
done
if [ "$PATCHED" != 1 ]; then
  echo "ERROR: could not inject the UI test environment into $XCTESTRUN" >&2
  exit 1
fi

echo "== run 3 measurements on 長編/第1巻"
xcodebuild test-without-building \
  -xctestrun "$RUN_XCTESTRUN" \
  -destination "platform=iOS Simulator,id=$UDID" \
  -parallel-testing-enabled NO \
  -only-testing:BookqUITests/PerfUITests/testTurnHitchesAreMeasured \
  > "$RUN_LOG" 2>&1
TEST_RC=$?

# 6. Every run must hit all four conditions; missing lines fail.
python3 - "$RUN_LOG" "$TEST_RC" <<'PY'
import sys

log_path, test_rc = sys.argv[1], int(sys.argv[2])
try:
    text = open(log_path, encoding="utf-8", errors="replace").read()
except OSError:
    print("ERROR: no test log", file=sys.stderr)
    sys.exit(1)

runs = {}
for line in text.splitlines():
    i = line.find("PERF_TURNS ")
    if i < 0:
        continue
    payload = line[i + len("PERF_TURNS "):].strip()
    parts = payload.split("|", 2)
    if len(parts) != 3:
        continue
    try:
        run = int(parts[0])
    except ValueError:
        continue
    runs[run] = (parts[1].strip(), parts[2].strip())

def parse(summary):
    groups = {}
    for group in summary.split(";"):
        if ":" not in group:
            continue
        name, body = group.split(":", 1)
        fields = {}
        for f in body.split(","):
            if "=" in f:
                k, v = f.split("=", 1)
                fields[k] = v
        groups[name] = fields
    return groups

ok = test_rc == 0
if not ok:
    print(f"xcodebuild test failed (exit {test_rc})", file=sys.stderr)
for run in (1, 2, 3):
    if run not in runs:
        print(f"run {run}: NO MEASUREMENT LINE", file=sys.stderr)
        ok = False
        continue
    counter, summary = runs[run]
    g = parse(summary)
    turn = g.get("turn", {})
    hitch = g.get("hitch", {})
    try:
        counted = int(turn.get("n", "")) + int(turn.get("drop", ""))
    except ValueError:
        counted = None
    try:
        turning = int(hitch.get("turning", ""))
    except ValueError:
        turning = None
    try:
        turn_frames = int(hitch.get("turnFrames", ""))
    except ValueError:
        turn_frames = None
    conds = [
        ("turn n+drop == 21", counted == 21, str(counted)),
        ("counter == 8 / 24", counter == "8 / 24", repr(counter)),
        ("turning == 0", turning == 0, str(turning)),
        ("turnFrames >= 210", turn_frames is not None and turn_frames >= 210, str(turn_frames)),
    ]
    run_ok = all(cond for _, cond, _ in conds)
    print(f"run {run}: {'PASS' if run_ok else 'FAIL'}")
    for name, cond, value in conds:
        print(f"  {'ok' if cond else 'NG'} {name} (got {value})")
    if not run_ok:
        ok = False

if not ok:
    # Show why the test failed when no lines explain it.
    if any(run not in runs for run in (1, 2, 3)):
        tail = [l for l in text.splitlines() if "error:" in l or "failed" in l.lower()][-20:]
        if tail:
            print("\n".join(tail), file=sys.stderr)
    sys.exit(1)
print("all 3 measurements met C10")
PY
RC=$?
if [ "$RC" -eq 0 ]; then
  exit 0
fi
exit 1
