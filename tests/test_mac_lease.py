"""Acceptance tests for scripts/mac_lease.py (#797).

These tests intentionally use real child processes and flock(2) state while
replacing the machine-dependent surfaces (ps/df/xcrun/xcodebuild) with fakes.
They must pass on Linux CI hosts that have no Xcode or Simulator.
"""
from __future__ import annotations

import importlib.util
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
    devices_json = json.dumps({"devices": {"iOS": [
        {"udid": D1, "name": "lease iPhone", "state": "Shutdown"},
        {"udid": D2, "name": "lease iPad", "state": "Shutdown"},
        {"udid": D3, "name": "lease iPhone SE", "state": "Shutdown"},
    ]}})
    _write_exe(
        bindir / "xcrun",
        "#!/bin/sh\n"
        "if [ \"$1 $2 $3\" = \"simctl list devices\" ]; then\n"
        f"  cat <<'JSON'\n{devices_json}\nJSON\n"
        "fi\n"
        "exit 0\n",
    )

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
    env.pop("CI", None)  # CI alone must not neuter these tests
    env.pop("GITHUB_ACTIONS", None)  # the production Actions bypass must not either
    for key in list(env):
        if key.startswith("BOOKQ_MAC_LEASE_"):
            env.pop(key, None)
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


def run_lease(le, args, cwd=None, timeout=15, env=None):
    return subprocess.run(
        [sys.executable, str(MAC_LEASE), *args],
        cwd=cwd or le.tmp, env=env or le.env, text=True,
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


def load_mac_lease_module():
    spec = importlib.util.spec_from_file_location("mac_lease", MAC_LEASE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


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
    child = le.tmp / "pid-worker.py"
    child.write_text(
        "import os, sys, time\n"
        "log, pidfile = sys.argv[1], sys.argv[2]\n"
        "open(pidfile, 'w').write(str(os.getpid()))\n"
        "with open(log, 'a') as f: f.write('owner start %f\\n' % time.monotonic())\n"
        "time.sleep(30)\n"
    )
    pidfile = le.tmp / "owner.pid"
    procs = []
    try:
        owner = spawn_lease(le, run_args(
            D1, [sys.executable, str(child), str(log), str(pidfile)]))
        procs.append(owner)
        assert wait_until(lambda: pidfile.exists())
        waiter = spawn_lease(le, run_args(D1, worker_cmd(le, log, "waiter", 0.05)))
        procs.append(waiter)
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        killed_at = time.monotonic()
        os.kill(int(pidfile.read_text()), signal.SIGKILL)
        owner.kill()
        owner.wait(timeout=3)
        assert wait_process(waiter, timeout=10) == 0
        ev = events(log)
        assert ev["waiter"]["start"] - killed_at < 10.0
    finally:
        cleanup_processes(procs)


def test_a_killed_owner_keeps_the_device_while_its_command_runs(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    procs = []
    try:
        owner = spawn_lease(le, run_args(D1, worker_cmd(le, log, "owner", 0.8)))
        procs.append(owner)
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        waiter = spawn_lease(le, run_args(D1, worker_cmd(le, log, "waiter", 0.05)))
        procs.append(waiter)
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        owner.kill()
        owner.wait(timeout=3)
        assert wait_process(waiter, timeout=10) == 0
        ev = events(log)
        assert ev["waiter"]["start"] >= ev["owner"]["end"]
        assert ev["waiter"]["start"] - ev["owner"]["end"] < 10.0
    finally:
        cleanup_processes(procs)

    # Kill the direct command too, but leave a grandchild from the same
    # process group. The fd-holding supervisor must keep the lease until that
    # descendant exits; merely waiting for the direct Python command is not
    # enough for verify.py-style process trees.
    log2 = le.tmp / "events-grand.log"
    grand_end = le.tmp / "grand-end"
    grand_release = le.tmp / "grand-release"
    grandchild = le.tmp / "grandchild.py"
    grandchild.write_text(
        "import os, sys, time\n"
        "endfile, release = sys.argv[1], sys.argv[2]\n"
        "while not os.path.exists(release):\n"
        "    time.sleep(0.02)\n"
        "open(endfile, 'w').write('done')\n"
    )
    parent = le.tmp / "parent-with-grandchild.py"
    parent.write_text(
        "import os, subprocess, sys, time\n"
        "log, endfile, release, grandchild = sys.argv[1:5]\n"
        "child = subprocess.Popen([sys.executable, grandchild, endfile, release])\n"
        "with open(log, 'a') as f: f.write('parent start %f\\n' % time.monotonic())\n"
        "open(log + '.pid', 'w').write(str(os.getpid()))\n"
        "while True: time.sleep(0.1)\n"
    )
    pidfile = Path(str(log2) + ".pid")
    procs = []
    try:
        owner = spawn_lease(le, run_args(
            D1, [sys.executable, str(parent), str(log2), str(grand_end),
                 str(grand_release), str(grandchild)]))
        procs.append(owner)
        assert wait_until(lambda: pidfile.exists())
        waiter = spawn_lease(le, run_args(D1, worker_cmd(le, log2, "waiter", 0.02)))
        procs.append(waiter)
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        os.kill(int(pidfile.read_text()), signal.SIGKILL)
        active_files = list((le.home / "active").glob("*.json"))
        assert len(active_files) == 1
        fd_guard_pid = int(json.loads(active_files[0].read_text())["child_pid"])
        owner.kill()
        owner.wait(timeout=3)
        os.kill(fd_guard_pid, signal.SIGKILL)
        assert not grand_end.exists()
        # The Python grandchild does not inherit the flock fds. Once the fd
        # guard is gone too, command_pgid is the only evidence that its group
        # is still running; the lease must nevertheless remain active.
        assert len(status(le)["active"]) == 1
        assert "waiter" not in events(log2)
        grand_release.write_text("go")
        assert wait_until(lambda: grand_end.exists(), timeout=4)
        assert wait_process(waiter, timeout=10) == 0
    finally:
        grand_release.write_text("go")
        cleanup_processes(procs)


def test_a_killed_measurement_still_runs_alone(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    procs = []
    try:
        measure = spawn_lease(le, run_args(
            D1, worker_cmd(le, log, "measure", 0.8), measure=True))
        procs.append(measure)
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        other = spawn_lease(le, run_args(D2, worker_cmd(le, log, "other", 0.05)))
        procs.append(other)
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        measure.kill()
        measure.wait(timeout=3)
        assert wait_process(other, timeout=10) == 0
        ev = events(log)
        assert ev["other"]["start"] >= ev["measure"]["end"]
    finally:
        cleanup_processes(procs)


def test_a_killed_waiter_leaves_the_queue(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    procs = []
    try:
        owner = spawn_lease(le, run_args(D1, worker_cmd(le, log, "owner", 0.7)))
        procs.append(owner)
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        measure = spawn_lease(le, run_args(
            D1, worker_cmd(le, log, "measure", 0.05), measure=True))
        procs.append(measure)
        later = spawn_lease(le, run_args(D1, worker_cmd(le, log, "later", 0.05)))
        procs.append(later)
        assert wait_for_status(le, lambda s: len(s["queue"]) == 2)
        measure.kill()
        measure.wait(timeout=3)
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        assert wait_process(owner) == 0
        assert wait_process(later) == 0
        ev = events(log)
        assert "measure" not in ev
        assert ev["later"]["start"] >= ev["owner"]["end"]
    finally:
        cleanup_processes(procs)


def test_a_stopped_owner_stops_its_command(lease_env):
    le = lease_env
    for sig, expected in ((signal.SIGTERM, 143), (signal.SIGINT, 130)):
        log = le.tmp / ("events-stop-%d.log" % sig)
        child_pid = le.tmp / ("stop-child-%d.pid" % sig)
        child = le.tmp / ("stop-%d.py" % sig)
        child.write_text(
            "import os, signal, subprocess, sys, time\n"
            "log, pidfile = sys.argv[1], sys.argv[2]\n"
            "grand = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])\n"
            "open(pidfile, 'w').write(str(grand.pid))\n"
            "def write(line):\n"
            "    with open(log, 'a') as f: f.write(line + '\\n')\n"
            "def cleanup(_signum, _frame):\n"
            "    write('cleanup-start')\n"
            "    time.sleep(2.0)\n"
            "    write('cleanup-end')\n"
            "    raise SystemExit(0)\n"
            "signal.signal(signal.SIGTERM, cleanup)\n"
            "signal.signal(signal.SIGINT, cleanup)\n"
            "write('start')\n"
            "while True: time.sleep(0.1)\n"
        )
        owner = subprocess.Popen(
            [sys.executable, str(MAC_LEASE),
             *run_args(D1, [sys.executable, str(child), str(log), str(child_pid)])],
            cwd=le.tmp, env=le.env, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            assert wait_until(lambda: child_pid.exists())
            os.kill(owner.pid, sig)
            assert wait_process(owner, timeout=8) == expected
            lines = log.read_text().splitlines()
            assert "cleanup-start" in lines and "cleanup-end" in lines
            grand_pid = int(child_pid.read_text())
            try:
                os.kill(grand_pid, 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError("command child survived the leased process group")
        finally:
            cleanup_processes([owner])

    # POSIX shells start asynchronous (`&`) children with SIGINT ignored when
    # job control is off. The supervisor deliberately escalates to SIGTERM for
    # the whole process group, so even that background child must stop.
    log = le.tmp / "events-stop-background.log"
    child_pid = le.tmp / "stop-background-child.pid"
    child = le.tmp / "stop-background-child.py"
    child.write_text(
        "import sys, time\n"
        "open(sys.argv[1], 'w').write(str(__import__('os').getpid()))\n"
        "while True: time.sleep(0.1)\n"
    )
    shell_script = (
        f"{shlex.quote(sys.executable)} {shlex.quote(str(child))} "
        f"{shlex.quote(str(child_pid))} & wait"
    )
    owner = subprocess.Popen(
        [sys.executable, str(MAC_LEASE),
         *run_args(D1, ["/bin/sh", "-c", shell_script])],
        cwd=le.tmp, env=le.env, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        assert wait_until(lambda: child_pid.exists())
        os.kill(owner.pid, signal.SIGINT)
        assert wait_process(owner, timeout=8) == 130
        grand_pid = int(child_pid.read_text())
        try:
            os.kill(grand_pid, 0)
            alive = True
        except OSError:
            alive = False
        assert not alive
    finally:
        cleanup_processes([owner])


def nested_measure_cmd(le, log: Path, device=D1):
    inner = [sys.executable, str(MAC_LEASE), "run", "--measure", "--device", device,
             "--", *worker_cmd(le, log, "nested", 0.05)]
    return ["/bin/sh", "-c", shlex.join(inner)]




def test_a_measurement_cannot_start_inside_a_plain_run(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    cp = run_lease(le, run_args(D1, nested_measure_cmd(le, log)))
    assert cp.returncode == 1
    assert "non-measurement lease" in cp.stderr
    assert "nested" not in events(log)


def test_verify_checks_nested_device_coverage_against_the_active_record(lease_env):
    le = lease_env
    verify = REPO_ROOT / "scripts/reader-sync/verify.py"
    script = (
        "export BOOKQ_MAC_LEASE_DEVICE_UDIDS="
        f"\"$BOOKQ_MAC_LEASE_DEVICE_UDIDS,{D2}\"; "
        "exec " + shlex.join([
            sys.executable, str(verify), "--driver", "simulator",
            "--leader-udid", D1, "--follower-udid", D2,
            "--url", "http://127.0.0.1:8080",
        ])
    )
    cp = run_lease(le, run_args(D1, ["/bin/sh", "-c", script]), timeout=10)
    # verify.py maps lease refusal to its own environment-error exit.
    assert cp.returncode == 2
    assert "nested lease would add devices" in cp.stderr


def test_a_nested_run_cannot_add_a_device(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    inner = [sys.executable, str(MAC_LEASE), "run", "--device", D2,
             "--", *worker_cmd(le, log, "nested", 0.05)]
    outer = ["/bin/sh", "-c", shlex.join(inner)]
    cp = run_lease(le, run_args(D1, outer))
    assert cp.returncode == 1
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


def test_an_unreadable_process_list_does_not_start(lease_env):
    le = lease_env
    fail_flag = make_ps_toggle(le)
    fail_flag.write_text("1")
    log = le.tmp / "events.log"
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "scan-wait", 0.05)))
    assert cp.returncode == 1
    assert "scan-wait" not in events(log)
    assert "could not read the process list" in cp.stderr
    assert "sandbox" in cp.stderr


def test_a_measurement_that_could_not_be_watched_is_not_a_pass(lease_env):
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
    destinations = (
        f"platform=iOS Simulator,id={D1}",
        "platform=iOS Simulator,name=lease iPhone",
    )
    for index, destination in enumerate(destinations):
        le.ps_out.write_text(
            f"988 1 xcodebuild test-without-building -destination {destination}\n"
        )
        p = spawn_lease(le, run_args(D1, worker_cmd(le, log, f"leased{index}", 0.05)))
        try:
            assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
            entry = status(le)["queue"][0]
            assert any(blocker.get("kind") == "foreign-xcodebuild"
                       for blocker in entry.get("waiting_for", []))
            assert f"leased{index}" not in events(log)
            le.ps_out.write_text("")
            assert wait_process(p, timeout=8) == 0
            assert f"leased{index}" in events(log)
        finally:
            cleanup_processes([p])
        le.ps_out.write_text("")


def test_xcodebuild_on_another_device_does_not_block(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    foreign_templates = (
        f"xcodebuild test -destination platform=iOS Simulator,id={D1}",
        "xcodebuild test -destination platform=iOS Simulator,id="
        "0A11CE00-0000-4000-8000-000000000099",
        "xcodebuild test -destination generic/platform=iOS Simulator",
    )
    for index, command in enumerate(foreign_templates):
        le.ps_out.write_text(f"988 1 {command}\n")
        ordinary = spawn_lease(le, run_args(
            D2, worker_cmd(le, log, f"ordinary{index}", 0.02)))
        measure = None
        try:
            assert wait_until(lambda: f"ordinary{index}" in events(log), timeout=5)
            measure = spawn_lease(le, run_args(
                D2, worker_cmd(le, log, f"measure{index}", 0.02), measure=True))
            assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
            entry = status(le)["queue"][0]
            assert any(blocker.get("kind") == "foreign-xcodebuild"
                       for blocker in entry.get("waiting_for", []))
            assert f"measure{index}" not in events(log)
            le.ps_out.write_text("")
            assert wait_process(ordinary, timeout=8) == 0
            assert wait_process(measure, timeout=8) == 0
        finally:
            cleanup_processes([ordinary, measure])
        le.ps_out.write_text("")


def test_an_unidentified_xcodebuild_blocks_every_device(lease_env):
    le = lease_env
    le.ps_out.write_text("988 1 xcodebuild test -project ios/Bookq.xcodeproj\n")
    log = le.tmp / "events.log"
    for device in (D1, D2):
        cp = run_lease(le, run_args(
            device, worker_cmd(le, log, "must-wait", 0.02), extra=["--no-wait"]))
        assert cp.returncode == 75
    le.ps_out.write_text("")
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "after", 0.02)))
    assert cp.returncode == 0
    assert "after" in events(log)


def use_real_ps(le):
    real = "/bin/ps" if Path("/bin/ps").exists() else shutil.which("ps")
    link = le.bindir / "ps"
    link.unlink()
    # A symlink keeps the real executable visible as the platform ps after
    # realpath resolution, so production's kernel fast path is exercised too.
    link.symlink_to(real)


def compiled_xcodebuild(le, directory: Path) -> Path:
    """Build a tiny native executable literally named xcodebuild.

    Copying /bin/sh is not portable evidence: macOS kills relocated system
    binaries. A small local binary gives ps the same executable-name shape as
    a real Xcode build while letting tests choose their sleep duration.
    """
    directory.mkdir(parents=True, exist_ok=True)
    source = directory / "xcodebuild.c"
    target = directory / "xcodebuild"
    source.write_text(
        "#include <stdio.h>\n"
        "#include <stdlib.h>\n"
        "#include <unistd.h>\n"
        "int main(int argc, char **argv) {\n"
        "    double seconds = 1.0;\n"
        "    for (int i = 1; i + 1 < argc; i++) {\n"
        "        if (argv[i][0] == '-' && argv[i][1] == '-' && argv[i][2] == 's')\n"
        "            seconds = atof(argv[i + 1]);\n"
        "    }\n"
        "    usleep((useconds_t)(seconds * 1000000));\n"
        "    return 0;\n"
        "}\n"
    )
    compiler = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
    if not compiler:
        raise AssertionError("a C compiler is required for the real-ps xcodebuild fixture")
    subprocess.run([compiler, str(source), "-o", str(target)], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    target.chmod(0o755)
    return target


def test_only_a_working_xcodebuild_counts(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    le.ps_out.write_text(
        "981 1 grep xcodebuild\n"
        "982 1 git commit -m fix xcodebuild\n"
        "983 1 xcodebuild -version\n"
    )
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "ordinary", 0.02),
                                extra=["--no-wait"]))
    assert cp.returncode == 0
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "measure", 0.02),
                                measure=True, extra=["--no-wait"]))
    assert cp.returncode == 0

    # A real xcodebuild-looking executable inside the measurement is managed
    # work, not foreign interference. A native binary under that name gives
    # Linux CI the same executable-name shape as macOS xcodebuild.
    use_real_ps(le)
    compiled_xcodebuild(le, le.bindir)
    command = ["/bin/sh", "-c",
               f"xcodebuild --sleep 0.25 test -destination platform=iOS\\ Simulator,id={D1}"]
    cp = run_lease(le, run_args(D1, command, measure=True))
    assert cp.returncode == 0, cp.stderr + cp.stdout


def test_a_managed_xcodebuild_does_not_enumerate_simulators(monkeypatch):
    module = load_mac_lease_module()
    monkeypatch.setattr(module, "kernel_process_entries", lambda: None)
    monkeypatch.setattr(module, "process_table", lambda: [
        {"pid": 10, "ppid": 1, "command": "python mac_lease.py run"},
        {"pid": 11, "ppid": 10, "command": "bash measure.sh"},
        {"pid": 12, "ppid": 11,
         "command": "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild test"},
    ])

    def forbidden_inventory():
        raise AssertionError("simulator inventory must not be refreshed")

    monkeypatch.setattr(module, "simulator_inventory", forbidden_inventory)
    assert module.foreign_xcodebuild([{"pid": 10, "child_pid": 11}]) == []


def test_an_empty_kernel_process_list_is_a_scan_error(monkeypatch):
    module = load_mac_lease_module()

    class EmptyProcList:
        @staticmethod
        def proc_listallpids(_pids, _size):
            return 0

    monkeypatch.setattr(module.ctypes, "CDLL",
                        lambda *args, **kwargs: EmptyProcList)
    with pytest.raises(module.ProcessScanError, match="kernel process scan failed"):
        module.darwin_kernel_process_entries()


def test_the_fast_scan_does_not_read_commands_for_managed_xcodebuild(monkeypatch):
    module = load_mac_lease_module()
    entries = {
        10: {"pid": 10, "ppid": 1, "comm": "Python", "exe": "/usr/bin/python3"},
        11: {"pid": 11, "ppid": 10, "comm": "bash", "exe": "/bin/bash"},
        12: {"pid": 12, "ppid": 11, "comm": "xcodebuild",
             "exe": "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"},
    }

    def forbidden_process_table():
        raise AssertionError("managed xcodebuild must not spawn ps")

    def forbidden_inventory():
        raise AssertionError("managed xcodebuild must not enumerate simulators")

    monkeypatch.setattr(module, "process_table", forbidden_process_table)
    monkeypatch.setattr(module, "simulator_inventory", forbidden_inventory)
    assert module.foreign_xcodebuild_kernel(
        [{"pid": 10, "child_pid": 11}], entries) == []


def test_the_real_process_list_finds_xcodebuild(lease_env):
    le = lease_env
    use_real_ps(le)
    spaced = le.tmp / "path with spaces"
    fake = compiled_xcodebuild(le, spaced)
    foreign = subprocess.Popen([
        str(fake), "--sleep", "20", "test", "-destination",
        f"platform=iOS Simulator,id={D1}",
    ])
    try:
        # The xdist CI shard can be heavily oversubscribed while Rust test
        # servers start on other workers. Keep this state-based, but give the
        # tiny native process enough time to reach exec and appear in ps.
        assert wait_until(lambda: foreign.poll() is None and any(
            str(fake) in line for line in subprocess.run(
                ["/bin/ps", "-ww", "-axo", "pid=,ppid=,command="],
                text=True, stdout=subprocess.PIPE).stdout.splitlines()), timeout=15)
        cp = run_lease(le, run_args(
            D1, [sys.executable, "-c", "print('must-not-run')"],
            extra=["--no-wait"]))
        assert cp.returncode == 75
        assert "must-not-run" not in cp.stdout
    finally:
        foreign.kill()
        foreign.wait(timeout=3)


def test_a_measurement_disturbed_from_outside_is_not_a_pass(lease_env):
    le = lease_env
    ps_calls = le.tmp / "ps-calls"
    ps_calls.write_text("")
    _write_exe(
        le.bindir / "ps",
        "#!/bin/sh\n"
        "echo scan >> " + str(ps_calls) + "\n"
        "cat " + str(le.ps_out) + "\n",
    )

    def scan_count():
        return len(ps_calls.read_text().splitlines())

    # success = foreign xcodebuild is still present when the command exits,
    # so the post-command audit must catch it even without a timing race.
    # failure = foreign work appears mid-measurement; the scan-count barrier
    # proves the watcher read the process table before the command was let go.
    for name, exit_code, wait_for_scan in (
            ("success", 0, False), ("failure", 7, True)):
        started = le.tmp / f"started-{name}"
        release = le.tmp / f"release-{name}"
        shell = le.tmp / f"measure-{name}.sh"
        shell.write_text(
            "#!/bin/sh\n"
            "echo started > " + str(started) + "\n"
            "while [ ! -f " + str(release) + " ]; do sleep 0.02; done\n"
            f"exit {exit_code}\n"
        )
        shell.chmod(0o755)
        p = spawn_lease(le, run_args(D1, [str(shell)], measure=True))
        try:
            assert wait_until(lambda: started.exists(), timeout=5)
            le.ps_out.write_text(
                f"977 1 xcodebuild test -destination platform=iOS Simulator,id={D2}\n"
            )
            if wait_for_scan:
                before = scan_count()
                assert wait_until(lambda: scan_count() > before, timeout=5)
            release.write_text("go")
            assert wait_process(p, timeout=8) == 3
            le.ps_out.write_text("")
        finally:
            release.write_text("go")
            cleanup_processes([p])
            le.ps_out.write_text("")


def test_the_process_list_is_read_at_most_once_a_second(lease_env):
    le = lease_env
    ps_log = le.tmp / "ps-times.log"
    _write_exe(
        le.bindir / "ps",
        "#!/usr/bin/env python3\n"
        "import os, sys, time\n"
        f"with open({str(ps_log)!r}, 'a') as f:\n"
        "    f.write(f'{os.getppid()} {time.monotonic()}\\n')\n"
        f"sys.stdout.write(open({str(le.ps_out)!r}).read())\n",
    )
    log = le.tmp / "events.log"
    measure = spawn_lease(le, run_args(
        D1, worker_cmd(le, log, "measure", 2.2), measure=True))
    waiters = []
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        waiters.append(spawn_lease(le, run_args(
            D1, worker_cmd(le, log, "waiter1", 0.02))))
        waiters.append(spawn_lease(le, run_args(
            D2, worker_cmd(le, log, "waiter2", 0.02))))
        assert wait_for_status(le, lambda s: len(s["queue"]) == 2)
        assert wait_process(measure, timeout=10) == 0
        for waiter in waiters:
            assert wait_process(waiter, timeout=10) == 0
    finally:
        cleanup_processes([measure, *waiters])

    by_pid = {}
    for line in ps_log.read_text().splitlines():
        pid_s, ts_s = line.split()
        by_pid.setdefault(int(pid_s), []).append(float(ts_s))
    repeated = [times for times in by_pid.values() if len(times) > 1]
    assert repeated, ps_log.read_text()
    for times in repeated:
        times.sort()
        gaps = [b - a for a, b in zip(times, times[1:])]
        assert min(gaps) >= 0.95, (times, gaps)


def test_verify_style_sim_owner_lock_is_respected(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    ready = le.tmp / "owner-ready"
    holder = le.tmp / "owner-holder.py"
    lock_path = le.owners / f"{D1}.lock"
    holder.write_text(
        "import fcntl, json, os, sys, time\n"
        f"fd = os.open({str(lock_path)!r}, os.O_RDWR | os.O_CREAT, 0o644)\n"
        "fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
        f"open({str(lock_path.with_suffix('.json'))!r}, 'w').write("
        "json.dumps({'pid': os.getpid(), 'label': 'raw-owner'}))\n"
        f"open({str(ready)!r}, 'w').write('ready')\n"
        "time.sleep(20)\n"
    )
    owner = subprocess.Popen([sys.executable, str(holder)])
    try:
        assert wait_until(lambda: ready.exists(), timeout=2)
        cp = run_lease(le, run_args(
            D1, worker_cmd(le, log, "nowait", 0.1), extra=["--no-wait"]))
        assert cp.returncode == 75
        waiter = spawn_lease(le, run_args(
            D1, worker_cmd(le, log, "waiter", 0.02)))
        try:
            assert wait_for_status(le, lambda s: len(s["waiting"]) == 1)
            blockers = status(le)["waiting"][0].get("waiting_for", [])
            flock = next((b for b in blockers
                          if b.get("kind") == "device-flock"), None)
            assert flock is not None, blockers
            assert flock.get("pid") == owner.pid, blockers
        finally:
            cleanup_processes([waiter])
    finally:
        owner.kill()
        owner.wait(timeout=3)
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "after-owner", 0.05)))
    assert cp.returncode == 0
    assert "after-owner" in events(log)


def test_verify_and_teardown_use_the_mac_lease_owner_dir_override(lease_env):
    le = lease_env
    code = (
        "import sys; "
        f"sys.path.insert(0, {str(REPO_ROOT / 'scripts/reader-sync')!r}); "
        "import verify_drivers; print(verify_drivers._SIM_OWNER_DIR)"
    )
    cp = subprocess.run([sys.executable, "-c", code], env=le.env,
                        text=True, stdout=subprocess.PIPE, check=True)
    assert cp.stdout.strip() == str(le.owners)
    text = (REPO_ROOT / "scripts/sim-teardown.sh").read_text()
    assert 'SIM_OWNER_DIR="${BOOKQ_MAC_LEASE_OWNER_DIR:-' in text


def test_the_device_lock_accepts_its_own_lease(lease_env):
    le = lease_env
    # sim-teardown.sh and verify_drivers read the same owner-dir override as
    # mac_lease, so even this integration test stays inside the temp sandbox.
    xcrun_log = le.tmp / "xcrun.log"
    devices_json = json.dumps({"devices": {"iOS": [
        {"udid": D1, "name": "lease iPhone", "state": "Booted"},
    ]}})
    _write_exe(
        le.bindir / "xcrun",
        "#!/bin/sh\n"
        "echo xcrun \"$@\" >> " + str(xcrun_log) + "\n"
        "if [ \"$1 $2\" = \"--find simctl\" ]; then echo /fake/simctl; exit 0; fi\n"
        "if [ \"$1 $2 $3\" = \"simctl list devices\" ]; then\n"
        f"  cat <<'JSON'\n{devices_json}\nJSON\n"
        "fi\n"
        "exit 0\n",
    )
    # The real teardown sleeps three seconds before its CPU audit. The sleep is
    # irrelevant to lock validation; keep this test fast without changing the
    # script under test.
    _write_exe(le.bindir / "sleep", "#!/bin/sh\nexit 0\n")

    envfile = le.tmp / "lease-env"
    inside_log = le.tmp / "inside-teardown.log"
    marker = le.tmp / "inside-done"
    verify_claim = (
        "import sys; "
        f"sys.path.insert(0, {str(REPO_ROOT / 'scripts/reader-sync')!r}); "
        "import verify_drivers, os; "
        "os.environ['BOOKQ_MAC_LEASE_CHILD_PID'] = '999999'; "
        f"assert verify_drivers._claim_sim_owner({D1!r}, 'leased-test') is None; "
        "print('verify-claim-ok')"
    )
    script = le.tmp / "inside-owner.sh"
    script.write_text(
        "#!/bin/sh\n"
        "env | grep '^BOOKQ_MAC_LEASE' > " + str(envfile) + "\n"
        "python3 -c " + shlex.quote(verify_claim) + " >> " + str(inside_log) + " 2>&1\n"
        "bash " + str(REPO_ROOT / "scripts/sim-teardown.sh") +
        " --udid " + D1 + " --skip-process-kills"
        " >> " + str(inside_log) + " 2>&1\n"
        "echo done > " + str(marker) + "\n"
        + shlex.join(worker_cmd(le, le.tmp / "hold-events.log", "owner-hold", 20)) + "\n"
    )
    script.chmod(0o755)
    owner = spawn_lease(le, run_args(D1, [str(script)]))
    try:
        assert wait_until(lambda: marker.exists(), timeout=8)
        inside = inside_log.read_text()
        assert "verify-claim-ok" in inside
        assert "shutdown: " + D1 in inside
        assert xcrun_log.read_text().count("simctl shutdown " + D1) == 1

        copied = dict(le.env)
        for line in envfile.read_text().splitlines():
            key, _eq, value = line.partition("=")
            copied[key] = value
        outside = subprocess.run(
            ["bash", str(REPO_ROOT / "scripts/sim-teardown.sh"),
             "--udid", D1, "--skip-process-kills"],
            cwd=le.tmp, env=copied, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=8)
        combined = outside.stdout + outside.stderr
        assert "skip: " + D1 in combined
        # Copied lease variables do not authenticate a foreign process group,
        # so the owner's flock still blocks the destructive operation.
        assert xcrun_log.read_text().count("simctl shutdown " + D1) == 1

        foreign_claim = subprocess.run(
            [sys.executable, "-c", verify_claim],
            cwd=le.tmp, env=copied, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=5)
        assert foreign_claim.returncode != 0
        assert "owned by a live run" in foreign_claim.stderr
    finally:
        cleanup_processes([owner])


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
        assert [q["position"] for q in s["waiting"]] == [1, 2]
        assert "first" in s["waiting"][0]["command"]
        assert "second" in s["waiting"][1]["command"]
        assert all(q["worktree"] for q in s["waiting"])
        assert all(q["pid"] and q["started_at"] for q in s["waiting"])
        assert s["waiting"][0]["waiting_for"]
        assert any(item.get("pid") for item in s["waiting"][0]["waiting_for"])
        # The first implementation used `queue`; keep it as a compatibility
        # mirror, but the contract schema is active+waiting.
        assert [q["position"] for q in s["queue"]] == [1, 2]
        human = subprocess.run(
            [sys.executable, str(MAC_LEASE), "status"],
            cwd=le.tmp, env=le.env, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=5)
        assert human.returncode == 0, human.stderr
        assert "active[run]" in human.stdout
        assert "waiting[1/run]" in human.stdout
        assert "waiting_for=leased-run" in human.stdout
        for p in procs:
            assert wait_process(p) == 0
    finally:
        cleanup_processes(procs)


def test_no_wait_exits_75(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    overlap = le.tmp / "actions-overlap"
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


def test_every_script_waits_for_a_device_in_use(lease_env):
    le = lease_env
    xcrun_log = le.tmp / "entry-xcrun.log"
    xcodebuild_log = le.tmp / "entry-xcodebuild.log"
    devices_json = json.dumps({"devices": {"iOS": [
        {"udid": D1, "name": "bookq-ci-tests", "state": "Booted"},
        {"udid": D2, "name": "reader-follower", "state": "Booted"},
        {"udid": D3, "name": "lease iPad", "state": "Shutdown"},
    ]}})
    _write_exe(
        le.bindir / "xcrun",
        "#!/bin/sh\n"
        "echo xcrun \"$@\" >> " + str(xcrun_log) + "\n"
        "if [ \"$1 $2\" = \"--find simctl\" ]; then echo /fake/simctl; exit 0; fi\n"
        "if [ \"$1 $2 $3\" = \"simctl list devices\" ]; then\n"
        f"  cat <<'JSON'\n{devices_json}\nJSON\n"
        "fi\n"
        "exit 0\n",
    )
    _write_exe(
        le.bindir / "xcodebuild",
        "#!/bin/sh\n"
        "echo xcodebuild \"$@\" >> " + str(xcodebuild_log) + "\n"
        "exit 0\n",
    )
    _write_exe(le.bindir / "curl", "#!/bin/sh\nexit 0\n")

    env = dict(le.env)
    env.update({
        "UI_TEST_PORT": "18991",
        "IOS_TEST_RESULTS": str(le.tmp / "ios-results"),
        "BOOKQ_PERF_PORT": "18992",
    })
    scripts = [
        ("ios-ui-test", ["bash", str(REPO_ROOT / ".github/scripts/ios-ui-test.sh"),
                         "http://127.0.0.1:18991"], {D1}, False),
        ("ios-perf-turns", ["bash", str(REPO_ROOT / "scripts/ios-perf-turns.sh"),
                            str(le.tmp), D1], {D1}, True),
        ("open-simulator", ["bash", str(REPO_ROOT / "scripts/open-simulator.sh"),
                            "open", "http://127.0.0.1:18991", "--udid", D1],
         {D1}, False),
        ("sim-gesture-battery", ["bash", str(REPO_ROOT / "scripts/sim-gesture-battery.sh"),
                                 "http://127.0.0.1:18991/?perf=1", "--udid", D1],
         {D1}, False),
        ("reader-sync-verify", [sys.executable,
                                str(REPO_ROOT / "scripts/reader-sync/verify.py"),
                                "--driver", "simulator",
                                "--leader-udid", D1,
                                "--follower-udid", D2,
                                "--url", "http://127.0.0.1:18991"],
         {D1, D2}, False),
    ]

    def forbidden_tool_use(xcrun_before: int, xcode_before: int) -> list[str]:
        bad = []
        xcrun_lines = xcrun_log.read_text().splitlines()[xcrun_before:] \
            if xcrun_log.exists() else []
        xcode_lines = xcodebuild_log.read_text().splitlines()[xcode_before:] \
            if xcodebuild_log.exists() else []
        mutating = (
            "simctl boot", "simctl shutdown", "simctl erase",
            "simctl install", "simctl uninstall", "simctl create",
            "simctl delete", "simctl clone", "simctl openurl",
            "simctl launch", "simctl terminate",
        )
        for line in xcrun_lines:
            if any(word in line for word in mutating):
                bad.append(line)
        for line in xcode_lines:
            if re.search(r"\b(build|build-for-testing|test|test-without-building)\b",
                         line) and "-list" not in line:
                bad.append(line)
        return bad

    log = le.tmp / "events.log"
    owner = spawn_lease(le, run_args(D1, worker_cmd(le, log, "owner", 20)))
    active = []
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        for label, argv, devices, measure in scripts:
            xcrun_before = len(xcrun_log.read_text().splitlines()) \
                if xcrun_log.exists() else 0
            xcode_before = len(xcodebuild_log.read_text().splitlines()) \
                if xcodebuild_log.exists() else 0
            proc = subprocess.Popen(
                argv, cwd=le.tmp, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            active.append(proc)
            try:
                assert wait_for_status(
                    le,
                    lambda s, label=label: any(
                        q.get("label") == label for q in s["waiting"]),
                    timeout=6)
                state = status(le)
                entry = next(q for q in state["waiting"]
                             if q.get("label") == label)
                assert set(entry.get("device_udids", [])) == devices
                assert bool(entry.get("measure")) is measure
                # By the time the entrypoint is visibly queued it must not
                # have reached a build/test or mutating simctl call.
                bad = forbidden_tool_use(xcrun_before, xcode_before)
                assert not bad, (label, bad)
            finally:
                if proc.poll() is None:
                    proc.kill()
                out, err = proc.communicate(timeout=3)
                assert proc.returncode is not None, (label, out, err)
    finally:
        for proc in active:
            cleanup_processes([proc])
        cleanup_processes([owner])


def test_verify_reports_a_refused_start_as_environment(lease_env):
    le = lease_env
    missing = "0A11CE00-0000-4000-8000-000000000099"
    verify = REPO_ROOT / "scripts" / "reader-sync" / "verify.py"
    cp = subprocess.run(
        [sys.executable, str(verify), "--driver", "simulator",
         "--leader-udid", D1, "--follower-udid", missing,
         "--url", "http://127.0.0.1:1"],
        cwd=le.tmp, env=le.env, text=True, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, timeout=8)
    assert cp.returncode == 2
    assert "does not exist" in cp.stderr or "not starting" in cp.stderr

    # chrome/real have no simulator resource to lease: unsupported declaration
    # combinations finish in the declaration phase without creating queue entries.
    before = set((le.home / "queue").glob("*.json"))
    for driver, extra in (
        ("chrome", ["--scenarios", str(le.tmp / "missing-scenarios.json")]),
        ("real", ["--surface", "ui"]),
    ):
        cp = subprocess.run(
            [sys.executable, str(verify), "--driver", driver,
             "--url", "http://127.0.0.1:1", *extra],
            cwd=le.tmp, env=le.env, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=8)
        assert cp.returncode == 3
    assert set((le.home / "queue").glob("*.json")) == before


def test_github_actions_runs_the_command_as_is(lease_env):
    le = lease_env
    xcrun_log = le.tmp / "xcrun.log"
    devices_json = json.dumps({"devices": {"iOS": [
        {"udid": D1, "name": "lease iPhone", "state": "Shutdown"},
        {"udid": D2, "name": "lease iPad", "state": "Shutdown"},
    ]}})
    _write_exe(
        le.bindir / "xcrun",
        "#!/bin/sh\n"
        f"echo xcrun \"$@\" >> {xcrun_log}\n"
        "if [ \"$1 $2 $3\" = \"simctl list devices\" ]; then\n"
        f"  cat <<'JSON'\n{devices_json}\nJSON\n"
        "fi\n"
        "if [ \"$1 $2\" = \"simctl create\" ]; then echo created-udid; fi\n"
        "exit 0\n",
    )

    log = le.tmp / "events.log"
    overlap = le.tmp / "actions-overlap"
    owner = spawn_lease(le, run_args(D1, worker_cmd(le, log, "owner", 0.8)))
    ci_waiter = None
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        env = dict(le.env)
        env["GITHUB_ACTIONS"] = "true"
        command = [
            "/bin/sh", "-c",
            "xcrun simctl create actions-device type runtime >/dev/null; "
            "echo actions-overlap >> " + str(overlap),
        ]
        cp = subprocess.run(
            [sys.executable, str(MAC_LEASE), *run_args(D1, command)],
            cwd=le.tmp, env=env, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=8)
        assert cp.returncode == 0, cp.stderr + cp.stdout
        assert overlap.exists()
        assert "simctl create" in xcrun_log.read_text()

        # CI=true without GITHUB_ACTIONS=true is only a CI-like local shell:
        # it must still queue behind the device owner.
        env = dict(le.env)
        env["CI"] = "true"
        ci_waiter = subprocess.Popen(
            [sys.executable, str(MAC_LEASE), *run_args(
                D1, worker_cmd(le, log, "ci-only", 0.02))],
            cwd=le.tmp, env=env, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE)
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        assert "ci-only" not in events(log)
    finally:
        cleanup_processes([p for p in (owner, ci_waiter) if p is not None])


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

    # If the outer mac_lease wrapper itself is SIGKILLed while its command
    # tree survives, the still-live fd guard/active lease is proof enough for
    # a later nested invocation in that orphaned command tree.
    log2 = le.tmp / "events-orphan-nested.log"
    go = le.tmp / "start-nested"
    script = le.tmp / "orphan-nested.sh"
    inner = [sys.executable, str(MAC_LEASE), "run", "--device", D1,
             "--", *worker_cmd(le, log2, "orphan-nested", 0.02)]
    script.write_text(
        "#!/bin/sh\n"
        f"echo parent-start >> {log2}\n"
        f"while [ ! -e {go} ]; do sleep 0.03; done\n"
        f"{shlex.join(inner)}\n"
        "sleep 0.25\n"
    )
    script.chmod(0o755)
    owner = spawn_lease(le, run_args(D1, [str(script)]))
    try:
        assert wait_until(lambda: log2.exists() and "parent-start" in log2.read_text())
        owner.kill()
        owner.wait(timeout=3)
        go.write_text("go")
        assert wait_until(
            lambda: "orphan-nested start" in log2.read_text(), timeout=6)
    finally:
        cleanup_processes([owner])


def test_a_nested_plain_run_inherits_an_outer_measurement(lease_env):
    le = lease_env
    log = le.tmp / "nested-measure-env.log"
    print_env = [
        sys.executable, "-c",
        "import os; open(" + repr(str(log)) + ", 'w').write("
        "os.environ.get('BOOKQ_MAC_LEASE_MEASURE', 'missing'))",
    ]
    nested = [sys.executable, str(MAC_LEASE), *run_args(D1, print_env)]
    outer = ["/bin/sh", "-c", shlex.join(nested)]
    cp = run_lease(le, run_args(D1, outer, measure=True))
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert log.read_text() == "1"


def test_a_tampered_measure_env_cannot_widen_a_plain_outer_lease(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    nested = [sys.executable, str(MAC_LEASE), *run_args(
        D1, worker_cmd(le, log, "nested-measure", 0.02), measure=True)]
    script = (
        "BOOKQ_MAC_LEASE_MEASURE=1; export BOOKQ_MAC_LEASE_MEASURE; "
        + shlex.join(nested)
    )
    cp = run_lease(le, run_args(D1, ["/bin/sh", "-c", script]))
    assert cp.returncode == 1
    assert "non-measurement lease" in cp.stderr
    assert "nested-measure" not in events(log)


def test_a_finished_outer_run_is_not_a_lease(lease_env):
    le = lease_env
    envfile = le.tmp / "lease-env"
    cp = run_lease(le, run_args(D1, [
        "/bin/sh", "-c",
        "env | grep '^BOOKQ_MAC_LEASE' > " + shlex.quote(str(envfile)),
    ]))
    assert cp.returncode == 0, cp.stderr + cp.stdout
    stale = dict(le.env)
    for line in envfile.read_text().splitlines():
        key, _eq, value = line.partition("=")
        stale[key] = value
    log = le.tmp / "events.log"
    cp = subprocess.run(
        [sys.executable, str(MAC_LEASE),
         *run_args(D1, worker_cmd(le, log, "fresh", 0.02))],
        cwd=le.tmp, env=stale, text=True, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, timeout=8)
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert "fresh" in events(log)
    # A finished parent must not make this an unaccounted nested execution:
    # the new invocation acquires and reports its own lease.
    assert "mac_lease: acquired" in cp.stderr


def test_open_simulator_tap_runs_as_a_nested_lease_inside_a_shell(lease_env):
    le = lease_env
    _xcrun_log, idb_log = install_fake_simulator_tools(le)
    open_sim = REPO_ROOT / "scripts/open-simulator.sh"
    command = "/bin/sh -c " + shlex.quote(
        f"{open_sim} tap 10 20 --udid {D1}")
    cp = run_lease(le, run_args(D1, ["/bin/sh", "-c", command]), timeout=10)
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert "ui tap 10 20 --udid " + D1 in idb_log.read_text()


def test_open_simulator_tap_keeps_the_udid_resolved_before_the_lease_wait(lease_env):
    le = lease_env
    _xcrun_log, idb_log = install_fake_simulator_tools(le)
    cp = subprocess.run(
        [str(REPO_ROOT / "scripts" / "open-simulator.sh"), "tap", "1", "2"],
        cwd=le.tmp, env=le.env, text=True, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, timeout=10)
    assert cp.returncode == 0, cp.stderr + cp.stdout
    line = idb_log.read_text().strip()
    assert f"--udid {D1}" in line
    assert f"--udid {D2}" not in line


def test_open_simulator_shutdown_uses_the_snapshot_of_booted_udids(lease_env):
    le = lease_env
    xcrun_log, _idb_log = install_fake_simulator_tools(le)
    cp = subprocess.run(
        [str(REPO_ROOT / "scripts" / "open-simulator.sh"), "shutdown"],
        cwd=le.tmp, env=le.env, text=True, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, timeout=10)
    assert cp.returncode == 0, cp.stderr + cp.stdout
    lines = xcrun_log.read_text().splitlines()
    assert f"simctl shutdown {D1}" in lines
    assert f"simctl shutdown {D2}" in lines
    assert "simctl shutdown booted" not in lines


def test_open_simulator_shutdown_continues_after_a_target_already_stopped(lease_env):
    le = lease_env
    xcrun_log = le.tmp / "xcrun-shutdown-race.log"
    xcrun = le.bindir / "xcrun"
    xcrun.write_text(
        "#!/usr/bin/env python3\n"
        "import json, sys\n"
        f"log = {str(xcrun_log)!r}\n"
        f"d1 = {D1!r}; d2 = {D2!r}\n"
        "args = sys.argv[1:]\n"
        "with open(log, 'a') as f: f.write(' '.join(args) + '\\n')\n"
        "def payload(states):\n"
        "    return {'devices': {'iOS': [\n"
        "        {'udid': d1, 'name': 'first', 'state': states[0]},\n"
        "        {'udid': d2, 'name': 'second', 'state': states[1]},\n"
        "    ]}}\n"
        "if args[:4] == ['simctl', 'list', 'devices', 'booted'] and '-j' in args:\n"
        "    print(json.dumps(payload(['Booted', 'Booted'])))\n"
        "    raise SystemExit(0)\n"
        "if args[:3] == ['simctl', 'list', 'devices'] and '-j' in args:\n"
        "    print(json.dumps(payload(['Shutdown', 'Booted'])))\n"
        "    raise SystemExit(0)\n"
        "if args[:2] == ['simctl', 'shutdown'] and len(args) >= 3:\n"
        "    if args[2] == d1:\n"
        "        sys.stderr.write('Unable to shutdown device in current state: Shutdown\\n')\n"
        "        raise SystemExit(1)\n"
        "    raise SystemExit(0)\n"
        "raise SystemExit(0)\n"
    )
    xcrun.chmod(0o755)

    cp = subprocess.run(
        [str(REPO_ROOT / "scripts" / "open-simulator.sh"), "shutdown"],
        cwd=le.tmp, env=le.env, text=True, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, timeout=10)
    assert cp.returncode == 0, cp.stderr + cp.stdout
    lines = xcrun_log.read_text().splitlines()
    assert f"simctl shutdown {D1}" in lines
    assert f"simctl shutdown {D2}" in lines
    assert f"Simulator already shutdown ({D1})" in cp.stdout
    assert f"Simulator shutdown ({D2})" in cp.stdout


def mac_lease_use_check(script_path: Path, wt: Path, env) -> int:
    text = script_path.read_text()
    start = text.index("mac_lease_uses_worktree() {")
    end = text.index("\n}\n", start) + 3
    func = text[start:end]
    return subprocess.run(
        ["bash", "-c", func + '\nmac_lease_uses_worktree "$1" "$2"',
         "_", str(wt), str(REPO_ROOT / "scripts/mac_lease.py")],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE).returncode


def test_cleanup_in_use_checks_include_mac_lease_records(lease_env):
    le = lease_env
    for script in ("scripts/cleanup-worktrees.sh", "scripts/test-preflight.sh"):
        text = (REPO_ROOT / script).read_text()
        assert "mac_lease_uses_worktree" in text
        assert "mac_lease\\.py" in text

    wt = le.tmp / "leased-worktree"
    wt.mkdir()
    owner = spawn_lease(le, run_args(
        D1, worker_cmd(le, le.tmp / "events-cleanup.log", "owner", 0.4)), cwd=wt)
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        assert mac_lease_use_check(REPO_ROOT / "scripts/test-preflight.sh", wt, le.env) == 0
        assert mac_lease_use_check(REPO_ROOT / "scripts/cleanup-worktrees.sh", wt, le.env) == 0
        assert wait_process(owner, timeout=8) == 0
        assert mac_lease_use_check(REPO_ROOT / "scripts/test-preflight.sh", wt, le.env) == 1
    finally:
        cleanup_processes([owner])


def test_the_entry_scripts_and_agent_rules_use_the_lease():
    for rel in (
        ".github/scripts/ios-ui-test.sh",
        "scripts/ios-perf-turns.sh",
        "scripts/open-simulator.sh",
        "scripts/sim-gesture-battery.sh",
        "scripts/reader-sync/verify_drivers.py",
        "AGENTS.md",
    ):
        assert "mac_lease" in (REPO_ROOT / rel).read_text(), rel
    for rel in (
        ".github/scripts/ios-ui-test.sh",
        "scripts/ios-perf-turns.sh",
        "scripts/open-simulator.sh",
        "scripts/sim-gesture-battery.sh",
    ):
        assert "BOOKQ_MAC_LEASE_CHILD_PID" in (REPO_ROOT / rel).read_text(), rel

    assert "mac_lease_has_other_active" in (
        REPO_ROOT / ".github/scripts/ios-ui-test.sh").read_text()


def hook_run(command: str):
    payload = json.dumps({"tool_input": {"command": command}})
    return subprocess.run(
        [sys.executable, str(HOOK)], input=payload, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5,
    )


def c9_blocked_commands():
    return [
        "xcodebuild test -project ios/Bookq.xcodeproj",
        "xcodebuild build -scheme Bookq",
        "xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq test",
        "xcodebuild -scheme Bookq",
        "xcodebuild build-for-testing -scheme Bookq",
        "xcodebuild test-without-building -scheme Bookq",
        "VAR=x xcodebuild test -scheme Bookq",
        "xcrun xcodebuild test -scheme Bookq",
        "xcrun --run xcodebuild test -scheme Bookq",
        "xcrun --sdk iphoneos xcodebuild test -scheme Bookq",
        "simctl boot " + D1,
        "xcrun --run simctl boot " + D1,
        "xcrun simctl shutdown " + D1,
        "xcrun simctl erase " + D1,
        "xcrun simctl install " + D1 + " /tmp/Bookq.app",
        "xcrun simctl uninstall " + D1 + " dev.bookq.reader",
        "xcrun simctl delete " + D1,
        "xcrun simctl launch " + D1 + " dev.bookq.reader",
        "xcrun simctl terminate " + D1 + " dev.bookq.reader",
        "xcrun simctl openurl " + D1 + " https://example.com",
        "xcrun simctl create iPhone iPhone17 runtime",
        "xcrun simctl clone " + D1 + " clone-device",
    ]


def c9_allowed_commands():
    return [
        "xcodebuild -version",
        "xcodebuild -list -project ios/Bookq.xcodeproj",
        "xcodebuild -showsdks",
        "xcodebuild -showdestinations -scheme Bookq",
        "xcodebuild -showBuildSettings -scheme Bookq",
        "xcodebuild -help",
        "xcrun simctl list devices",
        "xcrun simctl listapps " + D1,
        "xcrun simctl io " + D1 + " screenshot /tmp/sim.png",
        "xcrun simctl bootstatus " + D1,
        "xcrun simctl get_app_container " + D1 + " dev.bookq.reader",
        "xcrun simctl getenv " + D1 + " HOME",
        "xcrun simctl spawn " + D1 + " log show",
        "xcrun simctl diagnose",
        "xcrun simctl help",
        "python3 scripts/mac_lease.py run --device " + D1 +
        " -- xcodebuild test -project ios/Bookq.xcodeproj",
        "./scripts/mac_lease.py run --measure --device " + D1 +
        " -- scripts/ios-perf-turns.sh lib " + D1,
    ]


def test_the_hook_stops_direct_builds_and_device_changes():
    for command in c9_blocked_commands():
        cp = hook_run(command)
        assert cp.returncode == 2, command
        assert "scripts/mac_lease.py run" in cp.stderr
        if " simctl create " in command or " simctl clone " in command:
            assert "xcrun simctl create <name>" in cp.stderr
            assert "existing UDID" in cp.stderr


def test_the_hook_lets_reads_and_leased_commands_through():
    for command in c9_allowed_commands():
        cp = hook_run(command)
        assert cp.returncode == 0, (command, cp.stderr)


def test_the_hook_checks_every_part_of_a_compound_command():
    for command in (
        "xcodebuild -version && xcodebuild test -scheme Bookq",
        "echo mac_lease.py; xcodebuild test -scheme Bookq",
    ):
        cp = hook_run(command)
        assert cp.returncode == 2, command
        assert "scripts/mac_lease.py run" in cp.stderr


def load_hook_module():
    spec = importlib.util.spec_from_file_location("mac_lease_hook", HOOK)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def wildcard_match(pattern: str, value: str) -> bool:
    def recur(pi: int, vi: int) -> bool:
        if pi == len(pattern):
            return vi == len(value)
        if pattern[pi] == "*":
            return any(recur(pi + 1, end) for end in range(vi, len(value) + 1))
        if vi < len(value) and (pattern[pi] == "?" or pattern[pi] == value[vi]):
            return recur(pi + 1, vi + 1)
        return False
    if recur(0, 0):
        return True
    # OpenCode treats a shell pattern ending in " *" as also matching the
    # command without arguments.
    return pattern.endswith(" *") and value == pattern[:-2]


def opencode_decision(rules: dict, command: str) -> str:
    hook = load_hook_module()
    outcomes = []
    for segment in hook.command_segments(hook.shell_tokens(command)):
        resource = " ".join(segment)
        effect = "ask"
        for pattern, candidate in rules.items():
            if wildcard_match(pattern, resource):
                effect = candidate
        outcomes.append(effect)
    if "deny" in outcomes:
        return "deny"
    if "ask" in outcomes:
        return "ask"
    return "allow"


def test_opencode_denies_the_same_commands():
    configs = [REPO_ROOT / "opencode.json",
               REPO_ROOT / ".opencode" / "opencode.json"]
    destructive_wrapped = [
        "python3 scripts/mac_lease.py run --device " + D1 + " -- rm -rf /tmp/bookq-target",
        "python3 scripts/mac_lease.py run --device " + D1 + " -- git push origin main --force",
    ]
    commands = (c9_blocked_commands() + c9_allowed_commands() + [
        "xcodebuild -version && xcodebuild test -scheme Bookq",
        "echo mac_lease.py; xcodebuild test -scheme Bookq",
    ] + destructive_wrapped)
    for path in configs:
        data = json.loads(path.read_text())
        rules = data["permission"]["bash"]
        decisions = {command: opencode_decision(rules, command)
                     for command in commands}
        for command in c9_blocked_commands() + [
            "xcodebuild -version && xcodebuild test -scheme Bookq",
            "echo mac_lease.py; xcodebuild test -scheme Bookq",
            # Lease permission must not become a wrapper that re-allows the
            # repository's pre-existing destructive-command denials.
        ] + destructive_wrapped:
            assert decisions[command] == "deny", (path, command,
                                                  decisions[command])
        for command in c9_allowed_commands():
            assert decisions[command] == "allow", (path, command,
                                                   decisions[command])
    agents = (REPO_ROOT / "AGENTS.md").read_text()
    assert "python3 scripts/mac_lease.py run --device <UDID-or-name> -- <command>" in agents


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


def test_a_leased_build_records_its_derived_data(lease_env):
    le = lease_env
    xcode_log = le.tmp / "xcodebuild-args.log"
    _write_exe(
        le.bindir / "xcodebuild",
        "#!/bin/sh\n"
        "echo \"$@\" >> " + str(xcode_log) + "\n"
        "exit 0\n",
    )

    explicit_dd = le.derived / "Bookq-explicit-dd"

    direct_wt = le.tmp / "direct-wt"
    direct_wt.mkdir()
    cp = run_lease(le, run_args(D1, [
        "xcodebuild", "test", "-scheme", "Bookq",
        "-derivedDataPath", str(explicit_dd),
    ]), cwd=direct_wt)
    assert cp.returncode == 0, cp.stderr + cp.stdout

    implicit_wt = le.tmp / "implicit-wt"
    implicit_wt.mkdir()
    cp = run_lease(le, run_args(D1, [
        "xcodebuild", "test", "-scheme", "Bookq",
    ]), cwd=implicit_wt)
    assert cp.returncode == 0, cp.stderr + cp.stdout

    # Shell scripts are the important recording path: the entry scripts invoke
    # xcodebuild several commands below the leased shell, so the shim rather
    # than argv inspection of the immediate child must do the recording.
    script_wt = le.tmp / "script-wt"
    script_wt.mkdir()
    script = script_wt / "build-inside.sh"
    script.write_text("#!/bin/sh\nxcodebuild test -scheme Bookq\n")
    script.chmod(0o755)
    cp = run_lease(le, run_args(D1, [str(script)]), cwd=script_wt)
    assert cp.returncode == 0, cp.stderr + cp.stdout

    lines = xcode_log.read_text().splitlines()
    assert len(lines) == 3
    implicit_lines = [line for line in lines if str(explicit_dd) not in line]
    assert len(implicit_lines) == 2
    implicit_dd = None
    for line in implicit_lines:
        parts = line.split()
        assert "-parallel-testing-enabled" in parts
        assert parts[parts.index("-parallel-testing-enabled") + 1] == "NO"
        assert "-derivedDataPath" in parts
        dd = Path(parts[parts.index("-derivedDataPath") + 1])
        assert str(dd).startswith(str(le.derived))
        if implicit_dd is None:
            implicit_dd = dd
    assert implicit_dd is not None

    def record_for(dd: Path):
        for record in derived_records(le):
            data = json.loads(record.read_text())
            if data.get("path") == str(dd):
                return data
        raise AssertionError(f"no record for {dd}: {derived_records(le)}")

    explicit = record_for(explicit_dd)
    assert explicit["worktree"] == str(direct_wt)
    assert str(direct_wt) in explicit["worktrees"]
    assert time.time() - float(explicit["last_used_at"]) < 60
    assert explicit.get("lease_id")

    # Identify the two implicit per-worktree outputs from their records rather
    # than assuming the digest in the test.
    implicit_records = []
    for record in derived_records(le):
        data = json.loads(record.read_text())
        if data.get("path") != str(explicit_dd):
            implicit_records.append(data)
    assert len(implicit_records) == 2
    by_wt = {data["worktree"]: data for data in implicit_records}
    assert set(by_wt) == {str(implicit_wt), str(script_wt)}
    for wt in (implicit_wt, script_wt):
        data = by_wt[str(wt)]
        assert str(data["path"]).startswith(str(le.derived))
        assert str(wt) in data["worktrees"]
        assert time.time() - float(data["last_used_at"]) < 60
        assert data.get("lease_id")


def test_a_symlinked_derived_output_is_recorded_once(lease_env):
    le = lease_env
    _write_exe(le.bindir / "xcodebuild", "#!/bin/sh\nexit 0\n")
    real_root = le.tmp / "real-dd-root"
    real_root.mkdir()
    link_root = le.tmp / "linked-dd-root"
    link_root.symlink_to(real_root, target_is_directory=True)
    linked_dd = link_root / "Bookq-perf-shared"

    cp = run_lease(le, run_args(
        D1,
        ["xcodebuild", "test", "-scheme", "Bookq",
         "-derivedDataPath", str(linked_dd)],
        extra=["--derived-data", str(linked_dd)]))
    assert cp.returncode == 0, cp.stderr + cp.stdout

    records = derived_records(le)
    assert len(records) == 1
    data = json.loads(records[0].read_text())
    assert data["path"] == str((real_root / "Bookq-perf-shared").resolve())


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
    # The lease worker's proof log is test scaffolding, not an uncommitted
    # worktree change whose safety should suppress the merged branch rule.
    (merged_wt / "events.log").unlink(missing_ok=True)

    shutil.rmtree(gone_wt)
    age_record_for(le, unused_dd)
    age_record_for(le, merged_dd, seconds=2 * 86400)

    cp = run_lease(le, ["gc", "--apply"])
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert not gone_dd.exists()
    assert not merged_dd.exists()
    assert not unused_dd.exists()
    assert active_dd.exists()


def test_gc_waits_for_every_worktree_that_used_it(lease_env):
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

    shutil.rmtree(last_wt)
    cp = run_lease(le, ["gc", "--apply"])
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert not dd.exists()


def test_gc_keeps_a_fresh_branch_without_commits(lease_env):
    le = lease_env
    wt = le.tmp / "fresh-branch-wt"
    dd = le.derived / "Bookq-ci-fresh-branch"
    make_git_worktree_merged(wt)
    lease_once_with_derived(le, wt, dd)

    cp = run_lease(le, ["gc", "--apply"])
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert dd.exists()


def test_gc_does_not_treat_main_detached_or_dirty_as_merged(lease_env):
    le = lease_env
    cases = []
    for name in ("main-wt", "detached-wt", "dirty-wt"):
        wt = le.tmp / name
        dd = le.derived / ("Bookq-ci-" + name)
        make_git_worktree_merged(wt)
        lease_once_with_derived(le, wt, dd)
        cases.append((name, wt, dd))

    def git(wt, *args):
        subprocess.run(["git", *args], cwd=wt, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    for name, wt, dd in cases:
        if name == "main-wt":
            git(wt, "checkout", "-q", "main")
        elif name == "detached-wt":
            git(wt, "checkout", "-q", "--detach", "HEAD")
        else:
            with open(wt / "README", "a") as f:
                f.write("dirty\n")
        # Even old enough to pass the one-day merged grace, these shapes are
        # deliberately excluded by the same safety rules as cleanup-worktrees.
        age_record_for(le, dd, seconds=2 * 86400)

    cp = run_lease(le, ["gc", "--apply"])
    assert cp.returncode == 0, cp.stderr + cp.stdout
    for _name, _wt, dd in cases:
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
        # The process-table snapshot intentionally does not include the
        # holder. Open-file inspection has to read the kernel state at check
        # time rather than trusting that snapshot; a process can start after
        # the snapshot and already hold the candidate open.
        le.ps_out.write_text("")
        cp = run_lease(le, ["gc", "--apply"])
        assert cp.returncode == 0, cp.stderr + cp.stdout
        assert dd.exists()
    finally:
        sleeper.kill()
        sleeper.wait(timeout=3)
        le.ps_out.write_text("")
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
    # DERIVED_DATA_PATH names this one output, not the DerivedData root. Even
    # when it is exported in the caller's environment, GC must remain able to
    # reclaim the stale output instead of treating it as an undeletable root.
    env = dict(le.env)
    env["DERIVED_DATA_PATH"] = str(stale_dd)
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "started", 0.05)),
                   env=env)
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


def test_low_disk_on_either_volume_does_not_start(lease_env):
    le = lease_env

    def write_df(home_gib, derived_gib):
        mapping = {str(le.home): home_gib, str(le.derived): derived_gib}
        df_py = le.bindir / "df"
        df_py.write_text(
            "#!/usr/bin/env python3\n"
            "import sys\n"
            f"mapping = {mapping!r}\n"
            "target = sys.argv[-1]\n"
            "avail = mapping.get(target, 100)\n"
            "if avail is None:\n"
            "    sys.exit(2)\n"
            "print('Filesystem 1024-blocks Used Available Capacity Mounted on')\n"
            "print(f'/dev/disk1 104857600 1000 {avail * 1024 * 1024} 1% /')\n"
        )
        df_py.chmod(0o755)

    log = le.tmp / "events.log"
    for name, home_gib, derived_gib, low_path in (
        ("home-low", 11, 965, le.home),
        ("derived-low", 965, 11, le.derived),
    ):
        write_df(home_gib, derived_gib)
        cp = run_lease(le, run_args(
            D1, worker_cmd(le, log, name, 0.02)))
        assert cp.returncode == 1, (name, cp.stderr + cp.stdout)
        assert name not in events(log)
        out = cp.stdout + cp.stderr
        assert str(low_path) in out
        assert "11.0GiB" in out

    write_df(None, 965)
    cp = run_lease(le, run_args(D1, worker_cmd(le, log, "unreadable", 0.02)))
    assert cp.returncode == 1
    assert "unreadable" not in events(log)
    out = cp.stdout + cp.stderr
    assert "could not determine free disk space" in out
    assert str(le.home) in out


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


def test_the_real_command_is_marked_as_the_validated_immediate_child(lease_env):
    le = lease_env
    code = (
        "import os;"
        "print(os.environ.get('BOOKQ_MAC_LEASE_CHILD_PID'), os.getppid())"
    )
    cp = run_lease(le, run_args(D1, [sys.executable, "-c", code]))
    assert cp.returncode == 0, cp.stderr + cp.stdout
    token, ppid = cp.stdout.strip().split()
    assert token == ppid


def test_an_inherited_lease_env_does_not_bypass_nested_measurement_validation(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    entry = le.tmp / "entry.sh"
    nested = [
        sys.executable, str(MAC_LEASE), "run", "--measure", "--device", D1,
        "--", *worker_cmd(le, log, "nested", 0.02),
    ]
    entry.write_text(
        "#!/bin/sh\n"
        "if [ -z \"${BOOKQ_MAC_LEASE_ID:-}\" ] || "
        "[ \"${BOOKQ_MAC_LEASE_CHILD_PID:-}\" != \"$PPID\" ]; then\n"
        f"  exec {shlex.join(nested)}\n"
        "fi\n"
        f"echo direct-bypass >> {log}\n"
    )
    entry.chmod(0o755)
    cp = run_lease(le, run_args(
        D1, ["/bin/sh", "-c", f"{shlex.quote(str(entry))}; rc=$?; exit $rc"]))
    assert cp.returncode == 1
    assert "non-measurement lease" in cp.stderr
    assert "nested" not in events(log)
    if log.exists():
        assert "direct-bypass" not in log.read_text()


def test_a_killed_fd_guard_still_holds_the_lease_until_the_group_exits(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    release = le.tmp / "release-owner"
    owner_cmd = le.tmp / "owner-controlled.py"
    owner_cmd.write_text(
        "import time\n"
        f"log = {str(log)!r}; release = {str(release)!r}\n"
        "with open(log, 'a') as f: f.write('owner start %f\\n' % time.monotonic())\n"
        "while not __import__('os').path.exists(release): time.sleep(0.02)\n"
        "with open(log, 'a') as f: f.write('owner end %f\\n' % time.monotonic())\n"
    )
    owner = spawn_lease(le, run_args(D1, [sys.executable, str(owner_cmd)]))
    waiter = None
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        # `pid` remains the outer lease owner; `supervisor_pid` is the live
        # trusted fd guard a human can inspect after that owner is SIGKILLed.
        def fd_guard_ready():
            try:
                return int(status(le)["active"][0].get("supervisor_pid") or 0) > 0
            except (IndexError, TypeError, ValueError):
                return False
        assert wait_until(fd_guard_ready, timeout=5)
        child_pid = int(status(le)["active"][0]["supervisor_pid"])
        os.kill(child_pid, signal.SIGKILL)
        owner.kill()
        owner.wait(timeout=3)
        # With both wrappers gone the surviving direct command is the only
        # process that can still hold the inherited flock fds. The lock must
        # therefore keep the active record alive instead of making the
        # orphaned tree invisible to status and eligible for overlap.
        state = status(le)
        assert len(state["active"]) == 1, state
        assert int(state["active"][0].get("command_pgid") or 0) > 0

        waiter = spawn_lease(le, run_args(
            D1, worker_cmd(le, log, "waiter", 0.03)))
        assert wait_for_status(le, lambda s: len(s["waiting"]) == 1)
        assert "waiter" not in events(log)
        release.write_text("go")
        assert wait_process(waiter, timeout=8) == 0
        ev = events(log)
        assert ev["owner"]["end"] <= ev["waiter"]["start"]
        assert ev["waiter"]["start"] - ev["owner"]["end"] < 10
    finally:
        release.write_text("go")
        cleanup_processes([owner, waiter] if waiter else [owner])


def test_copied_live_lease_env_does_not_bypass_the_queue(lease_env):
    le = lease_env
    envfile = le.tmp / "live-lease-env"
    script = le.tmp / "capture-and-hold.sh"
    script.write_text(
        "#!/bin/sh\n"
        "env | grep '^BOOKQ_MAC_LEASE' > " + str(envfile) + "\n"
        + shlex.join(worker_cmd(le, le.tmp / "hold-events.log", "owner", 20)) + "\n"
    )
    script.chmod(0o755)
    owner = spawn_lease(le, run_args(D1, [str(script)]))
    try:
        assert wait_until(lambda: envfile.exists(), timeout=5)
        copied = dict(le.env)
        for line in envfile.read_text().splitlines():
            key, _eq, value = line.partition("=")
            copied[key] = value
        log = le.tmp / "foreign-events.log"
        cp = subprocess.run(
            [sys.executable, str(MAC_LEASE), *run_args(
                D1, worker_cmd(le, log, "foreign", 0.02),
                extra=["--no-wait"])],
            cwd=le.tmp, env=copied, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=8)
        assert cp.returncode == 75, cp.stderr + cp.stdout
        assert "foreign" not in events(log)
    finally:
        cleanup_processes([owner])


def test_sigint_cleanup_finishes_before_a_waiting_run_starts(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    child = le.tmp / "interruptible.py"
    child.write_text(
        "import signal, sys, time\n"
        "log = sys.argv[1]\n"
        "def write(line):\n"
        "    with open(log, 'a') as f: f.write(line + '\\n')\n"
        "def cleanup(_signum, _frame):\n"
        "    write('owner cleanup-start')\n"
        "    time.sleep(0.45)\n"
        "    write('owner cleanup-end')\n"
        "    raise SystemExit(0)\n"
        "signal.signal(signal.SIGINT, cleanup)\n"
        "signal.signal(signal.SIGTERM, cleanup)\n"
        "write('owner start')\n"
        "while True: time.sleep(0.1)\n"
    )
    owner = subprocess.Popen(
        [sys.executable, str(MAC_LEASE),
         *run_args(D1, [sys.executable, str(child), str(log)])],
        cwd=le.tmp, env=le.env, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        start_new_session=True)
    waiter = None
    try:
        assert wait_until(lambda: log.exists() and "owner start" in log.read_text())
        waiter = spawn_lease(le, run_args(D1, worker_cmd(le, log, "waiter", 0.05)))
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        os.killpg(owner.pid, signal.SIGINT)
        assert wait_process(owner, timeout=8) == 130
        assert wait_process(waiter, timeout=8) == 0
        lines = log.read_text().splitlines()
        cleanup_end = next(i for i, line in enumerate(lines)
                           if line == "owner cleanup-end")
        waiter_start = next(i for i, line in enumerate(lines)
                            if line.startswith("waiter start"))
        assert cleanup_end < waiter_start
    finally:
        cleanup_processes([p for p in (owner, waiter) if p is not None])


def test_gc_revalidates_a_candidate_that_becomes_active_after_collection(
        lease_env, monkeypatch):
    le = lease_env
    module = load_mac_lease_module()
    # This case exercises gc_apply_candidates's lease-lock revalidation, not
    # host process discovery. gc_collect runs in this pytest process, so
    # without a controlled snapshot a busy Linux xdist worker can look like
    # scan failure and make the candidate vanish before the race is tested.
    monkeypatch.setattr(module, "process_table", lambda: [])
    monkeypatch.setattr(module, "process_cwds", lambda pids=None: (set(), False))
    monkeypatch.setattr(
        module, "directory_has_open_files", lambda path: False)
    wt = le.tmp / "race-wt"
    dd = le.derived / "Bookq-ci-race"
    lease_once_with_derived(le, wt, dd)
    age_record_for(le, dd)
    candidates, _kept, _unrecorded = module.gc_collect(le.home, le.derived)
    assert any(item["path"] == str(dd) for item in candidates)

    log = wt / "events.log"
    active = spawn_lease(le, run_args(
        D3, worker_cmd(le, log, "active", 0.6),
        extra=["--derived-data", str(dd)]), cwd=wt)
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        removed = module.gc_apply_candidates(le.home, candidates, quiet=True)
        assert removed == []
        assert dd.exists()
        assert any(json.loads(path.read_text()).get("path") == str(dd)
                   for path in derived_records(le))
        assert wait_process(active) == 0
    finally:
        cleanup_processes([active])


def test_gc_rechecks_open_files_before_deleting(lease_env, monkeypatch):
    le = lease_env
    module = load_mac_lease_module()
    monkeypatch.setattr(module, "process_table", lambda: [])
    monkeypatch.setattr(module, "process_cwds", lambda pids=None: (set(), False))
    monkeypatch.setattr(
        module, "directory_has_open_files", lambda path: False)
    wt = le.tmp / "open-race-wt"
    dd = le.derived / "Bookq-ci-open-race"
    lease_once_with_derived(le, wt, dd)
    age_record_for(le, dd)
    candidates, _kept, _unrecorded = module.gc_collect(le.home, le.derived)
    assert any(item["path"] == str(dd) for item in candidates)

    # A lease-external process can open the tree after collection even when
    # it never becomes a lease owner. Deletion revalidates that state while
    # holding the lease lock, immediately before removing the candidate.
    monkeypatch.setattr(
        module, "directory_has_open_files", lambda path: True)
    removed = module.gc_apply_candidates(le.home, candidates, quiet=True)
    assert removed == []
    assert dd.exists()


def test_low_disk_is_checked_again_after_the_queue_wait(lease_env):
    le = lease_env
    log = le.tmp / "events.log"
    owner = spawn_lease(le, run_args(D1, worker_cmd(le, log, "owner", 0.6)))
    waiter = None
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        waiter = spawn_lease(le, run_args(D1, worker_cmd(le, log, "waiter", 0.05)))
        assert wait_for_status(le, lambda s: len(s["queue"]) == 1)
        le.df_out.write_text(_df_text(20))
        assert wait_process(owner) == 0
        assert wait_process(waiter) == 1
        assert "waiter" not in events(log)
    finally:
        cleanup_processes([p for p in (owner, waiter) if p is not None])


def install_fake_simulator_tools(le):
    xcrun_log = le.tmp / "xcrun-simctl.log"
    idb_log = le.tmp / "idb.log"
    xcrun = le.bindir / "xcrun"
    xcrun.write_text(
        "#!/usr/bin/env python3\n"
        "import json, os, sys\n"
        f"log = {str(xcrun_log)!r}\n"
        f"d1 = {D1!r}; d2 = {D2!r}\n"
        "args = sys.argv[1:]\n"
        "with open(log, 'a') as f: f.write(' '.join(args) + '\\n')\n"
        "def payload(order):\n"
        "    return {'devices': {'iOS': [\n"
        "        {'udid': order[0], 'name': 'first', 'state': 'Booted'},\n"
        "        {'udid': order[1], 'name': 'second', 'state': 'Booted'},\n"
        "    ]}}\n"
        "if args[:4] == ['simctl', 'list', 'devices', 'booted'] and '-j' in args:\n"
        "    order = [d2, d1] if os.environ.get('BOOKQ_MAC_LEASE_ID') else [d1, d2]\n"
        "    print(json.dumps(payload(order)))\n"
        "    raise SystemExit(0)\n"
        "if args[:3] == ['simctl', 'list', 'devices'] and '-j' in args:\n"
        "    print(json.dumps(payload([d1, d2])))\n"
        "    raise SystemExit(0)\n"
        "raise SystemExit(0)\n"
    )
    xcrun.chmod(0o755)
    idb = le.bindir / "idb"
    idb.write_text(
        "#!/bin/sh\n"
        f"echo \"$@\" >> {idb_log}\n"
    )
    idb.chmod(0o755)
    return xcrun_log, idb_log


def test_a_missing_device_is_reported_not_created(lease_env):
    le = lease_env
    xcrun_log = le.tmp / "missing-device-xcrun.log"
    devices_json = json.dumps({"devices": {"iOS": [
        {"udid": D1, "name": "lease iPhone", "state": "Shutdown"},
        {"udid": D2, "name": "lease iPad", "state": "Shutdown"},
    ]}})
    _write_exe(
        le.bindir / "xcrun",
        "#!/bin/sh\n"
        "echo xcrun \"$@\" >> " + str(xcrun_log) + "\n"
        "if [ \"$1 $2\" = \"--find simctl\" ]; then echo /fake/simctl; exit 0; fi\n"
        "if [ \"$1 $2 $3\" = \"simctl list devices\" ]; then\n"
        f"  cat <<'JSON'\n{devices_json}\nJSON\n"
        "fi\n"
        "if [ \"$1 $2\" = \"simctl create\" ]; then echo created-udid; fi\n"
        "exit 0\n",
    )
    _write_exe(le.bindir / "curl", "#!/bin/sh\nexit 0\n")
    _write_exe(le.bindir / "xcodebuild", "#!/bin/sh\nexit 0\n")
    missing = "missing-ci-device"
    env = dict(le.env)
    env.update({
        "UI_TEST_PORT": "18993",
        "IOS_TEST_RESULTS": str(le.tmp / "ios-results"),
        "IOS_DEVICE_NAME": missing,
        "SIMULATOR_DEVICE": missing,
    })
    invocations = [
        [sys.executable, str(MAC_LEASE), *run_args(
            missing, ["/bin/sh", "-c", "echo must-not-run"])],
        ["bash", str(REPO_ROOT / ".github/scripts/ios-ui-test.sh"),
         "http://127.0.0.1:18993"],
        ["bash", str(REPO_ROOT / "scripts/open-simulator.sh"), "verify"],
    ]
    for argv in invocations:
        cp = subprocess.run(
            argv, cwd=le.tmp, env=env, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=10)
        assert cp.returncode == 1, (argv, cp.stdout, cp.stderr)
        out = (cp.stdout + cp.stderr).lower()
        assert missing in out
        assert "lease iphone" in out and "lease ipad" in out
        assert "prepare" in out
        assert "must-not-run" not in cp.stdout

    # The default script-owned device is not an exception locally either:
    # when bookq-ci-tests is absent, ios-ui-test reports preparation instead
    # of provisioning a machine-wide simulator outside GitHub Actions.
    default_env = dict(env)
    default_env.pop("IOS_DEVICE_NAME", None)
    cp = subprocess.run(
        ["bash", str(REPO_ROOT / ".github/scripts/ios-ui-test.sh"),
         "http://127.0.0.1:18993"],
        cwd=le.tmp, env=default_env, text=True, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, timeout=10)
    assert cp.returncode == 1, (cp.stdout, cp.stderr)
    out = (cp.stdout + cp.stderr).lower()
    assert "bookq-ci-tests" in out
    assert "lease iphone" in out and "prepare" in out

    lines = xcrun_log.read_text().splitlines() if xcrun_log.exists() else []
    assert not any(" simctl create " in line or line.endswith("simctl create")
                   for line in lines), lines

    # The preparation guidance explicitly allows a UDID. Accepting only the
    # display name would make that correct guidance unusable on a Mac without
    # the script-owned device.
    owner = spawn_lease(le, run_args(
        D1, worker_cmd(le, le.tmp / "udid-owner-events.log", "owner", 20)))
    proc = None
    try:
        assert wait_for_status(le, lambda s: len(s["active"]) == 1)
        udid_env = dict(env)
        udid_env["IOS_DEVICE_NAME"] = D1
        proc = subprocess.Popen(
            ["bash", str(REPO_ROOT / ".github/scripts/ios-ui-test.sh"),
             "http://127.0.0.1:18993"],
            cwd=le.tmp, env=udid_env, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE)
        assert wait_for_status(
            le, lambda s: any(q.get("label") == "ios-ui-test"
                              for q in s["waiting"]), timeout=6)
        entry = next(q for q in status(le)["waiting"]
                     if q.get("label") == "ios-ui-test")
        assert entry.get("device_udids") == [D1]
    finally:
        if proc is not None:
            cleanup_processes([proc])
        cleanup_processes([owner])


def test_no_device_is_created_or_cloned(lease_env):
    le = lease_env
    xcrun_log = le.tmp / "xcrun.log"
    xcodebuild_log = le.tmp / "xcodebuild.log"
    devices_json = json.dumps({"devices": {"iOS": [
        {"udid": D1, "name": "lease iPhone", "state": "Shutdown"},
        {"udid": D2, "name": "lease iPad", "state": "Shutdown"},
        {"udid": D3, "name": "lease iPhone SE", "state": "Shutdown"},
    ]}})
    _write_exe(
        le.bindir / "xcrun",
        "#!/usr/bin/env python3\n"
        "import os, sys\n"
        f"log = {str(xcrun_log)!r}\n"
        f"devices_json = {devices_json!r}\n"
        "args = sys.argv[1:]\n"
        "with open(log, 'a') as f: f.write('xcrun ' + ' '.join(args) + '\\n')\n"
        "if len(args) >= 2 and args[0] in ['--find', '-f'] and args[1] == 'xcodebuild':\n"
        "    print('/fake/xcodebuild')\n"
        "    raise SystemExit(0)\n"
        "if args[:3] == ['simctl', 'list', 'devices']:\n"
        "    print(devices_json)\n"
        "    raise SystemExit(0)\n"
        "if args[:2] == ['simctl', 'create']:\n"
        "    print('0A11CE00-0000-4000-8000-000000000099')\n"
        "    raise SystemExit(0)\n"
        "if 'xcodebuild' in args:\n"
        "    i = args.index('xcodebuild')\n"
        "    real = os.environ.get('BOOKQ_MAC_LEASE_REAL_XCODEBUILD')\n"
        "    if real:\n"
        "        os.execv(real, [real] + args[i + 1:])\n"
        "raise SystemExit(0)\n",
    )
    _write_exe(
        le.bindir / "xcodebuild",
        "#!/bin/sh\n"
        f"echo xcodebuild \"$@\" >> {xcodebuild_log}\n"
        "exit 0\n",
    )

    mutations = (
        "xcrun simctl create bookq-ci-tests com.apple.CoreSimulator.SimType.iPhone-17 runtime",
        "xcrun simctl clone " + D1 + " clone1",
        "xcrun --run simctl create bookq-ci-tests com.apple.CoreSimulator.SimType.iPhone-17 runtime",
        "simctl create direct-create com.apple.CoreSimulator.SimType.iPhone-17 runtime",
        "simctl --set /tmp create direct-create com.apple.CoreSimulator.SimType.iPhone-17 runtime",
    )
    for mutation in mutations:
        cp = run_lease(le, run_args(D1, ["/bin/sh", "-c", mutation]))
        assert cp.returncode != 0, mutation
        assert "simctl" in cp.stderr and "blocked inside a lease" in cp.stderr

    # A direct test action without the flag gets NO appended, and a shell
    # script several process layers below the lease gets the same treatment.
    cp = run_lease(le, run_args(D1, [
        "xcodebuild", "test", "-project", "ios/Bookq.xcodeproj",
    ]))
    assert cp.returncode == 0, cp.stderr + cp.stdout
    script = le.tmp / "test-inside.sh"
    script.write_text("#!/bin/sh\nxcodebuild test -project ios/Bookq.xcodeproj\n")
    script.chmod(0o755)
    cp = run_lease(le, run_args(D1, [str(script)]))
    assert cp.returncode == 0, cp.stderr + cp.stdout
    cp = run_lease(le, run_args(D1, [
        "xcrun", "--run", "xcodebuild", "test", "-project", "ios/Bookq.xcodeproj",
    ]))
    assert cp.returncode == 0, cp.stderr + cp.stdout

    # Launcher options belong to the final real xcrun invocation. Losing
    # --sdk/--toolchain while passing through the xcodebuild shim would build
    # with the default toolchain instead of the requested one.
    cp = run_lease(le, run_args(D1, [
        "xcrun", "--sdk", "iphonesimulator",
        "--toolchain", "com.apple.dt.toolchain.XcodeDefault",
        "--run", "xcodebuild", "test", "-project", "ios/Bookq.xcodeproj",
    ]))
    assert cp.returncode == 0, cp.stderr + cp.stdout

    # --find is a query, not a launch: it must not execute xcodebuild.
    cp = run_lease(le, run_args(D1, ["xcrun", "-f", "xcodebuild"]))
    assert cp.returncode == 0, cp.stderr + cp.stdout
    assert "/fake/xcodebuild" in cp.stdout

    xcrun_lines = xcrun_log.read_text().splitlines() if xcrun_log.exists() else []
    assert not any(" simctl create " in line or " simctl clone " in line
                   or line.endswith("simctl create") or line.endswith("simctl clone")
                   for line in xcrun_lines), xcrun_lines
    assert not any("direct-create" in line or "clone1" in line
                   for line in xcrun_lines), xcrun_lines
    launcher_lines = [line for line in xcrun_lines
                      if "--sdk iphonesimulator" in line]
    assert len(launcher_lines) == 1, xcrun_lines
    assert "--toolchain com.apple.dt.toolchain.XcodeDefault" in launcher_lines[0]
    assert " xcodebuild test " in launcher_lines[0]
    xcode_lines = xcodebuild_log.read_text().splitlines()
    assert len(xcode_lines) == 4
    for line in xcode_lines:
        parts = line.split()
        assert "-parallel-testing-enabled" in parts
        assert parts[parts.index("-parallel-testing-enabled") + 1] == "NO"
