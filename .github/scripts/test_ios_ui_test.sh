#!/usr/bin/env bash
#
# test_ios_ui_test.sh — regression tests for two functions of ios-ui-test.sh:
# infra_failure(), which failed runs get a second attempt (from
# claude/ci-macos-requeue), and test_selection(), which tests a CI leg runs.
#
# Usage: bash .github/scripts/test_ios_ui_test.sh
#
# The functions are cut out of the script, so this needs no Xcode. `xcrun` is
# stubbed and prints the failure messages a test puts into the xcresult.

set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
# Left to the system to clear: a few KB in the temporary directory.
TMP="$(mktemp -d "${TMPDIR:-/tmp}/ios-ui-test.XXXXXX")" || exit 1

passed=0
failed=0

FUNC="$(sed -n '/^infra_failure() {$/,/^}$/p' "$DIR/ios-ui-test.sh")"
[ -n "$FUNC" ] || { echo "infra_failure() not found in ios-ui-test.sh" >&2; exit 1; }
eval "$FUNC"

BUNDLE="$TMP/tests.xcresult"
mkdir "$BUNDLE"
xcrun() { cat "$TMP/results.json"; }

# expect <retry|red> <what> <console> [failure message in the xcresult]...
# An @ in the console stands for a NUL.
expect() {
  local want="$1" what="$2" got=red
  printf '%s\n' "$3" | tr '@' '\0' > "$TMP/log"
  shift 3
  python3 -c '
import json, sys
print(json.dumps({"testNodes": [{"nodeType": "Test Case", "children": [
    {"nodeType": "Failure Message", "name": m}]} for m in sys.argv[1:]]}))
' "$@" > "$TMP/results.json"
  if infra_failure "$TMP/log"; then got=retry; fi
  if [ "$got" = "$want" ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $what: want $want, got $got"
  fi
}

# How the console of a run on one device shows a failed test (from real runs).
console() { echo "/w/ios/BookqUITests/ReadingUITests.swift:75: error: -[BookqUITests.ReadingUITests testPages] : $1"; }

ASSERT="XCTAssertTrue failed"
LOST="Lost connection to the application (pid 18374)."
HANG="Failed to get matching snapshots: Timed out while evaluating UI query."

expect red "an assertion" "$(console "$ASSERT")" "$ASSERT"
expect retry "an app that went away" "$(console "$LOST")" "$LOST"
expect retry "an app that did not launch" "" \
  "Failed to launch dev.bookq.reader" "The app does not have a process ID"
expect red "no failure message at all" "** TEST EXECUTE FAILED **"
# A screen that is too slow could pass the second time.
expect red "an app that stopped answering" "$(console "$HANG")" "$HANG"

# One test must not speak for the others.
expect red "an assertion beside an app that went away" \
  "$(console "$ASSERT")
$(console "$LOST")" "$ASSERT" "$LOST"
expect red "an assertion that quotes a signature" \
  "$(console "XCTAssertEqual failed: (\"encountered an error\") is not equal to (\"\")")" \
  'XCTAssertEqual failed: ("encountered an error") is not equal to ("")'
expect red "a Swift Testing failure that quotes a signature" \
  '✘ Test syncs() recorded an issue at SyncTests.swift:12:3: Expectation failed: "timed out waiting"' "$ASSERT"
expect red "a Swift Testing failure with a signature in its comment" \
  '✘ Test syncs() recorded an issue at SyncTests.swift:12:3: Issue recorded
↳ timed out waiting for the server' "$ASSERT"
expect red "a signature in the steps of a test" \
  '    t =    50.91s Checking existence of `"timed out waiting" StaticText`
    t =      nans Checking existence of `"timed out waiting" StaticText`' "$ASSERT"
expect red "a signature in the app's own log" \
  "2026-12-25 01:29:50.775607+0000 Bookq[18374:64783] [Default] sync encountered an error
2026-12-25 01:29:50.77 Bo2026-12-25 01:29:50.78 Bookq[18374:63079] [Default] sync encountered an error" "$ASSERT"
expect red "a signature in what the app prints" \
  "[bookq] pair: timed out waiting for the seat
), NSLocalizedDescripti[bookq] sync encountered an error" "$ASSERT"

# What xcodebuild says about the session counts whatever the tests recorded.
expect retry "the test runner went away" "Lost connection to the test runner" "$ASSERT"
expect retry "testmanagerd went away" \
  "2026-12-25 01:29:50.775 xcodebuild[12151:45050] [MT] Lost connection to testmanagerd" "$ASSERT"
expect retry "the runner did not start" \
  "BookqUITests-Runner (18166) encountered an error (Failed to install or launch the test runner.)"
for error in 'Error Domain=com.apple.CoreSimulator.SimError Code=405 "Unable to boot"' \
  "CoreSimulatorService connection became invalid.  Simulator services will no longer be available." \
  "The connection to service named com.apple.CoreSimulator.CoreSimulatorService was invalidated"; do
  expect retry "$error" "$error" "$ASSERT"
done

# grep stops at the first match, long before the end of a real log.
expect retry "a signature at the head of a long log" \
  "Lost connection to testmanagerd
$(yes 'Test Case passed' | head -200000)" "$ASSERT"

# A NUL makes grep take the log for binary, unless it is told not to.
expect retry "a log with a NUL in it" "@
Lost connection to testmanagerd" "$ASSERT"

# Runtime paths are in every log; the objc warning comes with every run.
expect red "a simulator path" \
  "/Library/Developer/CoreSimulator/Volumes/iOS_24B/com.apple.CoreSimulator.SimRuntime.iOS-27-2" "$ASSERT"
expect red "the warning about two classes" \
  "objc[21146]: Class UIAccessibilityLoaderWebShared is implemented in both /private/var/run/mnt/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.2.simruntime/a (0x1) and /b (0x2)." "$ASSERT"
expect red "the service's own path" \
  "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/XPCServices/com.apple.CoreSimulator.CoreSimulatorService.xpc" "$ASSERT"

# --- test_selection: every test runs in exactly one leg -------------------
FUNC="$(sed -n '/^test_selection() {$/,/^}$/p' "$DIR/ios-ui-test.sh")"
[ -n "$FUNC" ] || { echo "test_selection() not found in ios-ui-test.sh" >&2; exit 1; }
eval "$FUNC"

check() {
  if [ "$2" = "$3" ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $1: want '$2', got '$3'"
  fi
}

# The legs the workflow starts, as it writes them.
LEGS="$(sed -n 's/^ *leg: \[\(.*\)\]$/\1/p' "$DIR/../workflows/ios.yml" | tr -d ',')"
check "the legs in ios.yml" "unit ui-reader ui-rest" "$LEGS"

# selects <leg> <target/class>: xcodebuild's rule — a skip wins over an only,
# and with no only everything is in.
selects() {
  local arg id has_only=0 only=0
  for arg in $(test_selection "$1"); do
    id="${arg#*:}"
    case "$arg" in
      -skip-testing:*) case "$2/" in "$id/"*) return 1 ;; esac ;;
      -only-testing:*) has_only=1; case "$2/" in "$id/"*) only=1 ;; esac ;;
      *) return 2 ;;
    esac
  done
  [ "$has_only" -eq 0 ] || [ "$only" -eq 1 ]
}

# Every class there is, and ones nobody has written yet.
IOS="$DIR/../../ios"
CLASSES="$(cd "$IOS" && grep -rhoE "^(final )?class [A-Za-z0-9_]+: *XCTestCase" BookqUITests \
  | sed -E 's/^(final )?class ([A-Za-z0-9_]+):.*/BookqUITests\/\2/')"
check "ReaderUITests is still a class" 1 "$(echo "$CLASSES" | grep -cx "BookqUITests/ReaderUITests")"
for class in $CLASSES BookqTests/APIModelTests BookqTests/NewTests \
  BookqUITests/NewUITests BookqUITests/ReaderUITestsMore NewTarget/NewTests; do
  in=""
  for leg in $LEGS; do
    if selects "$leg" "$class"; then in="$in $leg"; fi
  done
  case "$class" in
    BookqTests/*) want=" unit" ;;
    BookqUITests/ReaderUITests) want=" ui-reader" ;;
    *) want=" ui-rest" ;;
  esac
  check "legs of $class" "$want" "$in"
done

check "a run without a leg selects everything" "" "$(test_selection all)"
check "an unknown leg is an error" "refused" "$(test_selection ui 2>/dev/null || echo refused)"

echo "passed: $passed, failed: $failed"
[ "$failed" -eq 0 ]
