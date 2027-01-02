#!/usr/bin/env python3
"""sim_snapshots.py — 停止中の iOS Simulator から使い捨ての壁紙スナップショットを消す。

iOS の PosterBoard は、シミュレータを起動するたびに全壁紙のスナップショットを
作り直す。キャッシュの鍵 (HardwareIdentifier) が起動ごとに変わるので前の世代は
二度と使われないが、消されもしない。実測で 1 起動あたり iPad Pro 13-inch は約 550MB、
iPhone 18 Pro は約 150MB 増える (docs/ios-simulator.md の「容量」の節)。

消すのは次の 2 種類だけ。どちらも次の起動で必ず作り直される:
  .../versions/<n>/scratch/SnapshotCache.cachedb   (画像と、その索引の DB)
  .../versions/<n>/RuntimeSnapshot*
壁紙の設定・アプリ・アプリのデータ・Keychain には触らない。

mac_lease.py が lease の前後に、対象の端末だけを呼び出す。手動では:
  scripts/sim_snapshots.py            # 一覧だけ (消さない)
  scripts/sim_snapshots.py --apply    # 停止中で、誰も lease していない端末から消す

環境変数:
  BOOKQ_SIM_DEVICES_DIR   端末の置き場 (既定 ~/Library/Developer/CoreSimulator/Devices)
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import uuid
from pathlib import Path

UDID_RE = re.compile(
    r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-"
    r"[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
# <store>/<OS の版>/Extensions/<壁紙>/<configurations など>/<uuid>/versions/<n>/
VERSION_GLOB = ("data/Library/Application Support/PRBPosterExtensionDataStore/"
                "*/Extensions/*/*/*/versions/*")
SNAPSHOT_GLOBS = ("scratch/SnapshotCache.cachedb", "RuntimeSnapshot*")
# 消す途中で止まったものは、次の回にこの名前で見つけて消し切る。
TRASH_PREFIX = ".bookq-snapshot-trash-"


def devices_dir() -> Path:
    return Path(os.environ.get(
        "BOOKQ_SIM_DEVICES_DIR",
        str(Path.home() / "Library/Developer/CoreSimulator/Devices"))).expanduser()


def owner_dir() -> Path:
    # mac_lease.py / sim-teardown.sh と同じ flock の置き場 (#596, #797)
    return Path(os.environ.get(
        "BOOKQ_MAC_LEASE_OWNER_DIR",
        f"/tmp/bookq-sim-owners/u{os.getuid()}")).expanduser()


def device_states() -> dict[str, str] | None:
    """{UDID: state}。simctl から読めなければ None (呼び出し側は何も消さない)。"""
    xcrun = shutil.which("xcrun")
    if not xcrun:
        return None
    try:
        cp = subprocess.run([xcrun, "simctl", "list", "devices", "-j"],
                            text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, timeout=15)
        if cp.returncode != 0:
            return None
        data = json.loads(cp.stdout)
    except Exception:
        return None
    return {str(dev.get("udid", "")).upper(): str(dev.get("state", ""))
            for devs in (data.get("devices") or {}).values()
            for dev in devs or []}


def snapshot_paths(udid: str) -> list[Path]:
    if not UDID_RE.match(udid or ""):
        return []
    root = devices_dir() / udid.upper()
    out = []
    for version in root.glob(VERSION_GLOB):
        for pattern in SNAPSHOT_GLOBS:
            out.extend(p for p in version.glob(pattern) if not p.is_symlink())
    out.extend(root.glob(f"data/{TRASH_PREFIX}*"))
    return out


def size_bytes(path: Path) -> int:
    try:
        total = path.lstat().st_blocks * 512
    except OSError:
        return 0
    if path.is_dir() and not path.is_symlink():
        for base, _dirs, files in os.walk(path):
            for name in files:
                try:
                    total += os.lstat(os.path.join(base, name)).st_blocks * 512
                except OSError:
                    pass
    return total


def detach_snapshots(udid: str) -> Path | None:
    """停止中の端末のスナップショットを 1 か所へ移し、その場所を返す。

    呼び出し側がその端末の flock を持っていること。停止中だと確かめられない
    端末には触らない (None)。移すのは一瞬で終わるので、時間のかかる削除は
    flock を放してからでよい。
    """
    if (device_states() or {}).get(udid.upper()) != "Shutdown":
        return None
    paths = snapshot_paths(udid)
    if not paths:
        return None
    # lease を通さない起動と重なっても、PosterBoard から見えるのは
    # 「無い」か「揃っている」のどちらかになる。
    trash = devices_dir() / udid.upper() / "data" / (
        TRASH_PREFIX + uuid.uuid4().hex)
    trash.mkdir()
    for index, path in enumerate(paths):
        try:
            path.rename(trash / str(index))
        except OSError:
            continue
    return trash


def remove_trash(trash: Path | None) -> int:
    """detach_snapshots の移した先を消し、空いたバイト数を返す。"""
    if trash is None:
        return 0
    before = size_bytes(trash)
    shutil.rmtree(trash, ignore_errors=True)
    return before - size_bytes(trash)


def prune_device(udid: str) -> int:
    """flock を持っている端末のスナップショットを消す。"""
    return remove_trash(detach_snapshots(udid))


def prune_unleased_device(udid: str, state: str, apply: bool) -> int:
    paths = snapshot_paths(udid)
    if not paths:
        return 0
    size = sum(size_bytes(p) for p in paths)
    label = f"{size / 2**30:.1f}GiB {udid}"
    if state != "Shutdown":
        print(f"sim_snapshots: keep ({state}) {label}")
        return 0
    owner_dir().mkdir(parents=True, exist_ok=True)
    fd = os.open(str(owner_dir() / f"{udid}.lock"),
                 os.O_RDWR | os.O_CREAT, 0o644)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            print(f"sim_snapshots: keep (leased) {label}")
            return 0
        if not apply:
            print(f"sim_snapshots: would remove {label}")
            return size
        trash = detach_snapshots(udid)
    finally:
        os.close(fd)
    freed = remove_trash(trash)
    print(f"sim_snapshots: removed {freed / 2**30:.1f}GiB {udid}")
    return freed


def prune_unleased(apply: bool) -> int:
    """全端末を調べ、使われていない端末だけを対象にする。合計バイト数を返す。"""
    states = device_states()
    if states is None:
        print("sim_snapshots: simctl から端末の状態を読めないため何もしません",
              file=sys.stderr)
        return 0
    total = 0
    for udid, state in sorted(states.items()):
        try:
            total += prune_unleased_device(udid, state, apply)
        except OSError as e:
            # 1 台の失敗 (途中で消えた端末・満杯のディスク) で残りを飛ばさない。
            print(f"sim_snapshots: skip {udid}: {e}", file=sys.stderr)
    return total


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        description="停止中の Simulator の壁紙スナップショットを消す")
    parser.add_argument("--apply", action="store_true",
                        help="実際に消す (既定は一覧だけ)")
    args = parser.parse_args(argv)
    total = prune_unleased(args.apply)
    print(f"sim_snapshots: total_kb={total // 1024}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
