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
    "reader_stress/series/ch-01/p001.webp": (268692, "8682d6fdc48029e5fabb1bea6181a0cdf9a0ab17ec94fd7ed908e699fc32a516"),
    "reader_stress/series/ch-12/p008.webp": (202078, "0bf2102caa11563667a6e31ec7b5f3cd08f0ecf168aa62a9b83601973816ba30"),
    "format_work/p003.webp": (192368, "206c1b8de1aa7bb61cdef689a75131e559bc166bac7b82b9368f6d01203a7e7d"),
    "grid_work_001/p001.jpg": (410461, "edd6bf98ab1dbbe606d29b2cfd9db395e92ac8df1600ab0f979206291624aee5"),
    "grid_work_120/p002.webp": (318932, "5b012a1b5bdc69bc9ac1e88e02a53049fdad8a744a3304e3f7ec7c268e310f69"),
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

    # Warm URLs are derived from the server's own tree, never from assumed
    # file names: fixture v2 mixes formats per chapter/work, so hardcoding
    # extensions would 404 and — worse — silently under-warm one arm's input
    # set. Node names are path segments; intermediate concatenated names
    # (e.g. "series/ch-01" from single-child flattening) already contain
    # slashes and join cleanly.
    def walk_images(node, prefix: str) -> list[str]:
        out = []
        here = f"{prefix}/{node.get('name', '')}" if prefix else node.get("name", "")
        children = node.get("children") or []
        if not children and node.get("type") == "image":
            out.append(here)
        for child in children:
            out.extend(walk_images(child, here))
        return out

    nodes = payload.get("nodes", [])
    by_name = {n.get("name", ""): n for n in nodes}

    urls: list[tuple[str, str]] = []
    reader_root = by_name.get("reader_stress")
    if reader_root:
        for rel in walk_images(reader_root, ""):
            urls.append((f"/view/{encoded(rel)}?w=1600", "reader"))
    format_root = by_name.get("format_work")
    if format_root:
        for rel in walk_images(format_root, ""):
            urls.append((f"/view/{encoded(rel)}?w=1600", "format"))
            # Stock/parity arms upgrade settled pages to the no-width tier. For
            # passthrough types this is cheap, but webp/avif enter the server's
            # normalized full-rendition cache; warm that cache too rather than
            # assigning first-generation latency to whichever arm runs first.
            urls.append((f"/view/{encoded(rel)}", "format-full"))
    thumb_count = 0
    for name in sorted(by_name):
        if not name.startswith(VALID_PREFIXES):
            continue
        if thumb_count >= args.thumbs:
            break
        images = walk_images(by_name[name], "")
        if images:
            urls.append((f"/thumb/{encoded(images[0])}?w=400", "thumb"))
            thumb_count += 1
    # Warm the archive cover as well; otherwise the first client arm alone pays
    # zip extraction/cache-generation latency even though server cache state is
    # supposed to be a shared constant across arms.
    archive_root = by_name.get("archive_work.zip")
    if archive_root:
        archive_images = walk_images(archive_root, "")
        if archive_images:
            urls.append((f"/thumb/{encoded(archive_images[0])}?w=400", "thumb"))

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
