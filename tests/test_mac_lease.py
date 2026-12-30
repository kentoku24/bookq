"""Acceptance tests for scripts/mac_lease.py (#797).

These tests intentionally use real child processes and flock(2) state while
replacing the machine-dependent surfaces (ps/df/xcrun/xcodebuild) with fakes.
They must pass on Linux CI hosts that have no Xcode or Simulator.
"""
from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path
from types import SimpleNamespace

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
MAC_LEASE = REPO_ROOT / "scripts" / "mac_lease.py"
HOOK = REPO_ROOT / "scripts" / "mac_lease_hook.py"

D1 = "0A11CE00-0000-4000-8000-000000000001"
D2 = "0A11CE00-0000-4000-8000-000000000002"
D3 = "0A11CE00-0000-4000-8000-000000000003"


def _write_exe(path: Path, text: str) -> None:
    path.write_text(text)
    path.chmod(0o755)


def _df_text(free_gib: float) -> str:
    avail_kib = int(free_gib * 1024 * 1024)
    return (
        "Filesystem 1024-blocks Used Available Capacity Mounted on\n"
        f"/dev/disk1 104857600 1000 {avail_kib} 1% /\n"
    )


@pytest.fixture
def lease_env(tmp_path):
    """Isolated lease state plus fake ps/df binaries in PATH."""
    home = tmp_path / "lease-home"
    owners = tmp_path / "owners"
    derived = tmp_path / "DerivedData"
    bindir = tmp_path / "bin"
    for p in (home, owners, derived, bindir):
        p.mkdir(parents=True, exist_ok=True)

    ps_out = tmp_path / "ps.out"
    ps_out.write_text("")
    df_out = tmp_path / "df.out"
    df_out.write_text(_df_text(100))

    _write_exe(bindir / "ps", f"#!/bin/sh\ncat {ps_out}\n")
    _write_exe(bindir / "df", f"#!/bin/sh\ncat {df_out}\n")

    worker = tmp_path / "worker.py"
    worker.write_text(
        "import sys, time\n"
        "log, name, duration = sys.argv[1], sys.argv[2], float(sys.argv[3])\n"
        "with open(log, 'a') as f:\n"
        "    f.write(f'{name} start {time.monotonic()}\\n')\n"
        "time.sleep(duration)\n"
        "with open(log, 'a') as f:\n"
        "    f.write(f'{name} end {time.monotonic()}\\n')\n"
    )

    env = os.environ.copy()
    env.pop("CI", None)  # the production CI bypass must not neuter these tests
    env.update({
        "PATH": str(bindir) + os.pathsep + env.get("PATH", ""),
        "BOOKQ_MAC_LEASE_HOME": str(home),
        "BOOKQ_MAC_LEASE_OWNER_DIR": str(owners),
        "BOOKQ_MAC_LEASE_DERIVED_ROOT": str(derived),
        "BOOKQ_MAC_LEASE_POLL_INTERVAL": "0.05",
    })
    return SimpleNamespace(
        tmp=tmp_path, home=home, owner=owners, owners=owners, derived=derived,
        bindir=bindir, ps_out=ps_out, df_out=df_out, worker=worker,
        env=env,
    )


def run_lease(le, args, cwd=None, timeout=15):
    return subprocess.run(
        [sys.executable, str(MAC_LEASE), *args],
        cwd=cwd or le.tmp, env=le.env, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
    )


def spawn_lease(le, args, cwd=None):
    return subprocess.Popen(
        [sys.executable, str(MAC_LEASE), *args],
        cwd=cwd or le.tmp, env=le.env, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )


def worker_cmd(le, log: Path, name: str, duration: float):
    return [sys.executable, str(le.worker), str(log), name, str(duration)]


def run_args(device: str, command, *, measure=False, extra=()):
    args = ["run", "--device", device]
    if measure:
        args.append("--measure")
    args += list(extra)
    return args + ["--", *map(str, command)]


def cleanup_processes(procs):
    for p in procs:
        if p.poll() is None:
            try:
                p.kill()
            except ProcessLookupError:
                pass
    for p in procs:
        try:
            p.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pass


def wait_until(pred, timeout=6.0, interval=0.04):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if pred():
            return True
        time.sleep(interval)
    return False


def status(le):
    cp = run_lease(le, ["status", "--json"], timeout=5)
    assert cp.returncode == 0, cp.stderr + cp.stdout
    return json.loads(cp.stdout)


def wait_for_status(le, pred, timeout=6.0):
    return wait_until(lambda: pred(status(le)), timeout=timeout)


def events(log: Path):
    out = {}
    if not log.exists():
        return out
    for line in log.read_text().splitlines():
        name, kind, ts = line.split()
        out.setdefault(name, {})[kind] = float(ts)
    return out


def wait_process(p, timeout=10):
    try:
        return p.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()
        raise AssertionError(f"lease process {p.pid} timed out")


def test_same_device_runs_one_at_a_time_in_order(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    procs = []
    try:
        procs.append(spawn_lease(le, run_args(D1, worker_cmd(le, log, "a", 1.1))))
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        procs.append(spawn_lease(le, run_args(D1, worker_cmd(le, log, "b", 0.45))))
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        procs.append(spawn_lease(le, run_args(D1, worker_cmd(le, log, "c", 0.15))))
        assert wait_for_status(le, lambda s: len(s["queue"]) == 2)
        for p in procs:
            assert wait_process(p) == 0
        ev = events(log)
        assert ev["a"]["start"] < ev["b"]["start"] < ev["c"]["start"]
        assert ev["b"]["start"] >= ev["a"]["end"]
        assert ev["c"]["start"] >= ev["b"]["end"]
    finally:
        cleanup_processes(procs)


def test_different_devices_run_together(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    procs = [
        spawn_lease(le, run_args(D1, worker_cmd(le, log, "iphone", 0.8))),
        spawn_lease(le, run_args(D2, worker_cmd(le, log, "ipad", 0.5))),
    ]
    try:
        for p in procs:
            assert wait_process(p) == 0
        ev = events(log)
        assert max(ev["iphone"]["start"], ev["ipad"]["start"]) < \
            min(ev["iphone"]["end"], ev["ipad"]["end"])
    finally:
        cleanup_processes(procs)


def test_a_measurement_waits_until_nothing_else_runs(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    procs = []
    try:
        procs.append(spawn_lease(le, run_args(D1, worker_cmd(le, log, "a", 0.8))))
        procs.append(spawn_lease(le, run_args(D2, worker_cmd(le, log, "b", 0.9))))
        assert wait_for_status(le, lambda s: len(s["active"]) == 2)
        procs.append(spawn_lease(le, run_args(
            D1, worker_cmd(le, log, "measure", 0.1), measure=True)))
        for p in procs:
            assert wait_process(p) == 0
        ev = events(log)
        assert ev["measure"]["start"] >= max(ev["a"]["end"], ev["b"]["end"])
    finally:
        cleanup_processes(procs)


def test_later_runs_do_not_overtake_a_waiting_measurement(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    procs = []
    try:
        procs.append(spawn_lease(le, run_args(D1, worker_cmd(le, log, "busy", 1.1))))
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        procs.append(spawn_lease(le, run_args(
            D1, worker_cmd(le, log, "measure", 0.15), measure=True)))
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        procs.append(spawn_lease(le, run_args(D2, worker_cmd(le, log, "later", 0.1))))
        assert wait_for_status(le, lambda s: len(s["queue"]) == 2)
        for p in procs:
            assert wait_process(p) == 0
        ev = events(log)
        assert ev["later"]["start"] >= ev["measure"]["end"]
    finally:
        cleanup_processes(procs)


def test_a_killed_owner_frees_the_device(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    procs = []
    try:
        owner = spawn_lease(le, run_args(D1, worker_cmd(le, log, "owner", 1.3)))
        procs.append(owner)
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        waiter = spawn_lease(le, run_args(D1, worker_cmd(le, log, "waiter", 0.1)))
        procs.append(waiter)
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        killed_at = time.monotonic()
        owner.kill()
        owner.wait(timeout=3)
        assert wait_process(waiter, timeout=10) == 0
        ev = events(log)
        assert ev["waiter"]["start"] - killed_at < 10.0
        assert "end" in ev["owner"]
        assert ev["waiter"]["start"] >= ev["owner"]["end"]
    finally:
        cleanup_processes(procs)


def nested_measure_cmd(le, log: Path, device=D1):
    inner = [sys.executable, str(MAC_LEASE), "run", "--measure", "--device", device,
             "--", *worker_cmd(le, log, "nested", 0.05)]
    return ["/bin/sh", "-c", shlex.join(inner)]


def test_a_nested_measurement_inside_an_ordinary_run_is_rejected(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    cp = run_lease(le, run_args(D1, nested_measure_cmd(le, log)))
    assert cp.returncode == 2
    assert "non-measurement lease" in cp.stderr
    assert "nested" not in events(log)


def test_a_nested_run_cannot_expand_devices(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    inner = [sys.executable, str(MAC_LEASE), "run", "--device", D2,
             "--", *worker_cmd(le, log, "nested", 0.05)]
    outer = ["/bin/sh", "-c", shlex.join(inner)]
    cp = run_lease(le, run_args(D1, outer))
    assert cp.returncode == 2
    assert "deadlock-prone" in cp.stderr
    assert "nested" not in events(log)


def make_ps_toggle(le):
    fail_flag = le.tmp / "ps-fail"
    _write_exe(
        le.bindir / "ps",
        "#!/bin/sh\n"
        f"if [ -e {fail_flag} ]; then exit 1; fi\n"
        f"cat {le.ps_out}\n",
    )
    return fail_flag


def test_a_process_scan_failure_blocks_a_new_run(lease_env):
    le = lease_env
    fail_flag = make_ps_toggle(le)
    fail_flag.write_text("1")
    log = le.tmp / "events.log"
    p = spawn_lease(le, run_args(D1, worker_cmd(le, log, "scan-wait", 0.05)))
    try:
        time.sleep(0.35)
        assert "scan-wait" not in events(log)
        fail_flag.unlink()
        assert wait_process(p) == 0
        assert "scan-wait" in events(log)
    finally:
        cleanup_processes([p])


def test_a_process_scan_failure_invalidates_a_measurement(lease_env):
    le = lease_env
    fail_flag = make_ps_toggle(le)
    log = le.tmp / "events.log"
    p = spawn_lease(le, run_args(D1, worker_cmd(le, log, "measure-scan", 0.45),
                                 measure=True))
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        fail_flag.write_text("1")
        assert wait_process(p) == 3
        assert "measure-scan" in events(log)
    finally:
        cleanup_processes([p])


def test_xcodebuild_outside_the_lease_counts_as_in_use(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    le.ps_out.write_text(
        f"988 1 xcodebuild test-without-building -destination platform=iOS Simulator,id={D1}\n"
    )
    p = spawn_lease(le, run_args(D1, worker_cmd(le, log, "leased", 0.1)))
    try:
        time.sleep(0.35)
        assert "leased" not in events(log)
        le.ps_out.write_text("")
        assert wait_process(p) == 0
        assert "leased" in events(log)
    finally:
        cleanup_processes([p])


def test_xcodebuild_on_another_device_does_not_block(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    le.ps_out.write_text(
        f"988 1 xcodebuild test-without-building -destination platform=iOS Simulator,id={D1}\n"
    )
    p = spawn_lease(le, run_args(D2, worker_cmd(le, log, "other-device", 0.1)))
    try:
        assert wait_until(lambda: "other-device" in events(log), timeout=1.5)
        assert wait_process(p) == 0
    finally:
        cleanup_processes([p])


def test_a_measurement_disturbed_from_outside_is_not_a_pass(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    p = spawn_lease(le, run_args(
        D1, worker_cmd(le, log, "measure", 1.2), measure=True))
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        le.ps_out.write_text(
            f"977 1 xcodebuild test -destination platform=iOS Simulator,id={D2}\n"
        )
        rc = wait_process(p)
        assert rc == 3
        out, err = p.communicate(timeout=2)
        assert "測り直し" in err or "remeasure" in err.lower() or "disturbed" in err.lower()
    finally:
        cleanup_processes([p])


def test_managed_xcodebuild_does_not_disturb_measurement(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    p = spawn_lease(le, run_args(
        D1, worker_cmd(le, log, "measure", 0.7), measure=True))
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        # A build/test inside the lease is expected during ios-perf-turns.sh.
        # It is a descendant of the lease process, not foreign interference.
        le.ps_out.write_text(
            f"976 {p.pid} xcodebuild test-without-building -destination platform=iOS Simulator,id={D1}\n"
        )
        assert wait_process(p) == 0
    finally:
        cleanup_processes([p])


def test_verify_style_sim_owner_lock_is_respected(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    ready = le.tmp / "owner-ready"
    holder = le.tmp / "owner-holder.py"
    lock_path = le.owners / f"{D1}.lock"
    holder.write_text(
        "import fcntl, os, sys, time\n"
        f"fd = os.open({str(lock_path)!r}, os.O_RDWR | os.O_CREAT, 0o644)\n"
        "fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
        f"open({str(ready)!r}, 'w').write('ready')\n"
        "time.sleep(20)\n"
    )
    owner = subprocess.Popen([sys.executable, str(holder)])
    try:
        assert wait_until(lambda: ready.exists(), timeout=2)
        cp = run_lease(le, run_args(
            D1, worker_cmd(le, log, "nowait", 0.1), extra=["--no-wait"]))
        assert cp.returncode == 75
    finally:
        owner.kill()
        owner.wait(timeout=3)
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "after-owner", 0.05)))
    assert cp.returncode == 0
    assert "after-owner" in events(log)


def test_status_names_the_owner_and_the_queue(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    wt = le.tmp / "status-worktree"
    wt.mkdir()
    procs = []
    try:
        procs.append(spawn_lease(le, run_args(
            D1, worker_cmd(le, log, "owner", 1.0)), cwd=wt))
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        procs.append(spawn_lease(le, run_args(D1, worker_cmd(le, log, "first", 0.2))))
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        procs.append(spawn_lease(le, run_args(D1, worker_cmd(le, log, "second", 0.1))))
        assert wait_for_status(le, lambda s: len(s["queue"]) == 2)
        s = status(le)
        assert len(s["active"]) == 1
        owner = s["active"][0]
        assert owner["worktree"] == str(wt)
        assert "owner" in owner["command"]
        assert owner["started_at"]
        assert [q["position"] for q in s["queue"]] == [1, 2]
        assert "first" in s["queue"][0]["command"]
        assert "second" in s["queue"][1]["command"]
        assert all(q["worktree"] for q in s["queue"])
        for p in procs:
            assert wait_process(p) == 0
    finally:
        cleanup_processes(procs)


def test_no_wait_exits_75(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    owner = spawn_lease(le, run_args(D1, worker_cmd(le, log, "owner", 0.8)))
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        cp = run_lease(le, run_args(
            D1, worker_cmd(le, log, "nowait", 0.1), extra=["--no-wait"]))
        assert cp.returncode == 75
        assert "nowait" not in events(log)
        assert wait_process(owner) == 0
    finally:
        cleanup_processes([owner])


def test_ci_passes_through_without_queuing_or_simctl(lease_env):
    le = lease_env
    xcrun_log = le.tmp / "xcrun.log"
    _write_exe(
        le.bindir / "xcrun",
        "#!/bin/sh\n"
        f"echo xcrun \"$@\" >> {xcrun_log}\n"
        "exit 0\n",
    )
    env = dict(le.env)
    env["CI"] = "true"
    log = le.tmp / "events.log"
    cp = subprocess.run(
        [sys.executable, str(MAC_LEASE), *run_args(
            "not-a-simulator", worker_cmd(le, log, "ci", 0.02))],
        cwd=le.tmp, env=env, text=True, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, timeout=8)
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert "ci" in events(log)
    assert not xcrun_log.exists()
    assert list((le.home / "queue").glob("*.json")) == []
    assert list((le.home / "active").glob("*.json")) == []


def test_a_nested_run_does_not_wait_for_itself(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    nested = [
        sys.executable, str(MAC_LEASE), "run", "--device", D1,
        "--", *worker_cmd(le, log, "nested", 0.05),
    ]
    cp = run_lease(le, run_args(D1, nested), timeout=8)
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert "nested" in events(log)


def test_the_four_entry_scripts_and_agent_rules_use_the_lease():
    for rel in (
        ".github/scripts/ios-ui-test.sh",
        "scripts/ios-perf-turns.sh",
        "scripts/open-simulator.sh",
        "scripts/reader-sync/verify_drivers.py",
        "AGENTS.md",
    ):
        assert "mac_lease" in (REPO_ROOT / rel).read_text(), rel


def hook_run(command: str):
    payload = json.dumps({"tool_input": {"command": command}})
    return subprocess.run(
        [sys.executable, str(HOOK)], input=payload, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5,
    )


def test_the_hook_stops_direct_builds_and_device_changes():
    blocked = [
        "xcodebuild test -project ios/Bookq.xcodeproj",
        "xcodebuild build -scheme Bookq",
        "xcrun simctl boot " + D1,
        "xcrun simctl shutdown " + D1,
        "xcrun simctl erase " + D1,
        "xcrun simctl install " + D1 + " /tmp/Bookq.app",
        "xcrun simctl uninstall " + D1 + " dev.bookq.reader",
        "xcrun simctl create iPhone iPhone17 com.apple.CoreSimulator.SimRuntime.iOS-27-2",
        "xcrun simctl delete " + D1,
    ]
    for command in blocked:
        cp = hook_run(command)
        assert cp.returncode == 2, command
        assert "mac_lease" in cp.stderr


def test_the_hook_lets_reads_and_leased_commands_through():
    allowed = [
        "xcrun simctl list devices",
        "xcodebuild -version",
        "python3 scripts/mac_lease.py run --device " + D1 + " -- xcodebuild test -project ios/Bookq.xcodeproj",
        "./scripts/mac_lease.py run --measure --device " + D1 + " -- scripts/ios-perf-turns.sh lib " + D1,
    ]
    for command in allowed:
        cp = hook_run(command)
        assert cp.returncode == 0, (command, cp.stderr)


def make_git_worktree_merged(path: Path):
    path.mkdir(parents=True)
    def git(*args):
        subprocess.run(["git", *args], cwd=path, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    git("init", "-q")
    git("config", "user.email", "mac-lease-test@example.invalid")
    git("config", "user.name", "mac lease test")
    (path / "README").write_text("x\n")
    git("add", "README")
    git("commit", "-q", "-m", "init")
    git("branch", "-M", "main")
    git("update-ref", "refs/remotes/origin/main", "refs/heads/main")
    git("checkout", "-q", "-b", "feature")


def lease_once_with_derived(le, wt: Path, dd: Path, *, device=D3):
    wt.mkdir(parents=True, exist_ok=True)
    dd.mkdir(parents=True, exist_ok=True)
    log = wt / "events.log"
    cp = run_lease(le, run_args(
        device, worker_cmd(le, log, "once", 0.02),
        extra=["--derived-data", str(dd)]), cwd=wt)
    assert cp.returncode == 0, cp.stderr + cp.stdout


def derived_records(le):
    return list((le.home / "derived").glob("*.json"))


def age_record_for(le, dd: Path, seconds=8 * 86400):
    for path in derived_records(le):
        data = json.loads(path.read_text())
        if data.get("path") == str(dd):
            data["last_used_at"] = time.time() - seconds
            path.write_text(json.dumps(data))
            return
    raise AssertionError(f"no derived-data record for {dd}")


def test_gc_removes_outputs_of_gone_merged_and_unused_worktrees(lease_env):
    le = lease_env
    gone_wt = le.tmp / "gone-wt"
    merged_wt = le.tmp / "merged-wt"
    unused_wt = le.tmp / "unused-wt"
    active_wt = le.tmp / "active-wt"
    gone_dd = le.derived / "Bookq-ci-gone"
    merged_dd = le.derived / "Bookq-ci-merged"
    unused_dd = le.derived / "Bookq-ci-unused"
    active_dd = le.derived / "Bookq-ci-active"

    lease_once_with_derived(le, gone_wt, gone_dd)
    lease_once_with_derived(le, unused_wt, unused_dd)
    lease_once_with_derived(le, active_wt, active_dd)
    make_git_worktree_merged(merged_wt)
    lease_once_with_derived(le, merged_wt, merged_dd)

    shutil.rmtree(gone_wt)
    age_record_for(le, unused_dd)

    cp = run_lease(le, ["gc", "--apply"])
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert not gone_dd.exists()
    assert not merged_dd.exists()
    assert not unused_dd.exists()
    assert active_dd.exists()


def test_gc_keeps_a_shared_output_while_any_recorded_worktree_is_live(lease_env):
    le = lease_env
    first_wt = le.tmp / "first-shared-wt"
    last_wt = le.tmp / "last-shared-wt"
    dd = le.derived / "Bookq-ci-shared"
    lease_once_with_derived(le, first_wt, dd)
    lease_once_with_derived(le, last_wt, dd)
    shutil.rmtree(first_wt)

    cp = run_lease(le, ["gc", "--apply"])
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert dd.exists()


def test_gc_keeps_what_is_in_use(lease_env):
    le = lease_env
    wt = le.tmp / "busy-wt"
    dd = le.derived / "Bookq-ci-busy"
    lease_once_with_derived(le, wt, dd)
    age_record_for(le, dd)
    open_me = dd / "open-file"
    open_me.write_text("x")
    holder = le.tmp / "holder.py"
    holder.write_text(
        "import os, time\n"
        "f = open(os.environ['OPEN_TARGET'], 'rb')\n"
        "print('ready', flush=True)\n"
        "time.sleep(20)\n"
    )
    env = os.environ.copy()
    env["OPEN_TARGET"] = str(open_me)
    # The path appears neither in argv nor in cwd: GC has to inspect the
    # process's open files, not just guess from its command line.
    sleeper = subprocess.Popen(
        [sys.executable, str(holder)], cwd=le.tmp, env=env,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        assert sleeper.stdout is not None
        assert sleeper.stdout.readline().strip() == b"ready"
        cp = run_lease(le, ["gc", "--apply"])
        assert cp.returncode == 0, cp.stderr + cp.stdout
        assert dd.exists()
    finally:
        sleeper.kill()
        sleeper.wait(timeout=3)
    cp = run_lease(le, ["gc", "--apply"])
    assert cp.returncode == 0
    assert not dd.exists()


def test_gc_only_lists_what_it_did_not_record(lease_env):
    le = lease_env
    small = le.derived / "Bookq-ci-unrecorded-small"
    large = le.derived / "Bookq-ci-unrecorded-large"
    small.mkdir()
    large.mkdir()
    (small / "f").write_bytes(b"x" * 1024)
    (large / "f").write_bytes(b"x" * 128 * 1024)
    cp = run_lease(le, ["gc", "--apply"])
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert small.exists() and large.exists()
    out = cp.stdout + cp.stderr
    assert str(large) in out and str(small) in out
    assert out.index(str(large)) < out.index(str(small))


def test_low_disk_cleans_first_then_starts(lease_env):
    le = lease_env
    stale_wt = le.tmp / "stale-wt"
    stale_dd = le.derived / "Bookq-ci-reclaimable"
    lease_once_with_derived(le, stale_wt, stale_dd)
    shutil.rmtree(stale_wt)

    df_py = le.bindir / "df"
    df_py.write_text(
        "#!/usr/bin/env python3\n"
        "import os\n"
        f"avail = 20 if os.path.exists({str(stale_dd)!r}) else 30\n"
        "print('Filesystem 1024-blocks Used Available Capacity Mounted on')\n"
        "print(f'/dev/disk1 104857600 1000 {avail * 1024 * 1024} 1% /')\n"
    )
    df_py.chmod(0o755)

    log = le.tmp / "events.log"
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "started", 0.05)))
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert not stale_dd.exists()
    assert "started" in events(log)


def test_low_disk_after_cleaning_does_not_start(lease_env):
    le = lease_env
    le.df_out.write_text(_df_text(20))
    small = le.derived / "Bookq-ci-manual-small"
    large = le.derived / "Bookq-ci-manual-large"
    small.mkdir()
    large.mkdir()
    (small / "f").write_bytes(b"x" * 1024)
    (large / "f").write_bytes(b"x" * 128 * 1024)
    log = le.tmp / "events.log"
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "must-not-start", 0.05)))
    assert cp.returncode == 1
    assert "must-not-start" not in events(log)
    out = cp.stdout + cp.stderr
    assert str(large) in out and str(small) in out
    assert out.index(str(large)) < out.index(str(small))


def test_low_disk_uses_the_derived_data_output_volume(lease_env):
    le = lease_env
    custom_root = le.tmp / "custom-dd-root"
    custom_root.mkdir()
    custom_dd = custom_root / "Bookq-perf-custom"
    df_py = le.bindir / "df"
    df_py.write_text(
        "#!/usr/bin/env python3\n"
        "import sys\n"
        f"avail = 20 if sys.argv[-1].startswith({str(custom_root)!r}) else 100\n"
        "print('Filesystem 1024-blocks Used Available Capacity Mounted on')\n"
        "print(f'/dev/disk1 104857600 1000 {avail * 1024 * 1024} 1% /')\n"
    )
    df_py.chmod(0o755)

    log = le.tmp / "events.log"
    args = run_args(D1, worker_cmd(le, log, "must-not-start", 0.05),
                    extra=("--derived-data", str(custom_dd)))
    cp = run_lease(le, args)
    assert cp.returncode == 1
    assert "must-not-start" not in events(log)
    assert str(custom_root) in (cp.stdout + cp.stderr)


def test_low_disk_on_the_baseline_volume_does_not_start(lease_env):
    le = lease_env
    custom_root = le.tmp / "custom-dd-root"
    custom_root.mkdir()
    custom_dd = custom_root / "Bookq-perf-custom"
    df_py = le.bindir / "df"
    df_py.write_text(
        "#!/usr/bin/env python3\n"
        "import sys\n"
        f"high = sys.argv[-1].startswith({str(custom_root)!r}) or sys.argv[-1].startswith({str(le.derived)!r})\n"
        "avail = 100 if high else 20\n"
        "print('Filesystem 1024-blocks Used Available Capacity Mounted on')\n"
        "print(f'/dev/disk1 104857600 1000 {avail * 1024 * 1024} 1% /')\n"
    )
    df_py.chmod(0o755)

    log = le.tmp / "events.log"
    args = run_args(D1, worker_cmd(le, log, "must-not-start", 0.05),
                    extra=("--derived-data", str(custom_dd)))
    cp = run_lease(le, args)
    assert cp.returncode == 1
    assert "must-not-start" not in events(log)


def test_no_device_is_created_or_cloned(lease_env):
    le = lease_env
    xcrun_log = le.tmp / "xcrun.log"
    xcodebuild_log = le.tmp / "xcodebuild.log"
    _write_exe(
        le.bindir / "xcrun",
        "#!/bin/sh\n"
        f"echo xcrun \"$@\" >> {xcrun_log}\n"
        "if [ \"$1 $2\" = \"simctl create\" ]; then echo 0A11CE00-0000-4000-8000-000000000099; fi\n"
        "exit 0\n",
    )
    _write_exe(
        le.bindir / "xcodebuild",
        "#!/bin/sh\n"
        f"echo xcodebuild \"$@\" >> {xcodebuild_log}\n"
        "exit 0\n",
    )
    shell_command = (
        "xcrun simctl create bookq-ci-tests com.apple.CoreSimulator.SimType.iPhone-17 runtime; "
        "xcrun simctl clone " + D1 + " clone1; "
        "simctl create direct-create com.apple.CoreSimulator.SimType.iPhone-17 runtime; "
        "xcodebuild test -parallel-testing-enabled YES -project ios/Bookq.xcodeproj"
    )
    cp = run_lease(le, run_args(D1, ["/bin/sh", "-c", shell_command]))
    assert cp.returncode == 0, cp.stderr + cp.stdout
    xcrun = xcrun_log.read_text() if xcrun_log.exists() else ""
    assert "simctl create" not in xcrun
    assert "simctl clone" not in xcrun
    assert "direct-create" not in xcrun
    xcodebuild = xcodebuild_log.read_text()
    assert "-parallel-testing-enabled NO" in xcodebuild
    assert "-parallel-testing-enabled YES" not in xcodebuild
