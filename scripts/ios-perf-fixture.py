#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = [
#   "pillow==13.0.0",
# ]
# ///
"""Deterministic manga-like library for the iOS perf monitor (docs/ios-app.md).

    uv run scripts/ios-perf-fixture.py <dir>          # build, then verify
    uv run scripts/ios-perf-fixture.py --check <dir>  # verify an existing tree

The tree is synthetic (no real library, no system fonts):

- 長編/第1巻..第3巻: 3 sibling volumes x 24 pages, 1200x1700 grayscale JPEG.
- 短編: 12 pages, page 07 is a landscape double page (2400x1700).
- 作品01..作品24: one page each, so the root grid has covers to load.

Pages are drawn from a seed derived from their path (sha256, never
Python's randomized hash()): panel frames, screentone dots, speed lines,
speech balloons and a large page number in Pillow's bundled font. Dots and
lines keep the JPEG bytes and the decode cost close to real scans.

Fail-closed: the tree's digest (sha256 over every file's path and sha256)
must equal EXPECTED_DIGEST. Another Pillow, libjpeg or Python build can
encode different bytes; numbers measured on a different tree are not
comparable, so a mismatch exits 2 instead of handing back a lookalike.
After a deliberate change, re-pin with --print-digest.
"""
from __future__ import annotations

import argparse
import hashlib
import io
import json
import random
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

GENERATOR = "scripts/ios-perf-fixture.py"
FORMAT = 1
PAGE_W, PAGE_H = 1200, 1700
JPEG_QUALITY = 85
# Pinned on macOS arm64 (uv, CPython 3.12.13, Pillow 13.0.0 wheel).
EXPECTED_DIGEST = "7795c54ca90095f67ac7116dfed9cb90a4c5cfc26e10b10ead6ec8cdac749f7c"
MANIFEST = "fixture-manifest.json"


def rng_for(rel: str) -> random.Random:
    seed = int.from_bytes(hashlib.sha256(rel.encode("utf-8")).digest()[:8], "big")
    return random.Random(seed)


def screentone(draw: ImageDraw.ImageDraw, box: tuple[int, int, int, int],
               pitch: int, radius: int, shade: int) -> None:
    x0, y0, x1, y1 = box
    for y in range(y0 + pitch // 2, y1, pitch):
        offset = (pitch // 2) if ((y - y0) // pitch) % 2 else 0
        for x in range(x0 + offset, x1, pitch):
            draw.ellipse((x - radius, y - radius, x + radius, y + radius), fill=shade)


def speed_lines(draw: ImageDraw.ImageDraw, box: tuple[int, int, int, int],
                rnd: random.Random) -> None:
    x0, y0, x1, y1 = box
    cx, cy = rnd.randint(x0, x1), rnd.randint(y0, y1)
    for _ in range(40):
        ex = rnd.choice([x0, x1]) if rnd.random() < 0.5 else rnd.randint(x0, x1)
        ey = rnd.randint(y0, y1) if ex in (x0, x1) else rnd.choice([y0, y1])
        draw.line((cx, cy, ex, ey), fill=0, width=rnd.randint(1, 3))


def balloon(draw: ImageDraw.ImageDraw, box: tuple[int, int, int, int],
            rnd: random.Random) -> None:
    x0, y0, x1, y1 = box
    w = max((x1 - x0) // 3, 60)
    h = max((y1 - y0) // 4, 50)
    bx = rnd.randint(x0 + 10, max(x0 + 11, x1 - w - 10))
    by = rnd.randint(y0 + 10, max(y0 + 11, y1 - h - 10))
    draw.ellipse((bx, by, bx + w, by + h), fill=255, outline=0, width=4)
    for i in range(3):
        ly = by + h // 4 + i * h // 5
        draw.line((bx + w // 5, ly, bx + w * 4 // 5, ly), fill=90, width=3)


def page(rel: str, label: str, width: int = PAGE_W, height: int = PAGE_H) -> bytes:
    rnd = rng_for(rel)
    img = Image.new("L", (width, height), 255)
    draw = ImageDraw.Draw(img)
    margin, gap = 60, 28
    rows = rnd.choice([2, 3, 3, 4])
    row_h = (height - 2 * margin - (rows - 1) * gap) // rows
    y = margin
    for _ in range(rows):
        cols = rnd.choice([1, 2, 2, 3])
        col_w = (width - 2 * margin - (cols - 1) * gap) // cols
        x = margin
        for _ in range(cols):
            box = (x, y, x + col_w, y + row_h)
            kind = rnd.random()
            if kind < 0.45:
                screentone(draw, box, pitch=rnd.choice([10, 12, 14]),
                           radius=rnd.choice([2, 3]), shade=rnd.choice([0, 60, 110]))
            elif kind < 0.7:
                speed_lines(draw, box, rnd)
            for _ in range(rnd.randint(1, 3)):
                r = rnd.randint(30, 110)
                cx = rnd.randint(box[0] + r, max(box[0] + r + 1, box[2] - r))
                cy = rnd.randint(box[1] + r, max(box[1] + r + 1, box[3] - r))
                draw.ellipse((cx - r, cy - r, cx + r, cy + r), outline=0, width=5)
            balloon(draw, box, rnd)
            draw.rectangle(box, outline=0, width=7)
            x += col_w + gap
        y += row_h + gap
    font = ImageFont.load_default(size=220)
    draw.text((width // 2, height // 2), label, font=font, fill=0, anchor="mm",
              stroke_width=10, stroke_fill=255)
    out = io.BytesIO()
    img.save(out, format="JPEG", quality=JPEG_QUALITY, optimize=False, progressive=False)
    return out.getvalue()


def layout() -> list[tuple[str, str, int]]:
    """(relative path, page label, width) for every page, in build order."""
    pages: list[tuple[str, str, int]] = []
    for vol in range(1, 4):
        for n in range(1, 25):
            pages.append((f"長編/第{vol}巻/{n:03d}.jpg", f"{vol}-{n}", PAGE_W))
    for n in range(1, 13):
        pages.append((f"短編/{n:03d}.jpg", f"S{n}", PAGE_W * 2 if n == 7 else PAGE_W))
    for work in range(1, 25):
        pages.append((f"作品{work:02d}/001.jpg", f"W{work}", PAGE_W))
    return pages


def files_of(root: Path) -> list[Path]:
    return sorted(p for p in root.rglob("*") if p.is_file() and p.name != MANIFEST)


def digest_of(rows: list[dict]) -> str:
    text = "".join(f"{row['path']}\t{row['sha256']}\n" for row in rows)
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def scan(root: Path) -> list[dict]:
    rows = []
    for path in files_of(root):
        data = path.read_bytes()
        rows.append({"path": path.relative_to(root).as_posix(), "bytes": len(data),
                     "sha256": hashlib.sha256(data).hexdigest()})
    return rows


def build(root: Path) -> list[dict]:
    if root.exists() and any(root.iterdir()):
        sys.exit(f"refusing to build into a non-empty directory: {root}")
    for rel, label, width in layout():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(page(rel, label, width=width))
    rows = scan(root)
    manifest = {"format": FORMAT, "generator": GENERATOR,
                "dependencies": {"pillow": "13.0.0", "python": "3.12"},
                "digest": digest_of(rows), "files": rows,
                "totalBytes": sum(r["bytes"] for r in rows)}
    (root / MANIFEST).write_text(json.dumps(manifest, ensure_ascii=False, indent=2,
                                            sort_keys=True) + "\n", encoding="utf-8")
    return rows


def verify(root: Path, rows: list[dict]) -> int:
    expected = {rel for rel, _, _ in layout()}
    found = {row["path"] for row in rows}
    if found != expected:
        print(f"tree mismatch: {len(found - expected)} unexpected, "
              f"{len(expected - found)} missing", file=sys.stderr)
        return 2
    digest = digest_of(rows)
    if digest != EXPECTED_DIGEST:
        print(f"digest mismatch: got {digest}, pinned {EXPECTED_DIGEST}. The bytes differ "
              "from the pinned fixture (another Pillow/libjpeg/Python build or an edited "
              "tree); numbers measured on it are not comparable.", file=sys.stderr)
        return 2
    total = sum(row["bytes"] for row in rows)
    print(f"ok: {len(rows)} files, {total / 1024 / 1024:.1f} MiB, digest {digest}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("dir", type=Path)
    parser.add_argument("--check", action="store_true", help="verify an existing tree only")
    parser.add_argument("--print-digest", action="store_true",
                        help="build and print the digest without verifying (re-pinning)")
    args = parser.parse_args()
    if args.check:
        return verify(args.dir, scan(args.dir))
    rows = build(args.dir)
    if args.print_digest:
        print(digest_of(rows))
        return 0
    return verify(args.dir, rows)


if __name__ == "__main__":
    sys.exit(main())
