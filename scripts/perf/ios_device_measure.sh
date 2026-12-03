#!/bin/bash
set -euo pipefail

# Physical-device manual smoke harness for the tile-UX perf monitor.
# This is intentionally explicit rather than silently skipped: pairing,
# unlock, trust, and provisioning failures all surface as non-zero exits.

usage() {
  cat <<'USAGE'
Usage: scripts/perf/ios_device_measure.sh --server-url http://<mac-lan-ip>:8081 [options]

Options:
  --server-url URL      TEST_MODE server reachable from the iPhone over LAN (required)
  --udid UDID           paired device UDID (default: first available physical device)
  --output DIR          output root (default: ios/build/ios-device-perf)
  --flush-after SEC     in-app auto flush delay (default: 20)
  --skip-deploy         reuse the currently installed dev app

The script deploys the Release dev app, launches it with perf recording and
HUD enabled, waits for the opt-in delayed flush, copies
Library/Application Support/perf with devicectl, and renders a report.
USAGE
}

SERVER_URL=""
UDID=""
OUT="ios/build/ios-device-perf"
FLUSH_AFTER="20"
SKIP_DEPLOY=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --server-url) SERVER_URL="${2:?}"; shift 2 ;;
    --udid) UDID="${2:?}"; shift 2 ;;
    --output) OUT="${2:?}"; shift 2 ;;
    --flush-after) FLUSH_AFTER="${2:?}"; shift 2 ;;
    --skip-deploy) SKIP_DEPLOY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$SERVER_URL" ] || { echo "--server-url is required" >&2; exit 2; }
case "$SERVER_URL" in
  http://127.*|http://localhost*|https://127.*|https://localhost*)
    echo "server-url must be the Mac LAN address reachable from the iPhone, not localhost" >&2
    exit 2 ;;
esac

if [ -z "$UDID" ]; then
  UDID="$(xcrun devicectl list devices --json-output /tmp/bookq-devices.json >/dev/null 2>&1 && \
    python3 - <<'PY'
import json
try:
    data=json.load(open('/tmp/bookq-devices.json'))
except Exception:
    raise SystemExit(1)
for d in data.get('result',{}).get('devices',[]):
    hw=d.get('hardwareProperties',{})
    if hw.get('platform') == 'iOS' and d.get('connectionProperties',{}).get('transportType') != 'localNetwork':
        ident=d.get('identifier')
        if ident:
            print(ident); break
PY
)"
  [ -n "$UDID" ] || { echo "no paired physical iOS device found; pair/trust the device first" >&2; exit 1; }
fi

if [ "$SKIP_DEPLOY" -eq 0 ]; then
  ./scripts/ios-device-deploy.sh --release --no-launch --udid "$UDID"
fi

TOKEN="$(python3 - <<'PY'
import base64
b=lambda x: base64.b64encode(x.encode()).decode().replace('+','-').replace('/','_').rstrip('=')
print(b('{"alg":"none","typ":"JWT"}')+'.'+b('{"sub":"ui-test@bookq.local","name":"UI Test","exp":4102444800}')+'.sig')
PY
)"
SESSION="physical-smoke-$(date +%Y%m%d-%H%M%S)"
ENVJSON="$(python3 - "$TOKEN" "$SERVER_URL" "$FLUSH_AFTER" <<'PY'
import json,sys
print(json.dumps({
  'BOOKQ_TEST_TOKEN': sys.argv[1],
  'BOOKQ_SERVER_URL': sys.argv[2],
  'BOOKQ_UI_TEST_RESET': '1',
  'BOOKQ_PERF_FLUSH_AFTER': sys.argv[3],
}))
PY
)"

echo "== launch physical perf smoke: $SESSION"
if ! xcrun devicectl device process launch --device "$UDID" --terminate-existing \
  -e "$ENVJSON" dev.bookq.reader.dev -- \
  -perfSession "$SESSION" -perfHUD -perfFixture ios-perf-v1 -perfRedactPaths; then
  echo "physical launch failed. Unlock/trust the device and keep it awake, then retry." >&2
  exit 1
fi

sleep $((FLUSH_AFTER + 4))
rm -rf "$OUT"
mkdir -p "$OUT/perf-sessions"

echo "== copy perf container"
if ! xcrun devicectl device copy from --device "$UDID" \
  --domain-type appDataContainer --domain-identifier dev.bookq.reader.dev \
  --source 'Library/Application Support/perf' \
  --destination "$OUT/perf-sessions"; then
  echo "perf container copy failed; verify the app stayed running long enough to flush" >&2
  exit 1
fi

python3 scripts/perf/ios_report.py \
  --app-container "$OUT/perf-sessions" \
  --output "$OUT/report/index.html" \
  --json-output "$OUT/report/summary.json" \
  --markdown-output "$OUT/report/report.md" \
  --no-baseline

echo "physical perf report: $OUT/report/index.html"
echo "physical perf summary: $OUT/report/summary.json"
