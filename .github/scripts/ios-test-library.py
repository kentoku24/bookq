#!/usr/bin/env python3
"""Synthetic library for the iOS UI tests (.github/workflows/ios.yml).

Same base tree as android.yml, plus Series/vol2 so the drill-down test sees
two volumes under Series/. Everything else lies below Series/ under names
that sort after vol2: the root keeps its two entries and the first volume of
Series stays vol1, which existing tests rely on.

Usage: uv run --with pillow python .github/scripts/ios-test-library.py <dir>
"""
import io
import sys
import zipfile
from pathlib import Path

from PIL import Image, ImageDraw

PAGE = (80, 120)


def jpeg(color, size=PAGE):
    out = io.BytesIO()
    Image.new("RGB", size, color).save(out, "JPEG")
    return out.getvalue()


def folder(path, colors):
    path.mkdir(parents=True, exist_ok=True)
    for i, color in enumerate(colors):
        (path / f"p{i:02d}.jpg").write_bytes(jpeg(color))


def archive(path, pages):
    path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(path, "w") as z:
        for i, data in enumerate(pages):
            z.writestr(f"p{i:02d}.jpg", data)


def long_strip():
    """400x6000: ten panels of 560 rows, each followed by 40 white rows.

    The halves of a panel differ: the server takes rows of one even
    brightness for the gap between panels, so a plain panel gives no cuts.
    """
    image = Image.new("RGB", (400, 6000), "white")
    draw = ImageDraw.Draw(image)
    for top in range(0, 6000, 600):
        draw.rectangle((0, top, 199, top + 559), fill=(60, 60, 60))
        draw.rectangle((200, top, 399, top + 559), fill=(190, 190, 190))
    out = io.BytesIO()
    image.save(out, "JPEG", quality=92)
    return out.getvalue()


def main(root):
    series = root / "Series"
    folder(series / "vol1", [(i * 60, 0, 0) for i in range(3)])
    folder(series / "vol2", [(0, i * 60, 0) for i in range(2)])
    folder(root / "Other", [(0, 0, 120)])

    # A page to scroll through, between two ordinary ones (#769).
    folder(series / "webtoon", [(90, 60, 0)] * 3)
    (series / "webtoon" / "p01.jpg").write_bytes(long_strip())

    # Third level: the leaves of one folder are chapters of one book (#778).
    folder(series / "x-chapters" / "a", [(0, 60, i * 60) for i in range(4)])
    folder(series / "x-chapters" / "b", [(60, 0, i * 60) for i in range(2)])

    # Long enough for five taps in a row (#766). Two leaves: with one, the
    # server would fold x-rapid/a into a single level.
    folder(series / "x-rapid" / "a", [(i * 30, i * 30, 0) for i in range(8)])
    folder(series / "x-rapid" / "b", [(0, 90, 90)])

    # A page that is no picture, and volumes that are no archives (#772, #770).
    damaged = series / "y-damaged"
    archive(damaged / "第1巻.zip", [jpeg((120, 0, 60)), b"not an image", jpeg((60, 0, 120))])
    archive(damaged / "第3巻.zip", [jpeg((0, 120, 60)), jpeg((0, 60, 120))])
    for name in ("第2巻.zip", "第4巻.zip"):
        (damaged / name).write_bytes(b"")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(Path(sys.argv[1]))
