"""Small-shape validation for the deterministic iOS perf fixture generator."""
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent / "fixtures"))
import perf_tree  # noqa: E402


def test_perf_fixture_small_shape_deterministic(tmp_path):
    root = tmp_path / "library"
    manifest = perf_tree.build(root, series_count=2, volumes_per_series=2, pages_per_volume=2)
    assert manifest["fixture_id"] == perf_tree.FIXTURE_ID
    assert manifest["page_count"] == 8
    assert len(list(root.rglob("*.png"))) == 8
    assert not (root / ".perf-templates").exists()

    first = sorted(p.name for p in root.iterdir() if p.is_dir())
    assert first == ["性能シリーズ001", "性能シリーズ002"]
    assert (tmp_path / "library" / "perf-fixture-manifest.json").exists()

    # The same invocation is byte/manifest deterministic (timestamps are not embedded).
    root2 = tmp_path / "library2"
    manifest2 = perf_tree.build(root2, series_count=2, volumes_per_series=2, pages_per_volume=2)
    assert manifest == manifest2
    written = json.loads((root / "perf-fixture-manifest.json").read_text())
    assert written["fixture_sha256"] == manifest["fixture_sha256"]


def test_thumb_sprite_url_matches_ios_client_encoding():
    url = perf_tree.thumb_sprite_url("http://127.0.0.1:8080", 1, 4)
    assert url is not None
    assert "folder=%E6%80%A7%E8%83%BD%E3%82%B7%E3%83%AA%E3%83%BC%E3%82%BA001" in url
    assert "rows=2%2C2" in url
    assert "names=%E7%AC%AC01%E5%B7%BB%2Fp001.png" in url
    assert ",%E7%AC%AC02%E5%B7%BB%2Fp001.png" in url
    assert "v=2" in url and "w=400" in url


def test_prewarm_requests_sprite_urls(tmp_path):
    seen = []

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            seen.append(self.path)
            body = b"{}" if self.path.startswith("/api/v1/tree") else b"png"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        result = perf_tree.prewarm(
            f"http://127.0.0.1:{server.server_port}", 2, 4, workers=2, timeout=20)
    finally:
        server.shutdown()
        server.server_close()
    assert result["sprites"] == 2
    sprites = [path for path in seen if path.startswith("/api/v1/thumb-sprite")]
    assert len(sprites) == 2
    assert any("rows=2%2C2" in path and "names=%E7%AC%AC01%E5%B7%BB%2Fp001.png" in path
               for path in sprites)
