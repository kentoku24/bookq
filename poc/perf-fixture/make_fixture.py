#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = [
#   "pillow==13.0.0",
#   "numpy==2.4.6",
# ]
# ///
"""Build the deterministic stress library for the Unity iOS reader PoC.

fixture v2 (2026-12-18, frozen before the physical-device matrix): page
dimensions, format mix, and byte-size complexity now follow the measured
distribution of the real library (`library-stats-2026-12-18.json`, pure
numeric aggregates collected by `collect_library_stats.py` — no library
identifiers ever leave that scan). v1 used fixed 2000x3000 reader pages, but
the real median page is ~1125x1600 — often *smaller* than the normalized
`?w=1600` rendition width — so v1 systematically over-credited normalization.
The tables below are the freeze: they must not change after measurement.

Structure (scenario workloads depend on it):

- reader_stress/series/ch-01..ch-12: 12 sibling chapters x 9 pages, depth 2
  so the sibling-concatenation rule stays active.
- format_work: edge-format coverage — png/webp/gif/avif plus one EXIF
  orientation-6 JPEG sentinel exercising client-side rotation handling.
- archive_work.zip: flat deterministic zip, realistic interior page stats.
- grid_work_001..grid_work_120: root-level leaf works for browse scrolling.

Images are generated, not copied. Content mixes smooth color regions, panel
grid lines, deterministic multi-scale noise, and bold page labels; per-page
noise amplitude varies so bytes-per-pixel dispersion approximates the real
library instead of the unnaturally tight v1 distribution.

Usage:
  uv run poc/perf-fixture/make_fixture.py /tmp/bookq-unity-perf-library-v2
"""
from __future__ import annotations

from io import BytesIO
import hashlib
import json
from multiprocessing import Pool
from pathlib import Path
import sys
import zipfile

import numpy as np
from PIL import Image, ImageDraw, ImageFont

# --- frozen real-library distributions (scan 2026-12-18, 166,080 images) ---
# Joint (width, height) buckets rounded to 200px, weighted by observed
# frequency; tail mass folded into representative outlier buckets. Per-page
# jitter of +/-30px keeps the distribution from being a trivially small set
# of exact sizes. 95% of the library is portrait.
DIMENSION_TABLE: list[tuple[tuple[int, int], float]] = [
    ((1200, 1800), 28.0),
    ((800, 1200), 15.5),
    ((1000, 1600), 15.3),
    ((1200, 1600), 11.6),
    ((1400, 2000), 8.7),
    ((1000, 1400), 5.0),
    ((1200, 800), 3.0),   # landscape minority — real library is 4.9% landscape
    ((600, 1000), 2.9),
    ((800, 1000), 2.2),
    ((1200, 2000), 2.1),
    ((800, 1400), 0.9),
    ((600, 800), 0.7),
    ((1560, 2160), 1.6),  # large tail
    ((720, 960), 1.4),    # small tail
    ((1400, 1800), 1.1),
]
# Real loose-image format mix: jpeg 60.0%, webp 29.2%, avif 9.7%, png 1.2%.
# Formats cluster per work in reality (a work is usually one format), so the
# draw is per chapter/work, not per page.
FORMAT_TABLE: list[tuple[str, float]] = [
    ("jpg", 60.0),
    ("webp", 29.0),
    ("avif", 9.7),
    ("png", 1.3),
]
# Real jpeg bytes-per-pixel p50 ~0.22 with wide dispersion (p5 0.05 / p95
# 0.41). Noise amplitude maps roughly linearly onto jpeg bpp; uniform
# amplitude in this band centers the median near the target while spreading
# the distribution. Calibrated 2026-12-18: amp 50 -> bpp 0.19, amp 70 -> 0.22,
# amp 95 -> ~0.25.
AMPLITUDE_RANGE = (48.0, 95.0)

ARCHIVE_PAGES = 12  # interior stats matter more than count; measurement never walks archives


def font(size: int) -> ImageFont.ImageFont:
    candidates = [
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/Supplemental/Arial.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    ]
    for path in candidates:
        try:
            return ImageFont.truetype(path, size=size)
        except Exception:
            pass
    return ImageFont.load_default()


def pick_weighted(rng: np.random.Generator, table: list[tuple[object, float]]):
    total = sum(w for _, w in table)
    x = rng.uniform(0, total)
    acc = 0.0
    for value, weight in table:
        acc += weight
        if x <= acc:
            return value
    return table[-1][0]


def sample_dimensions(rng: np.random.Generator) -> tuple[int, int]:
    (w, h) = pick_weighted(rng, DIMENSION_TABLE)
    jw = int(rng.integers(-30, 31))
    jh = int(rng.integers(-30, 31))
    # clamp to even, keep positive and reasonably sized
    w = max(400, min(2200, (w + jw) & ~1))
    h = max(560, min(3000, (h + jh) & ~1))
    return w, h


def noise_layer(rng: np.random.Generator, w: int, h: int, amplitude: float) -> np.ndarray:
    # Two-scale noise: coarse bicubic noise shapes large regions, a finer
    # layer adds high-frequency content so compression cost tracks real pages.
    sw, sh = max(8, w // 8), max(8, h // 8)
    noise = rng.normal(0.0, amplitude, size=(sh, sw, 1)).astype(np.float32)
    noise_img = Image.fromarray(np.clip(noise[:, :, 0] + 128, 0, 255).astype(np.uint8), mode="L")
    noise_img = noise_img.resize((w, h), Image.Resampling.BICUBIC)
    coarse = np.asarray(noise_img, dtype=np.float32)[:, :, None] - 128.0
    fw, fh = max(4, w // 64), max(4, h // 64)
    fine = rng.normal(0.0, amplitude * 0.35, size=(fh, fw, 1)).astype(np.float32)
    fine_img = Image.fromarray(np.clip(fine[:, :, 0] + 128, 0, 255).astype(np.uint8), mode="L")
    fine_img = fine_img.resize((w, h), Image.Resampling.BICUBIC)
    return coarse + (np.asarray(fine_img, dtype=np.float32)[:, :, None] - 128.0)


def render_page(seed: int, w: int, h: int, label: str, hue: int, amplitude: float) -> Image.Image:
    rng = np.random.default_rng(seed)
    base = np.zeros((h, w, 3), dtype=np.float32)
    yy, xx = np.mgrid[0:h, 0:w]
    base[:, :, 0] = 70 + 80 * (xx / w) + 30 * np.sin((yy / h) * np.pi * 2 + hue)
    base[:, :, 1] = 60 + 90 * (yy / h) + 25 * np.cos((xx / w) * np.pi * 2 + hue)
    base[:, :, 2] = 80 + 60 * ((xx + yy) / (w + h)) + hue * 9 % 50
    base += noise_layer(rng, w, h, amplitude)
    img = Image.fromarray(np.clip(base, 0, 255).astype(np.uint8), mode="RGB")

    draw = ImageDraw.Draw(img)
    # Fine grid and bold registration marks make dropped frames / stale pages
    # obvious in videos and screenshots.
    for x in range(0, w, 90):
        draw.line((x, 0, x, h), fill=(30, 30, 30), width=1 if x % 450 else 5)
    for y in range(0, h, 90):
        draw.line((0, y, w, y), fill=(30, 30, 30), width=1 if y % 450 else 5)
    margin = min(w, h) // 20
    colors = [(230, 40, 40), (40, 180, 70), (50, 100, 230), (235, 160, 30)]
    corners = [(0, 0), (w - margin * 3, 0), (0, h - margin * 3), (w - margin * 3, h - margin * 3)]
    for (cx, cy), color in zip(corners, colors):
        draw.rectangle((cx, cy, cx + margin * 3, cy + margin * 3), outline=color, width=max(2, margin // 3))

    band_h = h // 8
    draw.rectangle((0, h // 2 - band_h // 2, w, h // 2 + band_h // 2), fill=(12, 12, 12))
    f = font(band_h * 3 // 4)
    bbox = draw.textbbox((0, 0), label, font=f)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    draw.text(((w - tw) / 2, h // 2 - th / 2 - bbox[1]), label, font=f, fill=(245, 245, 245))
    return img


def encode_image(img: Image.Image, ext: str, exif_orientation: int = 1) -> bytes:
    out = BytesIO()
    if ext == "jpg":
        kwargs: dict = {}
        if exif_orientation != 1:
            ex = Image.Exif()
            ex[274] = exif_orientation  # 0x0112 Orientation
            kwargs["exif"] = ex.tobytes()
        # 4:2:0 chroma subsampling (Pillow default) matches the dominant
        # real-world encoding; v1's 4:4:4 overstated decode cost slightly.
        img.save(out, format="JPEG", quality=87, optimize=True, progressive=False, **kwargs)
    elif ext == "png":
        img.save(out, format="PNG", optimize=True, compress_level=6)
    elif ext == "webp":
        img.save(out, format="WEBP", quality=86, method=4)
    elif ext == "avif":
        img.save(out, format="AVIF", quality=80)
    elif ext == "gif":
        img.convert("P", palette=Image.Palette.ADAPTIVE, colors=192).save(out, format="GIF", optimize=True)
    else:
        raise ValueError(ext)
    return out.getvalue()


def page_job(args) -> tuple[str, bytes]:
    """Renders one page in a worker process. Content depends only on the seed."""
    (seed, w, h, label, hue, ext, amplitude, exif_orientation) = args
    img = render_page(seed=seed, w=w, h=h, label=label, hue=hue, amplitude=amplitude)
    if exif_orientation == 6:
        # Orientation 6 means the decoder must rotate the stored pixels 90
        # degrees *clockwise* for display, so the stored pixels are the
        # upright content rotated 90 degrees *counter*-clockwise (positive
        # angle in PIL). A client decoding without orientation support
        # renders the label sideways — that is the sentinel's purpose.
        img = img.rotate(90, expand=True)
    return (label, encode_image(img, ext, exif_orientation))


def validate_layout(root: Path) -> None:
    # The sibling-concatenation rule activates at raw depth >= 2. Keep this as
    # an assertion rather than a comment alone — restructuring the fixture
    # shall fail loudly instead of silently disabling cross-chapter reads.
    sample = Path("reader_stress/series/ch-01")
    assert len(sample.parts) - 1 >= 2, "reader_stress chapters must stay at raw depth >= 2"
    assert (root / "archive_work.zip").exists()
    ch01 = root / sample
    exts = {p.suffix.lower() for p in ch01.iterdir() if p.is_file()}
    assert exts & {".jpg", ".webp", ".avif", ".png"}, "ch-01 must contain image pages"
    assert (root / "format_work" / "p003.webp").exists()


def write_manifest(root: Path) -> None:
    rows = []
    for path in sorted(p for p in root.rglob("*") if p.is_file() and p.name != "fixture-manifest.json"):
        rel = path.relative_to(root).as_posix()
        data = path.read_bytes()
        rows.append({
            "path": rel,
            "bytes": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
        })
    manifest = {
        "format": 2,
        "generator": "poc/perf-fixture/make_fixture.py",
        "frozenDistributions": "library-stats-2026-12-18.json",
        "dependencies": {"pillow": "13.0.0", "numpy": "2.4.6"},
        "files": rows,
        "totalBytes": sum(r["bytes"] for r in rows),
    }
    payload = json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    (root / "fixture-manifest.json").write_text(payload, encoding="utf-8")


def plan_jobs(root: Path) -> list[tuple[str, tuple]]:
    """Deterministically plan every page: (output relpath, render args)."""
    jobs: list[tuple[str, tuple]] = []
    meta_rng = np.random.default_rng(20261218)
    reader_pages = 9
    for ch in range(1, 13):
        ch_fmt = pick_weighted(meta_rng, FORMAT_TABLE)
        for page in range(1, reader_pages + 1):
            seed = 10_000 + ch * 100 + page
            rng = np.random.default_rng(seed)
            w, h = sample_dimensions(rng)
            amp = float(rng.uniform(*AMPLITUDE_RANGE))
            rel = f"reader_stress/series/ch-{ch:02d}/p{page:03d}.{ch_fmt}"
            jobs.append((rel, (seed, w, h, f"C{ch:02d} P{page:02d}", ch, ch_fmt, amp, 1)))

    # format_work is edge coverage, not distribution sampling: every server
    # decode path plus the EXIF sentinel. Sizes stay distribution-sampled.
    formats = [("jpg", 1), ("png", 1), ("webp", 1), ("gif", 1),
               ("avif", 1), ("webp", 1), ("avif", 1), ("jpg", 6)]
    for page, (ext, orient) in enumerate(formats, start=1):
        seed = 40_000 + page
        rng = np.random.default_rng(seed)
        w, h = sample_dimensions(rng)
        amp = float(rng.uniform(*AMPLITUDE_RANGE))
        rel = f"format_work/p{page:03d}.{ext}"
        jobs.append((rel, (seed, w, h, f"FMT {ext.upper()}{' EXIF6' if orient == 6 else ''} P{page}", page, ext, amp, orient)))

    for work in range(1, 121):
        work_fmt = pick_weighted(meta_rng, FORMAT_TABLE)
        for page in range(1, 3):
            seed = 20_000 + work * 10 + page
            rng = np.random.default_rng(seed)
            w, h = sample_dimensions(rng)
            amp = float(rng.uniform(*AMPLITUDE_RANGE))
            rel = f"grid_work_{work:03d}/p{page:03d}.{work_fmt}"
            jobs.append((rel, (seed, w, h, f"W{work:03d} P{page}", work % 17, work_fmt, amp, 1)))
    return jobs


def build(root: Path) -> None:
    root.mkdir(parents=True, exist_ok=True)
    jobs = plan_jobs(root)
    # Parallel render: each page depends only on its seed, so process
    # scheduling cannot affect output bytes.
    with Pool(8) as pool:
        results = pool.map(page_job, [args for _, args in jobs], chunksize=4)
    for (rel, _args), (_label, data) in zip(jobs, results):
        out = root / rel
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(data)

    # archive: realistic interior dimensions/complexity, modest page count.
    entries: list[tuple[str, bytes]] = []
    arch_jobs = []
    for page in range(1, ARCHIVE_PAGES + 1):
        seed = 30_000 + page
        rng = np.random.default_rng(seed)
        w, h = sample_dimensions(rng)
        amp = float(rng.uniform(*AMPLITUDE_RANGE))
        arch_jobs.append((seed, w, h, f"ZIP P{page:02d}", 11, "jpg", amp, 1))
    with Pool(4) as pool:
        for _label, data in pool.map(page_job, arch_jobs):  # map preserves job order
            entries.append((None, data))
    with zipfile.ZipFile(root / "archive_work.zip", "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for idx, (_none, data) in enumerate(entries, start=1):
            info = zipfile.ZipInfo(f"p{idx:03d}.jpg", date_time=(2020, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            zf.writestr(info, data)

    validate_layout(root)
    write_manifest(root)


def main() -> None:
    target = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("/tmp/bookq-unity-perf-library-v2")
    build(target)
    media = sorted(p for p in target.rglob("*") if p.is_file() and p.name != "fixture-manifest.json")
    total = sum(p.stat().st_size for p in media)
    manifest = json.loads((target / "fixture-manifest.json").read_text(encoding="utf-8"))
    digest_input = "".join(row["sha256"] for row in manifest["files"])
    digest = hashlib.sha256(digest_input.encode("ascii")).hexdigest()
    print(f"tree built at {target} ({len(media)} files, {total / 1024 / 1024:.1f} MiB, manifest-digest {digest})")


if __name__ == "__main__":
    main()
