#!/usr/bin/env python3
"""Claude Code PreToolUse hook for #797.

Reads the hook JSON on stdin and blocks direct Bash invocations that either
build/test through xcodebuild or mutate an iOS Simulator through simctl.
Read-only inspection commands and commands already wrapped by mac_lease.py
pass through. Shell scripts can hide such commands from hooks; the runtime
foreign-xcodebuild detection in mac_lease.py is the second layer for that
gap.
"""
from __future__ import annotations

import json
import re
import sys

XCODEBUILD_RE = re.compile(r"(?:^|[/\s])xcodebuild(?:\s|$)")
XCODEBUILD_ACTION_RE = re.compile(
    r"(?:^|\s)(?:build|build-for-testing|test|test-without-building|archive)(?:\s|$)")
SIMCTL_MUTATION_RE = re.compile(
    r"(?:^|[\s;&|])(?:(?:\S*/)?xcrun\s+)?(?:\S*/)?simctl\s+"
    r"(?:boot|shutdown|erase|install|uninstall|create|delete|clone|openurl|launch|terminate)\b")


def wrapped_in_lease(command: str) -> bool:
    return "mac_lease.py" in command or re.search(
        r"(?:^|[/\s])mac_lease(?:\s|$)", command) is not None


def xcodebuild_is_mutating(command: str) -> bool:
    if not XCODEBUILD_RE.search(command):
        return False
    if XCODEBUILD_ACTION_RE.search(command):
        return True
    read_only_flags = ("-version", "-list", "-showsdks", "-showSDKs",
                       "-showBuildSettings", "-showdestinations",
                       "-showtestplans", "-help")
    if any(flag in command for flag in read_only_flags):
        return False
    return True


def objection(command: str) -> str | None:
    if wrapped_in_lease(command):
        return None
    if xcodebuild_is_mutating(command):
        return "direct xcodebuild build/test"
    if SIMCTL_MUTATION_RE.search(command):
        return "direct simctl state change"
    return None


def main() -> int:
    try:
        payload = json.load(sys.stdin)
    except Exception:
        return 0
    command = ((payload.get("tool_input") or {}).get("command") or "")
    why = objection(command)
    if why is None:
        return 0
    sys.stderr.write(
        "Blocked by bookq #797: " + why + " bypasses the Mac-wide lease.\n"
        "Use scripts/mac_lease.py instead, e.g.\n"
        "  python3 scripts/mac_lease.py run --device <UDID-or-name> -- <command>\n"
        "or use the project entry scripts (ios-ui-test.sh, ios-perf-turns.sh, "
        "open-simulator.sh, reader-sync/verify.py), which enter the lease themselves.\n"
        "Read-only simctl/xcodebuild inspection commands are allowed.\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
