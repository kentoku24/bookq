"""scripts/ios_sim.py — iOS テスト端末の標準 (端末とランタイムの選択) の単体テスト。

simctl は差し替えるので、Simulator の無い Linux CI でも動く。
"""
from __future__ import annotations

import importlib.util
import json
import subprocess
from pathlib import Path

import pytest

SPEC = importlib.util.spec_from_file_location(
    "ios_sim", Path(__file__).resolve().parent.parent / "scripts" / "ios_sim.py")
ios_sim = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ios_sim)

RT = "com.apple.CoreSimulator.SimRuntime."
DT = "com.apple.CoreSimulator.SimDeviceType."
IPHONE = DT + "iPhone-18-Pro"
IPAD = DT + "iPad-Pro-13-inch-M5-12GB"


class FakeSimctl:
    """simctl の JSON 応答と、端末・ランタイムへの変更を真似る。"""

    def __init__(self):
        self.images = {}
        self.devices = {}
        self.calls = []
        self.add_runtime("IMG-272", "iOS-27-2", "27.2", "24B8117")
        self.add_runtime("IMG-273", "iOS-27-3", "27.3", "24C64")

    def add_runtime(self, image, name, version, build, *, available=True, platform="iphonesimulator"):
        self.images[image] = {
            "identifier": image, "build": build, "version": version, "sizeBytes": 8_000_000_000,
            "platformIdentifier": "com.apple.platform." + platform,
            "runtimeIdentifier": RT + name, "deletable": True, "available": available,
        }
        self.devices.setdefault(RT + name, [])

    def add_device(self, runtime, udid, name, device_type, state="Shutdown"):
        self.devices[RT + runtime].append({
            "udid": udid, "name": name, "deviceTypeIdentifier": device_type,
            "state": state, "isAvailable": True})

    def __call__(self, *args):
        self.calls.append(args)
        if args == ("runtime", "list", "-j"):
            return json.dumps(self.images)
        if args == ("list", "runtimes", "-j"):
            return json.dumps({"runtimes": [
                {"identifier": i["runtimeIdentifier"], "version": i["version"],
                 "name": "iOS " + i["version"], "buildversion": i["build"],
                 "isAvailable": i["available"]} for i in self.images.values()]})
        if args == ("list", "devices", "-j"):
            return json.dumps({"devices": self.devices})
        if args[0] == "create":
            _, name, device_type, runtime = args
            self.add_device(runtime[len(RT):], "NEW-UDID", name, device_type)
            return "NEW-UDID\n"
        if args[0] == "delete":
            for devs in self.devices.values():
                devs[:] = [d for d in devs if d["udid"] != args[1]]
            return ""
        if args[:2] == ("runtime", "delete"):
            del self.images[args[2]]
            return ""
        raise AssertionError("unexpected simctl call: %r" % (args,))

    @property
    def changes(self):
        return [c for c in self.calls if c[0] in ("create", "delete") or c[:2] == ("runtime", "delete")]


@pytest.fixture
def simctl(monkeypatch):
    fake = FakeSimctl()
    monkeypatch.setattr(ios_sim, "simctl", fake)
    monkeypatch.setattr(ios_sim, "simulator_processes", lambda: [])
    return fake


# ── 標準ランタイム ─────────────────────────────────────────────────────

def test_runtime_is_pinned_even_when_newer_ones_are_installed(simctl, capsys):
    simctl.add_runtime("IMG-280", "iOS-28-0", "28.0", "25A100")
    simctl.add_runtime("IMG-DUO", "iOS-27-2-iPhone19-4", "27.2", "24B91016s")
    assert ios_sim.main(["runtime"]) == 0
    assert capsys.readouterr().out == RT + "iOS-27-2\n"


@pytest.mark.parametrize("command", [["runtime"], ["check"], ["udid", "iphone"], ["prune", "--apply"]])
def test_missing_standard_runtime_stops_without_changing_anything(simctl, capsys, command):
    del simctl.images["IMG-272"]
    simctl.add_runtime("IMG-270", "iOS-27-0", "27.0", "24A434")
    assert ios_sim.main(command) == 2
    captured = capsys.readouterr()
    assert captured.out == ""
    assert "xcodebuild -downloadPlatform iOS -buildVersion 27.2" in captured.err
    assert simctl.changes == []


def test_unavailable_standard_runtime_is_not_reported_as_missing(simctl, capsys):
    simctl.images["IMG-272"]["available"] = False
    assert ios_sim.main(["udid", "iphone"]) == 2
    err = capsys.readouterr().err
    assert "iOS 27.2" in err and "使用できない状態" in err
    assert "-downloadPlatform" not in err


def test_devin_blueprint_installs_the_pinned_version(simctl, capsys):
    """blueprint はリポジトリを取得する前に動くので、版を直接書いている。"""
    assert ios_sim.main(["version"]) == 0
    version = capsys.readouterr().out.strip()
    text = (Path(__file__).resolve().parent.parent / ".devin" / "blueprint.yaml").read_text()
    assert "xcodebuild -downloadPlatform iOS -buildVersion %s\n" % version in text


def test_simctl_failure_is_not_reported_as_running_simulators(simctl, capsys, monkeypatch):
    def broken(*args):
        raise subprocess.CalledProcessError(72, ["xcrun", "simctl", *args])
    monkeypatch.setattr(ios_sim, "simctl", broken)
    assert ios_sim.main(["prune", "--apply"]) == 3
    assert "simctl" in capsys.readouterr().err


# ── 標準端末 ───────────────────────────────────────────────────────────

def test_udid_finds_the_device_on_the_standard_runtime(simctl, capsys):
    simctl.add_device("iOS-27-3", "NEWER", "iPhone 18 Pro", IPHONE, state="Booted")
    simctl.add_device("iOS-27-2", "MAX", "iPhone 18 Pro Max", IPHONE + "-Max")
    simctl.add_device("iOS-27-2", "STD", "iPhone 18 Pro", IPHONE)
    assert ios_sim.main(["udid", "iphone"]) == 0
    assert capsys.readouterr().out == "STD\n"
    assert simctl.changes == []


def test_udid_creates_the_device_when_absent(simctl, capsys):
    assert ios_sim.main(["udid", "ipad"]) == 0
    assert capsys.readouterr().out == "NEW-UDID\n"
    assert simctl.changes == [("create", "iPad Pro 13-inch (M5)", IPAD, RT + "iOS-27-2")]


def test_duo_uses_the_first_regular_runtime_that_supports_it(simctl, capsys):
    """iOS 27.2 の通常版は iPhone Duo に対応していない。"""
    assert ios_sim.main(["udid", "duo"]) == 0
    assert simctl.changes == [("create", "iPhone Duo", DT + "iPhone-Duo", RT + "iOS-27-3")]


def test_duo_runtime_is_optional(simctl, capsys):
    del simctl.images["IMG-273"]
    assert ios_sim.main(["check"]) == 0
    assert "未導入" in capsys.readouterr().out
    assert ios_sim.main(["udid", "duo"]) == 2
    assert "-buildVersion 27.3" in capsys.readouterr().err


def test_named_device_is_separate_from_the_default_one(simctl, capsys):
    simctl.add_device("iOS-27-2", "STD", "iPhone 18 Pro", IPHONE)
    simctl.add_device("iOS-27-3", "NEWER", "bookq-ci-tests", IPHONE)
    assert ios_sim.main(["udid", "iphone", "--name", "bookq-ci-tests"]) == 0
    assert capsys.readouterr().out == "NEW-UDID\n"
    assert simctl.changes == [("create", "bookq-ci-tests", IPHONE, RT + "iOS-27-2")]


def test_same_name_with_another_model_is_not_reused(simctl, capsys):
    simctl.add_device("iOS-27-2", "WRONG", "bookq-ci-tests", IPHONE + "-Max")
    assert ios_sim.main(["udid", "iphone", "--name", "bookq-ci-tests"]) == 0
    assert capsys.readouterr().out == "NEW-UDID\n"


# ── 標準外の検出と削除 ─────────────────────────────────────────────────

def test_check_passes_and_names_the_extra_runtimes(simctl, capsys):
    simctl.add_runtime("IMG-270", "iOS-27-0", "27.0", "24A434")
    simctl.add_runtime("IMG-W", "watchOS-27-2", "27.2", "24S118", platform="watchsimulator")
    assert ios_sim.main(["check"]) == 0
    out = capsys.readouterr().out
    assert "標準外: iOS 27.0 (24A434) 8.0GB" in out
    assert out.count("標準外: ") == 1  # Duo 用の 27.3 と watchOS は標準外ではない
    assert "ios_sim.py prune" in out


def test_prune_without_apply_only_lists(simctl, capsys):
    simctl.add_runtime("IMG-270", "iOS-27-0", "27.0", "24A434")
    simctl.add_device("iOS-27-0", "OLD", "my-old-phone", IPHONE)
    assert ios_sim.main(["prune"]) == 0
    out = capsys.readouterr().out
    assert "iOS 27.0 (24A434)" in out and "my-old-phone" in out and "--apply" in out
    assert simctl.changes == []


def test_prune_apply_removes_extra_runtimes_and_their_devices_only(simctl):
    simctl.add_runtime("IMG-270", "iOS-27-0", "27.0", "24A434")
    simctl.add_runtime("IMG-DUO", "iOS-27-2-iPhone19-4", "27.2", "24B91016s")
    simctl.add_runtime("IMG-W", "watchOS-27-2", "27.2", "24S118", platform="watchsimulator")
    simctl.add_device("iOS-27-0", "OLD", "iPhone 18 Pro", IPHONE)
    simctl.add_device("iOS-27-2", "STD", "iPhone 18 Pro", IPHONE)
    assert ios_sim.main(["prune", "--apply"]) == 0
    assert sorted(simctl.images) == ["IMG-272", "IMG-273", "IMG-W"]
    left = [d["udid"] for devs in simctl.devices.values() for d in devs]
    assert "STD" in left and "OLD" not in left


def test_prune_apply_prepares_the_standard_devices_before_deleting(simctl, capsys):
    """消された端末の持ち主が、すぐ標準端末に移れるようにする。"""
    simctl.add_runtime("IMG-270", "iOS-27-0", "27.0", "24A434")
    simctl.add_device("iOS-27-0", "OLD", "my-old-phone", IPHONE)
    simctl.add_device("iOS-27-2", "STD", "iPhone 18 Pro", IPHONE)
    assert ios_sim.main(["prune", "--apply"]) == 0
    assert [c[:2] for c in simctl.changes] == [
        ("create", "iPad Pro 13-inch (M5)"), ("create", "iPhone Duo"),
        ("runtime", "delete"), ("delete", "OLD")]
    assert "iPhone 18 Pro (STD)" in capsys.readouterr().out


def test_prune_apply_works_without_the_optional_duo_runtime(simctl):
    del simctl.images["IMG-273"]
    simctl.add_runtime("IMG-270", "iOS-27-0", "27.0", "24A434")
    assert ios_sim.main(["prune", "--apply"]) == 0
    assert sorted(simctl.images) == ["IMG-272"]
    assert ("create", "iPhone Duo") not in [c[:2] for c in simctl.changes]


def test_prune_apply_refuses_to_delete_a_duo_that_cannot_be_replaced(simctl, capsys):
    """iOS 27.3 が無いと、消した iPhone Duo の代わりを作れない。"""
    del simctl.images["IMG-273"]
    simctl.add_runtime("IMG-DUO", "iOS-27-2-iPhone19-4", "27.2", "24B91016s")
    simctl.add_device("iOS-27-2-iPhone19-4", "OLD-DUO", "iPhone Duo", DT + "iPhone-Duo")
    assert ios_sim.main(["prune", "--apply"]) == 2
    err = capsys.readouterr().err
    assert "iPhone Duo" in err and "xcodebuild -downloadPlatform iOS -buildVersion 27.3" in err
    assert simctl.changes == []


@pytest.mark.parametrize("state", ["Booted", "Booting", "Shutting Down"])
def test_prune_apply_refuses_while_any_simulator_runs(simctl, capsys, state):
    """1 つ消すと全ランタイムの端末が止まる — 無関係な watchOS の端末でも拒否する。"""
    simctl.add_runtime("IMG-270", "iOS-27-0", "27.0", "24A434")
    simctl.add_runtime("IMG-W", "watchOS-27-2", "27.2", "24S118", platform="watchsimulator")
    simctl.add_device("watchOS-27-2", "W", "someones-watch", DT + "Watch", state=state)
    assert ios_sim.main(["prune", "--apply"]) == 1
    assert "someones-watch" in capsys.readouterr().err
    assert simctl.changes == []


def test_prune_never_touches_another_build_of_a_standard_version(simctl):
    """同じ版の別ビルドは、標準端末と同じ runtimeIdentifier を持つ。"""
    simctl.add_runtime("IMG-272-OLD", "iOS-27-2", "27.2", "24B8100")
    simctl.add_device("iOS-27-2", "STD", "iPhone 18 Pro", IPHONE)
    assert ios_sim.main(["prune", "--apply"]) == 0
    assert simctl.changes == []


def test_prune_apply_refuses_while_parallel_test_clones_run(simctl, capsys, monkeypatch):
    """xcodebuild の並列テストの端末は別の端末セットにあり、list devices に出ない。"""
    simctl.add_runtime("IMG-270", "iOS-27-0", "27.0", "24A434")
    monkeypatch.setattr(ios_sim, "simulator_processes", lambda: ["123 launchd_sim XCTestDevices/CLONE"])
    assert ios_sim.main(["prune", "--apply"]) == 1
    assert "XCTestDevices/CLONE" in capsys.readouterr().err
    assert simctl.changes == []


def two_extra_runtimes(simctl):
    simctl.add_runtime("IMG-270", "iOS-27-0", "27.0", "24A434")
    simctl.add_runtime("IMG-271", "iOS-27-1", "27.1", "24A900")
    simctl.add_device("iOS-27-0", "OLD-270", "iPhone 18 Pro", IPHONE)
    simctl.add_device("iOS-27-1", "OLD-271", "iPhone 18 Pro", IPHONE)
    simctl.add_device("iOS-27-2", "STD", "iPhone 18 Pro", IPHONE)


@pytest.mark.parametrize("boots_after, kept", [
    ("create", {"IMG-270", "OLD-270", "IMG-271", "OLD-271"}),  # 標準端末を用意した直後
    ("runtime", {"IMG-271", "OLD-271"}),                       # 1 つ目のランタイムを消した直後
])
def test_prune_keeps_the_rest_when_a_simulator_boots_midway(simctl, monkeypatch, boots_after, kept):
    """中止したときに、ランタイムだけ残って端末のデータが消えていることがないようにする。"""
    two_extra_runtimes(simctl)

    def boot_midway(*args):
        out = simctl(*args)
        if args[0] == boots_after and "list" not in args:
            simctl.devices[RT + "iOS-27-2"][0]["state"] = "Booted"
        return out

    monkeypatch.setattr(ios_sim, "simctl", boot_midway)
    assert ios_sim.main(["prune", "--apply"]) == 1
    left = set(simctl.images) | {d["udid"] for devs in simctl.devices.values() for d in devs}
    assert {x for x in left if x.endswith(("270", "271"))} == kept


def test_prune_keeps_the_devices_when_the_runtime_cannot_be_deleted(simctl, monkeypatch):
    two_extra_runtimes(simctl)

    def refuse_runtime_delete(*args):
        if args[:2] == ("runtime", "delete"):
            raise subprocess.CalledProcessError(1, ["xcrun", "simctl", *args])
        return simctl(*args)

    monkeypatch.setattr(ios_sim, "simctl", refuse_runtime_delete)
    assert ios_sim.main(["prune", "--apply"]) == 3
    assert [c for c in simctl.changes if c[0] == "delete"] == []


def test_prune_keeps_the_devices_until_every_build_of_their_version_is_deleted(simctl, monkeypatch):
    """同じ版の別ビルドは端末を共有する。1 つでも残るなら端末も残す。"""
    simctl.add_runtime("IMG-270A", "iOS-27-0", "27.0", "24A434")
    simctl.add_runtime("IMG-270B", "iOS-27-0", "27.0", "24A400")
    simctl.add_device("iOS-27-0", "OLD", "iPhone 18 Pro", IPHONE)

    def refuse_second_delete(*args):
        if args == ("runtime", "delete", "IMG-270B"):
            raise subprocess.CalledProcessError(1, ["xcrun", "simctl", *args])
        return simctl(*args)

    monkeypatch.setattr(ios_sim, "simctl", refuse_second_delete)
    assert ios_sim.main(["prune", "--apply"]) == 3
    assert "IMG-270A" not in simctl.images
    assert [d["udid"] for d in simctl.devices[RT + "iOS-27-0"]] == ["OLD"]


def test_prune_with_nothing_extra(simctl, capsys):
    assert ios_sim.main(["prune", "--apply"]) == 0
    assert "標準外の iOS ランタイムはありません" in capsys.readouterr().out
    assert simctl.changes == []
