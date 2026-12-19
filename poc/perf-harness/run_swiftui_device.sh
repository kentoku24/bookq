#!/usr/bin/env bash
# DEPRECATED single-arm bring-up helper — NOT an authoritative measurement path.
# Use run_matrix_device.py for anything you intend to compare or report: it
# interleaves all four arms, controls ordering/cooling, and feeds the strict
# summarizer. This script remains only for quick single-arm debugging loops.
#
# Usage:
#   ./poc/perf-harness/run_swiftui_device.sh <mac-http-backend-url> <udid> <out-dir> [runs] [cold|warm|hot]
#
# The script intentionally uses only synthetic fixture URLs. It builds Release
# and injects -buildConfiguration so artifacts pass strict validation, but the
# measurement protocol here (no arm interleaving, no ordering control) is not
# the pre-registered one. `warm` means
# reinstall → seeding run → kill → measured second launch; `cold` means
# reinstall → measured first launch.
set -euo pipefail

if [ $# -lt 3 ]; then
  echo "Usage: $0 <mac-http-backend-url> <udid> <out-dir> [runs] [cold|warm|hot]" >&2
  exit 2
fi
SERVER_URL="${1%/}"
UDID="$2"
OUT_DIR="$3"
RUNS="${4:-1}"
CACHE_STATE="${5:-warm}"
case "$CACHE_STATE" in cold|warm|hot) ;; *) echo "cache state must be cold, warm, or hot" >&2; exit 2 ;; esac
mkdir -p "$OUT_DIR" "$OUT_DIR/devicectl"

# The fixture server is normally published only on the Mac's loopback by the
# dev container. A physical iPhone cannot use that address, and ts.net names do
# not resolve unless the phone itself is on Tailscale. Instead the runner starts
# a temporary raw-TCP reverse forwarder on the Mac's LAN interface. ATS permits
# this RFC1918 HTTP endpoint because both apps carry NSAllowsLocalNetworking;
# this path is synthetic-fixture-only and never used for a real library.
LAN_IP="${PERF_LAN_IP:-$(ipconfig getifaddr en0 2>/dev/null || true)}"
if [ -z "$LAN_IP" ]; then
  echo "could not determine Mac LAN IPv4 on en0; set PERF_LAN_IP manually" >&2
  exit 1
fi
PORT="${PERF_COLLECTOR_PORT:-8765}"
PROXY_PORT="${PERF_PROXY_PORT:-8096}"
DEVICE_SERVER_URL="http://$LAN_IP:$PROXY_PORT"
UPLOAD_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
UPLOAD_URL="http://$LAN_IP:$PORT/upload/$UPLOAD_TOKEN"

if ! command -v python3 >/dev/null || ! command -v xcrun >/dev/null; then
  echo "python3 and xcrun are required" >&2; exit 1
fi
case "$SERVER_URL" in
  http://*) ;;
  *) echo "server-url must be a plain http URL reachable from the Mac (the raw forwarder does not terminate TLS)" >&2; exit 2 ;;
esac
python3 poc/perf-harness/prepare_perf_server.py "$SERVER_URL"

# Never let a stale collector/forwarder impersonate this run endpoint: the
# health probe would still pass while artifacts were written to the wrong
# directory. Fail loudly instead of silently mixing matrices.
python3 - "$PORT" "$PROXY_PORT" <<'PYEOF'
import socket, sys
for port in (int(sys.argv[1]), int(sys.argv[2])):
    probe = socket.socket()
    probe.settimeout(0.3)
    try:
        if probe.connect_ex(("127.0.0.1", port)) == 0:
            raise SystemExit(f"port {port} is already in use; kill the stale perf collector/forwarder first")
    finally:
        probe.close()
PYEOF

COLLECTOR_LOG="$OUT_DIR/collector.log"
FORWARDER_LOG="$OUT_DIR/tcp-forward.log"
python3 poc/perf-harness/collector_server.py --out "$OUT_DIR" --host "$LAN_IP" --port "$PORT" --token "$UPLOAD_TOKEN" >"$COLLECTOR_LOG" 2>&1 &
COLLECTOR_PID=$!
python3 poc/perf-harness/tcp_forward.py --listen-port "$PROXY_PORT" --target-url "$SERVER_URL" >"$FORWARDER_LOG" 2>&1 &
FORWARDER_PID=$!
cleanup() {
  terminate_last_app
  kill "$COLLECTOR_PID" "$FORWARDER_PID" 2>/dev/null || true
}
trap cleanup EXIT
sleep 0.5
kill -0 "$COLLECTOR_PID" 2>/dev/null || { echo "collector failed to start; see $COLLECTOR_LOG" >&2; cat "$COLLECTOR_LOG" >&2; exit 1; }
kill -0 "$FORWARDER_PID" 2>/dev/null || { echo "tcp forwarder failed to start; see $FORWARDER_LOG" >&2; cat "$FORWARDER_LOG" >&2; exit 1; }
python3 - "$LAN_IP" "$PORT" "$DEVICE_SERVER_URL" <<'PY'
import sys, urllib.request
lan, port, server = sys.argv[1:]
with urllib.request.urlopen(f"http://{lan}:{port}/health", timeout=3) as r:
    assert r.status == 200
with urllib.request.urlopen(f"{server}/api/v1/version", timeout=3) as r:
    assert r.status == 200
print(f"device endpoints ready: server={server} upload=http://{lan}:{port}/upload/<run-token>")
PY

PERF_TEST_TOKEN="e30.eyJzdWIiOiJwZXJmQGV4YW1wbGUuY29tIiwibmFtZSI6IlBlcmYiLCJleHAiOjk5OTk5OTk5OTl9.sig"
BUNDLE_ID=dev.bookq.reader.perf
APP_PATH_FILE="$OUT_DIR/swiftui-app-path.txt"
if [ "${SKIP_DEPLOY:-0}" != "1" ]; then
  echo "== build/install SwiftUI control app once (physical device)"
  : "${BOOKQ_DERIVED_DATA:?set BOOKQ_DERIVED_DATA to a machine-local writable directory (no committed default)}"
  BOOKQ_DERIVED_DATA="$BOOKQ_DERIVED_DATA" \
  BOOKQ_APP_PATH_FILE="$APP_PATH_FILE" \
  BOOKQ_PERF_COMPILE=1 \
  BOOKQ_PERF_INFOPLIST=1 \
    ./scripts/ios-device-deploy.sh --dev --release --no-launch --udid "$UDID"
fi
[ -s "$APP_PATH_FILE" ] || { echo "missing $APP_PATH_FILE; run without SKIP_DEPLOY first" >&2; exit 1; }
APP_PATH="$(cat "$APP_PATH_FILE")"
[ -d "$APP_PATH" ] || { echo "missing built SwiftUI app: $APP_PATH" >&2; exit 1; }
python3 - "$APP_PATH" "$BUNDLE_ID" <<'PYCHECK'
import plistlib, sys
app, expected = sys.argv[1:]
with open(f"{app}/Info.plist", "rb") as fh:
    actual = plistlib.load(fh).get("CFBundleIdentifier")
if actual != expected:
    raise SystemExit(f"bundle identifier mismatch: expected {expected}, got {actual}; refusing to replace the wrong app container")
PYCHECK

duration_for() {
  case "$1" in
    reader-open) echo 10 ;;
    reader-tap) [ "$CACHE_STATE" = hot ] && echo 24 || echo 15 ;;
    reader-swipe) [ "$CACHE_STATE" = hot ] && echo 25 || echo 17 ;;
    memory-soak) echo 45 ;;
    browse-scroll) [ "$CACHE_STATE" = hot ] && echo 40 || echo 32 ;;
    *) echo 14 ;;
  esac
}

default_scenarios() {
  case "$CACHE_STATE" in
    cold) echo "reader-open reader-tap reader-swipe browse-scroll memory-soak" ;;
    warm) echo "reader-tap reader-swipe browse-scroll memory-soak" ;;
    hot) echo "reader-tap reader-swipe browse-scroll" ;;
  esac
}

reader_path_for() {
  case "$1" in
    reader-open) echo "format_work" ;;
    *) echo "reader_stress/series/ch-01" ;;
  esac
}

launch_pid_from_json() {
  python3 - "$1" <<'PYEOF'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit(0)
found = []
def walk(x):
    if isinstance(x, dict):
        for k, v in x.items():
            lk = str(k).lower()
            if lk in {"pid", "processid", "processidentifier"}:
                if isinstance(v, int) or (isinstance(v, str) and v.isdigit()):
                    found.append(int(v))
            else:
                walk(v)
    elif isinstance(x, list):
        for v in x:
            walk(v)
walk(data)
print(found[-1] if found else "")
PYEOF
}

LAST_PID=""
LAST_LAUNCH_JSON=""

terminate_last_app() {
  if [ -n "$LAST_PID" ]; then
    xcrun devicectl device process terminate --device "$UDID" --pid "$LAST_PID" --kill >/dev/null 2>&1 || true
    LAST_PID=""
  fi
}

launch_run() {
  local pipeline="$1" scenario="$2" run="$3" measured="$4"
  local duration
  duration="$(duration_for "$scenario")"
  echo "== launch swiftui-$pipeline scenario=$scenario run=$run measured=$measured"
  LAST_LAUNCH_JSON="$OUT_DIR/devicectl/launch-$pipeline-$scenario-$run.json"
  launch_status=0
  xcrun devicectl device process launch \
    --device "$UDID" \
    --terminate-existing \
    --json-output "$LAST_LAUNCH_JSON" \
    "$BUNDLE_ID" -- \
    -perfHarness \
    -buildConfiguration Release \
    -perfPipeline "$pipeline" \
    -perfScenario "$scenario" \
    -perfRun "$run" \
    -perfCacheState "$CACHE_STATE" \
    -perfDuration "$duration" \
    -perfUploadURL "$UPLOAD_URL" \
    -perfReaderPath "$(reader_path_for "$scenario")" \
    -testToken "$PERF_TEST_TOKEN" \
    -serverURL "$DEVICE_SERVER_URL" >/dev/null || launch_status=$?
  redact_status=0
  python3 - "$LAST_LAUNCH_JSON" "$UPLOAD_TOKEN" <<'PYREDACT' || redact_status=$?
import pathlib, sys
path = pathlib.Path(sys.argv[1])
token = sys.argv[2]
path.write_text(path.read_text().replace(token, "<run-token>"))
PYREDACT
  if [ "$launch_status" != 0 ]; then
    echo "devicectl launch failed (status $launch_status); launch JSON token redaction was still attempted" >&2
    exit "$launch_status"
  fi
  if [ "$redact_status" != 0 ]; then
    echo "failed to redact launch JSON token: $LAST_LAUNCH_JSON" >&2
    exit 1
  fi
  LAST_PID="$(launch_pid_from_json "$LAST_LAUNCH_JSON")"
  # Finish + upload + network jitter. The next launch terminates the prior
  # process explicitly; the final one is cleaned up before summarization.
  sleep $((duration + 7))
}

reinstall_fresh() {
  echo "== fresh container: reinstall $BUNDLE_ID"
  xcrun devicectl device uninstall app --device "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun devicectl device install app --device "$UDID" "$APP_PATH" >/dev/null
}

for run in $(seq 1 "$RUNS"); do
  # Interleave arms inside each run so thermal drift is shared rather than
  # assigned wholesale to one pipeline.
  for scenario in ${SCENARIOS:-$(default_scenarios)}; do
    for pipeline in ${PIPELINES:-stock optimized}; do
      echo "\n== matrix swiftui-$pipeline / $scenario / run $run / $CACHE_STATE"
      reinstall_fresh
      if [ "$CACHE_STATE" = warm ]; then
        # Seed the second-launch disk/defaults state. run=-1 artifacts are
        # ignored by summarize.py; the measured run starts after process death.
        launch_run "$pipeline" "$scenario" -1 seed
      fi
      launch_run "$pipeline" "$scenario" "$run" measured
      cooldown="${COOLDOWN_SEC:-3}"
      [ "$cooldown" = 0 ] || { echo "== cooldown ${cooldown}s"; sleep "$cooldown"; }
    done
  done
done

terminate_last_app
python3 poc/perf-harness/summarize.py "$OUT_DIR"
echo "✅ SwiftUI perf matrix complete: $OUT_DIR/summary.md"
