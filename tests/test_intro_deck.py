"""Browser regression tests for the standalone bookq introduction deck.

The deck is documentation, but it is also a self-contained interactive artifact.
These tests serve docs/bookq-intro.html over local HTTP and verify the WebGL
layer is real (animated pixels), scene-reactive, and stable across the full
keyboard-driven pass.
"""

import http.server
import threading
from contextlib import contextmanager
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

# CI has no GPU: Chromium rasterizes the full-screen shader in software while
# every xdist worker drives its own browser, so the first frame can take
# seconds. Wait on renderer state with a generous deadline instead of racing
# a fixed budget (a 1200 ms budget timed out on every CI attempt).
GL_TIMEOUT_MS = 20_000


@contextmanager
def _intro_server():
    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=str(REPO_ROOT / "docs"), **kwargs)

        def log_message(self, _format, *args):  # noqa: A002 - stdlib name
            pass

    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{httpd.server_port}/bookq-intro.html"
    finally:
        httpd.shutdown()
        httpd.server_close()
        thread.join(timeout=2)


def _open_intro(browser, url, width=1440, height=900):
    context = browser.new_context(viewport={"width": width, "height": height})
    page = context.new_page()
    errors = []
    if hasattr(page, "on"):
        page.on("pageerror", lambda exc: errors.append(str(exc)))
        page.on(
            "console",
            lambda msg: errors.append(msg.text) if getattr(msg, "type", None) == "error" else None,
        )
    page.goto(url)
    return context, page, errors


def _wait_for_gl(page):
    """Block until the WebGL layer is up and has drawn at least one frame."""
    page.wait_for_selector("#glstage", timeout=GL_TIMEOUT_MS)
    page.wait_for_function(
        "() => !!(window.BQ && window.BQ.gl && window.BQ.gl.stats().frames > 0)",
        timeout=GL_TIMEOUT_MS,
        polling=100,
    )


def _stats(page):
    return page.evaluate("() => window.BQ && window.BQ.gl ? window.BQ.gl.stats() : null")


def _sample(page):
    """Sampled pixels plus the frame counter, read in one task so they match."""
    return page.evaluate(
        """() => window.BQ && window.BQ.gl
            ? { px: window.BQ.gl.sample().join(','), frames: window.BQ.gl.stats().frames }
            : { px: '', frames: 0 }""",
    )


def test_intro_deck_exposes_live_webgl_layer(browser):
    with _intro_server() as url:
        context, page, errors = _open_intro(browser, url)
        try:
            _wait_for_gl(page)
            stats = _stats(page)
            assert stats is not None, "window.BQ.gl must expose renderer state"
            assert stats["ready"] is True
            assert stats["particles"] >= 1800
            assert stats["scene"] == "shelf"
            assert stats["shape"] == "shelf"
        finally:
            context.close()
    assert errors == []


def test_intro_deck_webgl_pixels_move_and_scene_shape_changes(browser):
    with _intro_server() as url:
        context, page, errors = _open_intro(browser, url)
        try:
            _wait_for_gl(page)
            first = _sample(page)
            page.wait_for_timeout(450)
            # A slow software rasterizer may not finish a frame in 450 ms;
            # compare only once a newer frame than the first sample exists.
            page.wait_for_function(
                "(n) => window.BQ.gl.stats().frames > n",
                arg=first["frames"],
                timeout=GL_TIMEOUT_MS,
                polling=100,
            )
            later = _sample(page)
            assert first["px"], "WebGL sample must not be empty"
            assert first["px"] != later["px"], "shader/particle pixels should move without input"

            pair_stats = page.evaluate(
                """() => {
                    window.BQ.deck.show(6, 0, 'end');
                    return window.BQ.gl.stats();
                }""",
            )
            assert pair_stats["scene"] == "pair"
            assert pair_stats["shape"] == "pair"
        finally:
            context.close()
    assert errors == []


def test_intro_deck_webgl_survives_full_keyboard_pass(browser):
    with _intro_server() as url:
        context, page, errors = _open_intro(browser, url)
        try:
            _wait_for_gl(page)
            total = page.evaluate("() => window.BQ.deck.info().total")
            assert total == 25
            for _ in range(total - 1):
                page.keyboard.press("ArrowLeft")
                page.wait_for_timeout(35)
            page.wait_for_function(
                "() => window.BQ.gl.stats().scene === 'end'",
                timeout=GL_TIMEOUT_MS,
                polling=100,
            )
            stats = _stats(page)
            assert stats["scene"] == "end"
            assert stats["frames"] > 0
        finally:
            context.close()
    assert errors == []
