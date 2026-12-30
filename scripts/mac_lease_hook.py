#!/usr/bin/env python3
"""Claude Code PreToolUse hook for #797.

Reads the hook JSON on stdin and blocks direct Bash invocations that either
build/test through xcodebuild or mutate an iOS Simulator through simctl.
Every simple command in a compound shell command is checked independently:
the words `mac_lease.py` in an echo/comment do not authenticate a later
unleased command. Read-only inspection commands and commands actually wrapped
by mac_lease.py pass through. Shell scripts can still hide commands from a
text hook; the runtime foreign-xcodebuild detection in mac_lease.py is the
second layer for that gap.
"""
from __future__ import annotations

import json
import re
import shlex
import sys
from pathlib import Path

XCODEBUILD_ACTIONS = {
    "build", "build-for-testing", "test", "test-without-building", "archive",
}
XCODEBUILD_READ_ONLY = {
    "-version", "-list", "-showsdks", "-showdestinations",
    "-showbuildsettings", "-help",
}
SIMCTL_MUTATIONS = {
    "boot", "shutdown", "erase", "install", "uninstall", "create",
    "delete", "clone", "openurl", "launch", "terminate",
}
SIMCTL_READ_ONLY = {
    "list", "listapps", "io", "get_app_container", "getenv",
    "diagnose", "help",
}
ASSIGNMENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\+)?=")
SEPARATORS = {
    ";", "&", "|", "&&", "||", "(", ")", "{", "}", "if", "then", "else",
    "elif", "fi", "for", "while", "until", "do", "done", "case", "esac",
}


def shell_tokens(command: str) -> list[str]:
    try:
        lex = shlex.shlex(command, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        lex.commenters = "#"
        return list(lex)
    except ValueError:
        # A hook must not become an approval oracle for malformed shell: fail
        # closed only when a restricted tool visibly appears in the raw text.
        return command.split()


def shell_parse_failed(command: str) -> bool:
    try:
        lex = shlex.shlex(command, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        lex.commenters = "#"
        list(lex)
        return False
    except ValueError:
        return True


def command_segments(tokens: list[str]) -> list[list[str]]:
    segments = []
    current = []
    for token in tokens:
        if token in SEPARATORS or token in {"$", "`"}:
            if current:
                segments.append(current)
                current = []
            continue
        # Backticks are not shell punctuation to shlex. Treat delimiters inside
        # a token as separators too; this catches simple `xcodebuild test`
        # substitutions without pretending to be a complete shell parser.
        pieces = re.split(r"[`]", token)
        for i, piece in enumerate(pieces):
            if piece:
                current.append(piece)
            if i + 1 < len(pieces):
                segments.append(current)
                current = []
    if current:
        segments.append(current)
    return [segment for segment in segments if segment]


def executable_index(segment: list[str]) -> int | None:
    i = 0
    while i < len(segment) and ASSIGNMENT_RE.match(segment[i]):
        i += 1
    # `/usr/bin/env VAR=x cmd` is another common spelling of the same form.
    if i < len(segment) and Path(segment[i]).name == "env":
        i += 1
        while i < len(segment) and (ASSIGNMENT_RE.match(segment[i])
                                    or segment[i].startswith("-")):
            i += 1
    return i if i < len(segment) else None


def executable_and_args(segment: list[str]) -> tuple[str, list[str]]:
    index = executable_index(segment)
    if index is None:
        return "", []
    exe = Path(segment[index]).name
    args = segment[index + 1:]
    # xcrun is a launcher: inspect the executable it launches rather than
    # treating xcrun itself as the operation. Options may precede the tool
    # (`xcrun --run simctl ...`, `xcrun --sdk iphoneos xcodebuild ...`).
    if exe == "xcrun" and args:
        i = 0
        takes_value = {"--sdk", "--toolchain"}
        while i < len(args):
            token = args[i]
            if token in takes_value:
                i += 2
            elif token.startswith("--sdk=") or token.startswith("--toolchain="):
                i += 1
            elif token.startswith("-"):
                i += 1
            else:
                break
        if i < len(args):
            exe = Path(args[i]).name
            args = args[i + 1:]
        else:
            exe = ""
            args = []
    return exe, args


def is_lease_entry(exe: str, args: list[str]) -> bool:
    if exe in {"mac_lease", "mac_lease.py"}:
        return True
    if exe in {"python", "python3"} or re.fullmatch(r"python\d(?:\.\d+)?", exe):
        for arg in args:
            if arg.endswith("mac_lease.py"):
                return True
            if not arg.startswith("-"):
                return False
    return False


def xcodebuild_objection(args: list[str]) -> bool:
    words = [Path(arg).name if arg.startswith("./") else arg for arg in args]
    if any(arg in XCODEBUILD_ACTIONS for arg in words):
        return True
    # -showBuildSettings is case-insensitive here because the public spelling
    # is camel-case while the table names it in that spelling; all other flags
    # are already lower-case.
    lowered = {arg.lower() for arg in words}
    if lowered & XCODEBUILD_READ_ONLY:
        return False
    # With no explicit read-only operation xcodebuild performs its default
    # build action.
    return True


def simctl_operation(args: list[str]) -> tuple[str, list[str]]:
    # simctl accepts global options such as --set before the operation. Skip
    # simple flags and their values conservatively; unrecognized forms remain
    # blocked because they are not in the read-only table.
    i = 0
    while i < len(args) and args[i].startswith("-"):
        if args[i] == "--set":
            i += 2
        else:
            i += 1
    if i >= len(args):
        return "help", []
    return args[i], args[i + 1:]


def simctl_objection(args: list[str]) -> bool:
    op, rest = simctl_operation(args)
    if op in SIMCTL_MUTATIONS:
        return True
    if op in SIMCTL_READ_ONLY:
        return False
    if op == "bootstatus":
        return "-b" in rest
    if op == "spawn":
        # Only `spawn <device> log` is read-only enough for the C9 exception
        # table. spawn can otherwise execute arbitrary code on the device.
        return not (len(rest) >= 2 and rest[1] == "log")
    # Anything not enumerated by the issue is not passed through.
    return True


def segment_objection(segment: list[str], depth=0) -> str | None:
    exe, args = executable_and_args(segment)
    if not exe:
        return None
    if is_lease_entry(exe, args):
        return None
    if exe in {"sh", "bash", "zsh"} and depth < 4:
        for i, arg in enumerate(args[:-1]):
            if arg == "-c":
                nested = shell_tokens(args[i + 1])
                for part in command_segments(nested):
                    why = segment_objection(part, depth + 1)
                    if why:
                        return why
        return None
    if exe == "xcodebuild" and xcodebuild_objection(args):
        return "direct xcodebuild build/test"
    if exe == "simctl" and simctl_objection(args):
        return "direct simctl state change"
    return None


def objection(command: str) -> str | None:
    for segment in command_segments(shell_tokens(command)):
        why = segment_objection(segment)
        if why:
            return why
    # If parsing failed or substitution hid spacing, fail closed on an obvious
    # restricted invocation rather than treating unparseable shell as clean.
    # Do not apply that fallback to ordinary text such as `echo xcodebuild
    # test`: the executable parse already proved that xcodebuild is data there,
    # not an invocation.
    hidden_or_unparseable = ("`" in command or "$(" in command
                             or shell_parse_failed(command))
    if hidden_or_unparseable and \
            re.search(r"(?:^|[/\s`$(])xcodebuild(?:\s|$)", command) and \
            re.search(r"(?:^|\s)(?:build|build-for-testing|test|test-without-building|archive)(?:\s|$|`|\))", command):
        for segment in command_segments(shell_tokens(command)):
            exe, args = executable_and_args(segment)
            if is_lease_entry(exe, args):
                return None
        return "direct xcodebuild build/test"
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
        "open-simulator.sh, sim-gesture-battery.sh, reader-sync/verify.py), "
        "which enter the lease themselves.\n"
        "Do not create or clone a simulator inside an agent command. Prepare one "
        "outside the lease with xcrun simctl create <name> <device-type> "
        "<runtime> (manual setup), or pass an existing UDID/name.\n"
        "Read-only simctl/xcodebuild inspection commands are allowed.\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
