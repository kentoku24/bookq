#!/usr/bin/env python3
"""iOS テスト端末の標準 — 端末とランタイムをここだけで決める。

Usage:
  ./scripts/ios_sim.py version                       標準の iOS の版
  ./scripts/ios_sim.py runtime                       標準ランタイムの識別子
  ./scripts/ios_sim.py udid iphone|ipad|duo [--name N]
                                                     標準端末の UDID (無ければ端末を作る)
  ./scripts/ios_sim.py check                         標準の状態と、標準外の iOS ランタイム
  ./scripts/ios_sim.py prune [--apply]               標準外の iOS ランタイムとその端末を消す

iOS の版は、CI とローカルを揃えるために固定する。Xcode を更新しても変えない。
ランタイムは 1 つ約 8GB あるので、無くても自動でダウンロードはしない。
終了コード: 0 = OK / 1 = 起動中の Simulator があり削除を中止 / 2 = 標準ランタイムが無い /
            3 = simctl などの失敗
背景: docs/superpowers/specs/2026-12-25-ios-test-device-standard-design.md
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys

IOS = "27.2"  # CI のイメージに入っている最新の版。上げ方は ios-simulator スキルの devices.md
DUO_IOS = "27.3"  # iOS 27.2 の通常版ランタイムは iPhone Duo に対応していない

DEVICES = {  # 役割: (端末名, simctl の端末種別, iOS の版)
    "iphone": ("iPhone 18 Pro", "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", IOS),
    "ipad": ("iPad Pro 13-inch (M5)",
             "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB", IOS),
    "duo": ("iPhone Duo", "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo", DUO_IOS),
}


class Stop(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def simctl(*args):
    return subprocess.run(["xcrun", "simctl", *args], check=True,
                          stdout=subprocess.PIPE, universal_newlines=True).stdout


def query(*args):
    return json.loads(simctl(*args, "-j"))


def simulator_processes():
    """起動中の Simulator の launchd_sim (1 台につき 1 つ)。端末セットを問わず見える。"""
    result = subprocess.run(["pgrep", "-fl", "launchd_sim"],
                            stdout=subprocess.PIPE, universal_newlines=True)
    if result.returncode > 1:  # 1 = 該当なし
        result.check_returncode()
    return result.stdout.splitlines()


def runtime_id(version):
    return "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-")


def available_runtimes():
    return {r["identifier"] for r in query("list", "runtimes")["runtimes"] if r["isAvailable"]}


def standard_runtime(version=IOS):
    found = [r for r in query("list", "runtimes")["runtimes"] if r["identifier"] == runtime_id(version)]
    if any(r["isAvailable"] for r in found):
        return runtime_id(version)
    if found:
        raise Stop(2, "標準ランタイム iOS %s はありますが、使用できない状態です: %s\n"
                      "  ほかのランタイムを消した直後なら、少し待ってからやり直してください。"
                   % (version, found[0].get("availabilityError", "理由不明")))
    raise Stop(2, "標準ランタイム iOS %s がありません。\n  約 8GB あるので自動では取得しません。"
                  "取得するとき: xcodebuild -downloadPlatform iOS -buildVersion %s" % (version, version))


def device_udid(role, name=None):
    default_name, device_type, version = DEVICES[role]
    runtime = standard_runtime(version)
    name = name or default_name
    for device in query("list", "devices")["devices"].get(runtime, []):
        if device["name"] == name and device["deviceTypeIdentifier"] == device_type:
            return device["udid"]
    return simctl("create", name, device_type, runtime).strip()


def extra_images():
    standard = {runtime_id(version) for _, _, version in DEVICES.values()}
    return [i for i in query("runtime", "list").values()
            if i["platformIdentifier"] == "com.apple.platform.iphonesimulator"
            and i["runtimeIdentifier"] not in standard]


def describe(image):
    return "iOS %s (%s) %.1fGB" % (image["version"], image["build"], image["sizeBytes"] / 1e9)


def check():
    standard_runtime()
    available = available_runtimes()
    print("標準端末:")
    for role, (name, _, version) in DEVICES.items():
        missing = "" if runtime_id(version) in available else "（ランタイム未導入。使うときだけ取得する）"
        print("  %s = %s / iOS %s%s" % (role, name, version, missing))
    extras = extra_images()
    for image in extras:
        print("標準外: " + describe(image))
    if extras:
        print("  → 消すとき: ./scripts/ios_sim.py prune")


def refuse_if_running():
    # ランタイムを 1 つ消すと SimLaunchHost が落ち、別のランタイム (watchOS も) の
    # 端末まですべて止まる。ほかのセッションのテストを壊すので例外は設けない。
    running = ["%s (%s)" % (d["name"], d["state"])
               for devices in query("list", "devices")["devices"].values()
               for d in devices if d["state"] != "Shutdown"]
    # xcodebuild の並列テストの端末は別の端末セットにあり、list devices に出ない。
    running = running or simulator_processes()
    if running:
        raise Stop(1, "起動中の Simulator があるので削除を中止しました。1 台でも動いていると、"
                      "ランタイムの削除でほかの端末も止まります:\n  " + "\n  ".join(running))


def prune(apply):
    standard_runtime()
    extras = extra_images()
    if not extras:
        print("標準外の iOS ランタイムはありません")
        return
    if apply:
        refuse_if_running()
        # 消した端末を使っていた人がすぐ移れるよう、代わりを先に用意する。
        available = available_runtimes()
        devices = query("list", "devices")["devices"]
        losing = {d["deviceTypeIdentifier"] for i in extras for d in devices.get(i["runtimeIdentifier"], [])}
        for name, device_type, version in DEVICES.values():
            if device_type in losing and runtime_id(version) not in available:
                raise Stop(2, "%s の代わりを用意できないので、何も消さずに中止しました。iOS %s が要ります。\n"
                              "  取得するとき (約 8GB): xcodebuild -downloadPlatform iOS -buildVersion %s"
                           % (name, version, version))
        print("代わりに使う標準端末:")
        for role, (name, _, version) in DEVICES.items():
            if runtime_id(version) in available:
                print("  %s = %s (%s) / iOS %s" % (role, name, device_udid(role), version))
    for identifier in sorted({i["runtimeIdentifier"] for i in extras}):
        images = [i for i in extras if i["runtimeIdentifier"] == identifier]
        devices = query("list", "devices")["devices"].get(identifier, [])
        for image in images:
            print("%s: %s" % ("削除" if apply else "削除対象", describe(image)))
        for device in devices:
            print("  端末 %s (%s)" % (device["name"], device["udid"]))
        if apply:
            for image in images:
                refuse_if_running()
                simctl("runtime", "delete", image["identifier"])
            # 端末は最後に消す。先に消すと、途中で止まったときに端末のデータだけが失われる。
            for device in devices:
                simctl("delete", device["udid"])
    if not apply:
        print("端末のデータも消え、元に戻せません。消すとき: ./scripts/ios_sim.py prune --apply")


def main(argv=None):
    parser = argparse.ArgumentParser(description="iOS テスト端末の標準")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("version", help="標準の iOS の版を出す")
    commands.add_parser("runtime", help="標準ランタイムの識別子を出す")
    commands.add_parser("check", help="標準の状態と、標準外の iOS ランタイムを出す")
    udid = commands.add_parser("udid", help="標準端末の UDID を出す (無ければ端末を作る)")
    udid.add_argument("role", choices=DEVICES)
    udid.add_argument("--name", help="端末名 (既定は機種名。テスト専用の端末を分けるとき)")
    prune_parser = commands.add_parser("prune", help="標準外の iOS ランタイムを消す")
    prune_parser.add_argument("--apply", action="store_true", help="実際に消す (無ければ一覧だけ)")
    args = parser.parse_args(argv)
    try:
        if args.command == "version":
            print(IOS)
        elif args.command == "runtime":
            print(standard_runtime())
        elif args.command == "udid":
            print(device_udid(args.role, args.name))
        elif args.command == "check":
            check()
        else:
            prune(args.apply)
    except Stop as stop:
        print(stop, file=sys.stderr)
        return stop.code
    except subprocess.CalledProcessError as error:
        print("失敗しました (終了コード %d): %s" % (error.returncode, " ".join(error.cmd)), file=sys.stderr)
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
