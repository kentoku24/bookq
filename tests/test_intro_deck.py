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


def _stats(page):
    return page.evaluate("() => window.BQ && window.BQ.gl ? window.BQ.gl.stats() : null")


def _sample(page):
    return page.evaluate("() => window.BQ && window.BQ.gl ? window.BQ.gl.sample().join(',') : ''")


def test_intro_deck_exposes_live_webgl_layer(browser):
    with _intro_server() as url:
        context, page, errors = _open_intro(browser, url)
        try:
            page.wait_for_selector("#glstage", timeout=1200)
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
            page.wait_for_selector("#glstage", timeout=1200)
            first = _sample(page)
            page.wait_for_timeout(450)
            later = _sample(page)
            assert first, "WebGL sample must not be empty"
            assert first != later, "shader/particle pixels should move without input"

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
            page.wait_for_selector("#glstage", timeout=1200)
            total = page.evaluate("() => window.BQ.deck.info().total")
            assert total == 25
            for _ in range(total - 1):
                page.keyboard.press("ArrowLeft")
                page.wait_for_timeout(35)
            page.wait_for_timeout(450)
            stats = _stats(page)
            assert stats["scene"] == "end"
            assert stats["frames"] > 0
        finally:
            context.close()
    assert errors == []
