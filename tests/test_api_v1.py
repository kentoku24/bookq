"""API v1 endpoint contract tests (api/openapi.v1.yaml shapes).

Covers the normalized envelopes ({kind, nodes, generation} for tree,
{folder, images} for images), per-folder reading-position LWW semantics,
and v0↔v1 store interplay (v0 sees the global newest; its single-slot
stale/tombstone contract is preserved).
"""

import json
import os
import time
import urllib.error
import zipfile
import urllib.request

import pytest


def _req(server: str, method: str, path: str, body=None, headers=None):
    data = None
    hdrs = dict(headers or {})
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
    req = urllib.request.Request(server + path, data=data, headers=hdrs, method=method)

    def _headers(resp):
        return {k.lower(): v for k, v in resp.headers.items()}

    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else None), _headers(resp)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"null"), _headers(e)
        except Exception:
            return e.code, None, _headers(e)


def _get(server, path, **kw):
    status, body, headers = _req(server, "GET", path, **kw)
    if status == 202:  # cold index build: retry once after Retry-After
        import time

        time.sleep(2.5)
        status, body, headers = _req(server, "GET", path, **kw)
    return status, body, headers


# ── meta ─────────────────────────────────────────────────────────────


def test_health(server):
    status, body, _ = _get(server, "/api/v1/health")
    assert status == 200
    assert body == {"status": "ok"}


def test_version(server):
    status, body, headers = _get(server, "/api/v1/version")
    assert status == 200
    assert set(body) == {"version", "sha", "build_date"}
    assert "no-store" in headers.get("cache-control", "")


# ── tree envelope ────────────────────────────────────────────────────


def test_tree_envelope(server):
    status, body, headers = _get(server, "/api/v1/tree")
    assert status == 200
    assert body["kind"] == "tree"
    assert isinstance(body["generation"], int) and body["generation"] >= 1
    names = [n["name"] for n in body["nodes"]]
    assert "long" in names and "series" in names
    assert headers.get("etag")
    assert "private" in headers.get("cache-control", "")


def test_tree_children_kind(server):
    status, body, _ = _get(server, "/api/v1/tree?depth=1")
    assert status == 200
    assert body["kind"] == "children"
    for node in body["nodes"]:
        assert node["type"] == "folder"
        assert node["children"] == []
        assert "metadata" not in node and "subtree_facets" not in node


def test_tree_since_304_and_stale_full(server):
    _, body, _ = _get(server, "/api/v1/tree")
    gen = body["generation"]
    status, _, _ = _get(server, f"/api/v1/tree?since={gen}")
    assert status == 304
    status, body2, _ = _get(server, f"/api/v1/tree?since={gen + 1000}")
    assert status == 200 and body2["kind"] == "tree"


def test_index_refresh_scoped_path(server, library_tree):
    _, before, _ = _get(server, "/api/v1/tree")
    target = library_tree / "series" / "vol1" / "zz-partial.png"
    target.write_bytes((library_tree / "series" / "vol1" / "p1.png").read_bytes())
    try:
        status, body, _ = _req(
            server,
            "POST",
            "/api/v1/index/refresh",
            body={"path": "series/vol1/zz-partial.png"},
        )
        assert status == 200
        assert body["status"] == "ok"
        assert body["partial"] is True
        assert body["changed"] is True
        assert body["generation"] > before["generation"]
    finally:
        target.unlink(missing_ok=True)
        _req(
            server,
            "POST",
            "/api/v1/index/refresh",
            body={"path": "series/vol1/zz-partial.png"},
        )



def _write_minimal_pdf(path, pages: int) -> None:
    objs = ["1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"]
    kids = " ".join(f"{3 + i} 0 R" for i in range(pages))
    objs.append(f"2 0 obj\n<< /Type /Pages /Kids [{kids}] /Count {pages} >>\nendobj\n")
    for i in range(pages):
        objs.append(
            f"{3 + i} 0 obj\n<< /Type /Page /Parent 2 0 R "
            f"/MediaBox [0 0 200 200] /Contents {3 + pages + i} 0 R >>\nendobj\n"
        )
    for i in range(pages):
        content = f"BT 10 90 Td (Page {i + 1}) Tj ET"
        objs.append(
            f"{3 + pages + i} 0 obj\n<< /Length {len(content)} >>\n"
            f"stream\n{content}\nendstream\nendobj\n"
        )
    path.write_bytes(
        b"%PDF-1.4\n" + "".join(objs).encode() + b"trailer\n<< /Root 1 0 R >>\n%%EOF"
    )

def test_index_refresh_archive_replacement_same_stat(server, library_tree):
    target = library_tree / "replace-test.cbz"
    st = 1700000000_000000000

    def write_zip(member):
        with zipfile.ZipFile(target, "w", compression=zipfile.ZIP_STORED) as zf:
            zf.writestr(member, b"x")
        os.utime(target, ns=(st, st))

    write_zip("a.png")
    try:
        status, body, _ = _req(
            server,
            "POST",
            "/api/v1/index/refresh",
            body={"path": target.name},
        )
        assert status == 200 and body["changed"] is True
        _, tree, _ = _get(server, "/api/v1/tree")
        node = next(n for n in tree["nodes"] if n["name"] == target.name)
        assert [c["name"] for c in node["children"]] == ["a.png"]

        # Same size and same mtime: stat-keyed caches alone cannot detect
        # this replacement. The explicit scoped refresh must invalidate and
        # reopen the archive listing once.
        write_zip("b.png")
        status, body, _ = _req(
            server,
            "POST",
            "/api/v1/index/refresh",
            body={"path": target.name},
        )
        assert status == 200 and body["changed"] is True
        _, tree, _ = _get(server, "/api/v1/tree")
        node = next(n for n in tree["nodes"] if n["name"] == target.name)
        assert [c["name"] for c in node["children"]] == ["b.png"]
    finally:
        target.unlink(missing_ok=True)
        _req(server, "POST", "/api/v1/index/refresh", body={"path": target.name})




def test_index_refresh_directory_and_full_invalidate_archive_same_stat(server, library_tree):
    folder = library_tree / "scopedir"
    folder.mkdir()
    target = folder / "replace-dir-test.cbz"
    st = 1700000000_000000000

    def write_zip(member):
        with zipfile.ZipFile(target, "w", compression=zipfile.ZIP_STORED) as zf:
            zf.writestr(member, "x")
        os.utime(target, ns=(st, st))

    def read_child():
        _, tree, _ = _get(server, "/api/v1/tree")
        folder_node = next(n for n in tree["nodes"] if n["name"] == "scopedir")
        node = next(n for n in folder_node["children"] if n["name"] == target.name)
        return [c["name"] for c in node["children"]]

    write_zip("a.png")
    try:
        status, body, _ = _req(server, "POST", "/api/v1/index/refresh", body={"path": "scopedir"})
        assert status == 200 and body["changed"] is True
        assert read_child() == ["a.png"]

        write_zip("b.png")
        status, body, _ = _req(server, "POST", "/api/v1/index/refresh", body={"path": "scopedir"})
        assert status == 200 and body["changed"] is True
        assert read_child() == ["b.png"]

        write_zip("c.png")
        status, body, _ = _req(server, "POST", "/api/v1/index/refresh", body={})
        assert status == 200 and body["changed"] is True
        assert read_child() == ["c.png"]
    finally:
        target.unlink(missing_ok=True)
        folder.rmdir()
        _req(server, "POST", "/api/v1/index/refresh", body={"path": "scopedir"})


def test_index_refresh_pdf_replacement_same_stat(server, library_tree):
    target = library_tree / "replace-test.pdf"
    st = 1700000000_000000000

    def write_pdf(pages):
        _write_minimal_pdf(target, pages)
        # Keep byte size as well as mtime fixed so every stat-keyed memo key
        # is identical across the replacement.
        target.write_bytes(target.read_bytes() + b" " * (4096 - len(target.read_bytes())))
        os.utime(target, ns=(st, st))

    write_pdf(1)
    try:
        status, body, _ = _req(server, "POST", "/api/v1/index/refresh", body={"path": target.name})
        assert status == 200 and body["changed"] is True
        _, tree, _ = _get(server, "/api/v1/tree")
        node = next(n for n in tree["nodes"] if n["name"] == target.name)
        assert len(node["children"]) == 1

        write_pdf(2)
        status, body, _ = _req(server, "POST", "/api/v1/index/refresh", body={"path": target.name})
        assert status == 200 and body["changed"] is True
        _, tree, _ = _get(server, "/api/v1/tree")
        node = next(n for n in tree["nodes"] if n["name"] == target.name)
        assert len(node["children"]) == 2
    finally:
        target.unlink(missing_ok=True)
        _req(server, "POST", "/api/v1/index/refresh", body={"path": target.name})



def test_index_refresh_flattened_metadata_facets_advance_generation(server, library_tree):
    meta = library_tree / "chain" / "only" / "metadata.toml"
    st = 1700000000_000000000

    def write_meta(tag):
        meta.write_text(
            "[source]\n"
            'name = "generic"\n'
            "\n"
            "[comic]\n"
            'title_jp = "facet test"\n'
            "\n"
            "[tags]\n"
            f'artist = ["{tag}"]\n'
        )
        os.utime(meta, ns=(st, st))

    def chain_node():
        _, tree, _ = _get(server, "/api/v1/tree")
        return tree, next(n for n in tree["nodes"] if n["name"] == "chain")

    write_meta("aaaaa")
    try:
        _, before, _ = _get(server, "/api/v1/tree")
        status, body, _ = _req(
            server,
            "POST",
            "/api/v1/index/refresh",
            body={"path": "chain/only/metadata.toml"},
        )
        assert status == 200 and body["generation"] > before["generation"]
        tree, node = chain_node()
        assert "aaaaa" in node["subtree_facets"]["artists"]
        first_generation = tree["generation"]

        # Same length and mtime: even though the flattened intermediate
        # metadata does not alter any Node field, its aggregated facet is part
        # of the serialized tree contract and must advance the generation.
        write_meta("bbbbb")
        status, body, _ = _req(
            server,
            "POST",
            "/api/v1/index/refresh",
            body={"path": "chain/only/metadata.toml"},
        )
        assert status == 200 and body["generation"] > first_generation
        _, node = chain_node()
        assert "bbbbb" in node["subtree_facets"]["artists"]
        assert "aaaaa" not in node["subtree_facets"]["artists"]
    finally:
        meta.unlink(missing_ok=True)
        _req(server, "POST", "/api/v1/index/refresh", body={"path": "chain/only/metadata.toml"})


def test_index_refresh_rejects_unknown_fields(server):
    status, _, _ = _req(
        server,
        "POST",
        "/api/v1/index/refresh",
        body={"path": "series", "unexpected": True},
    )
    assert status == 400



def test_index_refresh_enforces_raw_path_max_length(server):
    # maxLength applies to the submitted JSON string before the server trims
    # trailing separators. Overlong padding cannot bypass the contract.
    overlong_series = "series" + "/" * (4097 - len("series"))
    for raw in (overlong_series, "/" * 4097):
        status, _, _ = _req(
            server,
            "POST",
            "/api/v1/index/refresh",
            body={"path": raw},
        )
        assert status == 400

    boundary_series = "series" + "/" * (4096 - len("series"))
    status, body, _ = _req(
        server,
        "POST",
        "/api/v1/index/refresh",
        body={"path": boundary_series},
    )
    assert status == 200
    assert body["path"] == "series"


def test_index_refresh_rejects_traversal(server):
    status, _, _ = _req(
        server,
        "POST",
        "/api/v1/index/refresh",
        body={"path": "../outside"},
    )
    assert status == 400


def test_tree_etag_revalidate(server):
    _, _, headers = _get(server, "/api/v1/tree")
    etag = headers["etag"]
    status, _, _ = _get(server, "/api/v1/tree", headers={"If-None-Match": etag})
    assert status == 304


def test_tree_depth_validation(server):
    status, _, _ = _get(server, "/api/v1/tree?depth=0")
    assert status == 400
    status, _, _ = _get(server, "/api/v1/tree?path=nope&depth=1")
    assert status == 404
    status, _, _ = _get(server, "/api/v1/tree?path=../../etc&depth=1")
    assert status == 403


# ── images / search / facets ─────────────────────────────────────────


def test_images_envelope(server):
    status, body, _ = _get(server, "/api/v1/images?folder=long")
    assert status == 200
    assert body["folder"] == "long"
    assert len(body["images"]) == 30
    assert body["images"][0] == "p001.png" and body["images"][-1] == "p030.png"


def test_images_sizes_from_headers(server):
    """Plain folders carry header-only page sizes aligned with ``images``.

    A cold folder may answer before every header is read (the listing waits
    only a short budget and the measure finishes in the background), so
    re-list until every page has its size.
    """
    deadline = time.monotonic() + 5
    while True:
        status, body, _ = _get(server, "/api/v1/images?folder=long")
        assert status == 200
        sizes = body.get("sizes")
        if sizes and None not in sizes:
            break
        assert time.monotonic() < deadline, f"sizes never complete: {body}"
        time.sleep(0.05)
    assert len(sizes) == len(body["images"]) == 30
    assert sizes == [{"w": 40, "h": 60}] * 30


def test_images_404(server):
    status, _, _ = _get(server, "/api/v1/images?folder=nope")
    assert status == 404


def test_search_envelope(server):
    status, body, _ = _get(server, "/api/v1/search")
    assert status == 200
    assert set(body) == {"query", "total", "results"}
    assert isinstance(body["results"], list)


def test_facets_envelope(server):
    status, body, _ = _get(server, "/api/v1/facets")
    assert status == 200
    assert set(body) == {"artists", "tags"}


# ── reading positions (per-folder LWW) ───────────────────────────────


def _v1_positions(server, folder=None):
    q = f"?folder={folder}" if folder is not None else ""
    _, body, _ = _req(server, "GET", "/api/v1/reading-positions" + q)
    return (body or {}).get("positions")


def test_positions_per_folder_lww(server):
    _, body, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=long",
                      {"page": 4, "total": 30, "ts": 100})
    assert body["status"] == "ok"
    _, body, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=series/vol1",
                      {"page": 0, "total": 2, "ts": 90})
    assert body["status"] == "ok"
    # Older ts for the same folder → stale; other folder untouched.
    _, body, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=long",
                      {"page": 9, "total": 30, "ts": 70})
    assert body["status"] == "stale"
    positions = _v1_positions(server)
    by_folder = {p["folder"]: p for p in positions}
    assert by_folder["long"]["page"] == 4 and by_folder["long"]["ts"] == 100
    assert by_folder["series/vol1"]["ts"] == 90


def test_positions_newest_first_order(server):
    _req(server, "PUT", "/api/v1/reading-positions?folder=a", {"page": 0, "total": 1, "ts": 10})
    _req(server, "PUT", "/api/v1/reading-positions?folder=b", {"page": 0, "total": 1, "ts": 30})
    _req(server, "PUT", "/api/v1/reading-positions?folder=c", {"page": 0, "total": 1, "ts": 20})
    positions = _v1_positions(server)
    assert [p["folder"] for p in positions] == ["b", "c", "a"]


def test_positions_folder_scoped_get(server):
    _req(server, "PUT", "/api/v1/reading-positions?folder=long", {"page": 1, "total": 30, "ts": 100})
    _req(server, "PUT", "/api/v1/reading-positions?folder=long/x", {"page": 0, "total": 1, "ts": 50})
    positions = _v1_positions(server, folder="long")
    assert [p["folder"] for p in positions] == ["long"]


def test_positions_folder_delete_tombstone(server):
    _req(server, "PUT", "/api/v1/reading-positions?folder=long", {"page": 1, "total": 30, "ts": 100})
    status, _, _ = _req(server, "DELETE", "/api/v1/reading-positions?folder=long")
    assert status == 200
    assert _v1_positions(server, folder="long") == []
    # Resurrect at the wiped ts → stale; strictly newer → ok.
    _, body, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=long",
                      {"page": 2, "total": 30, "ts": 100})
    assert body["status"] == "stale"
    _, body, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=long",
                      {"page": 2, "total": 30, "ts": 101})
    assert body["status"] == "ok"


def test_positions_delete_all_tombstone(server):
    _req(server, "PUT", "/api/v1/reading-positions?folder=long", {"page": 1, "total": 30, "ts": 200})
    status, _, _ = _req(server, "DELETE", "/api/v1/reading-positions")
    assert status == 200
    assert _v1_positions(server) == []
    _, body, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=other",
                      {"page": 0, "total": 9, "ts": 200})
    assert body["status"] == "stale"
    _, body, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=other",
                      {"page": 0, "total": 9, "ts": 201})
    assert body["status"] == "ok"


def test_positions_put_validation(server):
    status, _, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=long",
                        {"page": 0, "total": 5})
    assert status == 400  # ts required
    status, _, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=long",
                        {"page": 0, "total": 5, "ts": 1.5})
    assert status == 400  # ts must be int
    status, _, _ = _req(server, "PUT", "/api/v1/reading-positions?folder=/abs",
                        {"page": 0, "total": 5, "ts": 1})
    assert status == 400  # leading slash rejected
    # ints beyond SQLite i64 must 400 (Rust as_int parity), not 503
    for field, bad in (("page", 1 << 63), ("total", 1 << 63), ("ts", 1 << 63)):
        body = {"page": 0, "total": 5, "ts": 1, field: bad}
        status, _, _ = _req(server, "PUT",
                            "/api/v1/reading-positions?folder=long", body)
        assert status == 400, field


# ── folder-visibility ────────────────────────────────────────────────


def test_folder_visibility_v1_shape(server):
    status, body, _ = _get(server, "/api/v1/folder-visibility")
    assert status == 200
    assert set(body) == {"owner", "revision", "hiddenRoots"}
    assert isinstance(body["hiddenRoots"], list)


def test_folder_visibility_v1_put_roundtrip(server):
    _, snap, _ = _get(server, "/api/v1/folder-visibility")
    owner = snap["owner"]
    status, body, _ = _req(
        server, "PUT", "/api/v1/folder-visibility",
        {"root": "long", "hidden": True},
        headers={"x-bookq-visibility-owner": owner},
    )
    assert status == 200
    assert "long" in body["hiddenRoots"]
    # unhide to leave the shared state clean
    status, body, _ = _req(
        server, "PUT", "/api/v1/folder-visibility",
        {"root": "long", "hidden": False},
        headers={"x-bookq-visibility-owner": owner},
    )
    assert status == 200
    assert "long" not in body["hiddenRoots"]


# ── pair-report (test-only #142 bridge) ──────────────────────────────


def test_pair_report_post_get_roundtrip(server):
    payload = {"id": "pytest-bridge", "pc": {"phase": "reading"}, "pv": {"left": "1"}}
    status, body, _ = _req(server, "POST", "/api/v1/pair-report", payload)
    assert status == 200
    assert body == {"ok": True}

    status, body, _ = _get(server, "/api/v1/pair-report?id=pytest-bridge")
    assert status == 200
    state = body["state"]
    assert state["pc"] == {"phase": "reading"}
    assert state["pv"] == {"left": "1"}
    assert "id" not in state            # id is the key, not part of the state
    assert state["received_at"] > 0     # stamped by the endpoint


def test_pair_report_unknown_id_returns_null_state(server):
    status, body, _ = _get(server, "/api/v1/pair-report?id=never-posted")
    assert status == 200
    assert body == {"state": None}


def test_pair_report_post_requires_id(server):
    status, _, _ = _req(server, "POST", "/api/v1/pair-report", {"pc": {}})
    assert status == 400
