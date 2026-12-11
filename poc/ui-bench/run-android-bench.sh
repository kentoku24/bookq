#!/usr/bin/env bash
# Track U black-box Macrobenchmark runner. Usage:
#   run-android-bench.sh <target-package> <result-label> <server-url> [target-apk]
set -euo pipefail
PKG="${1:?target package}"; LABEL="${2:?result label}"; URL="${3:?server url}"; TARGET_APK="${4:-}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export JAVA_HOME="${JAVA_HOME:-$(brew --prefix openjdk@21)}"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"

if [[ -n "$TARGET_APK" ]]; then
  adb install -r "$TARGET_APK" >/dev/null
elif [[ "$PKG" == "dev.bookq.reader" ]]; then
  adb install -r "$ROOT/android/app/build/outputs/apk/benchmarkRelease/app-arm64-v8a-benchmarkRelease.apk" >/dev/null
fi
adb install -r "$ROOT/android/baselineprofile/build/outputs/apk/benchmarkRelease/baselineprofile-benchmarkRelease.apk" >/dev/null

RESULT_DIR="$ROOT/poc/ui-results"
LOG_DIR="$RESULT_DIR/logs"
mkdir -p "$LOG_DIR"
REMOTE_JSON="/sdcard/Android/media/dev.bookq.reader.baselineprofile/dev.bookq.reader.baselineprofile-benchmarkData.json"
adb shell rm -f "$REMOTE_JSON" 2>/dev/null || true

set +e
adb shell am instrument -w -r \
  -e class dev.bookq.reader.baselineprofile.PocBlackBoxBenchmark \
  -e targetPackage "$PKG" \
  -e bookqServerUrl "$URL" \
  -e compilation none \
  dev.bookq.reader.baselineprofile/androidx.test.runner.AndroidJUnitRunner \
  2>&1 | tee "$LOG_DIR/$LABEL-instrument.log"
INSTRUMENT_RC=${PIPESTATUS[0]}
set -e

if ! adb pull "$REMOTE_JSON" "$RESULT_DIR/$LABEL.json" >/dev/null 2>&1; then
  echo "no benchmarkData.json produced" >&2
  exit 2
fi
if [[ "$INSTRUMENT_RC" != 0 ]] || ! grep -q 'OK (3 tests)' "$LOG_DIR/$LABEL-instrument.log"; then
  echo "benchmark failed; see $LOG_DIR/$LABEL-instrument.log" >&2
  exit 3
fi
echo "$RESULT_DIR/$LABEL.json"
