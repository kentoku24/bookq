#!/usr/bin/env bash
# Track U black-box Macrobenchmark runner. Usage:
#   run-android-bench.sh <target-package> <result-label> <server-url>
set -euo pipefail
PKG="${1:?target package}"; LABEL="${2:?result label}"; URL="${3:?server url}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT/android"
export JAVA_HOME="${JAVA_HOME:-$(brew --prefix openjdk@21)}"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
STAMP="$(mktemp)"
./gradlew :baselineprofile:connectedBenchmarkReleaseAndroidTest \
  "-Pandroid.testInstrumentationRunnerArguments.class=dev.bookq.reader.baselineprofile.PocBlackBoxBenchmark" \
  "-Pandroid.testInstrumentationRunnerArguments.targetPackage=$PKG" \
  "-Pandroid.testInstrumentationRunnerArguments.bookqServerUrl=$URL" \
  "-Pandroid.testInstrumentationRunnerArguments.compilation=none" \
  --console=plain -q
OUT_DIR="baselineprofile/build/outputs/connected_android_test_additional_output"
mkdir -p "$ROOT/poc/ui-results"
FOUND=0
while IFS= read -r f; do
  cp "$f" "$ROOT/poc/ui-results/$LABEL.json"
  FOUND=1
done < <(find "$OUT_DIR" -name '*benchmarkData.json' -newer "$STAMP" 2>/dev/null | sort | tail -1)
rm -f "$STAMP"
[[ "$FOUND" == 1 ]] || { echo "no benchmarkData.json produced" >&2; exit 2; }
echo "$ROOT/poc/ui-results/$LABEL.json"
