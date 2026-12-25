"""A reader finds and opens everything in a library nobody has tidied up.

`tests/fixtures/messy_library.py` is written to disk and read through a live
server, by the same routes as the iOS app. Run:

    uv run --with pytest --with playwright --with-requirements requirements-dev.txt \
        pytest tests/test_messy_library.py -q
"""

import io
import json
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

import pytest
from PIL import Image

_repo_root = Path(__file__).resolve().parent.parent
if str(_repo_root) not in sys.path:
    sys.path.insert(0, str(_repo_root))

from scripts import check_library  # noqa: E402
from tests.fixtures import messy_library  # noqa: E402
from tests.fixtures.messy_library import SHELVES, Shelf  # noqa: E402

BY_NAME = {s.name: s for s in SHELVES}


@pytest.fixture(scope="module")
def server(tmp_path_factory):
    from rs_spawn import spawn_backend

    library = tmp_path_factory.mktemp("messy")
    messy_library.build(library)
    proc, url = spawn_backend(
        library_dir=library, state_dir=tmp_path_factory.mktemp("messy-state")
    )
    try:
        yield check_library.Server(url)
    finally:
        proc.terminate()
        proc.wait(timeout=10)
        messy_library.remove(library)


@pytest.fixture(scope="module")
def works(server):
    return server.json("/api/v1/works")["works"]


def on(works: list[dict], shelf: Shelf) -> list[dict]:
    below = shelf.name + "/"
    return [w for w in works if any(b["path"].startswith(below) for b in w["books"])]


def pages(server, path: str) -> list[dict]:
    status, body = server.get("/api/v1/book", path=path, wait=25_000)
    assert status == 200, path
    book = json.loads(body)
    assert book["complete"], path
    return [{**p, "path": f"{part['path']}/{p['n']}"}
            for part, some in zip(book["parts"], split(book)) for p in some]


def split(book: dict) -> list[list[dict]]:
    left = iter(book["pages"])
    return [[next(left) for _ in range(p["pages"])] for p in book["parts"]]


def test_whatever_is_there_can_be_read(server):
    """The checks that hold for any library, over all of this one."""
    report = check_library.check(server.url)
    assert report.problems == []
    assert report.opened > 50


def test_the_checks_see_what_is_out_of_place():
    """They are run over real libraries, where nobody knows the answer."""
    late = check_library.out_of_order
    assert late(["第1巻", "第１０巻", "第2巻", "番外編", "第3巻"]) == ["第2巻"]
    assert late(["1-9.jpg", "1-10.jpg", "2-1.jpg", "p1.jpg"]) == []
    for title in ("潮風 第3巻", "潮風（３）", "潮風 03", "潮風 vol.3", "潮風_v03"):
        assert check_library.VOLUME.search(check_library.same(title)), title
    for title in ("区画13", "潮風2", "1984", "第七夜", "君と7つの約束", "100%"):
        assert not check_library.VOLUME.search(check_library.same(title)), title


@pytest.mark.parametrize("shelf", SHELVES, ids=lambda s: s.name)
def test_works_and_their_order(works, shelf):
    below = len(shelf.name) + 1
    found = {
        w["title"]: ([b["path"][below:] for b in w["books"] if "of" not in b],
                     sorted(b["path"][below:] for b in w["books"] if "of" in b),
                     w["author"])
        for w in on(works, shelf)
    }
    assert found == {w.title: (w.books, sorted(w.others), w.author) for w in shelf.works}
    assert len(on(works, shelf)) == len(shelf.works)


@pytest.mark.parametrize("shelf", [s for s in SHELVES if s.broken], ids=lambda s: s.name)
def test_what_cannot_be_opened_says_so(works, shelf):
    """It stays on the shelf, without pages, and nothing else does."""
    found = {b["path"] for w in on(works, shelf) for b in w["books"] if b["pages"] == 0}
    assert found == {f"{shelf.name}/{b}" for b in shelf.broken}


@pytest.mark.parametrize(("path", "parts"), [
    ("おまけのある巻/雨の庭/第1巻", ["第1話", "第2話", "おまけ"]),
    ("おまけのある巻/雨の庭/第2巻", ["前編", "中編", "後編"]),
    ("書庫の中のフォルダ/鏡の川.zip", ["第1話", "第2話", "第3話"]),
    ("Windows の書庫/港の灯.zip", ["港の灯/第１話", "港の灯/第２話", "港の灯/第１０話"]),
    ("欧文の書庫/Reise.zip", ["Köln Pokémon"]),
])
def test_a_book_is_made_of_the_folders_of_the_tree(server, works, path, parts):
    """In the order they are read, the cover from the first."""
    book = next(b for w in works for b in w["books"] if b["path"] == path)
    assert [p["path"] for p in book["parts"]] == [f"{path}/{p}" for p in parts]
    assert book["cover"].startswith(f"{path}/{parts[0]}/")
    assert server.file("thumb", book["cover"], w=480, v=book["v"])[0] == 200


def test_a_folder_in_a_zip_still_answers_to_its_old_name(server):
    """Names that are not marked as UTF-8 were all taken for IBM437."""
    shelf = "Windows の書庫/港の灯.zip"
    old = "港の灯/第１話".encode("cp932").decode("cp437")
    status, body = server.get("/api/v1/images", folder=f"{shelf}/{old}")
    assert (status, len(json.loads(body)["images"])) == (200, 2)
    now, before = (server.file("image", f"{shelf}/{folder}/{name}")
                   for folder, name in (("港の灯/第１話", "１.jpg"),
                                        (old, "１.jpg".encode("cp932").decode("cp437"))))
    assert now[0] == 200
    assert now == before


@pytest.mark.parametrize("path", [
    "形式の違う巻/森の時計/第2巻.zip",
    "形式の違う巻/森の時計/第3巻.epub",
    "形式の違う巻/森の時計/第4巻.rar",
    "形式の違う巻/森の時計/第10巻",
    "書庫の中のフォルダ/鏡の川.zip",
    "Windows の書庫/港の灯.zip",
    "Windows の書庫/風の塔.zip",
    "Windows の書庫/能登の海.zip",
    "Mac の書庫/谷の店.zip",
    messy_library.nfd("Mac の書庫/ピアノの部屋.zip").replace(
        messy_library.nfd("Mac の書庫"), "Mac の書庫"),
])
def test_pages_are_in_order_whoever_packed_them(server, path):
    found = []
    for p in pages(server, path):
        status, data = server.file("image", p["path"], v=p["v"])
        assert status == 200, p["path"]
        found.append(messy_library.shade(Image.open(io.BytesIO(data))))
    assert found == list(range(1, len(found) + 1))
    assert len(found) >= 3


@pytest.mark.parametrize("book", ["いろいろな絵/見本帳", "いろいろな絵/見本帳の書庫.zip"])
def test_every_kind_of_picture_is_measured(server, book):
    found = {p["n"]: (p.get("w"), p.get("h")) for p in pages(server, book)}
    assert found == dict.fromkeys(messy_library.PICTURES, messy_library.SIZE)


def test_long_strips_are_measured(server):
    # `縦長` holds this one folder and nothing else, so the tree lists its pages.
    found = {p["n"].removeprefix("空の階段/"): p.get("h")
             for p in pages(server, "縦長/空の階段")}
    assert found == {"001.jpg": 6_000, "002.jpg": 32_768, "003.jpg": 36_000, "004.jpg": 65_000}


@pytest.mark.parametrize("book", ["傷んだ絵/欠けた月", "傷んだ絵/欠けた月の書庫.zip"])
def test_a_damaged_page_does_not_take_the_others_with_it(server, book):
    found = {p["n"] for p in pages(server, book) if "w" in p}
    assert {"001.jpg", "003.jpg", "006.jpg"} <= found
    assert not {"002.jpg", "004.jpg"} & found


def test_reading_is_remembered_whatever_the_name(server, works):
    """A place that cannot be written down is lost on every other device."""
    parts = [p["path"] for w in works for b in w["books"] for p in b.get("parts", [b])]
    for part in parts:
        body = json.dumps({"page": 2, "total": 3, "ts": int(time.time() * 1000)}).encode()
        req = urllib.request.Request(
            server.url + "/api/v1/reading-positions?" + urllib.parse.urlencode({"folder": part}),
            data=body, method="PUT", headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=10) as r:
            assert r.status == 200, part
    kept = server.json("/api/v1/reading-positions")
    assert set(parts) <= {p["folder"] for p in kept["positions"]}
