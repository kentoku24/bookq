#!/usr/bin/env bash
# ios-release-hooks-check.sh — the test-only entry points are not in a
# built Bookq.app.
#
# The credential injection (`-testToken` / `BOOKQ_TEST_TOKEN`,
# `-testRefreshToken` / `BOOKQ_TEST_REFRESH_TOKEN`), the `-uitestReset` /
# `BOOKQ_UI_TEST_RESET` wipe, `-idleSeconds`, `-uitestNoStatusBarFade` and
# `AuthManager.testSeed` exist only inside `#if DEBUG` (docs/ios-app.md).
# Every unit and UI test runs the Debug configuration, so moving one of them
# out of its `#if` passes them all: only the Release binary shows it. This
# script looks there.
#
# Usage:
#   ios-release-hooks-check.sh <Bookq.app>
#       Release: none of them may be in the app.
#   ios-release-hooks-check.sh --expect-present <Bookq.app>
#       Debug: every one must be in the app — proves the patterns below
#       still name what the source has (a rename would otherwise make the
#       Release check pass on nothing).
#
# Build the Release app for the simulator first (as .github/workflows/ios.yml
# does):
#   xcodebuild build -project ios/Bookq.xcodeproj -scheme Bookq \
#     -configuration Release -sdk iphonesimulator \
#     -destination 'generic/platform=iOS Simulator' \
#     -derivedDataPath <dd> CODE_SIGNING_ALLOWED=NO
#   scripts/ios-release-hooks-check.sh \
#     <dd>/Build/Products/Release-iphonesimulator/Bookq.app
#
# Exit: 0 pass, 1 check failed, 2 usage / missing tools.
set -euo pipefail

# Swift identifiers, searched in the demangled symbol table (`nm -U`).
HOOK_SYMBOLS=(
  testSeed
  injectedTestToken
  injectedTestRefreshToken
  uitestResetRequested
  wipeUITest
  injectedIdleSeconds
  uitestStatusBarFadeIsOff
)
# Byte strings, searched anywhere in the binaries (`grep -a`). Only
# literals longer than 15 UTF-8 bytes: under -O Swift builds a shorter one
# ("-testToken", "-uitestReset") from immediates in the instructions, so it
# would be "absent" from a Release binary whether or not the code is there.
# The symbols above cover the functions that read those two and
# "-idleSeconds".
HOOK_STRINGS=(
  BOOKQ_TEST_TOKEN
  BOOKQ_TEST_REFRESH_TOKEN
  BOOKQ_UI_TEST_RESET
  -testRefreshToken
  -uitestNoStatusBarFade
  "[bookq] test token injected"
  "[bookq] uitest reset: local state wiped"
)
# In every configuration. If one is missing the search itself is broken
# (stripped symbols, wrong file) and "nothing found" means nothing.
CONTROL_SYMBOLS=(AppModel)
CONTROL_STRINGS=(BOOKQ_SERVER_URL)

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed -e '/^set -euo/d' -e 's/^# \{0,1\}//' >&2
  exit 2
}

EXPECT=absent
case "${1:-}" in
  --expect-present) EXPECT=present; shift ;;
  -h|--help) usage ;;
esac
[ $# -eq 1 ] || usage
APP="${1%/}"
[ -d "$APP" ] || { echo "ERROR: not an app bundle: $APP" >&2; exit 2; }
for tool in nm file xcrun; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: $tool not found" >&2; exit 2; }
done
xcrun --find swift-demangle >/dev/null 2>&1 \
  || { echo "ERROR: swift-demangle not found (Xcode toolchain)" >&2; exit 2; }

# Every Mach-O file the app ships: the executable, a Debug build's
# Bookq.debug.dylib (the code moves there), frameworks. Embedded test
# bundles (PlugIns/*.xctest after build-for-testing) do not ship.
BINARIES=()
while IFS= read -r -d '' f; do
  case "$f" in */PlugIns/*.xctest/*) continue ;; esac
  if file -b "$f" | grep -q 'Mach-O'; then BINARIES+=("$f"); fi
done < <(find "$APP" -type f -print0)
[ "${#BINARIES[@]}" -gt 0 ] || { echo "ERROR: no Mach-O file in $APP" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ios-release-hooks.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
SYMS="$WORK/symbols.txt"
: > "$SYMS"
for f in "${BINARIES[@]}"; do
  # Written to a file, not piped into `grep -q`: an early exit would turn
  # into SIGPIPE under pipefail.
  nm -U "$f" 2>/dev/null | xcrun swift-demangle >> "$SYMS" || true
done

# Which binaries hold the string / which demangled symbols name the identifier.
string_hits() {
  local f
  for f in "${BINARIES[@]}"; do
    if LC_ALL=C grep -a -F -q -e "$1" "$f"; then printf '%s\n' "${f#"$APP"/}"; fi
  done
}
symbol_hits() {
  LC_ALL=C grep -F -e "$1" "$SYMS" | sed 's/^[0-9a-fA-F]* [A-Za-z] //' | head -3 || true
}

FAIL=0
echo "== $APP ($EXPECT expected; ${#BINARIES[@]} Mach-O file(s))"
for s in "${CONTROL_SYMBOLS[@]}"; do
  if [ -z "$(symbol_hits "$s")" ]; then
    echo "FAIL control symbol '$s' not found — symbol search is not working"; FAIL=1
  fi
done
for s in "${CONTROL_STRINGS[@]}"; do
  if [ -z "$(string_hits "$s")" ]; then
    echo "FAIL control string '$s' not found — string search is not working"; FAIL=1
  fi
done

check() {
  local kind="$1" pattern="$2" hits="$3"
  if [ "$EXPECT" = absent ] && [ -n "$hits" ]; then
    echo "FAIL $kind '$pattern' is in the app:"; printf '%s\n' "$hits" | sed 's/^/    /'; FAIL=1
  elif [ "$EXPECT" = present ] && [ -z "$hits" ]; then
    echo "FAIL $kind '$pattern' not found — update the pattern to match the source"; FAIL=1
  else
    echo "ok   $kind '$pattern' $EXPECT"
  fi
}
for s in "${HOOK_SYMBOLS[@]}"; do check symbol "$s" "$(symbol_hits "$s")"; done
for s in "${HOOK_STRINGS[@]}"; do check string "$s" "$(string_hits "$s")"; done

if [ "$FAIL" -ne 0 ]; then
  [ "$EXPECT" = absent ] && echo "Test-only entry points reached this build: keep them inside #if DEBUG."
  exit 1
fi
echo "PASS"
