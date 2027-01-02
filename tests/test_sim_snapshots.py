"""The simulator's wallpaper snapshots must not pile up with every boot.

PosterBoard renders every wallpaper again on each simulator boot under a new
key and never removes the previous generation (65GB on one iPad in a week).
mac_lease.py drops them around each lease. CoreSimulator is faked, so these
run on Linux too; docs/ios-simulator.md has the procedure on a real device.
"""
from __future__ import annotations

import fcntl
import json
import os
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
MAC_LEASE = REPO_ROOT / "scripts" / "mac_lease.py"
SNAPSHOTS = REPO_ROOT / "scripts" / "sim_snapshots.py"
D1 = "0A11CE00-0000-4000-8000-000000000001"
D2 = "0A11CE00-0000-4000-8000-000000000002"
VERSION = ("data/Library/Application Support/PRBPosterExtensionDataStore/61/"
           "Extensions/com.apple.MercuryPoster/configurations/C0/versions/0")


def _exe(path: Path, text: str) -> None:
    path.write_text(text)
    path.chmod(0o755)


@pytest.fixture
def sim(tmp_path):
    bindir = tmp_path / "bin"
    devices = tmp_path / "Devices"
    for p in (bindir, devices, tmp_path / "derived"):
        p.mkdir()
    states = tmp_path / "devices.json"
    _exe(bindir / "xcrun", f"#!/bin/sh\ncat {states}\n")
    _exe(bindir / "ps", "#!/bin/sh\nexit 0\n")
    _exe(bindir / "df", "#!/bin/sh\n"
         "echo 'Filesystem 1024-blocks Used Available Capacity Mounted on'\n"
         "echo '/dev/disk1 104857600 1000 104857600 1% /'\n")

    def set_states(**by_udid):
        states.write_text(json.dumps({"devices": {"iOS": [
            {"udid": u, "name": n, "state": by_udid.get(n, "Shutdown")}
            for n, u in (("ipad", D1), ("iphone", D2))]}}))

    set_states()
    # What one boot leaves behind: a generation under a key never used again.
    boot = tmp_path / "boot.py"
    boot.write_text(
        "import pathlib, sys, uuid\n"
        "v = pathlib.Path(sys.argv[1]); key = uuid.uuid4().hex\n"
        "c = v / 'scratch/SnapshotCache.cachedb/PosterSnapshotCache.bundle'\n"
        "b = c / 'SnapshotBundles' / key / 'Snapshot.pks'\n"
        "b.mkdir(parents=True)\n"
        "(b / 'Composite.atx').write_bytes(b'x' * 65536)\n"
        "(c / 'cache.db').write_text('index')\n"
        "(v / f'RuntimeSnapshot-{key}-home.atx').write_bytes(b'x' * 4096)\n")

    env = {k: v for k, v in os.environ.items()
           if k not in ("CI", "GITHUB_ACTIONS")
           and not k.startswith("BOOKQ_MAC_LEASE_")}
    env.update({
        "PATH": f"{bindir}{os.pathsep}{env.get('PATH', '')}",
        "BOOKQ_SIM_DEVICES_DIR": str(devices),
        "BOOKQ_MAC_LEASE_HOME": str(tmp_path / "home"),
        "BOOKQ_MAC_LEASE_OWNER_DIR": str(tmp_path / "owners"),
        "BOOKQ_MAC_LEASE_DERIVED_ROOT": str(tmp_path / "derived"),
        "BOOKQ_MAC_LEASE_POLL_INTERVAL": "0.05",
    })
    for udid in (D1, D2):
        version = devices / udid / VERSION
        (version / "contents").mkdir(parents=True)
        (version / "contents/userInfo").write_text("the chosen wallpaper")
        app = devices / udid / "data/Containers/Data/Application/A/Documents"
        app.mkdir(parents=True)
        (app / "book.db").write_text("app data")

    def run(*cmd):
        return subprocess.run([sys.executable, *map(str, cmd)], env=env,
                              cwd=tmp_path, text=True, capture_output=True,
                              timeout=30)

    return SimpleNamespace(
        tmp=tmp_path, devices=devices, owners=tmp_path / "owners",
        set_states=set_states, run=run,
        version=lambda udid: devices / udid / VERSION,
        boot=lambda udid: run(boot, devices / udid / VERSION),
        leased_boot=lambda udid: run(
            MAC_LEASE, "run", "--device", udid, "--",
            sys.executable, boot, devices / udid / VERSION))


def generations(sim, udid) -> int:
    return len(list(sim.version(udid).glob(
        "scratch/SnapshotCache.cachedb/*/SnapshotBundles/*"))) + len(
        list(sim.version(udid).glob("RuntimeSnapshot*")))


def assert_kept(sim, udid):
    assert (sim.version(udid) / "contents/userInfo").read_text() \
        == "the chosen wallpaper"
    assert (sim.devices / udid / "data/Containers/Data/Application/A/Documents"
            / "book.db").read_text() == "app data"
    assert not list((sim.devices / udid / "data").glob(".bookq-*"))


def test_repeated_leased_boots_do_not_accumulate(sim):
    for _ in range(4):
        cp = sim.leased_boot(D1)
        assert cp.returncode == 0, cp.stderr
        assert generations(sim, D1) == 0
    assert_kept(sim, D1)


def test_a_lease_clears_what_boots_outside_it_left(sim):
    for _ in range(3):
        sim.boot(D1)
    assert generations(sim, D1) == 6
    seen = sim.tmp / "seen"
    cp = sim.run(MAC_LEASE, "run", "--device", D1, "--", "sh", "-c",
                 f"ls '{sim.version(D1)}' > {seen}")
    assert cp.returncode == 0, cp.stderr
    # Cleared before the command starts, not only afterwards.
    assert "RuntimeSnapshot" not in seen.read_text()
    assert_kept(sim, D1)


def test_a_lease_leaves_other_devices_alone(sim):
    sim.boot(D2)
    assert sim.leased_boot(D1).returncode == 0
    assert generations(sim, D2) == 2


def test_a_booted_device_is_not_touched(sim):
    sim.boot(D1)
    sim.set_states(ipad="Booted")
    assert sim.leased_boot(D1).returncode == 0
    assert generations(sim, D1) == 4
    assert sim.run(SNAPSHOTS, "--apply").returncode == 0
    assert generations(sim, D1) == 4


def test_an_unreadable_device_state_removes_nothing(sim):
    sim.boot(D1)
    (sim.tmp / "devices.json").write_text("not json")
    assert sim.run(SNAPSHOTS, "--apply").returncode == 0
    assert generations(sim, D1) == 2


def test_the_command_only_lists_by_default_and_skips_a_leased_device(sim):
    sim.boot(D1)
    sim.boot(D2)
    cp = sim.run(SNAPSHOTS)
    assert "would remove" in cp.stdout and generations(sim, D1) == 2

    sim.owners.mkdir(exist_ok=True)
    with open(sim.owners / f"{D2}.lock", "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        cp = sim.run(SNAPSHOTS, "--apply")
    assert "keep (leased)" in cp.stdout
    assert generations(sim, D1) == 0 and generations(sim, D2) == 2
    assert_kept(sim, D1)


def test_one_failing_device_does_not_stop_the_others(sim):
    sim.boot(D1)
    sim.boot(D2)
    data = sim.devices / D1 / "data"
    data.chmod(0o555)  # nowhere to move this device's snapshots
    try:
        cp = sim.run(SNAPSHOTS, "--apply")
    finally:
        data.chmod(0o755)
    assert cp.returncode == 0 and f"skip {D1}" in cp.stderr
    assert generations(sim, D1) == 2 and generations(sim, D2) == 0


def test_a_stop_during_the_removal_keeps_the_exit_code(sim):
    # Signal the lease once its command is done: the state query of the final
    # removal is the first thing that runs after it.
    (sim.tmp / "bin/xcrun").write_text(
        f"#!/bin/sh\nif [ -e {sim.tmp}/done ]; then kill -TERM $PPID; fi\n"
        f"cat {sim.tmp}/devices.json\n")
    sim.boot(D1)
    cp = sim.run(MAC_LEASE, "run", "--device", D1, "--", "sh", "-c",
                 f"touch {sim.tmp}/done; exit 7")
    assert cp.returncode == 7, cp.stderr
    assert not list((sim.tmp / "home/active").glob("*.json"))


def test_an_interrupted_removal_is_finished_next_time(sim):
    trash = sim.devices / D1 / "data/.bookq-snapshot-trash-dead/0"
    trash.mkdir(parents=True)
    (trash / "left.atx").write_text("x")
    assert sim.run(SNAPSHOTS, "--apply").returncode == 0
    assert_kept(sim, D1)


def test_teardown_and_preflight_also_collect_them():
    for script in ("sim-teardown.sh", "test-preflight.sh"):
        assert "sim_snapshots.py" in (REPO_ROOT / "scripts" / script).read_text()
