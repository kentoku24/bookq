#!/usr/bin/env python3
"""Deterministic large browse tree for native iOS tile-UX performance runs.

Shape ios-perf-v1 (defaults): 72 top-level series x 4 volumes x 3 pages.
The pages are hard links to a small set of textured 480x720 PNG templates so
the tree exercises real scan/decode paths without consuming hundreds of MB.
No third-party dependencies.
"""
import argparse
import concurrent.futures
import hashlib
import json
import os
import random
import shutil
import struct
import sys
import time
import urllib.parse
import urllib.request
import zlib
from pathlib import Path

FIXTURE_ID = "ios-perf-v1"
DEFAULT_SERIES = 72
DEFAULT_VOLUMES = 4
DEFAULT_PAGES = 3
W = 480
H = 720


def png_chunk(tag: bytes, data: bytes) -> bytes:
    return (struct.pack(">I", len(data)) + tag + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))


def write_png(path: Path, seed: int, w: int = W, h: int = H) -> bytes:
    """Write a deterministic textured RGB PNG and return its sha256 hex."""
    rng = random.Random(seed)
    rows = []
    band_r = 40 + (seed * 29) % 180
    band_g = 40 + (seed * 47) % 180
    band_b = 40 + (seed * 71) % 180
    for y in range(h):
        row = bytearray(1 + w * 3)
        # Horizontal band + deterministic noise. Noise keeps the PNG/decode
        # path honest; bands make thumbnails visually distinguishable.
        in_band = 40 + (seed * 13) % 120 < y < 150 + (seed * 13) % 120
        base = (band_r, band_g, band_b) if in_band else (225, 225, 225)
        for x in range(w):
            n = rng.randrange(-18, 19)
            i = 1 + x * 3
            row[i] = max(0, min(255, base[0] + n))
            row[i + 1] = max(0, min(255, base[1] + n))
            row[i + 2] = max(0, min(255, base[2] + n))
        rows.append(bytes(row))
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    payload = (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr)
               + png_chunk(b"IDAT", zlib.compress(b"".join(rows), 1))
               + png_chunk(b"IEND", b""))
    path.write_bytes(payload)
    return hashlib.sha256(payload).hexdigest()


def link_or_copy(src: Path, dst: Path) -> None:
    if dst.exists():
        return
    try:
        os.link(src, dst)
    except OSError:
        dst.write_bytes(src.read_bytes())


def build(root: Path, series_count: int = DEFAULT_SERIES,
          volumes_per_series: int = DEFAULT_VOLUMES,
          pages_per_volume: int = DEFAULT_PAGES) -> dict:
    root.mkdir(parents=True, exist_ok=True)
    template_dir = root / ".perf-templates"
    template_dir.mkdir(exist_ok=True)
    template_hashes = []
    for i in range(12):
        template_hashes.append(write_png(template_dir / f"template-{i:02d}.png", seed=1000 + i))

    files = 0
    for s in range(series_count):
        series = root / f"性能シリーズ{s + 1:03d}"
        for v in range(volumes_per_series):
            volume = series / f"第{v + 1:02d}巻"
            volume.mkdir(parents=True, exist_ok=True)
            for p in range(pages_per_volume):
                template = template_dir / f"template-{(s + v + p) % 12:02d}.png"
                link_or_copy(template, volume / f"p{p + 1:03d}.png")
                files += 1

    # Templates only seed the hard links; they must not become an extra
    # top-level browse tile themselves.
    shutil.rmtree(template_dir)

    manifest = {
        "fixture_id": FIXTURE_ID,
        "series_count": series_count,
        "volumes_per_series": volumes_per_series,
        "pages_per_volume": pages_per_volume,
        "leaf_count": series_count * volumes_per_series,
        "page_count": files,
        "image_width": W,
        "image_height": H,
        "template_sha256": template_hashes,
    }
    canonical = json.dumps(manifest, sort_keys=True, separators=(",", ":")).encode()
    manifest["fixture_sha256"] = hashlib.sha256(canonical).hexdigest()
    (root / "perf-fixture-manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return manifest


def sprite_rows(thumb_count: int) -> list[int] | None:
    """Rows table mirroring `BrowseModel.multiThumbSpec` / web render.js."""
    rows = {
        2: [2],
        3: [1, 2],
        4: [2, 2],
        5: [2, 3],
        6: [2, 2, 2],
        7: [2, 3, 2],
        8: [3, 2, 3],
        9: [3, 3, 3],
    }
    return rows.get(min(thumb_count, 9))


def js_quote(value: str) -> str:
    """JS encodeURIComponent-compatible quoting used by the iOS client."""
    return urllib.parse.quote(value, safe="-_.!~*'()")


def thumb_sprite_url(base_url: str, series_index: int, volumes_per_series: int) -> str | None:
    rows = sprite_rows(volumes_per_series)
    if rows is None:
        return None
    count = min(volumes_per_series, 9)
    folder = f"性能シリーズ{series_index:03d}"
    names = [f"第{v:02d}巻/p001.png" for v in range(1, count + 1)]
    query = urllib.parse.urlencode({
        "folder": folder,
        "w": "400",
        "v": "2",
        "rows": ",".join(str(x) for x in rows),
    })
    encoded_names = ",".join(js_quote(name) for name in names)
    return f"{base_url.rstrip('/')}/api/v1/thumb-sprite?{query}&names={encoded_names}"


def _fetch_status(url: str, timeout: float) -> tuple[int, int]:
    with urllib.request.urlopen(url, timeout=timeout) as response:
        body = response.read()
        return int(response.status), len(body)


def prewarm(base_url: str, series_count: int, volumes_per_series: int,
            workers: int = 4, timeout: float = 300) -> dict:
    """Warm tree scan and all multi-cover sprite renditions before measurement.

    The CI gate measures client behavior on a controlled server-cache-warm
    population. Leaving dozens of first-hit server renders inside XCUITest made
    scroll completion depend on the runner's cold-generation throughput.
    """
    base = base_url.rstrip("/")
    deadline = time.monotonic() + timeout
    tree_status = 0
    while True:
        try:
            tree_status, _ = _fetch_status(f"{base}/api/v1/tree", timeout=30)
            if tree_status == 200:
                break
        except Exception:
            pass
        if time.monotonic() >= deadline:
            raise RuntimeError(f"tree did not become ready at {base}/api/v1/tree")
        time.sleep(1)

    urls = [u for i in range(1, series_count + 1)
            if (u := thumb_sprite_url(base, i, volumes_per_series))]
    errors = []

    def fetch(item):
        index, url = item
        try:
            status, size = _fetch_status(url, timeout=max(60, timeout / 3))
            if status != 200 or size == 0:
                return f"{index}: status={status} bytes={size}"
        except Exception as e:
            return f"{index}: {e}"
        return None

    started = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
        for result in pool.map(fetch, enumerate(urls, 1)):
            if result:
                errors.append(result)
    if errors:
        raise RuntimeError("sprite prewarm failed: " + "; ".join(errors[:5]))
    return {
        "tree_status": tree_status,
        "sprites": len(urls),
        "seconds": round(time.monotonic() - started, 3),
    }


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("target", nargs="?", default="/tmp/bookq-ios-perf/library")
    ap.add_argument("--series", type=int, default=DEFAULT_SERIES)
    ap.add_argument("--volumes", type=int, default=DEFAULT_VOLUMES)
    ap.add_argument("--pages", type=int, default=DEFAULT_PAGES)
    ap.add_argument("--prewarm", metavar="BASE_URL",
                    help="warm tree scan and thumb sprites on a TEST_MODE server")
    ap.add_argument("--prewarm-workers", type=int, default=4)
    args = ap.parse_args(argv)
    manifest = build(Path(args.target), args.series, args.volumes, args.pages)
    print(f"tree built at {args.target} ({manifest['page_count']} pages, "
          f"fixture={manifest['fixture_id']} sha256={manifest['fixture_sha256'][:16]})")
    if args.prewarm:
        result = prewarm(args.prewarm, args.series, args.volumes,
                         workers=args.prewarm_workers)
        print(f"prewarmed {result['sprites']} sprites in {result['seconds']}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
