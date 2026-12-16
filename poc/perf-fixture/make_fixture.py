#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = [
#   "pillow==13.0.0",
#   "numpy==2.4.6",
# ]
# ///
"""Build the deterministic stress library for the Unity iOS reader PoC.

The tree is synthetic and safe to publish in logs:

- reader_stress/series/ch-01..ch-12: 12 sibling chapters x 9 large pages.
  `reader_stress/series/ch-NN` is intentionally depth 2 so the existing
  sibling-concatenation rule is active.
- format_work: mixed jpg/png/webp/gif pages so the normalized `/view?w=`
  tier proves that Unity never has to decode the original formats itself.
- archive_work.zip: a flat deterministic zip archive so archive pathing and
  cover resolution are represented. Server rendition cache warming keeps zip
  extraction latency itself out of the renderer-comparison variable set.
- grid_work_001..grid_work_120: root-level leaf works for browse-grid scrolling.

Images are generated, not copied from any real library. They combine smooth
color regions, deterministic fine noise, grid lines, and large page labels so
compression and client decode cost are non-trivial while remaining reproducible.
A manifest with sha256/size/count is emitted as `fixture-manifest.json`.

Usage:
  uv run poc/perf-fixture/make_fixture.py /tmp/bookq-unity-perf-library
"""
from __future__ import annotations

from io import BytesIO
import hashlib
import json
from pathlib import Path
import sys
import zipfile

import numpy as np
from PIL import Image, ImageDraw, ImageFont

READER_W = 2000
READER_H = 3000
GRID_W = 1000
GRID_H = 1500
ARCHIVE_W = 1200
ARCHIVE_H = 1800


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


def noise_layer(rng: np.random.Generator, w: int, h: int) -> np.ndarray:
    # Low-resolution noise resized with bicubic interpolation: high-frequency
    # enough to defeat trivial compression, cheap enough to generate.
    small_w, small_h = w // 8, h // 8
    noise = rng.normal(0.0, 22.0, size=(small_h, small_w, 1)).astype(np.float32)
    noise_img = Image.fromarray(np.clip(noise[:, :, 0] + 128, 0, 255).astype(np.uint8), mode="L")
    noise_img = noise_img.resize((w, h), Image.Resampling.BICUBIC)
    return np.asarray(noise_img, dtype=np.float32)[:, :, None] - 128.0


def render_page(seed: int, w: int, h: int, label: str, hue: int) -> Image.Image:
    rng = np.random.default_rng(seed)
    base = np.zeros((h, w, 3), dtype=np.float32)
    yy, xx = np.mgrid[0:h, 0:w]
    base[:, :, 0] = 70 + 80 * (xx / w) + 30 * np.sin((yy / h) * np.pi * 2 + hue)
    base[:, :, 1] = 60 + 90 * (yy / h) + 25 * np.cos((xx / w) * np.pi * 2 + hue)
    base[:, :, 2] = 80 + 60 * ((xx + yy) / (w + h)) + hue * 9 % 50
    base += noise_layer(rng, w, h)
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
        draw.rectangle((cx, cy, cx + margin * 3, cy + margin * 3), outline=color, width=margin // 3)

    band_h = h // 8
    draw.rectangle((0, h // 2 - band_h // 2, w, h // 2 + band_h // 2), fill=(12, 12, 12))
    f = font(band_h * 3 // 4)
    bbox = draw.textbbox((0, 0), label, font=f)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    draw.text(((w - tw) / 2, h // 2 - th / 2 - bbox[1]), label, font=f, fill=(245, 245, 245))
    return img


def encode_image(img: Image.Image, ext: str) -> bytes:
    out = BytesIO()
    if ext == "jpg":
        img.save(out, format="JPEG", quality=87, optimize=True, progressive=False, subsampling=1)
    elif ext == "png":
        img.save(out, format="PNG", optimize=True, compress_level=6)
    elif ext == "webp":
        img.save(out, format="WEBP", quality=86, method=4)
    elif ext == "gif":
        img.convert("P", palette=Image.Palette.ADAPTIVE, colors=192).save(out, format="GIF", optimize=True)
    else:
        raise ValueError(ext)
    return out.getvalue()


def write_page(path: Path, seed: int, w: int, h: int, label: str, hue: int, ext: str = "jpg") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    img = render_page(seed=seed, w=w, h=h, label=label, hue=hue)
    path.write_bytes(encode_image(img, ext))


def write_archive(path: Path) -> None:
    entries: list[tuple[str, bytes]] = []
    for page in range(1, 9):
        seed = 30_000 + page
        img = render_page(seed=seed, w=ARCHIVE_W, h=ARCHIVE_H,
                          label=f"ZIP P{page:02d}", hue=11)
        entries.append((f"p{page:03d}.jpg", encode_image(img, "jpg")))
    path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for name, data in entries:
            info = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            zf.writestr(info, data)


def validate_layout(root: Path) -> None:
    # The sibling-concatenation rule activates at raw depth >= 2. Keep this as
    # an assertion rather than a comment alone — restructuring the fixture
    # shall fail loudly instead of silently disabling cross-chapter reads.
    sample = Path("reader_stress/series/ch-01")
    assert len(sample.parts) - 1 >= 2, "reader_stress chapters must stay at raw depth >= 2"
    assert (root / sample / "p001.jpg").exists()
    assert (root / "archive_work.zip").exists()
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
        "format": 1,
        "generator": "poc/perf-fixture/make_fixture.py",
        "dependencies": {"pillow": "13.0.0", "numpy": "2.4.6"},
        "files": rows,
        "totalBytes": sum(r["bytes"] for r in rows),
    }
    payload = json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    (root / "fixture-manifest.json").write_text(payload, encoding="utf-8")


def build(root: Path) -> None:
    root.mkdir(parents=True, exist_ok=True)

    reader_pages = 9
    for ch in range(1, 13):
        for page in range(1, reader_pages + 1):
            seed = 10_000 + ch * 100 + page
            write_page(
                root / "reader_stress" / "series" / f"ch-{ch:02d}" / f"p{page:03d}.jpg",
                seed=seed, w=READER_W, h=READER_H,
                label=f"C{ch:02d} P{page:02d}", hue=ch, ext="jpg",
            )

    # Mixed original formats. The PoC's normalized tier should receive a
    # Unity-decodable representation from the server even for webp/gif pages.
    formats = ["jpg", "png", "webp", "gif", "jpg", "png", "webp", "gif"]
    for page, ext in enumerate(formats, start=1):
        write_page(
            root / "format_work" / f"p{page:03d}.{ext}",
            seed=40_000 + page, w=READER_W, h=READER_H,
            label=f"FMT {ext.upper()} P{page}", hue=page, ext=ext,
        )

    write_archive(root / "archive_work.zip")

    # Browse stress: root-level leaves make the first browse screen itself a
    # long scrolling grid; no live-library names or metadata are present.
    for work in range(1, 121):
        for page in range(1, 3):
            seed = 20_000 + work * 10 + page
            write_page(
                root / f"grid_work_{work:03d}" / f"p{page:03d}.jpg",
                seed=seed, w=GRID_W, h=GRID_H,
                label=f"W{work:03d} P{page}", hue=work % 17, ext="jpg",
            )

    validate_layout(root)
    write_manifest(root)


def main() -> None:
    target = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("/tmp/bookq-unity-perf-library")
    build(target)
    media = sorted(p for p in target.rglob("*") if p.is_file() and p.name != "fixture-manifest.json")
    total = sum(p.stat().st_size for p in media)
    manifest = json.loads((target / "fixture-manifest.json").read_text(encoding="utf-8"))
    digest_input = "".join(row["sha256"] for row in manifest["files"])
    digest = hashlib.sha256(digest_input.encode("ascii")).hexdigest()
    print(f"tree built at {target} ({len(media)} files, {total / 1024 / 1024:.1f} MiB, manifest-digest {digest})")


if __name__ == "__main__":
    main()
