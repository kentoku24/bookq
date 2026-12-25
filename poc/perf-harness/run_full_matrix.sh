#!/bin/bash
# Orchestrate the full physical-device matrix: cold + warm + hot cache states,
# 5 runs each, shared artifact directory so the final gate evaluation sees
# complete coverage. Estimated 4-7 hours total; the device must stay unlocked,
# plugged in, and on the same LAN as the Mac for the entire run.
#
# Usage:
#   ./poc/perf-harness/run_full_matrix.sh <udid> [out-base]
#
# OPERATIONAL REQUIREMENT: set the device auto-lock to Never (Settings →
# Display & Brightness → Auto-Lock) before starting. The in-app idle-timer
# protection cannot cover no-foreground gaps (build phases, installs), and
# while launches retry transient locks for a bounded window, every retry
# is dead time the matrix cannot use.
#
# Required env:
#   BOOKQ_DERIVED_DATA         derived-data dir for the SwiftUI perf build
#   UNITY_XCODE_OUT            unity export destination root
#   BOOKQ_UNITY_DERIVED_DATA   derived-data dir for the unity xcodebuild
# Optional:
#   UNITY_EDITOR_BIN           unity editor binary override
#   PERF_LAN_IP                mac LAN ip override
set -uo pipefail

UDID="${1:?usage: run_full_matrix.sh <udid> [out-base]}"
OUT_BASE="${2:-/tmp/bookq-device-matrix-$(date +%Y%m%d-%H%M%S)}"
SERVER_URL="${PERF_SERVER_URL:-http://127.0.0.1:8095}"
cd "$(dirname "$0")/../.."

echo "matrix out base: $OUT_BASE"
echo "device: $UDID  server: $SERVER_URL"
echo "started: $(date)"

# Unity regeneration + xcodebuild happen on the FIRST invocation only;
# subsequent cache states reuse the identical binaries (an authoritative
# matrix must not rebuild mid-measurement).
first=1
for state in cold warm hot; do
  echo ""
  echo "=== cache state: $state (started $(date)) ==="
  if [ "$first" = "1" ]; then
    python3 poc/perf-harness/run_matrix_device.py "$SERVER_URL" "$UDID" "$OUT_BASE" 5 "$state"
    rc=$?
    first=0
  else
    SKIP_DEPLOY=1 SKIP_UNITY_REGENERATE=1 SKIP_XCODE_BUILD=1 \
      python3 poc/perf-harness/run_matrix_device.py "$SERVER_URL" "$UDID" "$OUT_BASE" 5 "$state"
    rc=$?
  fi
  if [ "$rc" != "0" ]; then
    echo "MATRIX ABORTED in state=$state rc=$rc at $(date)" | tee -a "$OUT_BASE/matrix-aborted.txt"
    exit "$rc"
  fi
done

echo ""
echo "=== full matrix complete at $(date) ==="
echo "summary: $OUT_BASE/summary.md"
