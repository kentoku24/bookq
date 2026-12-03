#!/bin/bash
set -euo pipefail
# Thin CI/local entry point for the Release tile-UX performance suite.
# The shared runner owns simulator lifecycle, xctestrun env injection,
# artifact extraction, and report generation.
export IOS_PERF_ONLY=1
if [ "${2:-}" ]; then
  export IOS_PERF_FIXTURE_MANIFEST="$2"
fi
exec "$(cd "$(dirname "$0")" && pwd)/ios-ui-test.sh" "${1:-http://127.0.0.1:8080}"
