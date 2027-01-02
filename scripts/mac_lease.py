#!/usr/bin/env python3
"""mac_lease.py — per-user serialization for scarce Mac resources (#797).

One daemonless entry point coordinates Simulator use, performance
measurements, DerivedData bookkeeping, and low-disk backpressure across
worktrees. State lives outside any checkout (default
``~/.bookq/mac-lease``) while device exclusion uses the #596/#597
``/tmp/bookq-sim-owners/u<uid>`` flock files.

The implementation deliberately uses only the Python standard library so
shell scripts can invoke it before uv/dependency setup.
"""
from __future__ import annotations

import argparse
import contextlib
import ctypes
import datetime as _datetime
import errno
import fcntl
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

EX_TEMPFAIL = 75
EXIT_MEASURE_DISTURBED = 3


def refused_start_exit_code() -> int:
    try:
        return int(os.environ.get("BOOKQ_MAC_LEASE_REFUSED_EXIT", "1"))
    except ValueError:
        return 1

UDID_RE = re.compile(
    r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-"
    r"[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
XCODEBUILD_ACTION_RE = re.compile(
    r"(?:^|\s)(?:build|build-for-testing|test|test-without-building|archive)(?:\s|$)")

ENV_HOME = "BOOKQ_MAC_LEASE_HOME"
ENV_OWNER_DIR = "BOOKQ_MAC_LEASE_OWNER_DIR"
ENV_DERIVED_ROOT = "BOOKQ_MAC_LEASE_DERIVED_ROOT"
ENV_POLL = "BOOKQ_MAC_LEASE_POLL_INTERVAL"
ENV_ID = "BOOKQ_MAC_LEASE_ID"
ENV_DEVICE_KEYS = "BOOKQ_MAC_LEASE_DEVICE_KEYS"
ENV_DEVICE_INPUTS = "BOOKQ_MAC_LEASE_DEVICES"
ENV_DEVICE_UDIDS = "BOOKQ_MAC_LEASE_DEVICE_UDIDS"
ENV_MEASURE = "BOOKQ_MAC_LEASE_MEASURE"
ENV_CHILD_PID = "BOOKQ_MAC_LEASE_CHILD_PID"
ENV_LEASE_FDS = "BOOKQ_MAC_LEASE_FDS"
ENV_REAL_XCRUN = "BOOKQ_MAC_LEASE_REAL_XCRUN"
ENV_REAL_XCODEBUILD = "BOOKQ_MAC_LEASE_REAL_XCODEBUILD"


def state_home() -> Path:
    return Path(os.environ.get(
        ENV_HOME, str(Path.home() / ".bookq" / "mac-lease"))).expanduser()


def owner_dir() -> Path:
    return Path(os.environ.get(
        ENV_OWNER_DIR, f"/tmp/bookq-sim-owners/u{os.getuid()}")).expanduser()


def derived_root() -> Path:
    # DERIVED_DATA_PATH is one build output, not the root that contains all
    # outputs. Treating it as the root makes that exact output undeletable,
    # which defeats low-disk cleanup precisely when reusing the customary
    # ios-ui-test/ios-perf-turns path could reclaim several GiB.
    return Path(os.environ.get(
        ENV_DERIVED_ROOT,
        str(Path.home() / "Library" / "Developer" / "Xcode" / "DerivedData"))
    ).expanduser()


def poll_interval() -> float:
    try:
        return max(0.02, float(os.environ.get(ENV_POLL, "0.5")))
    except ValueError:
        return 0.5


def stale_days() -> float:
    try:
        return float(os.environ.get("BOOKQ_STALE_DAYS", "7"))
    except ValueError:
        return 7.0


def min_free_bytes() -> int:
    try:
        gib = float(os.environ.get("BOOKQ_MIN_FREE_GB", "25"))
    except ValueError:
        gib = 25.0
    return int(gib * 1024 ** 3)


def now_iso() -> str:
    return _datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def ensure_state_dirs(home: Path) -> None:
    for sub in (home, home / "queue", home / "active", home / "derived",
                home / "shims"):
        sub.mkdir(parents=True, exist_ok=True)


def atomic_write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=path.name + ".")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(payload, f, sort_keys=True)
            f.write("\n")
        os.replace(tmp, path)
    finally:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass


def read_json(path: Path):
    try:
        data = json.loads(path.read_text())
        return data if isinstance(data, dict) else None
    except Exception:
        return None


class GlobalLock:
    def __init__(self, home: Path):
        self.home = home
        self.fd = None

    def __enter__(self):
        ensure_state_dirs(self.home)
        self.fd = os.open(str(self.home / "state.lock"),
                          os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(self.fd, fcntl.LOCK_EX)
        return self

    def __exit__(self, exc_type, exc, tb):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


def pid_alive(pid) -> bool:
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return False
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    # A zombie still answers kill(pid, 0) but cannot hold a queue place in
    # any useful sense. Linux CI exposes the state directly; on macOS the
    # parent normally reaps promptly, and active ownership is lock-based
    # rather than pid-based in either case.
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
        state = stat.rsplit(")", 1)[1].split()[0]
        if state == "Z":
            return False
    except Exception:
        pass
    return True


def safe_unlink(path: Path) -> None:
    try:
        path.unlink()
    except FileNotFoundError:
        pass
    except OSError:
        pass


def next_sequence_locked(home: Path) -> int:
    seq_path = home / "sequence"
    seq = 0
    try:
        seq = int(seq_path.read_text().strip())
    except Exception:
        existing = []
        for d in (home / "queue", home / "active"):
            for p in d.glob("*.json"):
                data = read_json(p)
                if data:
                    try:
                        existing.append(int(data.get("seq", 0)))
                    except Exception:
                        pass
        seq = max(existing, default=0)
    seq += 1
    try:
        seq_path.write_text(str(seq) + "\n")
    except OSError:
        pass
    return seq


def queue_entries_locked(home: Path):
    entries = []
    qdir = home / "queue"
    for path in sorted(qdir.glob("*.json")):
        data = read_json(path)
        if data is None or not pid_alive(data.get("pid")):
            safe_unlink(path)
            continue
        data["_path"] = path
        entries.append(data)
    entries.sort(key=lambda e: (int(e.get("seq", 0)), str(e.get("lease_id"))))
    return entries


def active_lock_path(home: Path, lease_id: str) -> Path:
    safe = re.sub(r"[^A-Za-z0-9_.-]", "_", lease_id)
    return home / "active" / f"{safe}.lock"


def refresh_active_locked(home: Path):
    active = []
    adir = home / "active"
    for path in sorted(adir.glob("*.json")):
        data = read_json(path)
        if data is None:
            safe_unlink(path)
            continue
        lease_id = str(data.get("lease_id") or path.stem)
        lock = active_lock_path(home, lease_id)
        stale = False
        if not lock.exists():
            stale = True
        else:
            try:
                fd = os.open(str(lock), os.O_RDWR)
            except OSError:
                stale = True
            else:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    stale = True
                except OSError:
                    stale = False
                os.close(fd)
                if stale:
                    # Python grandchildren normally close the inherited flock
                    # fds even when their shell parents do not. If every fd
                    # holder (including a SIGKILLed fd guard) is gone, the
                    # supervised process group is still the authoritative sign
                    # that command descendants remain and must keep the lease.
                    try:
                        pgid = int(data.get("command_pgid") or 0)
                    except (TypeError, ValueError):
                        pgid = 0
                    if pgid > 0 and process_group_exists(pgid):
                        stale = False
        if stale:
            # The flock files themselves must stay in place: unlinking a lock
            # pathname can split future users onto different inodes. The
            # display json belongs to this dead lease, though, and would
            # otherwise make stale ownership look current to human readers.
            for key in data.get("device_keys") or []:
                _lock_path, info = device_lock_paths(str(key))
                owner = read_json(info)
                if owner and owner.get("lease_id") == lease_id:
                    safe_unlink(info)
            safe_unlink(path)
            safe_unlink(lock)
        else:
            data["_path"] = path
            active.append(data)
    active.sort(key=lambda e: (int(e.get("seq", 0)), str(e.get("lease_id"))))
    return active


def is_udid(value: str) -> bool:
    return bool(UDID_RE.match(value or ""))


class DeviceResolutionError(RuntimeError):
    pass


def simulator_preparation_help(inventory) -> str:
    names = sorted(inventory[1]) if inventory else []
    if names:
        available = "available simulators: " + ", ".join(names)
    else:
        available = "no simulators are currently defined"
    return (available + ". Prepare the device outside the lease, for example: "
            "xcrun simctl create <name> <device-type> <runtime> (or #749's "
            "scripts/ios_sim.py udid iphone when available), then pass "
            "--device <name-or-UDID>")


def canonical_device(device: str) -> tuple[str, str | None]:
    inventory = simulator_inventory()
    if inventory is None:
        raise DeviceResolutionError(
            f"not starting: could not list simulators for --device {device!r}")
    by_udid, by_name = inventory
    if is_udid(device):
        udid = device.upper()
        if udid in by_udid:
            return "udid:" + udid, udid
        raise DeviceResolutionError(
            f"not starting: simulator UDID {udid} does not exist; "
            + simulator_preparation_help(inventory))
    matches = sorted(by_name.get(device, []))
    if len(matches) == 1:
        udid = matches[0]
        return "udid:" + udid, udid
    if len(matches) > 1:
        raise DeviceResolutionError(
            f"not starting: simulator name {device!r} is ambiguous; "
            f"use one of these UDIDs: {', '.join(matches)}")
    raise DeviceResolutionError(
        f"not starting: simulator {device!r} does not exist; "
        + simulator_preparation_help(inventory))


def device_lock_paths(key: str) -> tuple[Path, Path]:
    owner = owner_dir()
    if key.startswith("udid:"):
        base = key.split(":", 1)[1]
    else:
        base = "name-" + hashlib.sha256(key.encode()).hexdigest()
    return owner / f"{base}.lock", owner / f"{base}.json"


class ProcessScanError(RuntimeError):
    pass


class LeaseStartError(RuntimeError):
    pass


def process_table():
    """Return [{pid,ppid,command}] using the machine's ps(1).

    Tests put a fake ps first in PATH; the parser intentionally accepts the
    portable ``pid=,ppid=,command=`` format only. Scan failure is never the
    same as an empty process table: callers that judge foreign xcodebuild or
    deletion safety must fail closed instead.
    """
    try:
        cp = subprocess.run(
            ["ps", "-ww", "-axo", "pid=,ppid=,command="], text=True,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=3)
    except Exception as e:
        raise ProcessScanError(f"process scan failed: {e}") from e
    if cp.returncode != 0:
        raise ProcessScanError(f"process scan exited {cp.returncode}")
    out = []
    for line in cp.stdout.splitlines():
        m = re.match(r"^\s*(\d+)\s+(\d+)\s+(.*)$", line)
        if m:
            out.append({"pid": int(m.group(1)), "ppid": int(m.group(2)),
                        "command": m.group(3)})
    return out


def system_ps_is_default() -> bool:
    """Whether PATH's ps is the platform ps rather than a test replacement."""
    path = shutil.which("ps")
    if not path:
        return False
    try:
        return os.path.realpath(path) in {"/bin/ps", "/usr/bin/ps"}
    except OSError:
        return False


class ProcBsdShortInfo(ctypes.Structure):
    _fields_ = [
        ("pid", ctypes.c_uint32), ("ppid", ctypes.c_uint32),
        ("pgid", ctypes.c_uint32), ("status", ctypes.c_uint32),
        ("comm", ctypes.c_char * 16), ("flags", ctypes.c_uint32),
        ("uid", ctypes.c_uint32), ("gid", ctypes.c_uint32),
        ("ruid", ctypes.c_uint32), ("rgid", ctypes.c_uint32),
        ("svuid", ctypes.c_uint32), ("svgid", ctypes.c_uint32),
        ("rfu", ctypes.c_uint32),
    ]


def darwin_kernel_process_entries():
    """Return {pid: {pid,ppid,comm}} through libproc, without spawning ps."""
    try:
        lib = ctypes.CDLL(None, use_errno=True)
        capacity = 1024
        while True:
            pids = (ctypes.c_int * capacity)()
            count = lib.proc_listallpids(pids, ctypes.sizeof(pids))
            if count <= 0:
                raise ProcessScanError(
                    f"kernel process scan failed: errno {ctypes.get_errno()}")
            if count < capacity:
                break
            capacity = count + 128
        out = {}
        info = ProcBsdShortInfo()
        pathbuf = ctypes.create_string_buffer(4096)
        for pid in pids[:count]:
            if pid <= 0:
                continue
            ctypes.set_errno(0)
            size = lib.proc_pidinfo(pid, 13, 0, ctypes.byref(info),
                                    ctypes.sizeof(info))
            if size == ctypes.sizeof(info):
                comm = info.comm.split(b"\0", 1)[0].decode("utf-8", "replace")
                ctypes.memset(pathbuf, 0, len(pathbuf))
                path = ""
                if lib.proc_pidpath(pid, pathbuf, len(pathbuf)) > 0:
                    path = pathbuf.value.decode("utf-8", "replace")
                out[int(info.pid)] = {
                    "pid": int(info.pid), "ppid": int(info.ppid), "comm": comm,
                    "exe": path,
                }
                continue
            err = ctypes.get_errno()
            if size == 0 and err in (0, errno.ESRCH):
                continue
            raise ProcessScanError(
                f"kernel process scan failed for pid {pid}: errno {err}")
        return out
    except ProcessScanError:
        raise
    except Exception as e:
        raise ProcessScanError(f"kernel process scan failed: {e}") from e


def linux_kernel_process_entries():
    """Return {pid: {pid,ppid,comm}} from procfs, without spawning ps."""
    out = {}
    try:
        children = list(Path("/proc").iterdir())
    except Exception as e:
        raise ProcessScanError(f"kernel process scan failed: {e}") from e
    for child in children:
        if not child.name.isdigit():
            continue
        try:
            text = (child / "stat").read_text()
        except FileNotFoundError:
            continue
        except Exception as e:
            raise ProcessScanError(
                f"kernel process scan failed for pid {child.name}: {e}") from e
        try:
            left = text.index("(")
            right = text.rindex(")")
            comm = text[left + 1:right]
            rest = text[right + 2:].split()
            pid = int(child.name)
            try:
                exe = os.readlink(child / "exe")
            except (FileNotFoundError, PermissionError, OSError):
                exe = ""
            out[pid] = {"pid": pid, "ppid": int(rest[1]), "comm": comm,
                        "exe": exe}
        except (ValueError, IndexError) as e:
            raise ProcessScanError(
                f"kernel process scan could not parse pid {child.name}") from e
    return out


def kernel_process_entries():
    """Fast kernel process identity scan, or None when unsupported.

    A replacement ps first in PATH is part of the test contract. In that
    shape the legacy ps parser must remain the observation surface; the fast
    kernel scan is only for real machines using the platform ps.
    """
    if not system_ps_is_default():
        return None
    if sys.platform == "darwin":
        return darwin_kernel_process_entries()
    if Path("/proc").is_dir():
        return linux_kernel_process_entries()
    return None


class ProcessScanner:
    """Per-lease xcodebuild scan cache honoring C17's one-second spacing.

    The timestamp is taken when a scan finishes, not when it starts. Queue
    polling itself may be faster for responsiveness without turning each
    waiter into a continuous process-table scanner.
    """

    def __init__(self, interval=1.0):
        self.interval = max(1.0, interval)
        self.finished_at = 0.0
        self.cached_foreign = []
        self.cached_error = None

    def scan(self, active_entries, *, force=False):
        now = time.monotonic()
        if self.finished_at and now - self.finished_at < self.interval:
            if not force:
                return self.cached_foreign, self.cached_error
            # C6 requires one final read after command exit, but C17 still
            # applies to that read: wait out the remainder of the one-second
            # spacing instead of making the final audit a loophole.
            time.sleep(self.interval - (now - self.finished_at))
        try:
            self.cached_foreign = foreign_xcodebuild(active_entries)
            self.cached_error = None
        except ProcessScanError as e:
            self.cached_foreign = []
            self.cached_error = e
        self.finished_at = time.monotonic()
        return self.cached_foreign, self.cached_error


def executable_from_command(command: str) -> str:
    """Best-effort executable path for a ps args line.

    macOS ps prints argv without shell quoting, so a path containing spaces is
    inherently ambiguous. Prefer the first existing executable prefix (a real
    `/bin/sh` must win over a later xcodebuild argument). Fall back to the
    first token for the simple and fake-process cases.
    """
    text = command.strip()
    if not text:
        return ""
    parts = text.split()
    if not parts:
        return ""
    if "/" not in parts[0]:
        return parts[0]
    for count in range(1, len(parts) + 1):
        candidate = " ".join(parts[:count])
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return parts[0]


def xcodebuild_is_work(proc) -> bool:
    exe = proc.get("exe") or executable_from_command(proc.get("command", ""))
    if os.path.basename(exe) != "xcodebuild":
        return False
    command = proc.get("command", "")
    # A waiting lease has the child xcodebuild invocation in its argv; it is
    # queue metadata, not a running build. The actual xcodebuild child does
    # not contain mac_lease.py in its own command line.
    if "mac_lease.py" in command:
        return False
    read_only_flags = {"-version", "-list", "-showsdks",
                       "-showBuildSettings", "-showdestinations", "-help"}
    if XCODEBUILD_ACTION_RE.search(command):
        return True
    if read_only_flags & set(command.split()):
        return False
    # No explicit action means xcodebuild performs its default build action.
    return True


def simulator_inventory():
    """Return (by_udid, by_name), or None when the host cannot enumerate sims."""
    xcrun = shutil.which("xcrun")
    if not xcrun:
        return None
    try:
        cp = subprocess.run(
            [xcrun, "simctl", "list", "devices", "-j"],
            text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=8)
    except Exception:
        return None
    if cp.returncode != 0:
        return None
    try:
        data = json.loads(cp.stdout)
    except Exception:
        return None
    by_udid = {}
    by_name = {}
    for devices in (data.get("devices") or {}).values():
        for dev in devices or []:
            udid = dev.get("udid")
            name = dev.get("name")
            if is_udid(udid or ""):
                by_udid[str(udid).upper()] = name
            if name and udid:
                by_name.setdefault(str(name), set()).add(str(udid).upper())
    return by_udid, by_name


def xcodebuild_destination_scope(command: str, inventory):
    """Classify a working xcodebuild as device-scoped, measurement-only, or all.

    Unidentified build/test invocations are the most conservative case. An
    explicit generic destination or physical device affects only measurements;
    a resolvable simulator id/name affects that simulator and measurements.
    """
    keys = set()
    saw_destination_token = False
    saw_explicit_real = False

    ids = [m.group(1).upper()
           for m in re.finditer(r"\bid=([0-9A-Fa-f-]{36})\b", command)]
    if ids:
        saw_destination_token = True
    by_udid = by_name = None
    if inventory:
        by_udid, by_name = inventory
    for udid in ids:
        if by_udid is not None and udid in by_udid:
            keys.add("udid:" + udid)
        elif by_udid is not None:
            saw_explicit_real = True
        # Without a simulator inventory an id cannot be classified at all;
        # leave keys empty so the conservative all-device rule below applies.

    if by_name:
        for name, udids in by_name.items():
            pattern = r"(?:^|[,\s])name=" + re.escape(name) + r"(?:\s|,|$)"
            if re.search(pattern, command):
                saw_destination_token = True
                if len(udids) == 1:
                    keys.add("udid:" + next(iter(udids)))
    elif re.search(r"\bname=[^,\s]+", command):
        saw_destination_token = True

    if re.search(r"\bname=", command) or re.search(r"\bid=", command):
        saw_destination_token = True
    if keys:
        # Parallel-testing destinations can mix generic/real destinations with
        # concrete simulators. The concrete simulator intersection still must
        # serialize ordinary runs for that device; measurement waits either way.
        return "devices", sorted(keys)
    if "generic/" in command:
        return "measurement", []
    if saw_explicit_real:
        return "measurement", []
    if saw_destination_token or XCODEBUILD_ACTION_RE.search(command):
        return "all", []
    return "all", []


def foreign_scope_details(candidates):
    if not candidates:
        return []
    inventory = simulator_inventory()
    foreign = []
    for proc in candidates:
        scope, keys = xcodebuild_destination_scope(proc["command"], inventory)
        foreign.append({**proc, "devices": keys, "scope": scope})
    return foreign


def foreign_xcodebuild_kernel(active_entries, entries):
    ppid = {pid: row["ppid"] for pid, row in entries.items()}
    active_roots = set()
    for entry in active_entries:
        for key in ("pid", "child_pid"):
            try:
                active_roots.add(int(entry.get(key)))
            except (TypeError, ValueError):
                pass

    def managed(pid: int) -> bool:
        seen = set()
        cur = pid
        while cur and cur not in seen:
            if cur in active_roots:
                return True
            seen.add(cur)
            cur = ppid.get(cur, 0)
        return False

    candidate_pids = [
        pid for pid, row in entries.items()
        if os.path.basename(row.get("exe") or row.get("comm", "")) == "xcodebuild"
        and not managed(pid)
    ]
    if not candidate_pids:
        return []

    # Command lines are needed only to classify a foreign xcodebuild (read-
    # only versus work, and which destination). In the common measurement
    # case every xcodebuild is lease-managed, so no ps child is spawned here.
    procs = process_table()
    by_pid = {proc["pid"]: proc for proc in procs}
    candidates = []
    for pid in candidate_pids:
        proc = by_pid.get(pid)
        if proc is not None and xcodebuild_is_work(proc):
            candidates.append(proc)
    return foreign_scope_details(candidates)


def foreign_xcodebuild(active_entries):
    entries = kernel_process_entries()
    if entries is not None:
        return foreign_xcodebuild_kernel(active_entries, entries)

    procs = process_table()
    ppid = {p["pid"]: p["ppid"] for p in procs}
    active_roots = set()
    for entry in active_entries:
        for key in ("pid", "child_pid"):
            try:
                active_roots.add(int(entry.get(key)))
            except (TypeError, ValueError):
                pass

    def managed(pid: int) -> bool:
        seen = set()
        cur = pid
        while cur and cur not in seen:
            if cur in active_roots:
                return True
            seen.add(cur)
            cur = ppid.get(cur, 0)
        return False

    candidates = [
        proc for proc in procs
        if xcodebuild_is_work(proc) and not managed(proc["pid"])
    ]
    return foreign_scope_details(candidates)


def overlapping(a, b) -> bool:
    return bool(set(a or []) & set(b or []))


def queue_position(entries, lease_id: str) -> int:
    for i, entry in enumerate(entries, 1):
        if entry.get("lease_id") == lease_id:
            return i
    return 0


def eligibility_locked(home: Path, entry: dict, foreign, scan_error):
    entries = queue_entries_locked(home)
    active = refresh_active_locked(home)
    keys = entry.get("device_keys") or []
    measure = bool(entry.get("measure"))
    blockers = []
    if scan_error is not None:
        blockers.append({"kind": "process-scan", "error": scan_error})

    for proc in foreign:
        foreign_keys = proc.get("devices") or []
        # C5 is device-scoped for ordinary runs: an explicit destination on
        # another simulator must not erase C2 parallelism. Measurements are
        # CPU-sensitive and always wait. An xcodebuild whose device cannot be
        # determined (for example one hidden in an .xctestrun) is treated
        # conservatively as touching every device.
        scope = proc.get("scope") or ("devices" if foreign_keys else "all")
        if (measure or scope == "all"
                or (scope == "devices" and overlapping(keys, foreign_keys))):
            blockers.append({"kind": "foreign-xcodebuild", "process": proc})

    for other in entries:
        if other.get("lease_id") == entry.get("lease_id"):
            continue
        try:
            earlier = int(other.get("seq", 0)) < int(entry.get("seq", 0))
        except Exception:
            earlier = False
        if not earlier:
            continue
        other_keys = other.get("device_keys") or []
        if other.get("measure"):
            blockers.append({"kind": "queued-measurement", "entry": other})
        elif measure or overlapping(keys, other_keys):
            # One ordering rule covers C1-C3: an execution starts only when
            # it conflicts with no earlier queue entry. Measurements conflict
            # with everything; ordinary runs conflict on shared devices.
            blockers.append({"kind": "queued-device", "entry": other})

    for current in active:
        if measure or current.get("measure") or \
                overlapping(keys, current.get("device_keys") or []):
            blockers.append({"kind": "active", "entry": current})

    return not blockers, blockers, entries, active


def short(text: str, limit=110) -> str:
    text = str(text)
    return text if len(text) <= limit else text[:limit - 1] + "…"


def describe_blockers(blockers, entries, own_id) -> str:
    parts = []
    for blocker in blockers[:3]:
        kind = blocker["kind"]
        if kind == "foreign-xcodebuild":
            proc = blocker["process"]
            parts.append(
                f"foreign xcodebuild pid={proc['pid']} ({short(proc['command'], 70)})")
        elif kind == "process-scan":
            parts.append(str(blocker["error"]))
        elif kind == "active":
            e = blocker["entry"]
            parts.append(
                f"active {e.get('worktree')} `{short(e.get('command'), 60)}` "
                f"since {e.get('started_at')}")
        elif kind == "queued-measurement":
            parts.append("an earlier measurement is queued")
        elif kind == "queued-device":
            e = blocker["entry"]
            parts.append(
                f"earlier same-device queue `{short(e.get('command'), 50)}`")
        elif kind == "device-flock":
            e = blocker.get("entry") or blocker
            pid = e.get("pid")
            parts.append(
                f"device flock pid={pid if pid is not None else 'unknown'} "
                f"({short(e.get('command') or 'device flock', 60)})")
    pos = queue_position(entries, own_id)
    return f"position {pos}: " + "; ".join(parts or ["resource busy"])


def device_lock_holder(key: str) -> dict | None:
    """Return the external holder of a device flock, without keeping it.

    flock(2) itself does not expose the owning pid. The bookq owner protocol
    (#597) therefore publishes a sibling JSON file; mac_lease and verify.py
    both write it. A raw foreign flock can still be detected as busy, but its
    pid may be null.
    """
    lock, info = device_lock_paths(key)
    try:
        fd = os.open(str(lock), os.O_RDWR)
    except FileNotFoundError:
        return None
    except OSError:
        return {"kind": "device-flock", "pid": None,
                "command": "device flock", "worktree": "unknown"}
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            owner = read_json(info) or {}
            return {
                "kind": "device-flock",
                "pid": owner.get("pid"),
                "command": owner.get("label") or "device flock",
                "worktree": owner.get("worktree") or "outside mac_lease",
                "lease_id": owner.get("lease_id"),
                "started_at": owner.get("acquired_at"),
            }
        # The probe held the flock only for this instant; closing fd releases it.
        return None
    finally:
        try:
            os.close(fd)
        except OSError:
            pass


def publish_owner_json(path: Path, payload: dict) -> None:
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=path.name + ".")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(payload, f, sort_keys=True)
            f.write("\n")
        os.replace(tmp, path)
    finally:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass


class Lease:
    def __init__(self, home: Path, entry: dict, active_fd: int,
                 device_fds: dict[str, int]):
        self.home = home
        self.meta = dict(entry)
        self.active_fd = active_fd
        self.device_fds = device_fds
        self.released = False

    def release(self) -> None:
        if self.released:
            return
        self.released = True
        lease_id = self.meta["lease_id"]
        try:
            pgid = int(self.meta.get("command_pgid") or 0)
        except (TypeError, ValueError):
            pgid = 0
        orphan_tree = bool(pgid and process_group_exists(pgid))
        with GlobalLock(self.home):
            if not orphan_tree:
                safe_unlink(self.home / "active" / f"{lease_id}.json")
                for key in list(self.device_fds):
                    _lock, info = device_lock_paths(key)
                    owner = read_json(info)
                    if owner and owner.get("pid") == os.getpid():
                        safe_unlink(info)
            for fd in list(self.device_fds.values()):
                try:
                    os.close(fd)
                except OSError:
                    pass
            self.device_fds = {}
            try:
                os.close(self.active_fd)
            except OSError:
                pass
            if not orphan_tree:
                safe_unlink(active_lock_path(self.home, lease_id))


def allocate_entry(home: Path, devices, device_keys, udids, command,
                   measure: bool, label: str | None, derived):
    ensure_state_dirs(home)
    cwd = Path.cwd()
    with GlobalLock(home):
        seq = next_sequence_locked(home)
        lease_id = f"{int(time.time())}-{os.getpid()}-{uuid.uuid4().hex[:10]}"
        entry = {
            "lease_id": lease_id,
            "seq": seq,
            "pid": os.getpid(),
            "devices": devices,
            "device_keys": device_keys,
            "device_udids": udids,
            "measure": measure,
            "command": shlex.join([str(x) for x in command]),
            "label": label or (Path(str(command[0])).name if command else "command"),
            "cwd": str(cwd),
            "worktree": detect_worktree(cwd),
            "created_at": now_iso(),
            "created_ts": time.time(),
            "derived_data": derived,
        }
        atomic_write_json(home / "queue" / f"{lease_id}.json", entry)
    return entry


def acquire_lease(home: Path, entry: dict, no_wait=False) -> Lease | None:
    keys = sorted(set(entry.get("device_keys") or []))
    printed = False
    last_print = 0.0
    owner_dir().mkdir(parents=True, exist_ok=True)

    scanner = ProcessScanner()
    while True:
        with GlobalLock(home):
            active_snapshot = refresh_active_locked(home)
        # Process scanning is deliberately outside the state lock.
        # ProcessScanner also spaces completed scans by at least one second
        # even though queue polling below is faster for responsiveness.
        foreign, scan_error = scanner.scan(active_snapshot)
        if scan_error is not None:
            safe_unlink(home / "queue" / f"{entry['lease_id']}.json")
            raise LeaseStartError(
                "not starting: could not read the process list "
                f"({scan_error}); if this is Claude Code's sandbox, run the "
                "command outside the sandbox")
        with GlobalLock(home):
            eligible, blockers, entries, _active = eligibility_locked(
                home, entry, foreign, scan_error)
            if eligible:
                device_fds: dict[str, int] = {}
                failed = False
                failed_info = None
                for key in keys:
                    lock, info = device_lock_paths(key)
                    try:
                        fd = os.open(str(lock), os.O_RDWR | os.O_CREAT, 0o644)
                    except OSError:
                        failed = True
                        failed_info = info
                        break
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except OSError:
                        os.close(fd)
                        failed = True
                        failed_info = info
                        break
                    device_fds[key] = fd
                if failed:
                    for fd in device_fds.values():
                        os.close(fd)
                    owner = read_json(failed_info) if failed_info else None
                    blockers = [{"kind": "device-flock", "entry": {
                        "pid": (owner or {}).get("pid"),
                        "worktree": (owner or {}).get("worktree") or "outside mac_lease",
                        "command": (owner or {}).get("label") or "device flock",
                        "started_at": (owner or {}).get("acquired_at") or "unknown"}}]
                else:
                    lease_id = entry["lease_id"]
                    active_lock = active_lock_path(home, lease_id)
                    active_fd = os.open(str(active_lock),
                                        os.O_RDWR | os.O_CREAT, 0o600)
                    fcntl.flock(active_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    active_meta = dict(entry)
                    active_meta["started_at"] = now_iso()
                    active_meta["started_ts"] = time.time()
                    atomic_write_json(home / "active" / f"{lease_id}.json",
                                      active_meta)
                    for key in keys:
                        _lock, info = device_lock_paths(key)
                        publish_owner_json(info, {
                            "pid": os.getpid(),
                            "label": entry.get("label"),
                            "acquired_at": active_meta["started_at"],
                            "lease_id": lease_id,
                            "worktree": entry.get("worktree"),
                            "mechanism": "mac_lease",
                        })
                    safe_unlink(home / "queue" / f"{lease_id}.json")
                    lease = Lease(home, active_meta, active_fd, device_fds)
                    lease.scanner = scanner
                    print(f"mac_lease: acquired {entry.get('label')} "
                          f"on {', '.join(entry.get('devices') or [])}",
                          file=sys.stderr, flush=True)
                    return lease
        if no_wait:
            safe_unlink(home / "queue" / f"{entry['lease_id']}.json")
            print("mac_lease: resource busy; --no-wait: "
                  + describe_blockers(blockers, entries, entry["lease_id"]),
                  file=sys.stderr, flush=True)
            return None
        now = time.monotonic()
        if not printed or now - last_print >= 5.0:
            print("mac_lease: waiting "
                  + describe_blockers(blockers, entries, entry["lease_id"]),
                  file=sys.stderr, flush=True)
            printed = True
            last_print = now
        time.sleep(poll_interval())


def detect_worktree(cwd: Path) -> str:
    try:
        cp = subprocess.run(
            ["git", "-C", str(cwd), "rev-parse", "--show-toplevel"],
            text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=3)
        if cp.returncode == 0 and cp.stdout.strip():
            return str(Path(cp.stdout.strip()).resolve())
    except Exception:
        pass
    return str(cwd.resolve())


def normalize_derived(paths, cwd: Path):
    out = []
    for raw in paths or []:
        p = Path(raw).expanduser()
        if not p.is_absolute():
            p = cwd / p
        s = str(p.resolve(strict=False))
        if s not in out:
            out.append(s)
    return out


def derived_record_path(home: Path, dd: str) -> Path:
    return home / "derived" / (hashlib.sha256(dd.encode()).hexdigest() + ".json")


def register_derived(home: Path, paths, worktree: str, lease_id: str) -> None:
    now = time.time()
    lock_path = home / "derived" / "record.lock"
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with open(lock_path, "a+") as record_lock, GlobalLock(home):
        fcntl.flock(record_lock.fileno(), fcntl.LOCK_EX)
        for dd in paths:
            rp = derived_record_path(home, dd)
            old = read_json(rp) or {}
            worktrees = list(old.get("worktrees") or [])
            for legacy in (old.get("worktree"), old.get("last_worktree")):
                if legacy and legacy not in worktrees:
                    worktrees.append(legacy)
            if worktree and worktree not in worktrees:
                worktrees.append(worktree)
            atomic_write_json(rp, {
                "path": dd,
                "worktree": old.get("worktree") or worktree,
                "last_worktree": worktree,
                "worktrees": worktrees,
                "registered_at": old.get("registered_at") or now,
                "last_used_at": now,
                "lease_id": lease_id,
            })


XCODEBUILD_SHIM = r'''#!/usr/bin/env python3
import fcntl
import hashlib
import json
import os
import re
import sys
import tempfile
import time

real = os.environ.get("BOOKQ_MAC_LEASE_REAL_XCODEBUILD") or "/usr/bin/xcodebuild"
args = sys.argv[1:]
launcher_json = os.environ.pop("BOOKQ_MAC_LEASE_XCRUN_LAUNCHER", None)
launcher = []
if launcher_json:
    try:
        parsed = json.loads(launcher_json)
        if isinstance(parsed, list) and all(isinstance(x, str) for x in parsed):
            launcher = parsed
    except Exception:
        launcher = []

actions = {"build", "build-for-testing", "test", "test-without-building", "archive"}
info_flags = {"-version", "-list", "-showsdks",
              "-showBuildSettings", "-showdestinations", "-help"}
has_action = any(token in actions for token in args)
is_work = has_action or not any(token in info_flags for token in args)

if is_work:
    dd = None
    for i, token in enumerate(args):
        if token == "-derivedDataPath" and i + 1 < len(args):
            dd = args[i + 1]
            break
    if not dd:
        root = (os.environ.get("BOOKQ_MAC_LEASE_DERIVED_ROOT")
                or os.path.expanduser("~/Library/Developer/Xcode/DerivedData"))
        worktree = os.environ.get("BOOKQ_MAC_LEASE_WORKTREE") or os.getcwd()
        digest = hashlib.sha256(worktree.encode()).hexdigest()[:10]
        base = re.sub(r"[^A-Za-z0-9_.-]+", "-", os.path.basename(worktree) or "worktree")
        dd = os.path.join(root, "Bookq-" + base + "-" + digest)
        args += ["-derivedDataPath", dd]
    if not os.path.isabs(dd):
        dd = os.path.abspath(dd)
    # The lease normalizes declared outputs with Path.resolve(). Record the
    # same canonical path here so a home-directory symlink to an external
    # XcodeData volume does not produce two records for one output.
    dd = os.path.realpath(os.path.expanduser(dd))

    home = os.environ.get("BOOKQ_MAC_LEASE_STATE_HOME")
    worktree = os.environ.get("BOOKQ_MAC_LEASE_WORKTREE") or os.getcwd()
    if home:
        derived_dir = os.path.join(home, "derived")
        os.makedirs(derived_dir, exist_ok=True)
        record = os.path.join(
            derived_dir, hashlib.sha256(dd.encode()).hexdigest() + ".json")
        lock_path = os.path.join(derived_dir, "record.lock")
        with open(lock_path, "a+") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            try:
                with open(record) as fh:
                    old = json.load(fh)
            except Exception:
                old = {}
            worktrees = list(old.get("worktrees") or [])
            for legacy in (old.get("worktree"), old.get("last_worktree")):
                if legacy and legacy not in worktrees:
                    worktrees.append(legacy)
            if worktree not in worktrees:
                worktrees.append(worktree)
            now = time.time()
            payload = {
                "path": dd,
                "worktree": old.get("worktree") or worktree,
                "last_worktree": worktree,
                "worktrees": worktrees,
                "registered_at": old.get("registered_at") or now,
                "last_used_at": now,
                "lease_id": os.environ.get("BOOKQ_MAC_LEASE_ID"),
            }
            fd, tmp = tempfile.mkstemp(dir=derived_dir,
                                       prefix=os.path.basename(record) + ".")
            try:
                with os.fdopen(fd, "w") as fh:
                    json.dump(payload, fh, sort_keys=True)
                    fh.write("\n")
                os.replace(tmp, record)
            finally:
                try:
                    os.unlink(tmp)
                except FileNotFoundError:
                    pass

if any(token in {"test", "test-without-building"} for token in args):
    normalized = list(args)
    have_flag = False
    for i, arg in enumerate(normalized):
        if arg == "-parallel-testing-enabled":
            if i + 1 < len(normalized):
                normalized[i + 1] = "NO"
            else:
                normalized.insert(i + 1, "NO")
            have_flag = True
        elif arg.startswith("-parallel-testing-enabled="):
            normalized[i] = "-parallel-testing-enabled"
            if i + 1 >= len(normalized) or normalized[i + 1] != "NO":
                normalized.insert(i + 1, "NO")
            have_flag = True
    if not have_flag:
        normalized += ["-parallel-testing-enabled", "NO"]
    args = normalized
if launcher:
    real_xcrun = os.environ.get("BOOKQ_MAC_LEASE_REAL_XCRUN") or "/usr/bin/xcrun"
    os.execv(real_xcrun, [real_xcrun] + launcher + ["xcodebuild"] + args)
os.execv(real, [real] + args)
'''


XCRUN_SHIM = r'''#!/usr/bin/env python3
import json
import os
import sys

real = os.environ.get("BOOKQ_MAC_LEASE_REAL_XCRUN") or "/usr/bin/xcrun"
args = sys.argv[1:]

# xcrun accepts launcher options before the tool name. Parse them so
# `xcrun --run simctl ...` cannot bypass the no-create/clone or xcodebuild
# shim rules. -f/--find is a query mode rather than a launch; forward it
# untouched or the found tool would be executed instead of printed.
query_mode = False
i = 0
while i < len(args):
    token = args[i]
    if token in ("--sdk", "--toolchain"):
        i += 2
    elif token in ("--find", "-f"):
        query_mode = True
        i += 1
    elif token.startswith("-"):
        i += 1
    else:
        break
if query_mode:
    os.execv(real, [real] + args)
tool = args[i] if i < len(args) else ""
tool_args = args[i + 1:] if i < len(args) else []

j = 0
while j < len(tool_args) and tool_args[j].startswith("-"):
    if tool_args[j] == "--set":
        j += 2
    else:
        j += 1
operation = tool_args[j] if j < len(tool_args) else ""
if tool == "simctl" and operation in ("create", "clone"):
    sys.stderr.write(
        "mac_lease: simctl %s is blocked inside a lease; prepare the device "
        "outside the measurement/test path or use CI provisioning\n" % operation)
    sys.exit(1)
if tool == "xcodebuild":
    sibling = os.path.join(os.path.dirname(os.path.abspath(sys.argv[0])), "xcodebuild")
    # The xcodebuild shim must register DerivedData and force serial testing,
    # but xcrun launcher options such as --sdk/--toolchain still belong to the
    # real xcrun invocation. Hand them across the exec boundary as JSON; the
    # xcodebuild shim consumes and removes this variable before exec.
    os.environ["BOOKQ_MAC_LEASE_XCRUN_LAUNCHER"] = json.dumps(args[:i])
    os.execv(sibling, [sibling] + tool_args)
os.execv(real, [real] + args)
'''


SIMCTL_SHIM = r'''#!/usr/bin/env python3
import os
import sys

# Most scripts invoke simctl through xcrun, but a direct simctl spelling must
# not become a way to create/clone inside a lease simply because PATH was
# arranged differently. Forward ordinary direct calls through the real xcrun.
real = os.environ.get("BOOKQ_MAC_LEASE_REAL_XCRUN") or "/usr/bin/xcrun"
args = sys.argv[1:]
i = 0
while i < len(args) and args[i].startswith("-"):
    if args[i] == "--set":
        i += 2
    else:
        i += 1
operation = args[i] if i < len(args) else ""
if operation in ("create", "clone"):
    sys.stderr.write(
        "mac_lease: simctl %s is blocked inside a lease; prepare the device "
        "outside the measurement/test path or use CI provisioning\n" % operation)
    sys.exit(1)
os.execv(real, [real, "simctl"] + args)
'''


def write_if_changed(path: Path, content: str) -> None:
    try:
        if path.read_text() == content:
            return
    except Exception:
        pass
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=path.name + ".")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(content)
        os.chmod(tmp, 0o755)
        os.replace(tmp, path)
    finally:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass


def prepare_tool_shims(home: Path) -> Path:
    shimdir = home / "shims"
    shimdir.mkdir(parents=True, exist_ok=True)
    write_if_changed(shimdir / "xcodebuild", XCODEBUILD_SHIM)
    write_if_changed(shimdir / "xcrun", XCRUN_SHIM)
    write_if_changed(shimdir / "simctl", SIMCTL_SHIM)
    return shimdir


def lease_child_env(device_keys, devices, udids, measure: bool,
                    home: Path, *, ci=False, nested=False, lease_id=None):
    env = os.environ.copy()
    # Children need the concrete state home even when the parent used the
    # default rather than an explicit BOOKQ_MAC_LEASE_HOME override.
    env[ENV_HOME] = str(home)
    env[ENV_ID] = lease_id or env.get(ENV_ID) or \
        f"{'ci' if ci else 'lease'}-{os.getpid()}-{uuid.uuid4().hex[:8]}"
    env[ENV_DEVICE_KEYS] = ",".join(device_keys)
    env[ENV_DEVICE_INPUTS] = ",".join(devices)
    env[ENV_DEVICE_UDIDS] = ",".join(udids)
    effective_measure = bool(measure) or \
        (nested and os.environ.get(ENV_MEASURE) == "1")
    env[ENV_MEASURE] = "1" if effective_measure else "0"
    # Entry scripts compare this token with PPID. The value alone would be
    # inherited by every descendant; the pid comparison is what distinguishes
    # the immediate child mac_lease just validated from a later nested call.
    env[ENV_CHILD_PID] = str(os.getpid())
    if not ci and not nested:
        # Resolution happens BEFORE prepending the shim dir, so these values
        # are the real tools (or test fakes), never the shims themselves.
        env[ENV_REAL_XCRUN] = shutil.which("xcrun") or "/usr/bin/xcrun"
        env[ENV_REAL_XCODEBUILD] = shutil.which("xcodebuild") or "/usr/bin/xcodebuild"
        shimdir = prepare_tool_shims(home)
        env["PATH"] = str(shimdir) + os.pathsep + env.get("PATH", "")
    return env


def update_child_pid(home: Path, lease: Lease, child_pid: int) -> None:
    lease.meta["child_pid"] = child_pid
    path = home / "active" / f"{lease.meta['lease_id']}.json"
    with GlobalLock(home):
        try:
            current = json.loads(path.read_text())
        except (OSError, json.JSONDecodeError):
            current = dict(lease.meta)
        current["child_pid"] = child_pid
        lease.meta.update(current)
        atomic_write_json(path, current)


def update_command_pgid(home: Path, lease_id: str, pgid: int) -> None:
    """Publish the supervised command's process-group id for C16 validation."""
    path = home / "active" / f"{lease_id}.json"
    with GlobalLock(home):
        try:
            current = json.loads(path.read_text())
        except (OSError, json.JSONDecodeError):
            return
        current["command_pgid"] = pgid
        atomic_write_json(path, current)


class DeferStopSignals:
    """Keep a Python wrapper alive while the supervised command cleans up.

    A caught signal is reset to SIG_DFL across exec(2), so installing these
    handlers in a Python wrapper does not make the leased shell/test command
    ignore terminal interrupts. When ``forward_pid`` is set, the wrapper asks
    its supervisor child to terminate the command process group, but stays
    alive itself until that cleanup has finished.
    """

    def __init__(self):
        self.received = []
        self.forward_pid = None
        self.old_handlers = {}

    def __enter__(self):
        def handler(signum, _frame):
            self.received.append(signum)
            if self.forward_pid:
                try:
                    os.kill(self.forward_pid, signal.SIGTERM)
                except OSError:
                    pass

        for signum in (signal.SIGINT, signal.SIGTERM):
            self.old_handlers[signum] = signal.getsignal(signum)
            signal.signal(signum, handler)
        return self

    def __exit__(self, _exc_type, _exc, _tb):
        for signum, old in self.old_handlers.items():
            signal.signal(signum, old)
        self.old_handlers = {}

    @property
    def interrupted(self) -> bool:
        return bool(self.received)

    def exit_code(self, default: int) -> int:
        if not self.received:
            return default
        return 130 if self.received[0] == signal.SIGINT else 143


def reap_supervised_command_group(home: Path, lease: Lease) -> None:
    """Backstop group reaping if the trusted fd guard dies unexpectedly.

    Normally lease_fd_guard_main performs this wait. If that supervisor is
    SIGKILLed or crashes, the outer lease still must not release the device
    while the command's orphaned process group exists.
    """
    path = home / "active" / f"{lease.meta['lease_id']}.json"
    try:
        meta = json.loads(path.read_text())
        pgid = int(meta.get("command_pgid") or 0)
    except (OSError, json.JSONDecodeError, TypeError, ValueError):
        return
    if pgid > 0:
        lease.meta["command_pgid"] = pgid
        reap_process_group(pgid)


def wait_for_child(home: Path, lease: Lease, proc: subprocess.Popen,
                   measure: bool):
    if not measure:
        rc = proc.wait()
        reap_supervised_command_group(home, lease)
        return rc, False
    disturbed = False
    scanner = getattr(lease, "scanner", None) or ProcessScanner()
    # Measurement is exclusive, so this lease is the only active entry whose
    # descendants may be treated as managed work. Re-reading and probing the
    # lease files twice a second is avoidable interference in the measured
    # process; use the already-published child/root pids for the watch.
    active = [lease.meta]
    while True:
        rc = proc.poll()
        if rc is not None:
            break
        foreign, scan_error = scanner.scan(active)
        if scan_error is not None or foreign:
            # If the measurement could not even be audited for interference,
            # it is not a clean measurement.
            disturbed = True
        time.sleep(poll_interval())

    reap_supervised_command_group(home, lease)

    # C6's final audit happens after the command has finished, even when the
    # one-second scan cache says another read would be premature. Short-lived
    # xcodebuild work that both starts and ends in a scan gap is explicitly
    # out of scope; work still running at command end is not.
    foreign, scan_error = scanner.scan(active, force=True)
    if scan_error is not None or foreign:
        disturbed = True
    return rc, disturbed


def shell_returncode(rc: int) -> int:
    return 128 + (-rc) if rc < 0 else rc


def free_bytes_for(path: Path) -> int | None:
    try:
        cp = subprocess.run(["df", "-Pk", str(path)], text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=5)
    except Exception:
        return None
    if cp.returncode != 0:
        return None
    lines = cp.stdout.splitlines()
    if len(lines) < 2:
        return None
    try:
        return int(lines[-1].split()[3]) * 1024
    except Exception:
        return None


def path_is_within(path: str, root: str) -> bool:
    try:
        path = os.path.abspath(path)
        root = os.path.abspath(root)
        return os.path.commonpath([path, root]) == root
    except Exception:
        return False


def git_output(cwd: str, *args, timeout=5):
    try:
        cp = subprocess.run(["git", "-C", cwd, *args], text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=timeout)
    except Exception:
        return None, ""
    return cp.returncode, cp.stdout.strip()


def worktree_is_merged(worktree: str) -> bool:
    if not worktree or not Path(worktree).exists():
        return False
    rc, branch = git_output(worktree, "symbolic-ref", "--quiet", "--short", "HEAD")
    if rc != 0 or not branch or branch in ("main", "master"):
        return False
    rc, dirty = git_output(worktree, "status", "--porcelain")
    if rc != 0 or dirty.strip():
        return False
    for base in ("origin/main", "origin/master"):
        rc, _ = git_output(worktree, "rev-parse", "--verify", base)
        if rc != 0:
            continue
        rc, _ = git_output(worktree, "merge-base", "--is-ancestor", branch, base)
        if rc != 0:
            continue
        rc, count = git_output(worktree, "rev-list", "--count", f"{base}..{branch}")
        if rc == 0 and count.strip() == "0":
            return True
    return False


def scan_pid_set(pids):
    if pids is None:
        return None
    out = set()
    for pid in pids:
        try:
            out.add(int(pid))
        except (TypeError, ValueError):
            pass
    return out


def process_cwds(pids=None):
    """Return (process cwds, scan_failed); failure is fail-closed for GC.

    GC already has a process-table snapshot. Inspect the kernel state for
    those visible pids rather than every unrelated process on a shared CI
    machine: an unreadable or concurrently disappearing pid outside the
    snapshot must not make every recorded output look permanently busy.
    """
    cwds = set()
    wanted = scan_pid_set(pids)
    proc = Path("/proc")
    if proc.is_dir():
        if wanted is not None and not wanted:
            return cwds, False
        failed = False
        if wanted is None:
            children = list(proc.iterdir())
        else:
            children = [proc / str(pid) for pid in sorted(wanted)]
        for child in children:
            if not child.name.isdigit():
                continue
            try:
                if child.stat().st_uid != os.getuid():
                    continue
            except FileNotFoundError:
                continue
            except Exception:
                failed = True
                continue
            try:
                cwds.add(os.path.realpath(os.readlink(child / "cwd")))
            except FileNotFoundError:
                continue
            except Exception:
                failed = True
        return cwds, failed
    if wanted is not None and not wanted:
        return cwds, False
    command = ["lsof", "-a", "-d", "cwd", "-Fn"]
    if wanted is not None:
        command += ["-p", ",".join(str(pid) for pid in sorted(wanted))]
    try:
        cp = subprocess.run(command, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=8)
    except Exception:
        return cwds, True
    if cp.returncode not in (0, 1) or cp.stderr.strip():
        return cwds, True
    for line in cp.stdout.splitlines():
        if line.startswith("n/"):
            cwds.add(os.path.realpath(line[1:]))
    return cwds, False


def path_size_bytes(path: Path) -> int:
    try:
        cp = subprocess.run(["du", "-sk", str(path)], text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=20)
        if cp.returncode == 0:
            return int(cp.stdout.split()[0]) * 1024
    except Exception:
        pass
    total = 0
    try:
        if path.is_file():
            return path.stat().st_size
        for root, _dirs, files in os.walk(path):
            for name in files:
                try:
                    total += (Path(root) / name).stat().st_size
                except OSError:
                    pass
    except OSError:
        pass
    return total


def fmt_size(n: int) -> str:
    if n >= 1024 ** 3:
        return f"{n / 1024 ** 3:.1f}GiB"
    if n >= 1024 ** 2:
        return f"{n / 1024 ** 2:.1f}MiB"
    if n >= 1024:
        return f"{n / 1024:.1f}KiB"
    return f"{n}B"


def directory_has_open_files(path_s: str) -> bool:
    """Conservative open-file check for a DerivedData tree.

    Linux exposes fds cheaply through /proc. macOS has no equivalent stable
    API from Python, so use a targeted recursive lsof query rather than a
    machine-wide lsof scan (which can take minutes on a busy desktop).
    Timeout/error is treated as in-use: C11 prioritises never deleting an
    active artifact over reclaiming it quickly. The kernel state is read at
    each call, never from an earlier process-table snapshot: a process that
    started after that snapshot may already hold files in the tree.
    """
    if not path_s or not Path(path_s).exists():
        return False
    proc = Path("/proc")
    if proc.is_dir():
        root = os.path.realpath(path_s)
        try:
            pid_dirs = list(proc.iterdir())
        except OSError:
            return True
        for pid_dir in pid_dirs:
            if not pid_dir.name.isdigit():
                continue
            try:
                fds = list((pid_dir / "fd").iterdir())
            except OSError:
                # A process may exit while being scanned, and hardened or
                # other users' fd tables are invisible to an unprivileged
                # scan. Those entries cannot make every candidate busy
                # forever; the visible ones still have to be checked.
                continue
            for fd in fds:
                try:
                    target = os.path.realpath(fd)
                except OSError:
                    continue
                if path_is_within(target, root):
                    return True
        return False
    try:
        cp = subprocess.run(["lsof", "+D", path_s, "-Fn"], text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=15)
    except subprocess.TimeoutExpired:
        return True
    except Exception:
        return True
    if cp.returncode not in (0, 1) or cp.stderr.strip():
        return True
    return any(line.startswith("n/") for line in cp.stdout.splitlines())


def load_derived_records(home: Path):
    records = []
    for path in sorted((home / "derived").glob("*.json")):
        data = read_json(path)
        if data and data.get("path"):
            data["_record_path"] = path
            records.append(data)
    return records


def gc_collect(home: Path, root: Path):
    ensure_state_dirs(home)
    with GlobalLock(home):
        active = refresh_active_locked(home)
    records = load_derived_records(home)
    try:
        procs = process_table()
        process_scan_failed = False
    except ProcessScanError:
        procs = []
        process_scan_failed = True
    scan_pids = [proc.get("pid") for proc in procs]
    cwds, cwd_scan_failed = process_cwds(scan_pids)
    now = time.time()
    stale_after = stale_days() * 86400
    active_paths, active_worktrees = active_lease_sets(active)

    candidates = []
    kept = []
    recorded_paths = set()
    for rec in records:
        dd = str(rec.get("path"))
        wts = []
        for value in list(rec.get("worktrees") or []) + [
                rec.get("worktree"), rec.get("last_worktree")]:
            value = str(value or "")
            if value and value not in wts:
                wts.append(value)
        wt = wts[-1] if wts else ""
        recorded_paths.add(dd)
        reasons = []
        try:
            age = now - float(rec.get("last_used_at") or 0)
        except Exception:
            age = stale_after + 1
        existing_wts = [path for path in wts if Path(path).exists()]
        if wts and not existing_wts:
            reasons.append("worktree-gone")
        elif (existing_wts and age >= 86400
                and all(worktree_is_merged(path) for path in existing_wts)):
            # A freshly cut branch is trivially an ancestor of origin/main;
            # the one-day grace keeps that shape from looking disposable.
            reasons.append("worktree-merged")
        if age >= stale_after:
            reasons.append("unused")

        in_use = dd in active_paths or any(
            path in active_worktrees for path in wts)
        if not in_use:
            for cwd in cwds:
                if (any(path_is_within(cwd, path) for path in wts)
                        or path_is_within(cwd, dd)):
                    in_use = True
                    break
        if not in_use:
            for proc in procs:
                cmd = proc.get("command", "")
                if dd in cmd or any(path in cmd for path in wts):
                    in_use = True
                    break
        if reasons and not in_use and directory_has_open_files(dd):
            in_use = True
        if reasons and (process_scan_failed or cwd_scan_failed):
            # Without argv/cwd visibility GC cannot prove that the output is
            # not in use, so retain it rather than deleting possibly live data.
            in_use = True

        item = {
            "path": dd,
            "worktree": wt,
            "worktrees": wts,
            "reasons": reasons,
            "in_use": in_use,
            "size": path_size_bytes(Path(dd)) if Path(dd).exists() else 0,
            "record_path": rec["_record_path"],
        }
        if reasons and not in_use:
            candidates.append(item)
        else:
            kept.append(item)

    unrecorded = []
    if root.exists():
        for child in root.iterdir():
            child_s = str(child.resolve(strict=False))
            if (child_s in recorded_paths
                    or any(path_is_within(child_s, recorded)
                           for recorded in recorded_paths)):
                continue
            unrecorded.append({
                "path": child_s,
                "size": path_size_bytes(child),
            })
    unrecorded.sort(key=lambda x: x["size"], reverse=True)
    return candidates, kept, unrecorded


def active_lease_sets(active):
    active_paths = set()
    active_worktrees = set()
    for entry in active:
        active_paths.update(entry.get("derived_data") or [])
        if entry.get("worktree"):
            active_worktrees.add(entry["worktree"])
    return active_paths, active_worktrees


def item_used_by_active_lease(item, active) -> bool:
    active_paths, active_worktrees = active_lease_sets(active)
    return item["path"] in active_paths or any(
        path in active_worktrees for path in item.get("worktrees") or [])


def gc_apply_candidates(home: Path, candidates, *, quiet=False):
    """Apply a previously collected GC list without the collect/delete race.

    Expensive enumeration and size measurement happen outside the state lock,
    but deletion itself is serialized with lease acquisition. A lease cannot
    become active and hand the same DerivedData path to a child while this
    lock is held; candidates are revalidated first because one may have become
    active while the initial scan was still measuring other directories. Open
    files are checked again immediately before deletion because lease-external
    processes are not serialized by that lock.
    """
    removed = []
    if not candidates:
        return removed
    with GlobalLock(home):
        active = refresh_active_locked(home)
        for item in candidates:
            if item_used_by_active_lease(item, active):
                if not quiet:
                    print("mac_lease gc: skip-now-in-use "
                          f"{item['path']}", file=sys.stderr)
                continue
            if directory_has_open_files(item["path"]):
                if not quiet:
                    print("mac_lease gc: skip-open-file "
                          f"{item['path']}", file=sys.stderr)
                continue
            if remove_tree(item["path"]):
                safe_unlink(item["record_path"])
                removed.append(item)
    return removed


def remove_tree(path_s: str) -> bool:
    path = Path(path_s)
    resolved = path.resolve(strict=False)
    # The record format is user-local, but a corrupted record must never be
    # able to turn GC into a bulk delete of the home directory, a volume
    # root, or the DerivedData root itself. Custom DerivedData paths are
    # still allowed when they name a real child directory.
    forbidden = {Path.home().resolve(strict=False), Path("/"),
                 derived_root().resolve(strict=False)}
    if resolved in forbidden or len(resolved.parts) < 3:
        print(f"mac_lease gc: refusing unsafe delete target {path_s}",
              file=sys.stderr)
        return False
    try:
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        else:
            path.unlink(missing_ok=True)
        return True
    except FileNotFoundError:
        return True
    except OSError as e:
        print(f"mac_lease gc: could not remove {path_s}: {e}", file=sys.stderr)
        return False


def gc_run(home: Path, root: Path, apply: bool, *, quiet=False):
    candidates, kept, unrecorded = gc_collect(home, root)
    if not quiet:
        for item in candidates:
            print("mac_lease gc: recorded "
                  f"{fmt_size(item['size'])} {item['path']} "
                  f"[{','.join(item['reasons'])}]")
        for item in kept:
            if item["reasons"] and item["in_use"]:
                print("mac_lease gc: keep-in-use "
                      f"{fmt_size(item['size'])} {item['path']} "
                      f"[{','.join(item['reasons'])}]")
        for item in unrecorded:
            print("mac_lease gc: unrecorded "
                  f"{fmt_size(item['size'])} {item['path']}")
    if apply:
        gc_apply_candidates(home, candidates, quiet=quiet)
    elif not quiet and candidates:
        print("mac_lease gc: dry-run; pass --apply to remove recorded candidates")
    return candidates, kept, unrecorded


def df_probe_path(path: Path) -> Path:
    """Nearest existing parent, because DerivedData may not exist yet."""
    probe = path.expanduser()
    try:
        probe = probe.resolve(strict=False)
    except OSError:
        pass
    while not probe.exists() and probe != probe.parent:
        probe = probe.parent
    return probe


def disk_probe_paths(home: Path, derived) -> list[Path]:
    # DerivedData is the reclaimable large output, but it is not the only
    # output: logs, result bundles and temporary build files still land on
    # the volume holding the user's home/worktree. Check both that baseline
    # volume and every explicit DerivedData target. This also handles Macs
    # where Xcode data is deliberately relocated to an external SSD.
    raw = [Path.home(), home, derived_root(), *(Path(x) for x in (derived or []))]
    out = []
    seen = set()
    for path in raw:
        probe = df_probe_path(path)
        key = str(probe)
        if key not in seen:
            seen.add(key)
            out.append(probe)
    return out


def free_bytes_map(paths) -> dict[str, int | None]:
    return {str(path): free_bytes_for(path) for path in paths}


def low_disk_paths(paths, threshold: int) -> dict[str, int | None]:
    free_map = free_bytes_map(paths)
    low = {}
    for path, free in free_map.items():
        if free is None:
            print(f"mac_lease: could not determine free disk space for {path}",
                  file=sys.stderr)
            low[path] = None
        elif free < threshold:
            low[path] = free
    return low


def fmt_free(free) -> str:
    return "unknown" if free is None else fmt_size(free)


def prune_sim_snapshots(udids=None) -> None:
    """Drop the wallpaper snapshots of stopped simulators (sim_snapshots.py).

    Every boot writes a new generation (150-550MB) that iOS never reuses or
    removes, so the one place every boot passes through has to do it. With
    udids the caller holds those devices; without, only unleased ones are
    touched. Housekeeping must never decide whether the command runs.
    """
    try:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        try:
            import sim_snapshots
        finally:
            sys.path.pop(0)
        if udids is None:
            sim_snapshots.prune_unleased(apply=True)
            return
        for udid in udids:
            freed = sim_snapshots.prune_device(udid)
            if freed:
                print(f"mac_lease: removed {fmt_size(freed)} of wallpaper "
                      f"snapshots from {udid}", file=sys.stderr)
    except Exception as e:
        print(f"mac_lease: could not remove wallpaper snapshots: {e}",
              file=sys.stderr)


def ensure_disk_or_report(home: Path, derived=()) -> bool:
    ensure_state_dirs(home)
    threshold = min_free_bytes()
    paths = disk_probe_paths(home, derived)
    low = low_disk_paths(paths, threshold)
    if not low:
        return True
    detail = ", ".join(f"{path}={fmt_free(free)}" for path, free in low.items())
    print(f"mac_lease: free disk {detail} < {fmt_size(threshold)}; "
          "collecting recorded DerivedData first", file=sys.stderr)
    with contextlib.redirect_stdout(sys.stderr):
        prune_sim_snapshots()
    gc_run(home, derived_root(), apply=True, quiet=True)
    low = low_disk_paths(paths, threshold)
    if not low:
        return True
    _candidates, _kept, unrecorded = gc_collect(home, derived_root())
    detail = ", ".join(f"{path}={fmt_free(free)}" for path, free in low.items())
    print(f"mac_lease: free disk is still below {fmt_size(threshold)} "
          f"({detail}); not starting. Largest unrecorded DerivedData entries:",
          file=sys.stderr)
    for item in unrecorded[:20]:
        print(f"  {fmt_size(item['size'])} {item['path']}", file=sys.stderr)
    return False


def parent_lease_entry(home: Path) -> dict | None:
    lease_id = os.environ.get(ENV_ID)
    if not lease_id:
        return None
    with GlobalLock(home):
        for entry in refresh_active_locked(home):
            if entry.get("lease_id") == lease_id:
                return entry
    return None


def ppid_of(pid: int) -> int:
    try:
        cp = subprocess.run(["ps", "-o", "ppid=", "-p", str(pid)],
                            text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, timeout=2)
        return int(cp.stdout.strip()) if cp.returncode == 0 else 0
    except Exception:
        return 0


def process_is_descendant_of(pid: int, ancestor: int) -> bool:
    seen = set()
    current = pid
    for _ in range(32):
        if current == ancestor:
            return True
        if current <= 1 or current in seen:
            return False
        seen.add(current)
        current = ppid_of(current)
    return False


def nested_lease_is_command_tree(entry: dict) -> bool:
    """Validate that this process belongs to the parent lease command tree.

    A live active record alone is not enough: BOOKQ_MAC_LEASE_* variables are
    copyable. Direct ancestry covers the normal case even before the fd guard
    has published command_pgid; the published pgid then covers descendants
    reparented after an intermediate shell died.
    """
    try:
        child_pid = int(entry.get("child_pid") or 0)
    except (TypeError, ValueError):
        child_pid = 0
    if child_pid and process_is_descendant_of(os.getpid(), child_pid):
        return True
    try:
        command_pgid = int(entry.get("command_pgid") or 0)
    except (TypeError, ValueError):
        command_pgid = 0
    if not command_pgid:
        return False
    try:
        return os.getpgid(0) == command_pgid
    except OSError:
        return False


def nested_lease_matches(parent_entry: dict, device_keys, devices) -> bool:
    # Match against the locked active record, not inherited environment: a
    # child can edit its own env and must not be able to widen the lease.
    leased_keys = set(parent_entry.get("device_keys") or [])
    leased_inputs = set(parent_entry.get("devices") or [])
    return (set(device_keys).issubset(leased_keys)
            or set(devices).issubset(leased_inputs))


def process_group_exists(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    return True


def reap_process_group(pgid: int, *, terminate_after: float | None = None) -> None:
    """Wait until every member of a command process group exits.

    Orphaned children are reparented and reaped by init, so a group whose
    leader has already exited still disappears once its descendants finish.
    When termination was requested, escalate the whole group to SIGKILL after
    the grace period required by C15.
    """
    deadline = None
    if terminate_after is not None:
        deadline = time.monotonic() + terminate_after
    killed = False
    while process_group_exists(pgid):
        if deadline is not None and not killed and time.monotonic() >= deadline:
            try:
                os.killpg(pgid, signal.SIGKILL)
            except OSError:
                pass
            killed = True
        time.sleep(0.05)


FD_GUARD_ARG = "--mac-lease-fd-guard"


def lease_fd_guard_main(argv) -> int:
    """Run the leased command while holding the lease's inherited flock fds.

    This trusted wrapper and the direct command both receive the fds. The
    command's own children normally do not inherit them (Python subprocesses
    close fds by default), so the supervisor also tracks the command's process
    group and keeps its own copies until orphaned grandchildren exit too.
    Stop signals are forwarded to that group
    as SIGTERM (background shell jobs often ignore SIGINT), with a 60 second
    grace period before SIGKILL.
    """
    if not argv:
        return 2
    # The real command is a child of this supervisor, not of the outer lease
    # process. Re-stamp the immediate-child token before spawning it; entry
    # scripts compare the token with PPID and must not mistake their first
    # supervised invocation for an unvalidated nested one.
    os.environ[ENV_CHILD_PID] = str(os.getpid())

    received = []
    first_signal_at = None
    proc = None
    pgid = None
    killed = False

    def terminate_group(signum=signal.SIGTERM):
        if pgid is None:
            return
        try:
            os.killpg(pgid, signum)
        except OSError:
            pass

    def stop_handler(signum, _frame):
        nonlocal first_signal_at
        received.append(signum)
        if first_signal_at is None:
            first_signal_at = time.monotonic()
        terminate_group(signal.SIGTERM)

    old_handlers = {}
    for signum in (signal.SIGINT, signal.SIGTERM):
        old_handlers[signum] = signal.getsignal(signum)
        signal.signal(signum, stop_handler)
    lease_fds = []
    for token in os.environ.pop(ENV_LEASE_FDS, "").split(","):
        if token:
            try:
                lease_fds.append(int(token))
            except ValueError:
                pass
    try:
        try:
            proc = subprocess.Popen(list(argv), start_new_session=True,
                                    pass_fds=tuple(lease_fds))
        except FileNotFoundError:
            print(f"mac_lease: command not found: {argv[0]}", file=sys.stderr)
            return 127
        except OSError as e:
            print(f"mac_lease: could not execute {argv[0]}: {e}", file=sys.stderr)
            return 126
        pgid = proc.pid
        lease_id = os.environ.get(ENV_ID, "")
        home_value = os.environ.get(ENV_HOME, "")
        if lease_id and home_value:
            update_command_pgid(Path(home_value), lease_id, pgid)
        if received:
            terminate_group(signal.SIGTERM)

        while True:
            rc = proc.poll()
            if rc is not None:
                break
            if (first_signal_at is not None and not killed
                    and time.monotonic() - first_signal_at >= 60):
                terminate_group(signal.SIGKILL)
                killed = True
            time.sleep(0.05)

        if first_signal_at is not None:
            remaining = max(0.0, 60 - (time.monotonic() - first_signal_at))
            reap_process_group(pgid, terminate_after=remaining)
        else:
            reap_process_group(pgid)
        if received:
            return 130 if received[0] == signal.SIGINT else 143
        return shell_returncode(rc)
    finally:
        for signum, old in old_handlers.items():
            signal.signal(signum, old)


def supervised_command(command) -> list[str]:
    return [sys.executable, str(Path(__file__).resolve()),
            FD_GUARD_ARG, *map(str, command)]


def execute_child(command, env) -> int:
    try:
        proc = subprocess.Popen(command, env=env)
    except FileNotFoundError:
        print(f"mac_lease: command not found: {command[0]}", file=sys.stderr)
        return 127
    except OSError as e:
        print(f"mac_lease: could not execute {command[0]}: {e}", file=sys.stderr)
        return 126
    return shell_returncode(proc.wait())


def run_command(args) -> int:
    command = [str(x) for x in args.command]
    if command and command[0] == "--":
        command = command[1:]
    if not command:
        print("mac_lease: missing command after --", file=sys.stderr)
        return 2

    cwd = Path.cwd()
    devices = [str(x) for x in args.device]
    derived = normalize_derived(args.derived_data or [], cwd)

    # xcodebuild sometimes receives -derivedDataPath directly when users wrap
    # a raw command rather than a project script. Record that spelling too.
    for i, token in enumerate(command):
        if token == "-derivedDataPath" and i + 1 < len(command):
            derived.extend(normalize_derived([command[i + 1]], cwd))
    derived = list(dict.fromkeys(derived))

    github_actions = (os.environ.get("GITHUB_ACTIONS") == "true"
                      and not os.environ.get("BOOKQ_MAC_LEASE_FORCE"))
    home = state_home()
    if github_actions:
        # Actions runners are already job-isolated: pass the command through
        # without even a read-only simctl probe, queue file, disk check, or
        # tool shim. CI=true by itself is not enough: other CI-like local
        # environments still share this Mac and must queue. UDID-shaped inputs
        # still populate the nested-lease env so scripts do not re-enter.
        device_keys = sorted(
            "udid:" + d.upper() if is_udid(d) else "name:" + d
            for d in devices)
        udids = sorted(d.upper() for d in devices if is_udid(d))
        env = lease_child_env(device_keys, devices, udids, args.measure,
                              home, ci=True)
        return execute_child(command, env)

    try:
        canonical = [canonical_device(d) for d in devices]
    except DeviceResolutionError as e:
        print(f"mac_lease: {e}", file=sys.stderr)
        return refused_start_exit_code()
    device_keys = sorted({key for key, _udid in canonical})
    udids = sorted({udid for _key, udid in canonical if udid})

    parent_entry = parent_lease_entry(home) if os.environ.get(ENV_ID) else None
    if parent_entry and nested_lease_is_command_tree(parent_entry):
        if not nested_lease_matches(parent_entry, device_keys, devices):
            print("mac_lease: not starting: nested lease would add devices outside "
                  "the parent lease; refusing a deadlock-prone re-entry",
                  file=sys.stderr)
            return refused_start_exit_code()
        if args.measure and not parent_entry.get("measure"):
            print("mac_lease: not starting: cannot start a measurement inside "
                  "a non-measurement lease", file=sys.stderr)
            return refused_start_exit_code()
        effective_measure = bool(args.measure) or bool(parent_entry.get("measure"))
        env = lease_child_env(device_keys, devices, udids, effective_measure,
                              home, nested=True)
        return execute_child(command, env)

    if not ensure_disk_or_report(home, derived):
        return refused_start_exit_code()

    entry = allocate_entry(home, devices, device_keys, udids, command,
                           bool(args.measure), args.label, derived)
    try:
        lease = acquire_lease(home, entry, no_wait=bool(args.no_wait))
    except LeaseStartError as e:
        print(f"mac_lease: {e}", file=sys.stderr)
        return refused_start_exit_code()
    if lease is None:
        return EX_TEMPFAIL

    try:
        prune_sim_snapshots(udids)
        # The first disk check happens before queueing. A long wait behind
        # another build can consume several GiB, so re-check after acquiring
        # the lease and before handing the output paths to a new build.
        if not ensure_disk_or_report(home, derived):
            return refused_start_exit_code()
        worktree = lease.meta.get("worktree") or detect_worktree(cwd)
        if derived:
            register_derived(home, derived, worktree, lease.meta["lease_id"])
        env = lease_child_env(device_keys, devices, udids, args.measure, home,
                              lease_id=lease.meta["lease_id"])
        env["BOOKQ_MAC_LEASE_WORKTREE"] = worktree
        env["BOOKQ_MAC_LEASE_STATE_HOME"] = str(home)
        env[ENV_DERIVED_ROOT] = str(derived_root())
        lease_fds = [lease.active_fd, *lease.device_fds.values()]
        env[ENV_LEASE_FDS] = ",".join(str(fd) for fd in lease_fds)
        with DeferStopSignals() as stopped:
            try:
                proc = subprocess.Popen(supervised_command(command), env=env,
                                      pass_fds=lease_fds,
                                      start_new_session=True)
            except OSError as e:
                print(f"mac_lease: could not start the lease supervisor: {e}",
                      file=sys.stderr)
                return refused_start_exit_code()
            stopped.forward_pid = proc.pid
            if stopped.received:
                try:
                    os.kill(proc.pid, signal.SIGTERM)
                except OSError:
                    pass
            update_child_pid(home, lease, proc.pid)
            rc, disturbed = wait_for_child(home, lease, proc, bool(args.measure))
        if derived:
            register_derived(home, derived, worktree, lease.meta["lease_id"])
        if stopped.received:
            return stopped.exit_code(shell_returncode(rc))
        if disturbed:
            print("mac_lease: lease 管理外の xcodebuild を検知したため、この性能測定は"
                  "有効な結果として扱いません。混雑が収まった後に測り直してください "
                  "(foreign xcodebuild disturbed the measurement; remeasure).",
                  file=sys.stderr)
            return EXIT_MEASURE_DISTURBED
        return shell_returncode(rc)
    finally:
        # A stop signal here must not replace the finished command's exit code.
        try:
            with DeferStopSignals():
                prune_sim_snapshots(udids)
        finally:
            lease.release()


def status_command(args) -> int:
    home = state_home()
    ensure_state_dirs(home)
    with GlobalLock(home):
        active = refresh_active_locked(home)
        entries = queue_entries_locked(home)
    scan_error = None
    try:
        foreign = foreign_xcodebuild(active)
    except ProcessScanError as e:
        foreign = []
        scan_error = str(e)

    def public(entry, active_kind):
        data = {
            "lease_id": entry.get("lease_id"),
            "pid": entry.get("pid"),
            "worktree": entry.get("worktree"),
            "cwd": entry.get("cwd"),
            "command": entry.get("command"),
            "label": entry.get("label"),
            "devices": entry.get("devices") or [],
            "device_keys": entry.get("device_keys") or [],
            "device_udids": entry.get("device_udids") or [],
            "measure": bool(entry.get("measure")),
            "created_at": entry.get("created_at"),
        }
        if active_kind:
            data["started_at"] = entry.get("started_at")
            # When the outer wrapper is SIGKILLed these are the live handles a
            # human can inspect: the trusted fd-holding supervisor and the
            # supervised command's process group.
            data["supervisor_pid"] = entry.get("child_pid")
            data["command_pgid"] = entry.get("command_pgid")
        else:
            data["created_at"] = entry.get("created_at")
            # In a waiting element started_at is the time it joined the queue.
            data["started_at"] = entry.get("created_at")
        return data

    def public_blocker(blocker):
        kind = blocker.get("kind")
        if kind == "foreign-xcodebuild":
            proc = blocker.get("process") or {}
            return {"kind": "foreign-xcodebuild", "pid": proc.get("pid"),
                    "command": proc.get("command")}
        if kind == "process-scan":
            return {"kind": "process-scan", "pid": None,
                    "error": str(blocker.get("error"))}
        entry = blocker.get("entry") or {}
        if kind == "device-flock":
            source = entry or blocker
            return {"kind": "device-flock", "pid": source.get("pid"),
                    "command": source.get("command"),
                    "worktree": source.get("worktree")}
        mapped = {
            "active": "leased-run",
            "queued-device": "queued-lease",
            "queued-measurement": "queued-measurement",
        }.get(kind, kind or "unknown")
        return {"kind": mapped, "pid": entry.get("pid"),
                "command": entry.get("command"),
                "worktree": entry.get("worktree")}

    payload = {
        "active": [public(e, True) for e in active],
        "waiting": [],
        "queue": [],  # compatibility with the first #797 implementation
        "foreign_xcodebuild": foreign,
    }
    if scan_error:
        payload["process_scan_error"] = scan_error
    for i, entry in enumerate(entries, 1):
        item = public(entry, False)
        item["position"] = i
        scan_obj = ProcessScanError(scan_error) if scan_error else None
        with GlobalLock(home):
            _eligible, blockers, _entries, _active = eligibility_locked(
                home, entry, foreign, scan_obj)
        if not blockers:
            active_lease_ids = {a.get("lease_id") for a in active}
            for key in entry.get("device_keys") or []:
                holder = device_lock_holder(key)
                if holder and holder.get("lease_id") not in active_lease_ids:
                    blockers.append({"kind": "device-flock", **holder})
        item["waiting_for"] = [public_blocker(b) for b in blockers]
        payload["waiting"].append(item)
        payload["queue"].append(dict(item))

    if args.json:
        print(json.dumps(payload, indent=2, sort_keys=True))
        return 0

    if not active and not entries:
        print("mac_lease: no active or queued executions")
    for e in payload["active"]:
        kind = "measure" if e["measure"] else "run"
        print(f"active[{kind}] {e['worktree']} `{e['command']}` "
              f"started {e['started_at']} devices={','.join(e['devices'])} "
              f"pid={e.get('pid')} pgid={e.get('command_pgid')}")
    for e in payload["waiting"]:
        kind = "measure" if e["measure"] else "run"
        blockers = "; ".join(
            f"{b.get('kind')} pid={b.get('pid')} {short(b.get('command') or '', 60)}"
            for b in e.get("waiting_for") or []) or "-"
        print(f"waiting[{e['position']}/{kind}] {e['worktree']} `{e['command']}` "
              f"created {e['created_at']} devices={','.join(e['devices'])} "
              f"waiting_for={blockers}")
    for p in foreign:
        print(f"foreign xcodebuild pid={p['pid']}: {p['command']}")
    if scan_error:
        print(f"mac_lease: {scan_error}", file=sys.stderr)
    return 0


def build_parser():
    parser = argparse.ArgumentParser(
        prog="mac_lease.py",
        description="serialize Simulator/device and measurement work across bookq worktrees")
    sub = parser.add_subparsers(dest="subcommand", required=True)

    run = sub.add_parser("run", help="run a command under device/measurement leases")
    run.add_argument("--device", action="append", required=True,
                     help="simulator UDID or device name; repeat for multi-device runs")
    run.add_argument("--measure", action="store_true",
                     help="run exclusively as a performance measurement")
    run.add_argument("--no-wait", action="store_true",
                     help="exit 75 immediately instead of queueing")
    run.add_argument("--label", help="short human-readable label")
    run.add_argument("--derived-data", action="append", default=[],
                     help="DerivedData directory used by this run")
    run.add_argument("command", nargs=argparse.REMAINDER)

    status = sub.add_parser("status", help="show active and queued executions")
    status.add_argument("--json", action="store_true")

    gc = sub.add_parser("gc", help="collect registered DerivedData outputs")
    gc.add_argument("--apply", action="store_true",
                    help="actually remove collectible directories")
    return parser


def main(argv=None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] == FD_GUARD_ARG:
        return lease_fd_guard_main(argv[1:])
    args = build_parser().parse_args(argv)
    home = state_home()
    if args.subcommand == "run":
        return run_command(args)
    if args.subcommand == "status":
        return status_command(args)
    if args.subcommand == "gc":
        gc_run(home, derived_root(), apply=bool(args.apply))
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
