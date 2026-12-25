"""A made-up library that is as untidy as real ones are.

Every other fixture is written the way a programmer names files. What people
have collected for years is not: one title in two Unicode normal forms, file
names in Shift JIS, downloads that broke off, pages saved under the wrong
extension. `CASES` holds one shelf for each such habit, with what a reader
should find there. All titles are invented.

`tests/test_messy_library.py` reads it through a live server. To look at it::

    uv run --with pillow python -m tests.fixtures.messy_library /tmp/messy
"""

from __future__ import annotations

import io
import os
import shutil
import sys
import unicodedata
import zipfile
from collections.abc import Callable
from dataclasses import dataclass, field
from functools import cache
from pathlib import Path

from PIL import Image, ImageDraw

from tests.fixtures.rar5 import make_rar5_store

SIZE = (120, 170)


# ── pages ────────────────────────────────────────────────────────────────────


def drawn(n: int, size: tuple[int, int] = SIZE, mode: str = "RGB") -> Image.Image:
    """A page that shows by its brightness which one it is."""
    im = Image.new("L", size, 255)
    d = ImageDraw.Draw(im)
    w, h = size
    d.rectangle((w // 10, h // 20, w - w // 10, h - h // 20), fill=20 * (n % 10) + 20)
    return im.convert(mode)


def shade(im: Image.Image) -> int:
    """Which page `drawn` made this."""
    grey = im.convert("L").getpixel((im.width // 2, im.height // 2))
    return round((grey - 20) / 20)


def encoded(im: Image.Image, fmt: str, **how) -> bytes:
    out = io.BytesIO()
    im.save(out, format=fmt, **how)
    return out.getvalue()


@cache
def page(n: int) -> bytes:
    return encoded(drawn(n), "JPEG", quality=80)


def strip(n: int, height: int) -> bytes:
    return encoded(drawn(n, (200, height), "L"), "JPEG", quality=60)


def deep(n: int) -> Image.Image:
    """Sixteen bits a sample, as scanners have it."""
    twice = bytes(b for v in drawn(n, mode="L").tobytes() for b in (v, v))
    return Image.frombytes("I;16", SIZE, twice)


def turned(n: int) -> bytes:
    """Stored lying on its side, with a note to turn it."""
    exif = Image.Exif()
    exif[0x0112] = 6
    return encoded(drawn(n).rotate(90, expand=True), "JPEG", exif=exif)


# ── books ────────────────────────────────────────────────────────────────────

Pages = dict[str, bytes]
Writer = Callable[[Path], None]


def pages(count: int = 3, name: str = "{:03}.jpg") -> Pages:
    return {name.format(n): page(n) for n in range(1, count + 1)}


class _Unmarked(zipfile.ZipInfo):
    """Not a word of which characters the name is in. That is how Windows wrote
    Shift JIS for decades, and how macOS still writes UTF-8."""

    encoding = "cp932"

    def _encodeFilenameFlags(self):  # noqa: N802 — zipfile's name
        return self.filename.encode(self.encoding), self.flag_bits & ~0x800


def zipped(entries: Pages, *, unmarked: str = "", locked: bool = False,
           upto: float = 1.0) -> Writer:
    def write(path: Path) -> None:
        out = io.BytesIO()
        with zipfile.ZipFile(out, "w") as z:
            for name, data in entries.items():
                info = (_Unmarked if unmarked else zipfile.ZipInfo)(name)
                if unmarked:
                    info.encoding = unmarked
                # `ZipInfo` tidies separators that real archives keep.
                info.filename = name
                z.writestr(info, data)
        data = bytearray(out.getvalue())
        if locked:  # says it needs a password
            for sign, at in ((b"PK\x03\x04", 6), (b"PK\x01\x02", 8)):
                i = data.find(sign)
                while i >= 0:
                    data[i + at] |= 1
                    i = data.find(sign, i + 4)
        path.write_bytes(data[: int(len(data) * upto)])

    return write


def rar(entries: Pages) -> Writer:
    return lambda path: make_rar5_store(path, list(entries.items()))


def epub(count: int = 3) -> Writer:
    """Pages in the order of the spine, which is not that of their names."""

    def write(path: Path) -> None:
        items = "".join(
            f'<item id="p{n}" href="t/p{n}.xhtml" media-type="application/xhtml+xml"/>'
            f'<item id="i{n}" href="i/{count - n}.jpg" media-type="image/jpeg"/>'
            for n in range(1, count + 1)
        )
        spine = "".join(f'<itemref idref="p{n}"/>' for n in range(1, count + 1))
        with zipfile.ZipFile(path, "w") as z:
            z.writestr("mimetype", "application/epub+zip")
            z.writestr(
                "META-INF/container.xml",
                '<?xml version="1.0"?><container version="1.0" '
                'xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>'
                '<rootfile full-path="O/c.opf" media-type="application/oebps-package+xml"/>'
                "</rootfiles></container>",
            )
            z.writestr(
                "O/c.opf",
                '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" '
                f'version="3.0" unique-identifier="u"><metadata/><manifest>{items}</manifest>'
                f"<spine>{spine}</spine></package>",
            )
            for n in range(1, count + 1):
                z.writestr(
                    f"O/t/p{n}.xhtml",
                    '<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml"><head>'
                    f'<title>p</title></head><body><img src="../i/{count - n}.jpg" alt=""/>'
                    "</body></html>",
                )
                z.writestr(f"O/i/{count - n}.jpg", page(n))

    return write


EMPTY: Writer = lambda path: path.touch()  # noqa: E731


def raw(data: bytes) -> Writer:
    return lambda path: path.write_bytes(data)


# ── shelves ──────────────────────────────────────────────────────────────────


@dataclass
class Work:
    title: str
    #: Paths below the shelf, in the order they are read.
    books: list[str]
    #: Other files of volumes in `books`, in any order.
    others: list[str] = field(default_factory=list)
    author: str | None = None


@dataclass
class Shelf:
    name: str
    #: Path below the shelf → a writer for a file, or the pages of a folder.
    files: dict[str, Writer | Pages]
    works: list[Work]
    #: Books that cannot be opened, for the reason the shelf is there.
    broken: set[str] = field(default_factory=set)


def nfd(s: str) -> str:
    return unicodedata.normalize("NFD", s)


def books(*names: str) -> dict[str, Writer | Pages]:
    return {n: zipped(pages()) for n in names}


def folders(*names: str, count: int = 3) -> dict[str, Writer | Pages]:
    return {n: pages(count) for n in names}


#: What a page may hold. Everything here is a page somebody can read.
PICTURES: dict[str, bytes] = {
    "001.jpg": page(1),
    "002.JPG": page(2),
    "003.jpeg": encoded(drawn(3), "JPEG", progressive=True),
    "004.jpg": encoded(drawn(4, mode="L"), "JPEG"),
    "005.png": encoded(drawn(5), "PNG"),
    "006.png": encoded(drawn(6, mode="P"), "PNG"),
    "007.png": encoded(drawn(7, mode="RGBA"), "PNG"),
    "008.png": encoded(drawn(8, mode="LA"), "PNG"),
    "009.webp": encoded(drawn(9), "WEBP"),
    "010.gif": encoded(drawn(10), "GIF"),
    "011.bmp": encoded(drawn(1), "BMP"),
    # Saved from a page that converts pictures on the way.
    "012.jpg": encoded(drawn(2), "PNG"),
    "013.jpg": encoded(drawn(3), "WEBP"),
    "014.png": encoded(drawn(4), "JPEG"),
    # Exported for print, from a scanner, and from a phone.
    "015.jpg": encoded(drawn(5, mode="CMYK"), "JPEG"),
    "016.png": encoded(deep(6), "PNG"),
    "017.jpg": turned(7),
    "018.jpg": page(8) + b"\0" * 5_000,
}

STRIPS: dict[str, bytes] = {
    "001.jpg": strip(1, 6_000),
    "002.jpg": strip(2, 32_768),
    "003.jpg": strip(3, 36_000),
    "004.jpg": strip(4, 65_000),
}

#: Three pages that are there, and what else is found between them.
HALF = page(9)[: len(page(9)) // 2]
DAMAGED: dict[str, bytes] = {
    "001.jpg": page(1),
    "002.jpg": b"",
    "003.jpg": page(3),
    "004.jpg": b"<!DOCTYPE html><title>404 Not Found</title>",
    "005.jpg": HALF,
    "006.jpg": page(6),
}

LONG = "とても長い題名の物語" * 7

SHELVES: list[Shelf] = [
    # ── found in a real library ──
    Shelf(
        "二つの正規形",
        books("ガラスの灯台 第1巻.zip", nfd("ガラスの灯台 第2巻.zip"), "ガラスの灯台 第3巻.zip"),
        [Work("ガラスの灯台", ["ガラスの灯台 第1巻.zip", nfd("ガラスの灯台 第2巻.zip"),
                              "ガラスの灯台 第3巻.zip"])],
    ),
    Shelf(
        "二つの正規形のフォルダ",
        books("パズルの庭/第1巻.zip", "パズルの庭/第2巻.zip", nfd("パズルの庭 第3巻.zip")),
        [Work("パズルの庭", ["パズルの庭/第1巻.zip", "パズルの庭/第2巻.zip",
                            nfd("パズルの庭 第3巻.zip")])],
    ),
    Shelf(
        "形式の名のフォルダ",
        {**{f"潮騒の町/epub/潮騒の町 {n}.epub": epub() for n in (1, 2, 10)},
         **{f"砂の鐘/ZIP/第{n}巻.zip": zipped(pages()) for n in (1, 2)}},
        [Work("潮騒の町", [f"潮騒の町/epub/潮騒の町 {n}.epub" for n in (1, 2, 10)]),
         Work("砂の鐘", ["砂の鐘/ZIP/第1巻.zip", "砂の鐘/ZIP/第2巻.zip"])],
    ),
    Shelf(
        "無関係な単品",
        books("夜明けの約束.zip", "月と自転車.zip", "7つの坂.zip", "Vivid.zip", "十二国の旅人.zip"),
        [Work(t, [f"{t}.zip"])
         for t in ("夜明けの約束", "月と自転車", "7つの坂", "Vivid", "十二国の旅人")],
    ),
    Shelf(
        "番号の後に作者",
        {f"霧の図書館（{n}） - 秋山.epub": epub() for n in ("１", "２", "１０")},
        [Work("霧の図書館", [f"霧の図書館（{n}） - 秋山.epub" for n in ("１", "２", "１０")],
              author="秋山")],
    ),
    Shelf(
        "別版と合本",
        books("月の庭/第1巻.zip", "月の庭/第2巻.zip", "月の庭/第2巻 高画質.zip",
              "月の庭/第3巻.zip", "月の庭/第1-2巻.zip"),
        [Work("月の庭", ["月の庭/第1巻.zip", "月の庭/第2巻 高画質.zip", "月の庭/第3巻.zip"],
              ["月の庭/第2巻.zip", "月の庭/第1-2巻.zip"])],
    ),
    Shelf(
        "空の書庫",
        {**books("鳥の手紙/第1巻.zip", "鳥の手紙/第3巻.zip"), "鳥の手紙/第2巻.zip": EMPTY,
         "鳥の手紙/第4巻.epub": EMPTY, "鳥の手紙/第5巻.rar": EMPTY},
        [Work("鳥の手紙", ["鳥の手紙/第1巻.zip", "鳥の手紙/第2巻.zip", "鳥の手紙/第3巻.zip",
                          "鳥の手紙/第4巻.epub", "鳥の手紙/第5巻.rar"])],
        {"鳥の手紙/第2巻.zip", "鳥の手紙/第4巻.epub", "鳥の手紙/第5巻.rar"},
    ),
    Shelf(
        "大半が空",
        {"冬の駅": {f"{n:03}.jpg": page(n) if n in (1, 7) else b"" for n in range(1, 11)}},
        [Work("冬の駅", ["冬の駅"])],
    ),
    Shelf("縦長", {"空の階段": STRIPS}, [Work("空の階段", ["空の階段"])]),
    # ── files as people have them ──
    Shelf(
        "いろいろな絵",
        {"見本帳": PICTURES, "見本帳の書庫.zip": zipped(PICTURES)},
        [Work("見本帳", ["見本帳"]), Work("見本帳の書庫", ["見本帳の書庫.zip"])],
    ),
    Shelf(
        "傷んだ絵",
        {"欠けた月": DAMAGED, "欠けた月の書庫.zip": zipped(DAMAGED)},
        [Work("欠けた月", ["欠けた月"]), Work("欠けた月の書庫", ["欠けた月の書庫.zip"])],
    ),
    Shelf(
        "傷んだ書庫",
        {"石の舟 第1巻.zip": zipped(pages()),
         "石の舟 第2巻.zip": zipped(pages(), upto=0.5),
         "石の舟 第3巻.zip": raw(b"<!DOCTYPE html><title>404 Not Found</title>"),
         "石の舟 第4巻.zip": zipped({"readme.txt": b"no pictures"}),
         "石の舟 第5巻.rar": raw(b"Rar!\x1a\x07\x01\x00" + b"\0" * 40),
         "石の舟 第6巻.zip": zipped(pages())},
        [Work("石の舟", [f"石の舟 第{n}巻.{'rar' if n == 5 else 'zip'}" for n in range(1, 7)])],
        {f"石の舟 第{n}巻.{'rar' if n == 5 else 'zip'}" for n in range(2, 6)},
    ),
    Shelf(
        "鍵のかかった書庫",
        {"秘密の箱.zip": zipped(pages(), locked=True)},
        [Work("秘密の箱", ["秘密の箱.zip"])],
    ),
    Shelf(
        "Windows の書庫",
        {"港の灯.zip": zipped({f"港の灯/第{c}話/{n}.jpg": page(p) for p, (c, n) in enumerate(
             [("１", "１"), ("１", "２"), ("２", "１"), ("１０", "１"), ("１０", "１０")], 1)},
             unmarked="cp932"),
         "風の塔.zip": zipped(pages(3, "風の塔\\{:03}.jpg")),
         # The second byte of ソ, 表 and 十 is a backslash.
         "能登の海.zip": zipped(pages(3, "能登の海ソ表十/予{}.jpg"), unmarked="cp932"),
         "星の市場 全2巻.zip": zipped({f"{v}/{n}.jpg": page(n) for v in ("第１巻", "第２巻")
                                  for n in (1, 2, 3)}, unmarked="cp932")},
        [*(Work(t, [f"{t}.zip"]) for t in ("港の灯", "風の塔", "能登の海")),
         Work("星の市場", ["星の市場 全2巻.zip/第１巻", "星の市場 全2巻.zip/第２巻"])],
    ),
    Shelf(
        "Mac の書庫",
        {"谷の店.zip": zipped(
            {**pages(3, "谷の店/{:03}.jpg"), "谷の店/.DS_Store": b"x", "谷の店/Thumbs.db": b"x",
             **{f"__MACOSX/谷の店/._{n:03}.jpg": b"\0\5\x16\7" for n in range(1, 4)}}),
         "丘の家": {**pages(), "._001.jpg": b"\0\5\x16\7", ".DS_Store": b"x", "Thumbs.db": b"x",
                  "desktop.ini": b"x", "info.txt": b"x"},
         nfd("ピアノの部屋.zip"): zipped({nfd(f"ピアノの部屋/ページ{n}.jpg"): page(n)
                                     for n in range(1, 4)}, unmarked="utf-8")},
        [Work("谷の店", ["谷の店.zip"]), Work("丘の家", ["丘の家"]),
         Work("ピアノの部屋", [nfd("ピアノの部屋.zip")])],
    ),
    Shelf(
        "NAS の置き土産",
        {"雲の地図": pages(),
         "@eaDir/雲の地図": {"SYNOPHOTO_THUMB_XL.jpg": page(1), "SYNOPHOTO_THUMB_M.jpg": page(1)},
         "雲の地図/@eaDir/001.jpg": {"SYNOPHOTO_THUMB_XL.jpg": page(1)},
         "#recycle/捨てた本": pages(),
         "$RECYCLE.BIN/捨てた本": pages(),
         "__MACOSX/雲の地図": {"._001.jpg": b"\0\5\x16\7"}},
        [Work("雲の地図", ["雲の地図"])],
    ),
    # ── names ──
    Shelf(
        "記号の入った名前",
        {n: zipped(pages(2, "p#{} 100%?&+.jpg")) for n in (
            "100% の空 & #海?.zip", "a+b;c=d.zip", "50%25 off.zip", "『海』と「山」.zip",
            "It's \"quoted\".zip", "絵文字🌊の夏.zip", "後ろに空白 .zip", "点...zip",
            "[角] (丸) {波}.zip", "半角ｶﾅﾉｷﾛｸ.zip", "back\\slash.zip")},
        [Work(t, [f"{n}.zip"]) for n, t in (
            ("100% の空 & #海?", "100% の空 & #海?"), ("a+b;c=d", "a+b;c=d"),
            ("50%25 off", "50%25 off"), ("『海』と「山」", "『海』と「山」"),
            ("It's \"quoted\"", "It's \"quoted\""), ("絵文字🌊の夏", "絵文字🌊の夏"),
            ("後ろに空白 ", "後ろに空白"), ("点..", "点.."),
            ("半角ｶﾅﾉｷﾛｸ", "半角ｶﾅﾉｷﾛｸ"), ("back\\slash", "back\\slash"))]
        + [Work("(丸) {波}", ["[角] (丸) {波}.zip"], author="角")],
    ),
    Shelf(
        "長い名前",
        books(f"{LONG} 第1巻.zip", f"{LONG} 第2巻.zip"),
        [Work(LONG, [f"{LONG} 第1巻.zip", f"{LONG} 第2巻.zip"])],
    ),
    Shelf(
        "大文字の拡張子",
        {"北の窓 第1巻.ZIP": zipped(pages()), "北の窓 第2巻.Cbz": zipped(pages()),
         "北の窓 第3巻.EPUB": epub(), "北の窓 第4巻.CBR": rar(pages())},
        [Work("北の窓", ["北の窓 第1巻.ZIP", "北の窓 第2巻.Cbz", "北の窓 第3巻.EPUB",
                        "北の窓 第4巻.CBR"])],
    ),
    # ── ways to file things ──
    Shelf(
        "形式の違う巻",
        {"森の時計/第1巻": pages(), "森の時計/第2巻.zip": zipped(pages()),
         "森の時計/第3巻.epub": epub(), "森の時計/第4巻.rar": rar(pages()),
         "森の時計/第10巻": pages()},
        [Work("森の時計", ["森の時計/第1巻", "森の時計/第2巻.zip", "森の時計/第3巻.epub",
                          "森の時計/第4巻.rar", "森の時計/第10巻"])],
    ),
    Shelf(
        "書庫の中のフォルダ",
        {"鏡の川.zip": zipped({f"第{c}話/{n:03}.jpg": page(c * 3 - 3 + n)
                             for c in (1, 2, 3) for n in (1, 2, 3)})},
        [Work("鏡の川", ["鏡の川.zip"])],
    ),
    Shelf(
        "欧文の書庫",
        {"Reise.zip": zipped(pages(3, "Köln Pokémon/{:03}.jpg"), unmarked="cp437")},
        [Work("Reise", ["Reise.zip"])],
    ),
    Shelf(
        "巻ごとのフォルダ",
        books(*(f"遠い汽笛/第{n}巻/遠い汽笛 第{n}巻.zip" for n in (1, 2, 10)),
              *(f"柱時計/0{n}/0{n}.zip" for n in (1, 2))),
        [Work("遠い汽笛", [f"遠い汽笛/第{n}巻/遠い汽笛 第{n}巻.zip" for n in (1, 2, 10)]),
         Work("柱時計", ["柱時計/01/01.zip", "柱時計/02/02.zip"])],
    ),
    Shelf(
        "巻と話",
        books("白い橋/v01/第1話.zip", "白い橋/v01/第2話.zip", "白い橋/v02/第3話.zip",
              "青い門 1巻 第1話.zip", "青い門 1巻 第2話.zip", "青い門 2巻 第3話.zip"),
        [Work("白い橋", ["白い橋/v01/第1話.zip", "白い橋/v01/第2話.zip", "白い橋/v02/第3話.zip"]),
         Work("青い門", ["青い門 1巻 第1話.zip", "青い門 1巻 第2話.zip", "青い門 2巻 第3話.zip"])],
    ),
    Shelf(
        "分けて出た話",
        books(*(f"硝子の町/第{n}話.zip" for n in ("9", "10-1", "10-2", "11")),
              *(f"羊の丘 {n}.zip" for n in ("9-1", "9-2", "10-1", "10-2", "11"))),
        [Work("硝子の町", [f"硝子の町/第{n}話.zip" for n in ("9", "10-1", "10-2", "11")]),
         Work("羊の丘", [f"羊の丘 {n}.zip" for n in ("9-1", "9-2", "10-1", "10-2", "11")])],
    ),
    Shelf(
        "最後の巻",
        books("夜の舟 第01巻.zip", "夜の舟 第02巻.zip", "夜の舟 第03巻 完結.zip"),
        [Work("夜の舟", ["夜の舟 第01巻.zip", "夜の舟 第02巻.zip", "夜の舟 第03巻 完結.zip"])],
    ),
    Shelf(
        "おまけのある巻",
        folders("雨の庭/第1巻/おまけ", "雨の庭/第1巻/第1話", "雨の庭/第1巻/第2話",
                "雨の庭/第2巻/後編", "雨の庭/第2巻/前編", "雨の庭/第2巻/中編"),
        [Work("雨の庭", ["雨の庭/第1巻", "雨の庭/第2巻"])],
    ),
    Shelf(
        "表紙だけ外にある",
        {"花の道": {"cover.jpg": page(1)}, **folders("花の道/第1巻", "花の道/第2巻")},
        [Work("花の道", ["花の道", "花の道/第1巻", "花の道/第2巻"])],
    ),
    Shelf(
        "作者の下",
        books("[冬木] 雪の橋 第01巻.zip", "[冬木] 雪の橋 第02巻.zip",
              "冬木/星の井戸/第1巻.zip", "冬木/星の井戸/第2巻.zip", "冬木/短い話.zip"),
        [Work("雪の橋", ["[冬木] 雪の橋 第01巻.zip", "[冬木] 雪の橋 第02巻.zip"], author="冬木"),
         Work("星の井戸", ["冬木/星の井戸/第1巻.zip", "冬木/星の井戸/第2巻.zip"]),
         Work("短い話", ["冬木/短い話.zip"])],
    ),
    Shelf(
        "空のフォルダ",
        {"何もない": {}, "絵のない/中": {"notes.txt": b"x"}, "光の種": pages()},
        [Work("光の種", ["光の種"])],
    ),
    Shelf(
        "巻の中の空のフォルダ",
        {**folders("潮の家/第1巻/第1話", "潮の家/第2巻/第2話", "麦の歌/scan"),
         "潮の家/第1巻/空": {}, "潮の家/第2巻/下書き/中": {"notes.txt": b"x"}, "麦の歌/空": {}},
        [Work("潮の家", ["潮の家/第1巻", "潮の家/第2巻"]),
         Work("麦の歌", ["麦の歌/scan"])],
    ),
    Shelf(
        "包むだけのフォルダ",
        {**folders("石の舟/本", "秋山/霧の駅/スキャン画像", "砂の城/data/第1巻", "砂の城/data/第2巻",
                   "冬木/orange", "窓の雪/第1巻/scan", "窓の雪/第2巻/scan"),
         **books("糸の橋/新しいフォルダー/糸の橋 第1巻.zip", "糸の橋/新しいフォルダー/糸の橋 第2巻.zip")},
        [Work("石の舟", ["石の舟/本"]), Work("霧の駅", ["秋山/霧の駅/スキャン画像"]),
         Work("砂の城", ["砂の城/data/第1巻", "砂の城/data/第2巻"]),
         # An author with one work looks just the same.
         Work("orange", ["冬木/orange"]),
         Work("窓の雪", ["窓の雪/第1巻", "窓の雪/第2巻"]),
         Work("糸の橋", ["糸の橋/新しいフォルダー/糸の橋 第1巻.zip",
                        "糸の橋/新しいフォルダー/糸の橋 第2巻.zip"])],
    ),
    Shelf(
        "数で始まる題名",
        books("1001夜の店 1巻.zip", "1001夜の店 2巻.zip", "48幕の秘密 1巻.zip", "48幕の秘密 2巻.zip",
              "第三章の女 上巻.zip", "第三章の女 下巻.zip", "[秋山] 2002夜物語.zip",
              "春野/8回目の夏 第1巻.zip", "春野/短い夢.zip"),
        [Work("1001夜の店", ["1001夜の店 1巻.zip", "1001夜の店 2巻.zip"]),
         Work("48幕の秘密", ["48幕の秘密 1巻.zip", "48幕の秘密 2巻.zip"]),
         Work("第三章の女", ["第三章の女 上巻.zip", "第三章の女 下巻.zip"]),
         Work("2002夜物語", ["[秋山] 2002夜物語.zip"], author="秋山"),
         Work("8回目の夏", ["春野/8回目の夏 第1巻.zip"]), Work("短い夢", ["春野/短い夢.zip"])],
    ),
    Shelf(
        "読めないもの",
        {"影の本/閉じた部屋": pages(), "影の本/第1巻": pages(), "影の本/第2巻": pages()},
        [Work("影の本", ["影の本/第1巻", "影の本/第2巻"])],
    ),
]

#: Not for the server's eyes: another user's folder, a NAS's own.
CLOSED = "読めないもの/影の本/閉じた部屋"


def build(root: Path) -> None:
    for s in SHELVES:
        for name, what in s.files.items():
            path = root / s.name / name
            if callable(what):
                path.parent.mkdir(parents=True, exist_ok=True)
                what(path)
                continue
            path.mkdir(parents=True, exist_ok=True)
            for inner, data in what.items():
                (path / inner).write_bytes(data)
    try:  # copied from a machine that wrote Shift JIS
        (root / "読めないもの" / os.fsdecode("海の本.zip".encode("cp932"))).write_bytes(b"PK")
    except OSError:
        pass  # macOS has no such names
    (root / CLOSED).chmod(0)


def remove(root: Path) -> None:
    if (root / CLOSED).exists():
        (root / CLOSED).chmod(0o755)
    shutil.rmtree(root)


if __name__ == "__main__":
    target = Path(sys.argv[1])
    if target.exists():
        remove(target)
    build(target)
