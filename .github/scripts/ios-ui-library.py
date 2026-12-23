#!/usr/bin/env python3
"""Draw the small library that BookqUITests read.

    uv run --with pillow python .github/scripts/ios-ui-library.py /tmp/dl

`Series` has two volumes to read across, `Scans` a double page scanned as one
picture, `Other` a book that only gets hidden. `Strips` is drawn for scrolling;
one page is longer than most decoders allow by themselves. `Damaged` is what a
real library looks like: an archive and a page without a single byte, and a
second copy of a volume. Every page shows its number.
"""
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

BOOKS = {"Series/vol1": 12, "Series/vol2": 10, "Scans": 8, "Other": 3, "Strips": 4,
         "Damaged/第1巻": 4, "Damaged/第3巻": 4, "Damaged/第3巻 fix": 4}
WIDE = {("Scans", 4)}
STRIPS = {("Strips", 2): 6_000, ("Strips", 3): 36_000}
EMPTY = {("Damaged/第1巻", 3)}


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


def strip(path: Path, number: int, height: int) -> None:
    """Panels of 560 lines, with 40 between them."""
    page = Image.new("L", (400, height), 255)
    d = ImageDraw.Draw(page)
    for i, y in enumerate(range(0, height, 600)):
        d.rectangle((0, y, 399, y + 559), fill=60 + i * 37 % 120)
        d.text((200, y + 280), f"{number}-{i + 1}", fill=255, anchor="mm", font=ImageFont.load_default(90))
    page.save(path, quality=85)


def main() -> None:
    root = Path(sys.argv[1])
    for book, count in BOOKS.items():
        folder = root / book
        folder.mkdir(parents=True, exist_ok=True)
        for n in range(1, count + 1):
            page = folder / f"p{n:02d}.jpg"
            if (book, n) in EMPTY:
                page.touch()
            elif (book, n) in STRIPS:
                strip(page, n, STRIPS[book, n])
            else:
                draw(page, n, (book, n) in WIDE)
    (root / "Damaged" / "第2巻.zip").touch()


if __name__ == "__main__":
    main()
