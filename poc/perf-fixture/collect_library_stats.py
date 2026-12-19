#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = [
#   "pillow==13.0.0",
# ]
# ///
"""Collect leak-safe aggregate image statistics from the real library.

Output is pure numeric aggregates: percentiles, histogram buckets, ratios.
No file names, directory names, or paths are ever emitted — per repo rules
live library identifiers must not appear in code, logs, or reports.

Usage:
  uv run poc/perf-fixture/collect_library_stats.py <library-root> <out-json>
"""
from __future__ import annotations

import json
from multiprocessing import Pool
import os
from pathlib import Path
import sys

from PIL import Image

IMG_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".gif", ".bmp", ".avif"}
ARCHIVE_EXTS = {".rar", ".zip", ".cbz", ".epub"}


def probe_one(path_str: str) -> dict | None:
    """Read only image headers; never decode full pixels."""
    try:
        st = os.stat(path_str)
        if st.st_size < 64:
            return None
        with open(path_str, "rb") as fh:
            head = fh.read(256 * 1024)  # headers + exif live near the front
        import io
        try:
            with Image.open(io.BytesIO(head)) as im:
                w, h = im.size
                fmt = (im.format or "").lower()
            try:
                with Image.open(io.BytesIO(head)) as im2:
                    exif = im2.getexif()
                    orientation = int(exif.get(274, 1) or 1)  # 0x0112 Orientation
            except Exception:
                orientation = 1
        except Exception:
            # webp/avif riff parsing can need bytes past the head window even
            # for header-only metadata. Fall back to the full file; Image.open
            # still decodes metadata only unless pixels are explicitly loaded.
            with Image.open(path_str) as im:
                w, h = im.size
                fmt = (im.format or "").lower()
            try:
                with Image.open(path_str) as im2:
                    orientation = int(im2.getexif().get(274, 1) or 1)
            except Exception:
                orientation = 1
        return {
            "w": int(w), "h": int(h), "bytes": int(st.st_size),
            "fmt": fmt or Path(path_str).suffix.lower().lstrip("."),
            "orient": orientation,
        }
    except Exception:
        return None


def pct(values: list[float], ps=(5, 25, 50, 75, 95, 99)) -> dict:
    if not values:
        return {}
    s = sorted(values)
    out = {}
    for p in ps:
        i = min(len(s) - 1, max(0, round((p / 100) * (len(s) - 1))))
        out[f"p{p}"] = round(s[i], 2)
    out["mean"] = round(sum(s) / len(s), 2)
    out["n"] = len(s)
    return out


def aggregate(rows: list[dict]) -> dict:
    fmts: dict[str, int] = {}
    for r in rows:
        fmts[r["fmt"]] = fmts.get(r["fmt"], 0) + 1
    widths = [r["w"] for r in rows]
    heights = [r["h"] for r in rows]
    bytes_ = [r["bytes"] for r in rows]
    bpp = [r["bytes"] / max(1.0, r["w"] * r["h"]) for r in rows]
    aspects = {"portrait": 0, "landscape": 0, "square": 0}
    for r in rows:
        ratio = r["w"] / max(1, r["h"])
        if ratio < 0.9:
            aspects["portrait"] += 1
        elif ratio > 1.1:
            aspects["landscape"] += 1
        else:
            aspects["square"] += 1
    n = max(1, len(rows))
    orient: dict[str, int] = {}
    for r in rows:
        if r["fmt"] in ("jpeg", "jpg"):
            k = str(r["orient"])
            orient[k] = orient.get(k, 0) + 1
    # joint width/height buckets rounded to 200px — the fixture samples these
    joint: dict[str, int] = {}
    for r in rows:
        key = f"{round(r['w'] / 200) * 200}x{round(r['h'] / 200) * 200}"
        joint[key] = joint.get(key, 0) + 1
    top_joint = dict(sorted(joint.items(), key=lambda kv: -kv[1])[:30])
    # per-format byte stats (compression behavior differs by format)
    per_fmt_bytes: dict[str, dict] = {}
    per_fmt_bpp: dict[str, dict] = {}
    for f in fmts:
        sub = [r for r in rows if r["fmt"] == f]
        per_fmt_bytes[f] = pct([r["bytes"] for r in sub])
        per_fmt_bpp[f] = pct([r["bytes"] / max(1.0, r["w"] * r["h"]) for r in sub])
    return {
        "count": len(rows),
        "byFormat": dict(sorted(fmts.items(), key=lambda kv: -kv[1])),
        "width": pct(widths),
        "height": pct(heights),
        "bytes": pct(bytes_),
        "bytesPerPixel": pct(bpp),
        "aspectRatio": {k: round(v / n, 4) for k, v in aspects.items()},
        "jpegExifOrientation": dict(sorted(orient.items(), key=lambda kv: -kv[1])),
        "widthHeightJointBuckets200px": top_joint,
        "perFormatBytes": per_fmt_bytes,
        "perFormatBytesPerPixel": per_fmt_bpp,
    }


def collect_archives(lib: Path, rows_out: list[dict]) -> dict:
    """Sample archive interiors with bsdtar; bounded work, headers only."""
    import random
    import subprocess
    archives = []
    for root, _dirs, files in os.walk(lib):
        for f in files:
            if Path(f).suffix.lower() in ARCHIVE_EXTS:
                archives.append(os.path.join(root, f))
    rng = random.Random(20261218)
    rng.shuffle(archives)
    sample = archives[:40]
    interior_rows: list[dict] = []
    entries_counts: list[int] = []
    probed_archives = 0
    for apath in sample:
        try:
            lst = subprocess.run(["bsdtar", "-tf", apath], capture_output=True, text=True, timeout=60)
            if lst.returncode != 0:
                continue
            entries = [e for e in lst.stdout.splitlines()
                       if Path(e).suffix.lower() in IMG_EXTS and not Path(e).name.startswith(".")]
            if not entries:
                continue
            probed_archives += 1
            entries_counts.append(len(entries))
            rng.shuffle(entries)
            for entry in entries[:3]:
                try:
                    ext = subprocess.run(["bsdtar", "-xOf", apath, entry],
                                         capture_output=True, timeout=60)
                    if ext.returncode != 0 or len(ext.stdout) < 64:
                        continue
                    import io
                    head = ext.stdout[:256 * 1024]
                    with Image.open(io.BytesIO(head)) as im:
                        w, h = im.size
                        fmt = (im.format or "").lower()
                    orientation = 1
                    try:
                        with Image.open(io.BytesIO(head)) as im2:
                            orientation = int(im2.getexif().get(274, 1) or 1)
                    except Exception:
                        pass
                    interior_rows.append({
                        "w": int(w), "h": int(h), "bytes": len(ext.stdout),
                        "fmt": fmt or "unknown", "orient": orientation,
                    })
                except Exception:
                    continue
        except Exception:
            continue
    return {
        "archiveCount": len(archives),
        "archivesSampled": probed_archives,
        "entriesPerArchive": pct(entries_counts),
        "interiorPages": aggregate(interior_rows) if interior_rows else {},
        "note": "interior byte sizes are uncompressed-entry file sizes as stored",
    }


def main() -> int:
    lib = Path(sys.argv[1])
    out = Path(sys.argv[2])
    candidates = []
    for root, _dirs, files in os.walk(lib):
        for f in files:
            if Path(f).suffix.lower() in IMG_EXTS and not f.startswith("."):
                candidates.append(os.path.join(root, f))
    print(f"scanning {len(candidates)} image files (headers only)...", flush=True)
    rows: list[dict] = []
    with Pool(8) as pool:
        for i, r in enumerate(pool.imap_unordered(probe_one, candidates, chunksize=64)):
            if r:
                rows.append(r)
            if (i + 1) % 20000 == 0:
                print(f"  {i + 1}/{len(candidates)}...", flush=True)
    print(f"probed ok: {len(rows)}", flush=True)
    result = {
        "collected": "2026-12-18",
        "looseImages": aggregate(rows),
        "archives": collect_archives(lib, rows),
    }
    out.write_text(json.dumps(result, indent=2, ensure_ascii=False))
    print(f"wrote {out}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
