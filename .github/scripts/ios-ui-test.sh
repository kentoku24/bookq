#!/usr/bin/env bash
# ios-ui-test.sh — Xcode test runner for .github/workflows/ios.yml
#
# One build per run: `build-for-testing` runs once into a cached
# DerivedData dir, then `test-without-building` executes BookqTests
# (unit + API contract) and BookqUITests (XCUITest UX suite) against the
# same .xctestrun bundle. A local run does both back to back; CI gives
# each IOS_TEST_LEG a runner of its own (test_selection below).
#
# The simulator reaches the host-side TEST_MODE bookq at
# http://127.0.0.1:8080 directly (simulator shares the host network —
# the Android 10.0.2.2 alias does NOT apply here). The app is launched
# by the test bundle with -serverURL/-testToken arguments; nothing in
# this script touches app credentials.
#
# Usage: ios-ui-test.sh [server_url]
# Env:   DERIVED_DATA_PATH (default ~/Library/.../Bookq-ci-<worktree>),
#        IOS_TEST_RESULTS (default ios/build/ios-test-results),
#        IOS_DEVICE_NAME (dedicated simulator name, default "bookq-ci-tests"),
#        IOS_SIM_ERASE=1 (force `simctl erase` instead of app uninstall),
#        IOS_TEST_LEG (all | unit | ui-reader | ui-rest, default all)
set -u
set -o pipefail
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
cd "$(dirname "$0")/../.."

# The xcodebuild arguments of a leg, one per line. ReaderUITests is more
# than half of the UI suite's time, so it has a leg to itself. `ui-rest` is
# written as what the other legs leave over, not as a list of classes: a new
# or renamed test class lands there by itself and can never run nowhere.
# test_ios_ui_test.sh pins that.
test_selection() {
  case "$1" in
    all) ;;
    unit) echo "-only-testing:BookqTests" ;;
    ui-reader) echo "-only-testing:BookqUITests/ReaderUITests" ;;
    ui-rest)
      echo "-skip-testing:BookqTests"
      echo "-skip-testing:BookqUITests/ReaderUITests"
      ;;
    *)
      echo "ERROR: unknown IOS_TEST_LEG '$1' (all | unit | ui-reader | ui-rest)" >&2
      return 1
      ;;
  esac
}
LEG="${IOS_TEST_LEG:-all}"
SELECTION="$(test_selection "$LEG")" || exit 1

SERVER_URL="${1:-http://127.0.0.1:8080}"
PROJECT="ios/Bookq.xcodeproj"
SCHEME="Bookq"
# Worktree ごとに DD を分ける (並列セッションの build.db 競合と単一 DD の肥大化を防ぐ)。
# CI は DERIVED_DATA_PATH を明示するので従来どおり。
WT_TAG=$(printf '%s' "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" | shasum -a 256 | cut -c1-8)
DD="${DERIVED_DATA_PATH:-$HOME/Library/Developer/Xcode/DerivedData/Bookq-ci-$WT_TAG}"
DEVICE_NAME="${IOS_DEVICE_NAME:-bookq-ci-tests}"

# 内蔵ディスクの事前チェック (CI には helper が無いので no-op)。
if [[ -x "$HOME/.local/bin/disk-guard" ]]; then
  "$HOME/.local/bin/disk-guard" --check || {
    echo "!! 内蔵ディスクの空きが不足しています — ビルドを中止します" >&2
    exit 1
  }
fi
RESULTS="${IOS_TEST_RESULTS:-ios/build/ios-test-results}"
mkdir -p "$RESULTS"
# xcodebuild refuses to reuse an existing -resultBundlePath, and the
# results dir survives between local runs — clean last run's bundles.
rm -rf "$RESULTS/build.xcresult" "$RESULTS/tests.xcresult" \
  "$RESULTS"/tests.attempt*.log "$RESULTS"/tests.attempt*.xcresult

# Warm the Xcode build service in the background: the first real
# xcodebuild invocation otherwise sits silent for minutes before printing
# "Command line invocation". `-list` exercises the same service startup
# and overlaps the server gate + simulator prep below. Best-effort —
# nobody waits on it.
xcodebuild -list -project "$PROJECT" >/dev/null 2>&1 &

# --- preflight ---------------------------------------------------------
# Environment hygiene before tests: kills stale test servers squatting
# the port, warns on persisted reading-positions and low memory/disk.
# Non-fatal here — the server gate below stays the readiness authority.
"$(dirname "$0")/../../scripts/ui-test-preflight.sh" || true

# --- server gate -------------------------------------------------------
# Host-side check is sufficient: the simulator shares the host network
# namespace for loopback, so if the host can reach it the sim can too.
# 127.0.0.1 (not localhost) forces IPv4 — on hosts where another service
# listens on [::1]:8080 (e.g. AirPlay Receiver), localhost may resolve to ::1
# and the health gate would hit the wrong service.
# The unit tests stub the network, so their leg runs without a server.
[ "$LEG" = unit ] || echo "== server gate: $SERVER_URL/api/v1/health"
for i in $(seq 1 60); do
  [ "$LEG" != unit ] || break
  if curl -sf "$SERVER_URL/api/v1/health" >/dev/null; then
    echo "server healthy after ${i}s"
    break
  fi
  if [ "$i" -eq 60 ]; then
    echo "ERROR: server did not become healthy"
    exit 1
  fi
  sleep 1
done

# --- dedicated test device ---------------------------------------------
# A script-owned simulator guarantees clean app/Keychain/UserDefaults
# state: app/test-bundle containers are uninstalled and the device
# keychain is reset before every run (full `simctl erase` remains
# available via IOS_SIM_ERASE=1). Reusing a
# daily-driver sim lets leftovers fail stateful unit tests —
# ProgressSyncTests read UserDefaults.standard and break on progress
# entries the UI tests wrote on an earlier run (clones inherit device
# app data).
DEVICE_NAME="${IOS_DEVICE_NAME:-bookq-ci-tests}"
echo "== prepare simulator '$DEVICE_NAME' (app containers cleaned each run)"

# Locate our device by name or UDID across all runtimes. The error path
# below tells the caller either spelling is accepted, so both must work;
# keep the resolved display name separate from the input variable.
find_device_info() {
  python3 - "$DEVICE_NAME" <<'PY'
import json, subprocess, sys
query = sys.argv[1]
devs = json.loads(subprocess.check_output(
    ["xcrun", "simctl", "list", "devices", "-j"]))["devices"]
for ds in devs.values():
    for d in ds:
        if d["name"] == query or d.get("udid", "").lower() == query.lower():
            print(d["udid"] + "\t" + d["name"])
            sys.exit(0)
PY
}
use_device_info() {
  local info="$1"
  UDID=""
  if [ -n "$info" ]; then
    UDID="${info%%$'\t'*}"
    DEVNAME="${info#*$'\t'}"
  fi
}
UDID=""
DEVNAME="$DEVICE_NAME"
use_device_info "$(find_device_info)"

if [ -z "$UDID" ] && [ "${GITHUB_ACTIONS:-}" != "true" ]; then
  # #797 C13: local leased runs never create a simulator, not even the
  # script-owned default. Creation remains below exclusively for GitHub
  # Actions runners, which are job-isolated and start from a clean image.
  python3 - "$DEVICE_NAME" <<'PY' >&2
import json, subprocess, sys
name = sys.argv[1]
try:
    devs = json.loads(subprocess.check_output(
        ["xcrun", "simctl", "list", "devices", "-j"]))["devices"]
    names = sorted({d.get("name", "") for ds in devs.values() for d in ds
                    if d.get("name")})
except Exception:
    names = []
print(f"ERROR: simulator {name!r} does not exist; not creating it")
print("available simulators: " + (", ".join(names) if names else "(none)"))
print("prepare one outside the lease with xcrun simctl create <name> "
      "<device-type> <runtime>, then pass the name or UDID explicitly")
PY
  exit 1
fi

if [ -z "$UDID" ]; then
  # GitHub Actions runners are job-isolated and disposable: first-time
  # provisioning is allowed there even though local leased runs never create
  # devices. Serialize same-name creation so two jobs/steps cannot race here.
  PROVISION_DIR="$HOME/Library/Caches/bookq-ios-ui-test"
  PROVISION_KEY="$(printf '%s' "$DEVICE_NAME" | shasum -a 256 | cut -c1-16)"
  PROVISION_LOCK="$PROVISION_DIR/provision-$PROVISION_KEY.lock"
  mkdir -p "$PROVISION_DIR" || {
    echo "ERROR: cannot create simulator provisioning state dir: $PROVISION_DIR"
    exit 1
  }
  if ! command -v shlock >/dev/null 2>&1; then
    echo "ERROR: shlock is required to coordinate simulator provisioning"
    exit 1
  fi
  provision_attempts=0
  while ! shlock -f "$PROVISION_LOCK" -p $$ 2>/dev/null; do
    provision_attempts=$((provision_attempts + 1))
    if [ "$provision_attempts" -ge 120 ]; then
      echo "ERROR: timed out acquiring simulator provisioning lock: $PROVISION_LOCK"
      exit 1
    fi
    sleep 1
  done
  # Another worktree may have created it while we waited for the lock.
  use_device_info "$(find_device_info)"
  if [ -n "$UDID" ]; then
    rm -f "$PROVISION_LOCK"
  fi
fi

if [ -z "$UDID" ]; then
  # Create on the newest iOS runtime with the first available modern
  # iPhone type (iPhone 17 preferred — closest to the iPhone 13/18
  # class the suite was validated on; layout tests use identifiers and
  # proportional tap zones, so the exact model is not load-bearing).
  # Command substitution (not `read < <(...)`): process-substitution +
  # heredoc mis-parses `{` in the body as an unterminated substitution
  # on bash — "bad substitution: no closing ')'" — and swallows the
  # python exit status. $( ) propagates it instead.
  SIMINFO="$(python3 - "$DEVICE_NAME" <<'PY'
import json, re, subprocess, sys
name = sys.argv[1]
runtimes = json.loads(subprocess.check_output(
    ["xcrun", "simctl", "list", "runtimes", "-j"]))["runtimes"]
def rt_key(r):
    m = re.search(r"(\d+)\.(\d+)", r.get("version", ""))
    return (int(m.group(1)), int(m.group(2))) if m else (-1, -1)
# Xcode 27 images also ship per-device runtime variants
# (…SimRuntime.iOS-27-2-iPhone19-4) which only accept their paired
# device model — prefer the generic iOS-N-N runtime; fall back to any.
generic = [r for r in runtimes
           if re.match(r".*SimRuntime\.iOS-\d+-\d+$",
                       r.get("identifier", ""))]
ios = generic or [r for r in runtimes if "iOS" in r.get("name", "")]
runtime = sorted(ios, key=rt_key, reverse=True)[0]
types = json.loads(subprocess.check_output(
    ["xcrun", "simctl", "list", "devicetypes", "-j"]))["devicetypes"]
supported = {d["identifier"]
             for d in runtime.get("supportedDeviceTypes", [])}
iphones = [t for t in types if t["name"].startswith("iPhone")
           and (not supported or t["identifier"] in supported)]
iphones.sort(key=lambda t: t["name"], reverse=True)
# Prefer a 15+ generation device for a modern screen; fall back to any.
pick = next((t for t in iphones
             if re.match(r"iPhone (1[5-9]|2\d)", t["name"])), iphones[0])
udid = subprocess.check_output(
    ["xcrun", "simctl", "create", name, pick["identifier"],
     runtime["identifier"]],
    text=True).strip()
print(udid, pick["name"])
PY
)" || {
    rm -f "$PROVISION_LOCK"
    echo "ERROR: could not create simulator"
    exit 1
  }
  read -r UDID DEVNAME <<<"$SIMINFO"
  DEVNAME="$DEVICE_NAME ($DEVNAME)"
  rm -f "$PROVISION_LOCK"
fi
if [ -n "${PROVISION_LOCK:-}" ]; then
  rm -f "$PROVISION_LOCK"
fi

# #797: enter the user-wide lease after the one-time provisioning decision,
# but before boot/erase/build/test. In GitHub Actions mac_lease.py is a
# pass-through; locally it prevents simulator creation/parallel clones via
# its shims for everything inside the leased execution. The pid token is
# matched against PPID so a merely inherited lease env cannot bypass nested
# device/measurement validation: only the immediate child mac_lease just
# validated may continue without re-entering.
if [ -z "${BOOKQ_MAC_LEASE_ID:-}" ] || \
   [ "${BOOKQ_MAC_LEASE_CHILD_PID:-}" != "$PPID" ]; then
  exec python3 scripts/mac_lease.py run \
    --device "$UDID" \
    --derived-data "$DD" \
    --label ios-ui-test \
    -- "$SCRIPT_PATH" "$@"
fi

# XCUITest `typeText` can only target a field whose keyboard focus is
# visible to XCTest. Hardware-keyboard mode suppresses the software
# keyboard; iOS 27's bottom `.searchable` can then show a caret while
# XCTest still reports no focused input (#621). Parallel test clones do
# not inherit per-device DevicePreferences, so the legacy global key is
# still the only public mechanism that covers them.
#
# The key is shared by every simulator for this macOS user. Keep a small
# reference count while cooperating test runs overlap: the first run
# captures the host value, every run forces software keyboards, and only
# the last run restores the captured value. `shlock` protects the state
# file and removes locks left by dead processes.
SIM_PREF_DOMAIN="com.apple.iphonesimulator"
KEYBOARD_PREF_DIR="$HOME/Library/Caches/bookq-ios-ui-test"
KEYBOARD_PREF_LOCK="$KEYBOARD_PREF_DIR/keyboard.lock"
KEYBOARD_PREF_STATE_FILE="$KEYBOARD_PREF_DIR/keyboard.state"
if ! mkdir -p "$KEYBOARD_PREF_DIR"; then
  echo "ERROR: cannot create simulator keyboard state dir: $KEYBOARD_PREF_DIR"
  exit 1
fi
if ! command -v shlock >/dev/null 2>&1; then
  echo "ERROR: shlock is required to coordinate simulator keyboard prefs"
  exit 1
fi
KEYBOARD_PREF_STATE="__missing__"

keyboard_pref_lock() {
  local attempts=0
  while ! shlock -f "$KEYBOARD_PREF_LOCK" -p $$ 2>/dev/null; do
    attempts=$((attempts + 1))
    if [ "$attempts" -ge 300 ]; then
      echo "ERROR: timed out acquiring simulator keyboard lock: $KEYBOARD_PREF_LOCK"
      return 1
    fi
    sleep 0.1
  done
}

keyboard_pref_unlock() {
  rm -f "$KEYBOARD_PREF_LOCK"
}

keyboard_pref_write_state() {
  local tmp="$KEYBOARD_PREF_STATE_FILE.$$"
  {
    printf '%s' "$KEYBOARD_PREF_STATE"
    for pid in $1; do
      printf ' %s' "$pid"
    done
    printf '\n'
  } > "$tmp"
  mv "$tmp" "$KEYBOARD_PREF_STATE_FILE"
}

keyboard_pref_lock || exit 1
if [ -f "$KEYBOARD_PREF_STATE_FILE" ]; then
  read -r KEYBOARD_PREF_STATE active_pids < "$KEYBOARD_PREF_STATE_FILE"
else
  KEYBOARD_PREF_STATE="$(defaults read "$SIM_PREF_DOMAIN" ConnectHardwareKeyboard 2>/dev/null || printf '__missing__')"
  active_pids=""
fi
live_pids=""
for pid in $active_pids; do
  if kill -0 "$pid" 2>/dev/null; then
    live_pids="$live_pids $pid"
  fi
done
keyboard_pref_write_state "$live_pids $$"
keyboard_pref_unlock
defaults write "$SIM_PREF_DOMAIN" ConnectHardwareKeyboard -bool false

release_keyboard_pref() {
  if ! keyboard_pref_lock; then
    echo "WARN: simulator keyboard state was not updated"
    return 1
  fi
  active_pids=""
  if [ -f "$KEYBOARD_PREF_STATE_FILE" ]; then
    read -r KEYBOARD_PREF_STATE active_pids < "$KEYBOARD_PREF_STATE_FILE"
  fi
  live_pids=""
  for pid in $active_pids; do
    [ "$pid" = "$$" ] && continue
    if kill -0 "$pid" 2>/dev/null; then
      live_pids="$live_pids $pid"
    fi
  done
  if [ -n "$live_pids" ]; then
    keyboard_pref_write_state "$live_pids"
  else
    rm -f "$KEYBOARD_PREF_STATE_FILE"
    if [ "$KEYBOARD_PREF_STATE" = "__missing__" ]; then
      defaults delete "$SIM_PREF_DOMAIN" ConnectHardwareKeyboard >/dev/null 2>&1 || true
    else
      defaults write "$SIM_PREF_DOMAIN" ConnectHardwareKeyboard -bool "$KEYBOARD_PREF_STATE" >/dev/null 2>&1 || true
    fi
  fi
  keyboard_pref_unlock
}
# The main cleanup trap replaces this one below, so cleanup() calls the
# same release function. The early trap covers the narrow boot/erase path.
trap release_keyboard_pref EXIT

xcrun simctl shutdown "$UDID" 2>/dev/null || true
# Isolation without a full erase: `simctl erase` pays a cold first boot
# (~3min) every run. Uninstalling the app + test bundles below removes
# their data containers — the UserDefaults state the suites must not
# inherit — while the device keeps a warm boot; `simctl keychain reset`
# covers the Keychain half (uninstall does not touch it). IOS_SIM_ERASE=1
# restores the old full-erase path.
if [ "${IOS_SIM_ERASE:-0}" = "1" ]; then
  xcrun simctl erase "$UDID" || { echo "ERROR: simctl erase failed"; exit 1; }
fi
xcrun simctl boot "$UDID" 2>/dev/null || true
# bootstatus -b can wedge even after the device reports Booted (seen
# locally on CoreSimulator after repeated erase/boot cycles) — bound it.
# The wait overlaps build-for-testing: a build only needs the
# destination device to exist, not to be Booted.
xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1 &
BSPID=$!

[ -z "$DEVNAME" ] && DEVNAME="$DEVICE_NAME"
echo "simulator: $DEVNAME ($UDID)"
DEST="platform=iOS Simulator,id=$UDID"

# Another leased run can be alive without an xcodebuild process at this exact
# instant (for example a turn measurement). Treat an unreadable registry as
# contention too: cleanup must never interrupt a run it failed to see.
mac_lease_has_other_active() {
  python3 scripts/mac_lease.py status --json 2>/dev/null | python3 -c '
import json, os, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
own = os.environ.get("BOOKQ_MAC_LEASE_ID", "")
active = data.get("active") or []
sys.exit(0 if any(entry.get("lease_id") != own for entry in active) else 1)
'
}

# Leave no running simulator behind (AGENTS.md iOS Simulator rule).
# Scoped part always runs: shutdown our device + clones (delete fails
# on a Booted clone), prune our XCTestDevices data — never another
# session's. Then the repo teardown: --audit-only while other
# verification is in flight (its global kills would interrupt them),
# full cleanup otherwise. CPU-audit failure propagates as an error on
# a quiet host, warning under contention — never silently dropped.
cleanup() {
  rc=$?
  xcrun simctl shutdown "$UDID" 2>/dev/null || true
  clone_udids="$(xcrun simctl list devices -j 2>/dev/null | python3 -c '
import json,sys
suffix = " of " + sys.argv[1]
for devs in json.load(sys.stdin).get("devices", {}).values():
    for d in devs:
        n = d.get("name", "")
        if n.startswith("Clone") and n.endswith(suffix):
            print(d["udid"])
' "$DEVICE_NAME")"
  for cu in $clone_udids; do
    xcrun simctl shutdown "$cu" 2>/dev/null || true
    xcrun simctl delete "$cu" 2>/dev/null || true
  done
  # XCTestDevices dirs are keyed by the (clone) device uuid.
  for xctd in "$HOME"/Library/Developer*/XCTestDevices \
              "$HOME"/Library/Developer*/Xcode/XCTestDevices; do
    [ -d "$xctd" ] || continue
    for cu in $UDID $clone_udids; do
      rm -rf "$xctd/$cu" 2>/dev/null || true
    done
  done
  if ! release_keyboard_pref; then
    echo "ERROR: simulator keyboard preference restore could not be coordinated"
    rc=1
  fi
  if [ -z "${CI:-}" ] && [ -x scripts/sim-teardown.sh ]; then
    lease_contention=0
    if mac_lease_has_other_active; then
      lease_contention=1
    fi
    if [ "$lease_contention" -eq 1 ] || \
       pgrep -f "xcodebuild|idb_companion|simctl diagnose" >/dev/null 2>&1; then
      scripts/sim-teardown.sh --udid "$UDID" --audit-only \
        || echo "WARN: sim teardown audit flagged leftovers (並走検証の所有の可能性あり)"
    else
      scripts/sim-teardown.sh --udid "$UDID" \
        || { echo "ERROR: sim teardown / CPU audit failed"; rc=1; }
    fi
  fi
  exit "$rc"
}
trap cleanup EXIT

# NOTE: no CODE_SIGNING_ALLOWED=NO — an unsigned app cannot write the
# Keychain, which silently breaks AuthManagerTests' refresh-persist path
# (SecItemAdd fails → refresh returns nil). Simulator builds ad-hoc sign
# ("Sign to Run Locally") without any certificate, so plain signing works
# on CI runners too.
echo "== build-for-testing"
xcodebuild build-for-testing \
  -project "$PROJECT" -scheme "$SCHEME" \
  -destination "$DEST" \
  -derivedDataPath "$DD" \
  -resultBundlePath "$RESULTS/build.xcresult" || exit 1

# The boot usually finished during the build; wait (bounded) for the
# cases where it did not — the test clones need a Booted device.
for _ in $(seq 1 48); do
  kill -0 "$BSPID" 2>/dev/null || break
  sleep 5
done
if kill -0 "$BSPID" 2>/dev/null; then
  echo "WARN: bootstatus timed out after 240s — device reports Booted, continuing"
  kill "$BSPID" 2>/dev/null || true
fi
wait "$BSPID" 2>/dev/null || true

# iOS puts off its work of a first boot (the wallpaper gallery, media
# analysis, search indexes) and starts all of it at once, 9 to 24 minutes
# after the boot. On a hosted runner the app then stops answering for
# minutes, and a UI test that runs at that time fails. The unit tests used to
# run first and take the hit; a UI leg has nothing in front of it. dasd is
# the daemon that starts this work, and the app's background downloads do
# not go through it. Only on GitHub Actions: the device is thrown away
# there, and a local one would keep the setting.
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  DASD="user/$(id -u)/com.apple.dasd"
  xcrun simctl spawn "$UDID" launchctl disable "$DASD" || true
  xcrun simctl spawn "$UDID" launchctl bootout "$DASD" || true
  if xcrun simctl spawn "$UDID" launchctl print "$DASD" >/dev/null 2>&1; then
    echo "WARN: $DASD still runs — first-boot work may slow the UI tests"
  else
    echo "== first-boot background work is off ($DASD)"
  fi
fi

# `simctl uninstall` drops app containers but NOT Keychain items — they
# live in the device keychain db outside the container, and AuthManager's
# persist() writes there on every refresh. Reset it explicitly so the
# warm-boot path keeps erase's isolation; the verb needs a Booted device,
# which the bootstatus wait above provides. Redundant after
# IOS_SIM_ERASE=1 but harmless (~0.3s), so it runs unconditionally.
if ! out="$(xcrun simctl keychain "$UDID" reset 2>&1)"; then
  echo "WARN: simctl keychain reset failed: $out"
fi

# Drop the app + test-bundle containers so clones inherit clean state —
# replaces the old full-device erase (a no-op when IOS_SIM_ERASE=1 ran).
# The .xctrunner id covers the auto-generated UI-test runner for the
# non-parallel edge case. On a Booted device uninstall is a silent no-op
# when the bundle is absent; the only realistic failure is the device
# not being Booted — surface that instead of swallowing it silently.
for bid in dev.bookq.reader dev.bookq.reader.tests dev.bookq.reader.uitests \
           dev.bookq.reader.uitests.xctrunner; do
  if ! out="$(xcrun simctl uninstall "$UDID" "$bid" 2>&1)"; then
    echo "WARN: simctl uninstall $bid failed: $out"
  fi
done

XCTESTRUN="$(ls "$DD"/Build/Products/*.xctestrun 2>/dev/null | head -1)"
if [ -z "$XCTESTRUN" ]; then
  echo "ERROR: no .xctestrun under $DD/Build/Products"
  exit 1
fi
echo "xctestrun: $XCTESTRUN"

# UITestSupport reads the TEST_MODE server URL from the test runner's
# environment (BOOKQ_UI_TEST_SERVER_URL) — inject the URL this script
# health-gated so the gate and the UI tests always agree. xctestrun
# files carry per-target EnvironmentVariables; patch BookqUITests'.
PB=/usr/libexec/PlistBuddy
INJECTED=0
for cfg in 0 1 2 3; do
  $PB -c "Print :TestConfigurations:$cfg" "$XCTESTRUN" >/dev/null 2>&1 || break
  for t in 0 1 2 3 4; do
    bn=$($PB -c "Print :TestConfigurations:$cfg:TestTargets:$t:BlueprintName" "$XCTESTRUN" 2>/dev/null) || break
    [ "$bn" = "BookqUITests" ] || continue
    envp=":TestConfigurations:$cfg:TestTargets:$t:EnvironmentVariables"
    # The dict itself is absent when the scheme defines no env vars —
    # create it first (the Add errors harmlessly when it exists).
    $PB -c "Add $envp dict" "$XCTESTRUN" 2>/dev/null || true
    if $PB -c "Add $envp:BOOKQ_UI_TEST_SERVER_URL string $SERVER_URL" "$XCTESTRUN" 2>/dev/null \
       || $PB -c "Set $envp:BOOKQ_UI_TEST_SERVER_URL $SERVER_URL" "$XCTESTRUN" 2>/dev/null; then
      INJECTED=1
      echo "injected BOOKQ_UI_TEST_SERVER_URL=$SERVER_URL -> $bn"
    fi
  done
done
if [ "$INJECTED" != 1 ]; then
  if [ "$SERVER_URL" != "http://127.0.0.1:8080" ]; then
    echo "ERROR: BOOKQ_UI_TEST_SERVER_URL injection failed — UI tests"
    echo "  would hit the default, not $SERVER_URL"
    exit 1
  fi
  echo "WARN: env injection failed; UI tests use default $SERVER_URL"
fi

# One test-without-building invocation runs everything the leg selects
# (both bundles, for `all`) in a single session — halves the
# clone-creation surface where the "device remained in Creating state"
# flake lives, and skips a second device setup.
#
# Parallel testing is OFF: with it on, two simulator clones ran the UI
# suite concurrently and starved each other — every test in a run was
# inflated 4-10x from the first one (a trivial render check took
# 16-25 s, a sheet open/close 123 s), and the tail of that starvation
# is what pushed testmanagerd past its own launch/snapshot deadlines
# (PR #744, 2026-12-22). One device gets the whole runner instead.
# The cost: test classes no longer spread over two clones, so a run
# that does not speed up per-test takes up to twice as long — and the
# booted device replaces the per-run clone as the isolation boundary,
# which relies on each launch's -uitestReset (ProgressSyncTests failing
# on leftovers is the signal this tradeoff did not hold).
#
# Retry ONCE, and only when the failure looks infrastructural — real
# assertion failures must never get a second chance to pass. Console
# signatures cover transport/clone errors; app.launch() flakes such as
# "does not have a process ID" / "Failed to terminate" are recorded
# only inside the xcresult, so failure messages there are inspected as
# a second signal: retry only when EVERY recorded failure is
# launch/transport-class.
#
# A timeout is not one of them. A product that never shows what a test
# waits for (waitForExistence → XCTAssert, an XCTWaiter "Exceeded
# timeout", "Timed out while evaluating UI query") is recorded in the
# xcresult as an ordinary failure message, and the INFRA pattern below
# deliberately lists no timeout phrase: a retry could let a slow or
# broken screen pass on its second attempt and hide the regression.
# "Failed to get launch progress" is not that timeout: no screen exists
# while the app is still launching, so there is no slow screen for a
# retry to excuse — and a genuinely broken launch fails its retry too.
# It is the same transport class as the "Failed to get background
# assertion" entry ai/ios-reading-ux-rewrite carries.
# (Idea from ai/ios-reading-ux-rewrite 09bade0b.)
#
# The console patterns are for what xcodebuild says about the session as a
# whole. The console also has the failure message and the steps of each
# test and what the app logs and prints ("[bookq] …"); lines of those
# shapes are left out, or one test would speak for the others (from
# claude/ci-macos-requeue a646e3f1). The bare word "CoreSimulator" is no
# signature: it is in the path of every simulator runtime, which a harmless
# objc warning prints on every run — so every failure was retried, and the
# second pass ran into the job's time limit. test_ios_ui_test.sh pins all
# this.
BUNDLE="$RESULTS/tests.xcresult"
echo "== test leg: $LEG ${SELECTION//$'\n'/ }"

infra_failure() {
  local log="$1"
  # Not a pipe: grep -q stops at the first match, and pipefail would turn the
  # SIGPIPE of the other grep into "no match".
  grep -qE "Failed to clone device|com\.apple\.CoreSimulator\.SimError|[Dd]omain[=:] ?com\.apple\.CoreSimulator\.|CoreSimulatorService (connection|was )|remained in Creating|Failed to install|Lost connection|timed out waiting|test runner crashed|encountered an error|died unexpectedly" \
    <(grep -avE ": error: -\[|^(✘|↳) |^ +t = +[0-9.nan]+s |Bookq[^ ]*\[[0-9]+:[0-9]+\] |\[bookq\] " "$log") && return 0
  [ -d "$BUNDLE" ] || return 1
  xcrun xcresulttool get test-results tests --path "$BUNDLE" 2>/dev/null | python3 -c '
import json, re, sys
INFRA = re.compile(
    r"does not have a process ID|[Ff]ailed to launch|[Uu]nable to launch|"
    r"[Ff]ailed to terminate|[Ll]ost connection|[Ff]ailed to install|"
    r"[Ff]ailed to get launch progress|"
    r"testmanagerd|process exited", re.I)
try:
    root = json.load(sys.stdin)
except Exception:
    sys.exit(1)
msgs = []
def walk(n):
    if n.get("nodeType") == "Failure Message":
        msgs.append(str(n.get("name", "")))
    for c in n.get("children", []):
        walk(c)
for n in root.get("testNodes", []):
    walk(n)
sys.exit(0 if msgs and all(INFRA.search(m) for m in msgs) else 1)
' 2>/dev/null
}

for attempt in 1 2; do
  log="$RESULTS/tests.attempt${attempt}.log"
  # Unquoted on purpose: one argument per line, and none holds a space.
  # shellcheck disable=SC2086
  if xcodebuild test-without-building \
      -xctestrun "$XCTESTRUN" \
      $SELECTION \
      -destination "$DEST" \
      -parallel-testing-enabled NO \
      -resultBundlePath "$BUNDLE" 2>&1 | tee "$log"; then
    exit 0
  fi
  if ! infra_failure "$log"; then
    echo "== test failures (not infra) — no retry"
    exit 1
  fi
  [ "$attempt" -eq 1 ] || break
  echo "== infra error on attempt $attempt — retrying once"
  # xcodebuild refuses to reuse an existing -resultBundlePath. What this
  # attempt recorded stays beside it: a retried failure is looked into there.
  [ ! -d "$BUNDLE" ] || mv "$BUNDLE" "$RESULTS/tests.attempt${attempt}.xcresult"
  sleep 10
done
exit 1
