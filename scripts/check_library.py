#!/usr/bin/env python3
"""Check that a library can be read: every work, every book, every page.

    python3 scripts/check_library.py http://127.0.0.1:8080            # 50 books
    python3 scripts/check_library.py http://127.0.0.1:8080 --books all

What it checks holds for any library, whatever the files are called, so the
same checks run over the made-up library of `tests/test_messy_library.py` and
over a real one. It only reads. The server decodes every page of the books that
are opened, once, and keeps the result in its cache.

Names are never printed, only their shape (`漢あ（1） - 漢.epub`), so what it
prints can be shown to others. A signed-in server takes `BOOKQ_TOKEN`.

Two kinds of findings: *problems* are ours (a book that is nowhere on the shelf,
a picture that is fine but cannot be read), *damage* is in the files (an archive
without a single byte). Exits with 1 when there are problems.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import struct
import sys
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter
from dataclasses import dataclass, field

FORMATS = {"epub", "zip", "cbz", "rar", "cbr", "pdf", "jpg", "png", "webp"}


@dataclass
class Report:
    works: int = 0
    books: int = 0
    opened: int = 0
    pages: int = 0
    problems: list[tuple[str, str]] = field(default_factory=list)
    damage: list[tuple[str, str]] = field(default_factory=list)

    def problem(self, what: str, where: str) -> None:
        self.problems.append((what, where))

    def damaged(self, what: str, where: str) -> None:
        self.damage.append((what, where))


class Server:
    def __init__(self, url: str, token: str | None = None) -> None:
        self.url = url.rstrip("/")
        self.headers = {"Authorization": f"Bearer {token}"} if token else {}

    def get(self, route: str, /, **query: str | int) -> tuple[int, bytes]:
        url = self.url + route
        if query:
            url += "?" + urllib.parse.urlencode(query)
        for _ in range(60):
            try:
                with urllib.request.urlopen(
                    urllib.request.Request(url, headers=self.headers), timeout=120
                ) as r:
                    status, body = r.status, r.read()
            except urllib.error.HTTPError as e:
                status, body = e.code, e.read()
            # Not there yet: the index or the previews are being made.
            if status not in (202, 503):
                break
            time.sleep(0.5)
        return status, body

    def json(self, route: str, /, **query: str | int):
        status, body = self.get(route, **query)
        if status != 200:
            raise SystemExit(f"{route}: {status}")
        return json.loads(body)

    def file(self, kind: str, path: str, /, **query: str | int) -> tuple[int, bytes]:
        """`path` escaped the way the app does it, segment by segment."""
        parts = (urllib.parse.quote(p, safe="") for p in path.split("/"))
        return self.get(f"/{kind}/" + "/".join(parts), **query)


def shape(name: str) -> str:
    """`潮風のうた（１） - 春野.epub` → `漢あ漢あ（1） - 漢.epub`"""

    def one(c: str) -> str:
        if c.isdigit():
            return c
        kind = unicodedata.name(c, "")
        for start, sign in (("HIRAGANA", "あ"), ("KATAKANA", "ア"), ("CJK UNIFIED", "漢"),
                            ("HALFWIDTH KATAKANA", "ｱ"), ("HANGUL", "가")):
            if kind.startswith(start):
                return sign
        return "A" if c.isalpha() else c

    def segment(s: str) -> str:
        stem, dot, ext = s.rpartition(".")
        if not (dot and ext.lower() in FORMATS):
            stem, dot, ext = s, "", ""
        # What says which volume it is may stay: it is why this is printed.
        words = re.split(r"([第全巻話章回上中下前後編部集版])", unicodedata.normalize("NFC", stem))
        out = "".join(w if len(w) == 1 and i % 2 else "".join(map(one, w))
                      for i, w in enumerate(words))
        note = "" if unicodedata.is_normalized("NFC", stem) else "⟨NFD⟩"
        return re.sub(r"([あア漢ｱ가A])\1+", r"\1", out) + note + dot + ext

    return "/".join(map(segment, name.split("/")))


def same(name: str) -> str:
    """What two spellings of one title have in common."""
    return re.sub(r"\s+", "", unicodedata.normalize("NFKC", name)).casefold()


#: `第3巻`, `(3)`, `v03`, `03` at the end of a title are not part of it.
VOLUME = re.compile(r".(第\d+[巻話集]|\(\d+\)|(?<![a-z])v(ol)?\.?\d+|(?<!\d)0\d+)$")


#: The last folder of a path when it is one volume.
OF_ONE_VOLUME = re.compile(r"/[^/]*?(第?\d+[巻話集章]?|v(ol)?\.?\d+)$", re.IGNORECASE)


def out_of_order(names: list[str]) -> list[str]:
    """Names that differ from the one before in nothing but numbers, and count
    backwards."""
    out, before = [], ("", [])
    for name in names:
        parts = re.split(r"(\d+)", unicodedata.normalize("NFKC", name))
        now = ("\0".join(parts[::2]), [int(n) for n in parts[1::2]])
        if now[0] == before[0] and now[1] < before[1]:
            out.append(name)
        before = now
    return out


def picture(data: bytes) -> tuple[str, int, int] | None:
    """Format and size of what looks like an intact picture, from its header."""
    if data.startswith(b"\x89PNG\r\n\x1a\n") and len(data) > 24:
        return ("png", *struct.unpack(">II", data[16:24])) if b"IEND" in data[-16:] else None
    if data[:6] in (b"GIF87a", b"GIF89a") and len(data) > 10:
        return ("gif", *struct.unpack("<HH", data[6:10]))
    if data[:2] == b"BM" and len(data) > 26:
        w, h = struct.unpack("<ii", data[18:26])
        return "bmp", w, abs(h)
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return ("webp", 0, 0) if len(data) >= struct.unpack("<I", data[4:8])[0] + 8 else None
    if data[4:12] in (b"ftypavif", b"ftypavis"):
        return "avif", 0, 0
    if data[:3] == b"\xff\xd8\xff" and b"\xff\xd9" in data[-4096:]:
        at = 2
        while at + 9 < len(data) and data[at] == 0xFF:
            mark, size = data[at + 1], struct.unpack(">H", data[at + 2 : at + 4])[0]
            if 0xC0 <= mark <= 0xCF and mark not in (0xC4, 0xC8, 0xCC):
                h, w = struct.unpack(">HH", data[at + 5 : at + 9])
                return "jpeg", w, h
            at += 2 + size
    return None


def leaves(nodes: list, empty: set[str], parent: str = "") -> set[str]:
    """Every folder that lists pictures itself, those in archives included. (The
    name of a picture may have folders in it, too.) Adds to `empty` the archives in
    which there are none."""
    out: set[str] = set()
    for n in nodes:
        path = f"{parent}/{n['name']}".lstrip("/")
        if n["type"] == "folder":
            children = n.get("children", [])
            if not children and path.lower().rpartition(".")[2] in FORMATS:
                empty.add(path)
            out |= leaves(children, empty, path)
        else:
            out.add(parent)
    return out - {""}


def check_shelf(server: Server, report: Report) -> list[dict]:
    """The works as they stand on the shelf. Returns their books."""
    works = server.json("/api/v1/works")["works"]
    works += server.json("/api/v1/works", hidden="only")["works"]
    report.works = len(works)

    for what, ids in (
        ("two works have the same id", [w["id"] for w in works]),
        ("a book is listed twice", [b["path"] for w in works for b in w["books"]]),
    ):
        for path, n in Counter(ids).items():
            if n > 1:
                report.problem(what, shape(path))

    # `潮風/第1巻/潮風 第1巻.zip`: the folder of one volume is part of its name.
    titles = Counter((OF_ONE_VOLUME.sub("", w["folder"]), same(w["title"]),
                      same(w["author"] or "")) for w in works)
    for (folder, title, _), n in titles.items():
        if n > 1:
            report.problem("one title stands there as several works", shape(f"{folder}/{title}"))

    # `潮風 01 …`, `潮風 02 …`, `潮風 03 …`, each on its own.
    stems = Counter((w["folder"], m[1]) for w in works
                    if (m := re.match(r"(\D{2,}?)[第(\[#v_-]*\d", same(w["title"]))))
    for (folder, stem), n in stems.items():
        if n > 2:
            report.problem(f"{n} works differ only after a number", shape(f"{folder}/{stem}"))

    read: Counter[str] = Counter()
    for w in works:
        where = shape(w["id"])
        if not w["title"].strip():
            report.problem("a work has no title", where)
        if same(w["title"]) in FORMATS:
            report.problem("a work is called what its files are", where)
        if VOLUME.search(same(w["title"])) or VOLUME.fullmatch("-" + same(w["title"])):
            report.problem("a volume number is left in a title", where)
        if not w["books"]:
            report.problem("a work has no books", where)
        for label in out_of_order([b["label"] for b in w["books"] if "of" not in b]):
            report.problem("a volume comes after a later one", f"{where}: {shape(label)}")
        paths = {b["path"]: b for b in w["books"]}
        for b in w["books"]:
            of = b.get("of")
            if of is not None and (of not in paths or "of" in paths[of]):
                report.problem("another file of a volume that is not there", shape(b["path"]))
            if not b["label"].strip():
                report.problem("a book has no name", shape(b["path"]))
            read.update(p["path"] for p in b.get("parts", [b]))
        if w["books"] and all("of" in b for b in w["books"]):
            report.problem("a work has only other files of its volumes", where)

    for path, n in read.items():
        if n > 1:
            report.problem("the same pages are in two books", shape(path))
    # The place in a book is kept under the folder that lists its pages. Only an
    # archive with pages of its own among its folders may be one part as a whole.
    empty: set[str] = set()
    listed = leaves(server.json("/api/v1/tree")["nodes"], empty)
    for path in listed - set(read):
        whole = {path[: m.start()] for m in re.finditer("/", path)} & set(read)
        if not whole:
            report.problem("not on the shelf", shape(path))
        elif not whole & listed:
            report.problem("the shelf knows its pages by another path", shape(path))
    for path in empty - set(read):
        report.damaged("an archive without pictures, not on the shelf", shape(path))
    return [b for w in works for b in w["books"]]


def check_book(server: Server, report: Report, b: dict) -> dict | None:
    """Open one book the way the app does."""
    where = shape(b["path"])
    status, body = server.get("/api/v1/book", path=b["path"], wait=25_000)
    if b["pages"] == 0:
        if status == 200:
            report.problem("said to be empty, but it opens", where)
        report.damaged("a book without pages", where)
        return None
    if status != 200:
        report.problem(f"a book does not open: {status}", where)
        return None
    book = json.loads(body)
    while not book["complete"]:
        book = json.loads(server.get("/api/v1/book", path=b["path"], wait=25_000)[1])
    report.opened += 1
    report.pages += len(book["pages"])
    if len(book["pages"]) != b["pages"]:
        report.problem("the shelf counts other pages than the book has", where)
    if sum(p["pages"] for p in book["parts"]) != len(book["pages"]):
        report.problem("the parts do not add up to the book", where)
    parts = [{k: p[k] for k in ("path", "pages")} for p in book["parts"]]
    if parts != [{"path": p["path"], "pages": p["pages"]} for p in b.get("parts", [b])]:
        report.problem("the shelf has other parts than the book", where)

    status, body = server.get("/api/v1/book-previews", path=b["path"], wait=25_000)
    sizes: list[int] = []
    if status == 200:
        count = struct.unpack("<I", body[:4])[0]
        sizes = list(struct.unpack(f"<{count}I", body[4 : 4 + 4 * count]))
    if len(sizes) != len(book["pages"]) or 4 + 4 * len(sizes) + sum(sizes) != len(body):
        report.problem("the previews do not fit the pages", where)
        sizes = [1] * len(book["pages"])

    folders = [p["path"] for p in book["parts"] for _ in range(p["pages"])]
    paths = [f"{folder}/{page['n']}" for folder, page in zip(folders, book["pages"])]
    # An EPUB says itself in which order it is read.
    if ".epub" not in b["path"].lower():
        for path in out_of_order(paths):
            report.problem("a page comes after a later one", shape(path))

    for path, page, size in zip(paths, book["pages"], sizes):
        if "w" in page:
            if not size:
                report.problem("a page that can be read has no preview", shape(path))
            continue
        status, data = server.file("image", path)
        intact = picture(data) if status == 200 else None
        if intact:
            kind, w, h = intact
            report.problem(f"an intact {kind} of {w}x{h} cannot be read", shape(path))
        elif status >= 500 and status != 501:
            report.problem(f"a page answers {status}", shape(path))
        elif status != 200:
            report.damaged(f"a page that cannot be unpacked: {status}", shape(path))
        elif not data:
            report.damaged("a page without a single byte", shape(path))
        else:
            report.damaged("a page that is no picture", shape(path))

    status, data = server.file("thumb", b["cover"], w=480, v=b["v"]) if b["cover"] else (0, b"")
    if status != 200 and any("w" in p for p in book["pages"]):
        report.problem(f"a book that can be read has no cover: {status}", where)
    return book


def check(url: str, token: str | None = None, books: int | None = None) -> Report:
    server, report = Server(url, token), Report()
    shelf = check_shelf(server, report)
    report.books = len(shelf)
    step = max(1, len(shelf) // books) if books else 1
    for b in shelf[::step][:books]:
        check_book(server, report, b)
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("url")
    parser.add_argument("--books", default="50", help="how many to open, or `all`")
    args = parser.parse_args()
    report = check(args.url, os.environ.get("BOOKQ_TOKEN"),
                   None if args.books == "all" else int(args.books))
    print(f"{report.works} works, {report.books} books; "
          f"opened {report.opened} with {report.pages} pages")
    for title, found in (("problems", report.problems), ("damage", report.damage)):
        print(f"\n{title}: {len(found)}")
        for what, n in Counter(w for w, _ in found).most_common():
            print(f"  {n:5} {what}")
            for where in list(dict.fromkeys(p for w, p in found if w == what))[:10]:
                print(f"          {where}")
    return 1 if report.problems else 0


if __name__ == "__main__":
    sys.exit(main())
