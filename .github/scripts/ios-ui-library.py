#!/usr/bin/env python3
"""Draw the small library that BookqUITests read.

    uv run --with pillow python .github/scripts/ios-ui-library.py /tmp/dl

`Series` has two volumes to read across, `Scans` a double page scanned as one
picture, `Other` a book that only gets hidden. Every page shows its number.
"""
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

BOOKS = {"Series/vol1": 12, "Series/vol2": 10, "Scans": 8, "Other": 3}
WIDE = {("Scans", 4)}


def draw(path: Path, number: int, wide: bool) -> None:
    size = (1600, 1138) if wide else (800, 1138)
    page = Image.new("RGB", size, "white")
    d = ImageDraw.Draw(page)
    # Panels up to the edge, so that nothing hints at left or right.
    for row in range(3):
        d.rectangle((40, 40 + row * 355, size[0] - 40, 370 + row * 355), outline="black", width=6)
    d.text((size[0] / 2, size[1] / 2), str(number), fill="black", anchor="mm",
           font=ImageFont.load_default(260))
    page.save(path, quality=85)


def main() -> None:
    root = Path(sys.argv[1])
    for book, count in BOOKS.items():
        folder = root / book
        folder.mkdir(parents=True, exist_ok=True)
        for n in range(1, count + 1):
            draw(folder / f"p{n:02d}.jpg", n, (book, n) in WIDE)


if __name__ == "__main__":
    main()
