#!/bin/bash
set -euo pipefail

# Physical-device manual smoke harness for the tile-UX perf monitor.
# This is intentionally explicit rather than silently skipped: pairing,
# unlock, trust, and provisioning failures all surface as non-zero exits.

usage() {
  cat <<'USAGE'
Usage: scripts/perf/ios_device_measure.sh --server-url http://<mac-hostname>.local:8081 [options]

Options:
  --server-url URL      TEST_MODE server reachable from the iPhone over LAN (required)
                        Use a trusted HTTPS URL, or plain HTTP only with a
                        Bonjour/unqualified LAN hostname such as <mac>.local.
  --udid UDID           paired device UDID (default: first available physical device)
  --output DIR          output root (default: ios/build/ios-device-perf);
                        each run writes an isolated DIR/<session>/ directory
  --flush-after SEC     in-app auto flush delay (default: 20)
  --skip-deploy         reuse the currently installed dev app

The script deploys the Release dev app, launches it with perf recording and
HUD enabled, waits for the opt-in delayed flush, copies only this run's
Library/Application Support/perf/<session> with devicectl, and renders a report.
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
python3 - "$SERVER_URL" <<'PY'
import ipaddress
import sys
import urllib.parse

url = sys.argv[1]
try:
    parsed = urllib.parse.urlparse(url)
except Exception:
    raise SystemExit("server-url is not a valid URL")
host = (parsed.hostname or "").strip("[]").lower()
if parsed.scheme not in ("http", "https") or not host:
    raise SystemExit("server-url must be an http(s) URL with a host")
if host == "localhost" or host.endswith(".localhost") or host == "::1" or host.startswith("127."):
    raise SystemExit("server-url must be reachable from the iPhone, not localhost")
if parsed.scheme == "http":
    try:
        ipaddress.ip_address(host)
        raise SystemExit(
            "plain-http IP literals are rejected on modern iOS; "
            "use http://<mac-hostname>.local:<port> or a trusted HTTPS URL")
    except ValueError:
        pass
    if not (host.endswith(".local") or "." not in host):
        raise SystemExit(
            "plain-http measurement URLs must use a Bonjour/unqualified LAN "
            "hostname; use trusted HTTPS for remote or public DNS names")
PY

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
    props=(d.get('properties') or {}).get('hardware') or {}
    reality=props.get('reality') or hw.get('reality')
    dp=d.get('deviceProperties',{})
    cp=d.get('connectionProperties',{})
    usable=(cp.get('pairingState') == 'paired' and dp.get('bootState') == 'booted')
    if hw.get('platform') == 'iOS' and reality == 'physical' and usable:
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
SESSION="physical-smoke-$(date +%Y%m%d-%H%M%S)-$$"
ENVJSON="$(python3 - "$TOKEN" "$SERVER_URL" "$FLUSH_AFTER" <<'PY'
import json,sys
print(json.dumps({
  'BOOKQ_TEST_TOKEN': sys.argv[1],
  'BOOKQ_SERVER_URL': sys.argv[2],
  'BOOKQ_PERF_FLUSH_AFTER': sys.argv[3],
}))
PY
)"

PERF_ARGS=(-serverURL "$SERVER_URL" -testToken "$TOKEN" -perfSession "$SESSION" -perfHUD -perfFixture ios-perf-v1 -perfRedactPaths)
case "$SERVER_URL" in
  http://*) PERF_ARGS+=("-perfAllowInsecureLAN") ;;
esac

echo "== launch physical perf smoke: $SESSION"
if ! xcrun devicectl device process launch --device "$UDID" --terminate-existing \
  -e "$ENVJSON" dev.bookq.reader.dev -- \
  "${PERF_ARGS[@]}"; then
  echo "physical launch failed. Unlock/trust the device and keep it awake, then retry." >&2
  exit 1
fi

sleep $((FLUSH_AFTER + 4))
RUN_OUT="$OUT/$SESSION"
mkdir -p "$RUN_OUT/perf-sessions"

echo "== copy this session's perf container"
if ! xcrun devicectl device copy from --device "$UDID" \
  --domain-type appDataContainer --domain-identifier dev.bookq.reader.dev \
  --source "Library/Application Support/perf/$SESSION" \
  --destination "$RUN_OUT/perf-sessions"; then
  echo "perf container copy failed; verify the app stayed running long enough to flush" >&2
  exit 1
fi

SESSION_HOME="$(python3 - "$RUN_OUT/perf-sessions" "$SESSION" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
session = sys.argv[2]
candidates = []
if (root / "events.jsonl").exists():
    candidates.append(root)
candidates.extend(p.parent for p in root.rglob("events.jsonl") if p.parent != root)
for directory in candidates:
    meta_path = directory / "session.json"
    meta = {}
    if meta_path.exists():
        try:
            meta = json.loads(meta_path.read_text())
        except Exception:
            meta = {}
    if directory.name != session and meta.get("sessionID") != session:
        continue
    missing = [name for name in ("events.jsonl", "frames.jsonl", "session.json")
               if not (directory / name).exists()]
    if missing:
        print(f"copied session is incomplete; missing {missing}", file=sys.stderr)
        raise SystemExit(1)
    events = [json.loads(line) for line in (directory / "events.jsonl").read_text().splitlines() if line.strip()]
    loaded = any(
        e.get("type") == "span" and e.get("name") == "bookq.ux.libraryTreeLoad"
        and e.get("meta", {}).get("outcome") in ("changed", "notModified")
        for e in events)
    if not loaded:
        print(
            "session did not record a completed library tree load; "
            "verify server reachability/trust from the iPhone and increase --flush-after for a cold server scan",
            file=sys.stderr)
        raise SystemExit(1)
    print(directory)
    break
else:
    print(f"copied perf data does not contain session {session}", file=sys.stderr)
    raise SystemExit(1)
PY
)"

python3 scripts/perf/ios_report.py \
  --app-container "$SESSION_HOME" \
  --output "$RUN_OUT/report/index.html" \
  --json-output "$RUN_OUT/report/summary.json" \
  --markdown-output "$RUN_OUT/report/report.md" \
  --no-baseline

echo "physical perf report: $RUN_OUT/report/index.html"
echo "physical perf summary: $RUN_OUT/report/summary.json"
