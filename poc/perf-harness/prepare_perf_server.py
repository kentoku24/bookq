#!/usr/bin/env python3
"""Validate the synthetic fixture tree and warm shared server renditions.

The client cache state must remain a per-client variable; server rendition
cache warming is deliberately shared before every comparison matrix.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import json
import sys
from urllib.parse import quote
from urllib.request import Request, urlopen

VALID_PREFIXES = ("grid_work_",)
VALID_EXACT = {"format_work", "archive_work.zip"}

# A small identity vector from fixture-manifest.json. Fetching originals and
# comparing hashes proves the server is not merely rooted at a lookalike tree.
FIXTURE_HASH_VECTORS = {
    "reader_stress/series/ch-01/p001.jpg": (891923, "5cc6ce75ebba22d6ae79bab31caed102f6c158d9c6d9ed7d16735e3c92d2df2f"),
    "reader_stress/series/ch-12/p008.jpg": (899705, "8fb662fde0b92a9d8dc8da75553b973dad25c99a65b0126f958052adc181131a"),
    "format_work/p003.webp": (451118, "43dc0c285137849d9fb17c9eb7420119555603f83beb2a3e1d80bf14f607bacc"),
    "grid_work_001/p001.jpg": (235339, "2dba75c99a9e9f80a7f3f25692950047d044eaa8d61ca15ef57edc5e2f2cc2cf"),
    "grid_work_120/p002.jpg": (237029, "da72dcffe0d54b8738b5bb526643f749b6c20c1c970854b774f11589a7149fe1"),
}


def count_images(node: dict) -> int:
    if node.get("type") == "image":
        return 1
    return sum(count_images(child) for child in (node.get("children") or []))

def encoded(path: str) -> str:
    # Synthetic fixture paths are ASCII, but keep the same per-segment slash
    # preservation contract as encode-path vectors.
    return quote(path, safe="/-._~!*'()")


def fetch(base: str, path: str, timeout: float = 60.0) -> tuple[int, str, int]:
    req = Request(base + path, headers={"User-Agent": "bookq-perf-prepare/1"})
    try:
        with urlopen(req, timeout=timeout) as resp:
            data = resp.read(128)
            # Drain is intentionally skipped for cache warming speed; server
            # generation happens before response streaming. A small read is
            # enough to force generation and validate status/content type.
            return resp.status, resp.headers.get("Content-Type", ""), len(data)
    except Exception as exc:
        return 0, str(exc), 0


def verify_fixture_identity(base: str) -> str | None:
    for rel, (expected_size, expected_sha) in FIXTURE_HASH_VECTORS.items():
        req = Request(base + "/image/" + encoded(rel), headers={"User-Agent": "bookq-perf-prepare/1"})
        try:
            with urlopen(req, timeout=30) as resp:
                data = resp.read()
        except Exception as exc:
            return f"identity fetch failed for a synthetic sample: {exc}"
        sha = hashlib.sha256(data).hexdigest()
        if len(data) != expected_size or sha != expected_sha:
            return "fixture identity mismatch: synthetic sample bytes differ from the pinned manifest"
    return None


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("base_url")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--thumbs", type=int, default=120)
    args = parser.parse_args()
    base = args.base_url.rstrip("/")

    status, ctype, _ = fetch(base, "/api/v1/tree", timeout=90)
    if status != 200:
        print(f"tree fetch failed: {status} {ctype}", file=sys.stderr)
        return 1
    req = Request(base + "/api/v1/tree", headers={"User-Agent": "bookq-perf-prepare/1"})
    with urlopen(req, timeout=90) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    names = [n.get("name", "") for n in payload.get("nodes", [])]
    bad = [n for n in names if not (n.startswith(VALID_PREFIXES) or n in VALID_EXACT or n == "reader_stress")]
    if bad:
        print(f"fixture validation failed: unexpected roots present ({len(bad)})", file=sys.stderr)
        return 2
    grid_count = sum(1 for n in names if n.startswith(VALID_PREFIXES))
    required = {"reader_stress", "format_work", "archive_work.zip"}
    if len(names) != 123 or grid_count != 120 or not required.issubset(names):
        print(
            "fixture validation failed: expected exactly 123 roots "
            f"(120 grid_work_* plus reader_stress/format_work/archive_work.zip), got {len(names)} roots/{grid_count} grid roots",
            file=sys.stderr,
        )
        return 2
    reader_images = sum(
        count_images(n) for n in payload.get("nodes", [])
        if n.get("name", "") == "reader_stress"
    )
    if reader_images != 108:
        print(
            f"fixture validation failed: reader_stress has {reader_images} images, expected 108; "
            "the server is probably holding a stale pre-100-turn tree cache",
            file=sys.stderr,
        )
        return 2
    identity_error = verify_fixture_identity(base)
    if identity_error:
        print(identity_error, file=sys.stderr)
        return 2

    urls: list[tuple[str, str]] = []
    for ch in range(1, 13):
        for page in range(1, 10):
            rel = f"reader_stress/series/ch-{ch:02d}/p{page:03d}.jpg"
            urls.append((f"/view/{encoded(rel)}?w=1600", "reader"))
    for idx, ext in enumerate(["jpg", "png", "webp", "gif", "jpg", "png", "webp", "gif"], start=1):
        rel = f"format_work/p{idx:03d}.{ext}"
        urls.append((f"/view/{encoded(rel)}?w=1600", "format"))
        # Stock/parity arms upgrade settled pages to the no-width tier. For
        # passthrough types this is cheap, but webp enters the server's
        # normalized full-rendition cache; warm that cache too rather than
        # assigning first-generation latency to whichever arm runs first.
        urls.append((f"/view/{encoded(rel)}", "format-full"))
    for work in range(1, args.thumbs + 1):
        rel = f"grid_work_{work:03d}/p001.jpg"
        urls.append((f"/thumb/{encoded(rel)}?w=400", "thumb"))
    # Warm the archive cover as well; otherwise the first client arm alone pays
    # zip extraction/cache-generation latency even though server cache state is
    # supposed to be a shared constant across arms.
    urls.append(("/thumb/archive_work.zip/p001.jpg?w=400", "thumb"))

    failures = []
    format_types = []
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        futures = {pool.submit(fetch, base, path): (path, kind) for path, kind in urls}
        for fut in as_completed(futures):
            path, kind = futures[fut]
            status, ctype, _ = fut.result()
            if status != 200:
                failures.append((path, status, ctype))
            elif kind == "format":
                format_types.append((path, ctype))

    if failures:
        print(f"warm failed for {len(failures)} URLs; first={failures[0]}", file=sys.stderr)
        return 3
    bad_types = [(p, c) for p, c in format_types if not (c.startswith("image/jpeg") or c.startswith("image/png"))]
    if bad_types:
        print(f"normalized /view returned non-JPEG/PNG output: {bad_types[:2]}", file=sys.stderr)
        return 4
    print(f"perf server ready: {len(urls)} renditions warm, {len(names)} fixture roots, format boundary ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
