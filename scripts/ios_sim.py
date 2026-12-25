#!/usr/bin/env python3
"""iOS テスト端末の標準 — 端末とランタイムをここだけで決める。

Usage:
  ./scripts/ios_sim.py runtime                       標準ランタイムの識別子
  ./scripts/ios_sim.py udid iphone|ipad|duo [--name N]
                                                     標準端末の UDID (無ければ端末を作る)
  ./scripts/ios_sim.py check                         標準の状態と、標準外の iOS ランタイム
  ./scripts/ios_sim.py prune [--apply]               標準外の iOS ランタイムとその端末を消す

ランタイムは「使用中の Xcode の SDK に対応する 1 つだけ」。版は書かず simctl に聞く。
1 つ約 8GB あるので、無くても自動でダウンロードはしない。
例外は CI だけ: IOS_SIM_USE_INSTALLED=1 なら、対応する版が無いときに入っている最新を使う。
終了コード: 0 = OK / 1 = 起動中の Simulator があり削除を中止 / 2 = 標準ランタイムが無い /
            3 = simctl などの失敗
背景: docs/superpowers/specs/2026-12-25-ios-test-device-standard-design.md
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys

DEVICES = {  # 役割: (端末名, simctl の端末種別)
    "iphone": ("iPhone 18 Pro", "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"),
    "ipad": ("iPad Pro 13-inch (M5)", "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB"),
    "duo": ("iPhone Duo", "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"),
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


def version_key(version):
    return [int(n) for n in version.split(".")]


def standard_runtime(exact=False):
    sdks = [s for s in query("runtime", "match", "list").values()
            if s["platform"] == "com.apple.platform.iphoneos"]
    if not sdks:
        raise Stop(2, "使用中の Xcode に iOS SDK がありません。xcode-select -p を確認してください。")
    sdk = max(sdks, key=lambda s: version_key(s["sdkVersion"]))
    runtimes = query("list", "runtimes")["runtimes"]
    for runtime in runtimes:
        if runtime["buildversion"] == sdk["chosenRuntimeBuild"]:
            if runtime["isAvailable"]:
                return runtime
            raise Stop(2, "標準ランタイム %s はありますが、使用できない状態です: %s\n"
                          "  ほかのランタイムを消した直後なら、少し待ってからやり直してください。"
                       % (runtime["name"], runtime.get("availabilityError", "理由不明")))
    if os.environ.get("IOS_SIM_USE_INSTALLED") and not exact:
        # iOS-27-2-iPhone19-4 のような機種専用のランタイムは除く。
        usable = [r for r in runtimes
                  if r["isAvailable"] and re.search(r"\.iOS-\d+-\d+$", r["identifier"])]
        if usable:
            newest = max(usable, key=lambda r: version_key(r["version"]))
            print("iOS %s が無いので、入っている最新の %s を使います"
                  % (sdk["sdkVersion"], newest["name"]), file=sys.stderr)
            return newest
    raise Stop(2, "標準ランタイム iOS %s がありません（使用中の Xcode の SDK に対応する版）。\n"
                  "  約 8GB あるので自動では取得しません。取得するとき: xcodebuild -downloadPlatform iOS"
               % sdk["sdkVersion"])


def device_udid(role, name=None):
    runtime = standard_runtime()["identifier"]
    default_name, device_type = DEVICES[role]
    name = name or default_name
    for device in query("list", "devices")["devices"].get(runtime, []):
        if device["name"] == name and device["deviceTypeIdentifier"] == device_type:
            return device["udid"]
    return simctl("create", name, device_type, runtime).strip()


def extra_images(runtime):
    return [i for i in query("runtime", "list").values()
            if i["platformIdentifier"] == "com.apple.platform.iphonesimulator"
            and i["build"] != runtime["buildversion"]]


def describe(image):
    return "iOS %s (%s) %.1fGB" % (image["version"], image["build"], image["sizeBytes"] / 1e9)


def check():
    runtime = standard_runtime()
    print("標準ランタイム: %s (%s)" % (runtime["name"], runtime["buildversion"]))
    print("標準端末: " + " / ".join("%s = %s" % (role, name) for role, (name, _) in DEVICES.items()))
    extras = extra_images(runtime)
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
    runtime = standard_runtime(exact=True)
    extras = extra_images(runtime)
    if not extras:
        print("標準外の iOS ランタイムはありません")
        return
    if apply:
        refuse_if_running()
        # 消した端末を使っていた人がすぐ移れるよう、代わりを先に用意する。
        print("代わりに使う標準端末 (%s):" % runtime["name"])
        for role, (name, _) in DEVICES.items():
            print("  %s = %s (%s)" % (role, name, device_udid(role)))
    for image in extras:
        devices = []
        # 同じ版の別ビルドは識別子が同じ。その端末は標準ランタイムで動くので残す。
        if image["runtimeIdentifier"] != runtime["identifier"]:
            devices = query("list", "devices")["devices"].get(image["runtimeIdentifier"], [])
        print("%s: %s" % ("削除" if apply else "削除対象", describe(image)))
        for device in devices:
            print("  端末 %s (%s)" % (device["name"], device["udid"]))
        if apply:
            refuse_if_running()
            for device in devices:
                simctl("delete", device["udid"])
            refuse_if_running()
            simctl("runtime", "delete", image["identifier"])
    if not apply:
        print("端末のデータも消え、元に戻せません。消すとき: ./scripts/ios_sim.py prune --apply")


def main(argv=None):
    parser = argparse.ArgumentParser(description="iOS テスト端末の標準")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("runtime", help="標準ランタイムの識別子を出す")
    commands.add_parser("check", help="標準の状態と、標準外の iOS ランタイムを出す")
    udid = commands.add_parser("udid", help="標準端末の UDID を出す (無ければ端末を作る)")
    udid.add_argument("role", choices=DEVICES)
    udid.add_argument("--name", help="端末名 (既定は機種名。テスト専用の端末を分けるとき)")
    prune_parser = commands.add_parser("prune", help="標準外の iOS ランタイムを消す")
    prune_parser.add_argument("--apply", action="store_true", help="実際に消す (無ければ一覧だけ)")
    args = parser.parse_args(argv)
    try:
        if args.command == "runtime":
            print(standard_runtime()["identifier"])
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
