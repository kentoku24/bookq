#!/bin/bash
set -euo pipefail
# Usage: ./scripts/open-simulator.sh https://dev-xxx.<your-tailnet>.ts.net
#       ./scripts/open-simulator.sh http://127.0.0.1:8080   # ./dev.sh up --local の環境
#       SIMULATOR_DEVICE="iPad Pro 13-inch (M4) (16GB)" ./scripts/open-simulator.sh https://dev-xxx.<your-tailnet>.ts.net
#       ./scripts/open-simulator.sh check | list | screenshot [path] [--udid <udid>] | shutdown [--udid <udid>] | verify | open <url> [--udid <udid>] | tap <x> <y> [--udid <udid>] | swipe <x1> <y1> <x2> <y2> [--duration <s>] [--udid <udid>]
# iOS Simulator の Safari で URL を開くヘルパー
# Supports both bare https:// URL and subcommands for backward compatibility
# --udid を受け付ける subcommand は複数台同時起動 (#85 2台検証) でも対象を一意化する
# boot 後に simslim (brew install mobai-app/tap/simslim) があれば不要デーモンを止めて
# メモリを削減する (実測 ~4x)。無効化するには SIMSLIM=0 を付ける。

DEVICE=${SIMULATOR_DEVICE:-"iPhone 13"}
[ -z "$DEVICE" ] && DEVICE="iPhone 13"
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"

usage() {
  echo "Usage: $0 <dev-url> | $0 {check|list|screenshot [path] [--udid <u>]|shutdown [--udid <u>]|verify|open <url> [--udid <u>]|tap <x> <y> [--udid <u>]|swipe <x1> <y1> <x2> <y2> [--duration <s>] [--udid <u>]}" >&2
  echo "  <dev-url>              https://... または http://127.0.0.1[:port] を Simulator の Safari で開く (?touch=1 を自動付与、recordVideoで赤丸表示)" >&2
  echo "  check                  Xcode / simctl / Runtime 前提チェック (idb 有無も表示)" >&2
  echo "  list                   利用可能な Simulator デバイス一覧" >&2
  echo "  screenshot [path] [--udid <u>]  Simulator のスクリーンショット (default: /tmp/sim.png; --udid省略時はbooted)" >&2
  echo "  shutdown [--udid <u>]  Simulator を shutdown (--udid省略時はbooted)" >&2
  echo "  verify                 check → boot → open https://example.com → screenshot の一連検証" >&2
  echo "  open <url> [--udid <u>]  指定デバイスでURLを開く (デバイス名/UDID; --udid省略時はbooted解決)" >&2
  echo "  tap <x> <y> [--udid <u>]  座標タップ (idb ui tap, --udid省略時はbooted UDIDを自動取得)" >&2
  echo "  swipe <x1> <y1> <x2> <y2> [--duration <s>] [--udid <u>]  スワイプ (idb ui swipe, ?touch=1 前提で赤丸が追従)" >&2
}

linux_skip() {
  echo "⚠️  xcrun not found — skipping (Linux CI)" >&2
  exit 0
}

# booted simulator のメモリ削減 (任意依存: brew install mobai-app/tap/simslim)。
# 起動した sim は ~160 の背景デーモンで GB 級を常駐させる。simslim はそれらを
# launchd override で止め、永続化するので次回 boot も自動で slim になる。
# web カテゴリ (Safari sync / web push / universal links) は実機Safari検証用に残す。
# SIMSLIM=0 で無効化。simslim 未導入・UDID 未解決・失敗時は何もしない。
slim_if_available() {
  [ "${SIMSLIM:-1}" = "0" ] && return 0
  command -v simslim >/dev/null 2>&1 || return 0
  local target="$1" udid=""
  if [[ "$target" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
    udid="$target"
  elif command -v python3 >/dev/null 2>&1; then
    # simslim は UDID 必須なので booted デバイス名から解決する (名前は argv 渡し — 引用符を含んでも崩れない)
    udid=$(xcrun simctl list devices booted -j 2>/dev/null | python3 -c 'import sys,json; d=json.load(sys.stdin); print(next((dev["udid"] for runtimes in d.get("devices",{}).values() for dev in runtimes if dev.get("state")=="Booted" and dev.get("name")==sys.argv[1]), ""))' "$target" 2>/dev/null || true)
  fi
  [ -z "$udid" ] && return 0
  # 永続 override 済みかつ現在 boot でも停止済みなら再適用しない
  simslim status "$udid" --json 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get('persistent') and d.get('managedDisabled',0)>0 else 1)" 2>/dev/null && return 0
  echo "simslim: stopping background daemons on $udid (first apply can take minutes)..." >&2
  if simslim on "$udid" --except web --no-reboot >/dev/null 2>&1; then
    echo "simslim: slimmed $udid (except web; persists across reboots)" >&2
  fi
}

cmd_check() {
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  local xcrun_path
  xcrun_path=$(xcrun --find simctl 2>/dev/null || true)
  if [ -z "$xcrun_path" ]; then
    echo "Error: xcrun --find simctl failed. Install Xcode and run 'xcode-select -p'." >&2
    echo "  → Run: xcode-select --install" >&2
    echo "  → Or: Xcode > Settings > Platforms で iOS Runtime をインストール" >&2
    exit 2
  fi
  echo "$xcrun_path" >&2
  local xcode_path
  if ! xcode_path=$(xcode-select -p 2>/dev/null); then
    echo "Error: xcode-select -p failed. Run 'xcode-select --install'." >&2
    exit 2
  fi
  echo "Xcode path: $xcode_path" >&2
  if ! xcrun simctl list runtimes 2>/dev/null | grep -q "iOS"; then
    echo "Error: No iOS Runtime found. Install via Xcode > Settings > Platforms." >&2
    echo "  → Run: xcode-select --install" >&2
    echo "  → Or open Xcode > Settings > Platforms > iOS" >&2
    exit 2
  fi
  echo "iOS Runtime: available" >&2
  if command -v idb >/dev/null 2>&1; then
    echo "idb: available ($(command -v idb))" >&2
  else
    echo "idb: not found (tap requires: brew tap facebook/fb && brew install idb-companion && pipx install fb-idb)" >&2
  fi
  if command -v simslim >/dev/null 2>&1; then
    echo "simslim: available ($(command -v simslim)) — open 時に booted sim を自動 slim" >&2
  else
    echo "simslim: not found (optional — booted sim のメモリを ~4x 削減: brew install mobai-app/tap/simslim)" >&2
  fi
}

cmd_list() {
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  xcrun simctl list devices available
}

cmd_screenshot() {
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  local dest="/tmp/sim.png"
  local udid="booted"
  while [ $# -gt 0 ]; do
    case "$1" in
      --udid)
        if [ $# -lt 2 ] || [[ "$2" == --* ]]; then
          echo "Error: --udid requires a value" >&2; exit 1
        fi
        udid="$2"; shift 2 ;;
      --help|-h|help)
        echo "Usage: $0 screenshot [path] [--udid <udid>]" >&2; exit 0 ;;
      *)
        dest="$1"; shift ;;
    esac
  done
  xcrun simctl io "$udid" screenshot "$dest"
  echo "Screenshot saved to $dest (device: $udid)"
}

device_state() {
  xcrun simctl list devices -j 2>/dev/null | python3 -c '
import sys, json
target = sys.argv[1].lower()
try:
    data = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for devs in data.get("devices", {}).values():
    for dev in devs:
        if dev.get("udid", "").lower() == target:
            print(dev.get("state", ""))
            break
' "$1" 2>/dev/null || true
}

shutdown_one() {
  local target="$1"
  if xcrun simctl shutdown "$target"; then
    echo "Simulator shutdown ($target)"
    return 0
  fi
  # Another lease owner can finish its cleanup while this batch was waiting.
  # That is the desired end state, not a failure, and it must not prevent the
  # remaining explicitly leased devices from being shut down.
  if [ "$(device_state "$target")" = "Shutdown" ]; then
    echo "Simulator already shutdown ($target)"
    return 0
  fi
  echo "Error: could not shutdown simulator ($target)" >&2
  return 1
}

cmd_shutdown() {
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  local udid="booted"
  local udids=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --udid)
        if [ $# -lt 2 ] || [[ "$2" == --* ]]; then
          echo "Error: --udid requires a value" >&2; exit 1
        fi
        udid="$2"; shift 2 ;;
      --udids)
        if [ $# -lt 2 ] || [[ "$2" == --* ]]; then
          echo "Error: --udids requires a comma-separated value" >&2; exit 1
        fi
        udids="$2"; shift 2 ;;
      --help|-h|help)
        echo "Usage: $0 shutdown [--udid <udid>]" >&2; exit 0 ;;
      *)
        echo "Error: unknown shutdown option: $1" >&2; exit 1 ;;
    esac
  done
  if [ -n "$udids" ]; then
    if [ "$udid" != "booted" ]; then
      echo "Error: --udid and --udids are mutually exclusive" >&2; exit 1
    fi
    local -a targets=()
    local IFS=','
    read -r -a targets <<< "$udids"
    local shutdown_failed=0
    for target in "${targets[@]}"; do
      [ -n "$target" ] || continue
      shutdown_one "$target" || shutdown_failed=1
    done
    return "$shutdown_failed"
  fi
  shutdown_one "$udid"
}

cmd_tap() {
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "help" ] || [ $# -eq 0 ]; then
    echo "Usage: $0 tap <x> <y> [--udid <udid>]" >&2
    echo "  <x> <y>              tap coordinates (e.g. 200 400)" >&2
    echo "  --udid <udid>        target UDID (default: booted device auto-detected)" >&2
    echo "  Example: $0 tap 200 400" >&2
    echo "           $0 tap 200 400 --udid <UDID>" >&2
    exit 0
  fi
  if [ $# -lt 2 ]; then
    echo "Error: tap requires <x> <y> (got: $*)" >&2
    echo "Usage: $0 tap <x> <y> [--udid <udid>]" >&2
    exit 1
  fi
  local x="$1" y="$2"
  shift 2
  local udid=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --udid)
        if [ $# -lt 2 ] || [[ "$2" == --* ]]; then
          echo "Error: --udid requires a value" >&2
          exit 1
        fi
        udid="$2"
        shift 2
        ;;
      --help|-h|help)
        echo "Usage: $0 tap <x> <y> [--udid <udid>]" >&2
        exit 0
        ;;
      *)
        echo "Error: unknown tap option: $1" >&2
        echo "Usage: $0 tap <x> <y> [--udid <udid>]" >&2
        exit 1
        ;;
    esac
  done
  if ! [[ "$x" =~ ^[0-9]+$ ]] || ! [[ "$y" =~ ^[0-9]+$ ]]; then
    echo "Error: tap coordinates must be integers (got: $x $y)" >&2
    exit 1
  fi
  if ! command -v idb >/dev/null 2>&1; then
    echo "idb not found: brew tap facebook/fb && brew install idb-companion && pipx install fb-idb" >&2
    exit 2
  fi
  if [ -z "$udid" ]; then
    if command -v python3 >/dev/null 2>&1; then
      udid=$(xcrun simctl list devices booted -j 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); print(next((dev['udid'] for runtimes in d.get('devices',{}).values() for dev in runtimes if dev.get('state')=='Booted'), ''))" 2>/dev/null || true)
    fi
    if [ -z "$udid" ]; then
      udid=$(xcrun simctl list devices booted 2>/dev/null | grep -oE '[0-9A-F-]{36}' | head -n1 || true)
    fi
    if [ -z "$udid" ] && command -v idb >/dev/null 2>&1; then
      udid=$(idb list-targets --json 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); targets=d if isinstance(d,list) else d.get('targets',[]); print(next((t.get('udid','') for t in targets if t.get('state')=='Booted' or t.get('isAvailable',False)), ''))" 2>/dev/null || true)
    fi
    if [ -z "$udid" ]; then
      echo "Error: no booted Simulator found. Boot one via 'xcrun simctl boot \"$DEVICE\"' or specify --udid." >&2
      exit 1
    fi
  fi
  idb ui tap "$x" "$y" --udid "$udid"
  echo "Tapped ($x, $y) on $udid via idb (use ?touch=1 URL for red dot in recordVideo)"
}

cmd_swipe() {
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "help" ] || [ $# -lt 4 ]; then
    echo "Usage: $0 swipe <x1> <y1> <x2> <y2> [--duration <seconds>] [--udid <udid>]" >&2
    echo "  <x1> <y1> <x2> <y2>   swipe from/to coordinates" >&2
    echo "  --duration <s>       duration in seconds (default: 0.5)" >&2
    echo "  --udid <udid>        target UDID (default: booted device auto-detected)" >&2
    echo "  Example: $0 swipe 200 400 200 100 --duration 0.3" >&2
    [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "help" ] && exit 0
    echo "Error: swipe requires <x1> <y1> <x2> <y2>" >&2
    exit 1
  fi
  local x1="$1" y1="$2" x2="$3" y2="$4"
  shift 4
  local duration="0.5"
  local udid=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --duration)
        if [ $# -lt 2 ] || [[ "$2" == --* ]]; then echo "Error: --duration requires a value" >&2; exit 1; fi
        duration="$2"; shift 2 ;;
      --udid)
        if [ $# -lt 2 ] || [[ "$2" == --* ]]; then echo "Error: --udid requires a value" >&2; exit 1; fi
        udid="$2"; shift 2 ;;
      --help|-h|help) echo "Usage: $0 swipe <x1> <y1> <x2> <y2> [--duration <s>] [--udid <udid>]" >&2; exit 0 ;;
      *) echo "Error: unknown swipe option: $1" >&2; echo "Usage: $0 swipe <x1> <y1> <x2> <y2> [--duration <s>] [--udid <udid>]" >&2; exit 1 ;;
    esac
  done
  for v in "$x1" "$y1" "$x2" "$y2"; do
    if ! [[ "$v" =~ ^[0-9]+$ ]]; then echo "Error: swipe coordinates must be integers (got: $x1 $y1 $x2 $y2)" >&2; exit 1; fi
  done
  if ! [[ "$duration" =~ ^[0-9]*\.?[0-9]+$ ]]; then echo "Error: --duration must be numeric (got: $duration)" >&2; exit 1; fi
  if ! command -v idb >/dev/null 2>&1; then
    echo "idb not found: brew tap facebook/fb && brew install idb-companion && pipx install fb-idb" >&2
    exit 2
  fi
  if [ -z "$udid" ]; then
    if command -v python3 >/dev/null 2>&1; then
      udid=$(xcrun simctl list devices booted -j 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); print(next((dev['udid'] for runtimes in d.get('devices',{}).values() for dev in runtimes if dev.get('state')=='Booted'), ''))" 2>/dev/null || true)
    fi
    if [ -z "$udid" ]; then
      udid=$(xcrun simctl list devices booted 2>/dev/null | grep -oE '[0-9A-F-]{36}' | head -n1 || true)
    fi
    if [ -z "$udid" ] && command -v idb >/dev/null 2>&1; then
      udid=$(idb list-targets --json 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); targets=d if isinstance(d,list) else d.get('targets',[]); print(next((t.get('udid','') for t in targets if t.get('state')=='Booted' or t.get('isAvailable',False)), ''))" 2>/dev/null || true)
    fi
    if [ -z "$udid" ]; then echo "Error: no booted Simulator found. Boot one via 'xcrun simctl boot \"$DEVICE\"' or specify --udid." >&2; exit 1; fi
  fi
  idb ui swipe "$x1" "$y1" "$x2" "$y2" --duration "$duration" --udid "$udid"
  echo "Swiped ($x1,$y1)->($x2,$y2) duration $duration on $udid via idb (use ?touch=1 URL for red dot in recordVideo)"
}

with_touch_url() {
  local u="$1"
  if [[ "$u" == *"touch=1"* ]]; then echo "$u"; return; fi
  if [[ "$u" == *"#"* ]]; then
    local base="${u%%#*}"
    local hash="#${u#*#}"
    if [[ "$base" == *"?"* ]]; then echo "${base}&touch=1${hash}"
    else echo "${base}?touch=1${hash}"
    fi
  else
    if [[ "$u" == *"?"* ]]; then echo "${u}&touch=1"
    else echo "${u}?touch=1"
    fi
  fi
}

# open_url_on <url> <target> — target is a device name OR an explicit UDID.
# With a UDID, openurl targets that device exactly — the ambiguity the
# 'booted' alias has under two concurrently booted simulators (#85) is gone.
open_url_on() {
  local url="$1" target="$2"
  url="$(with_touch_url "$url")"
  # https:// は tailnet の dev-XX、http://127.0.0.1|localhost は ./dev.sh up --local。
  # Simulator は host network を共有するので loopback にそのまま到達でき、
  # http://127.0.0.1 は Secure Context なので Service Worker も動く。
  # 素の http://<lan-ip> は Secure Context でないため拒否する（README: Secure Context 注意）。
  if [[ ! "$url" =~ ^https://[^[:space:]]+$ && ! "$url" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?([/?#][^[:space:]]*)?$ ]]; then
    echo "Error: URL must be https://... or http://127.0.0.1[:port] (got: $url)" >&2
    exit 1
  fi
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  # 既boot時は boot をskip（失敗は無視）
  xcrun simctl boot "$target" 2>/dev/null || true
  open -a Simulator 2>/dev/null || true
  # Simulator の起動待ち — sleep 2 固定ではなく bootstatus でポーリング（最大30秒）
  local ready=0
  for _ in $(seq 1 30); do
    if xcrun simctl bootstatus "$target" -b >/dev/null 2>&1; then ready=1; break; fi
    # booted エイリアスでも確認（DEVICE名解決が不安定な環境向けフォールバック）
    if [ "$target" = "$DEVICE" ] && xcrun simctl bootstatus booted -b >/dev/null 2>&1; then ready=1; break; fi
    sleep 1
  done
  if [ "$ready" -eq 0 ]; then
    echo "Error: timed out waiting for Simulator ($target) to boot (30s). Check 'xcrun simctl list | grep Booted'." >&2
    exit 1
  fi
  slim_if_available "$target"
  if ! xcrun simctl openurl "$target" "$url"; then
    echo "Error: failed to open $url in Simulator ($target)." >&2
    exit 1
  fi
  echo "Opened $url in Simulator ($target)"
}

open_url() {
  local url="$1"
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  open_url_on "$url" "$DEVICE"
  # 複数台 boot 時の警告（booted はいずれか1台に解決される）
  local booted_count
  booted_count=$(xcrun simctl list devices booted 2>/dev/null | grep -c "Booted" || true)
  if [ "${booted_count:-0}" -gt 1 ]; then
    echo "Note: multiple simulators are booted ($booted_count). For an unambiguous target use '$0 open <url> --udid <UDID>'." >&2
  fi
}

# open <url> [--udid <udid>] — explicit-device variant for multi-sim runs.
cmd_open() {
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  local url="" udid=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --udid)
        if [ $# -lt 2 ] || [[ "$2" == --* ]]; then
          echo "Error: --udid requires a value" >&2; exit 1
        fi
        udid="$2"; shift 2 ;;
      --help|-h|help)
        echo "Usage: $0 open <url> [--udid <udid>]" >&2; exit 0 ;;
      http://*|https://*)
        url="$1"; shift ;;
      *)
        echo "Error: unknown open option: $1" >&2; exit 1 ;;
    esac
  done
  if [ -z "$url" ]; then
    echo "Error: open requires a URL" >&2
    echo "Usage: $0 open <url> [--udid <udid>]" >&2
    exit 1
  fi
  if [ -z "$udid" ]; then
    udid=$(xcrun simctl list devices booted -j 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); print(next((dev['udid'] for runtimes in d.get('devices',{}).values() for dev in runtimes if dev.get('state')=='Booted'), ''))" 2>/dev/null || true)
    if [ -z "$udid" ]; then
      echo "Error: no booted Simulator and no --udid given." >&2
      exit 1
    fi
  fi
  open_url_on "$url" "$udid"
}

cmd_verify() {
  if ! command -v xcrun >/dev/null 2>&1; then
    linux_skip
  fi
  echo "== check ==" >&2
  cmd_check >&2
  echo "== boot & open ==" >&2
  # verify は example.com で到達性を証明（tailnet不要）
  open_url "https://example.com"
  echo "== screenshot ==" >&2
  mkdir -p .omo/evidence 2>/dev/null || true
  local dest=".omo/evidence/sim-verify.png"
  if xcrun simctl io "$DEVICE" screenshot "$dest" 2>/dev/null; then
    echo "Screenshot saved to $dest" >&2
  else
    echo "Warning: screenshot failed (Simulator may not be fully ready)" >&2
  fi
  echo "✅ Simulator ready"
}

# ---- mac lease entry (#797) ---------------------------------------------
# Device-opening/input/shutdown paths share one simulator pool with the UI
# tests and reader-sync verification. Re-enter this script through the
# user-wide lease before any mutation. Read-only check/list/screenshot are
# deliberately not leased.
extract_udid_arg() {
  while [ $# -gt 0 ]; do
    if [ "$1" = "--udid" ] && [ $# -ge 2 ]; then
      printf '%s\n' "$2"
      return 0
    fi
    shift
  done
  return 1
}

booted_udids() {
  command -v xcrun >/dev/null 2>&1 || return 0
  xcrun simctl list devices booted -j 2>/dev/null | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for runtimes in d.get("devices", {}).values():
    for dev in runtimes:
        if dev.get("state") == "Booted":
            print(dev.get("udid", ""))
' 2>/dev/null || true
}

first_booted_udid() {
  booted_udids | sed -n '1p'
}

mac_lease_reexec() {
  # Only the immediate child that mac_lease just validated may continue. An
  # inherited BOOKQ_MAC_LEASE_ID by itself is not sufficient: a nested tap or
  # measurement must still prove that its target belongs to the outer lease.
  if [ -n "${BOOKQ_MAC_LEASE_ID:-}" ] && \
     [ "${BOOKQ_MAC_LEASE_CHILD_PID:-}" = "$PPID" ]; then
    return 0
  fi
  command -v python3 >/dev/null 2>&1 || return 0
  command -v xcrun >/dev/null 2>&1 || return 0
  local -a pinned=("$@")
  local -a lease_args=()
  local target=""
  local booted_list=""

  case "${1:-}" in
    verify|http://*|https://*)
      lease_args+=(--device "$DEVICE")
      ;;
    open)
      shift
      target="$(extract_udid_arg "$@" || true)"
      if [ -z "$target" ]; then
        target="$(first_booted_udid)"
        [ -n "$target" ] && pinned+=(--udid "$target")
      fi
      [ -n "$target" ] && lease_args+=(--device "$target")
      ;;
    tap|swipe)
      target="$(extract_udid_arg "$@" || true)"
      if [ -z "$target" ]; then
        target="$(first_booted_udid)"
        [ -n "$target" ] && pinned+=(--udid "$target")
      fi
      [ -n "$target" ] && lease_args+=(--device "$target")
      ;;
    shutdown)
      shift
      target="$(extract_udid_arg "$@" || true)"
      if [ -n "$target" ]; then
        lease_args+=(--device "$target")
      else
        # `shutdown booted` means a set, not whichever devices happen to be
        # booted after the lease wait. Snapshot the set, hold every member,
        # and pass it back as explicit UDIDs so a newly booted device is not
        # shut down without being leased.
        booted_list="$(booted_udids | paste -sd, -)"
        if [ -n "$booted_list" ]; then
          while IFS= read -r udid; do
            [ -n "$udid" ] && lease_args+=(--device "$udid")
          done < <(booted_udids)
          pinned+=(--udids "$booted_list")
        else
          # Do not fall through to `shutdown booted`: a device that boots after
          # this empty snapshot would otherwise be shut down without a lease.
          echo "No booted simulators to shut down"
          exit 0
        fi
      fi
      ;;
  esac

  if [ "${#lease_args[@]}" -gt 0 ]; then
    exec python3 "$SCRIPT_DIR/mac_lease.py" run \
      "${lease_args[@]}" \
      --label open-simulator \
      -- "$SCRIPT_PATH" "${pinned[@]}"
  fi
}

# ---- dispatch ----
if [ $# -eq 0 ]; then
  usage
  exit 1
fi

mac_lease_reexec "$@"

case "$1" in
  check)
    cmd_check
    ;;
  list)
    cmd_list
    ;;
  screenshot)
    shift
    cmd_screenshot "$@"
    ;;
  shutdown)
    shift
    cmd_shutdown "$@"
    ;;
  open)
    shift
    cmd_open "$@"
    ;;
  verify)
    cmd_verify
    ;;
  tap)
    shift
    cmd_tap "$@"
    ;;
  swipe)
    shift
    cmd_swipe "$@"
    ;;
  -h|--help|help)
    usage
    exit 0
    ;;
  http://*|https://*)
    # loopback http か https のみ通す（判定は open_url 側）
    open_url "$1"
    ;;
  *)
    # 後方互換: 引数がURLっぽくなければUsageを出す（check以外はデフォルト動作）
    echo "Error: unknown subcommand or invalid URL: $1" >&2
    usage
    exit 1
    ;;
esac
