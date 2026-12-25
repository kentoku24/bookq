#!/usr/bin/env python3
"""Receive PoC perf JSON uploads from physical devices and store sanitized artifacts.

Stdlib-only so it can run beside dev.sh without creating another service:
  uv run python poc/perf-harness/collector_server.py --out output/unity-poc-runs/run-001 --port 8765 --token <run-token>
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hmac
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import re
import threading
from typing import Any

REDACT_KEYS = {"url", "urls", "path", "folder", "coverUrl", "coverUrls", "baseUrl", "serverUrl", "uploadUrl", "uploadURL", "perfUploadURL"}
SAFE_NAME = re.compile(r"[^A-Za-z0-9_.-]+")
# Large enough for the worst current frame/event artifact (~1 MiB) with headroom,
# small enough that a LAN peer cannot turn the throwaway collector into a memory sink.
MAX_UPLOAD_BYTES = 8 * 1024 * 1024
UPLOAD_TIMEOUT_SEC = 10


def sanitize(value: Any) -> Any:
    """Remove accidental wire/path leakage while preserving event names.

    The synthetic fixture is safe to publish, but raw payloads must not become
    a side channel if somebody points the harness at the wrong server. Event
    `name` is an enum-like measurement label and is intentionally retained.
    """
    if isinstance(value, dict):
        out = {}
        for key, child in value.items():
            if key in REDACT_KEYS:
                out[key] = "<redacted>"
            else:
                out[key] = sanitize(child)
        return out
    if isinstance(value, list):
        return [sanitize(v) for v in value]
    return value


def safe_component(value: Any, default: str = "unknown") -> str:
    text = str(value or default)
    text = SAFE_NAME.sub("-", text).strip(".")
    return text[:80] or default


class CollectorState:
    def __init__(self, out: Path, token: str):
        self.out = out
        self.token = token
        self.out.mkdir(parents=True, exist_ok=True)
        self.lock = threading.Lock()
        self.received: list[Path] = []

    def store(self, payload: dict[str, Any]) -> Path:
        clean = sanitize(payload)
        arm = safe_component(clean.get("arm"))
        scenario = safe_component(clean.get("scenario"))
        run = safe_component(clean.get("run"), "0")
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
        path = self.out / f"{arm}__{scenario}__run{run}__{stamp}.json"
        data = json.dumps(clean, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        if self.token:
            data = data.replace(self.token, "<run-token>")
        with self.lock:
            path.write_text(data, encoding="utf-8")
            self.received.append(path)
        return path


def make_handler(state: CollectorState):
    class Handler(BaseHTTPRequestHandler):
        server_version = "bookq-perf-collector/1"

        def log_message(self, fmt: str, *args: Any) -> None:
            text = fmt % args
            if state.token:
                text = text.replace(state.token, "<run-token>")
            print("[collector] " + text, flush=True)

        def setup(self) -> None:  # noqa: N802 - stdlib hook
            super().setup()
            self.connection.settimeout(UPLOAD_TIMEOUT_SEC)

        def do_POST(self) -> None:  # noqa: N802 - stdlib hook
            # The collector must be LAN-reachable for a physical phone, so the
            # upload path itself carries a per-run unguessable token. Without
            # it, any peer on the network could fabricate an artifact whose
            # filename the matrix would accept as the device result.
            expected_path = f"/upload/{state.token}"
            if not hmac.compare_digest(self.path.split("?", 1)[0], expected_path):
                self.send_error(404)
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                self.send_error(400)
                return
            if length <= 0:
                self.send_error(411)
                self.close_connection = True
                return
            if length > MAX_UPLOAD_BYTES:
                self.send_response(413)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps({"ok": False, "error": "upload too large"}).encode())
                self.close_connection = True
                return
            try:
                body = self.rfile.read(length)
                payload = json.loads(body.decode("utf-8"))
                if not isinstance(payload, dict) or "client" not in payload or "frames" not in payload:
                    raise ValueError("not a perf payload")
                path = state.store(payload)
            except Exception as exc:
                self.send_response(400)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps({"ok": False, "error": str(exc)}).encode())
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"ok": True, "file": path.name}).encode())

        def do_GET(self) -> None:  # noqa: N802 - stdlib hook
            if self.path.split("?", 1)[0] == "/health":
                body = json.dumps({"ok": True, "received": len(state.received)}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(body)
            else:
                self.send_error(404)

    return Handler


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", required=True, type=Path)
    # Loopback default: uploads carry a per-run unguessable token but the
    # fixture server behind the measured traffic has no auth. Binding LAN by
    # default would expose the measurement apparatus to the network.
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--token", required=True)
    args = parser.parse_args()
    state = CollectorState(args.out, args.token)
    # Runs upload one artifact at a time. A plain sequential server plus the
    # socket timeout avoids unbounded thread/memory growth from LAN peers while
    # keeping the throwaway harness dependency-free.
    server = HTTPServer((args.host, args.port), make_handler(state))
    print(f"collector listening on http://{args.host}:{args.port}/upload out={args.out}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
