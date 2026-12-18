#!/usr/bin/env python3
"""Small TCP reverse forwarder used only for the synthetic perf fixture.

The dev container publishes the fixture server on host loopback, which a
physical iPhone cannot reach. This listens on the LAN interface and forwards
raw TCP to that loopback backend for the duration of a measurement run.
"""

import argparse
import socket
import socketserver
import threading
from urllib.parse import urlparse


def pipe(src: socket.socket, dst: socket.socket) -> None:
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


class Handler(socketserver.BaseRequestHandler):
    def handle(self) -> None:
        target_host, target_port = self.server.target  # type: ignore[attr-defined]
        try:
            upstream = socket.create_connection((target_host, target_port), timeout=5)
        except OSError:
            return
        downstream = self.request
        t1 = threading.Thread(target=pipe, args=(downstream, upstream), daemon=True)
        t2 = threading.Thread(target=pipe, args=(upstream, downstream), daemon=True)
        t1.start(); t2.start()
        t1.join(); t2.join()
        upstream.close()


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--listen-host", default="127.0.0.1",
                        help="Bind address. Default is loopback-only: the TEST_MODE server has no auth, so binding 0.0.0.0 would expose it to the LAN/tailnet for the whole measurement.")
    parser.add_argument("--listen-port", type=int, required=True)
    parser.add_argument("--target-url", required=True)
    args = parser.parse_args()
    parsed = urlparse(args.target_url)
    if parsed.scheme != "http" or not parsed.hostname:
        raise SystemExit("target-url must be a plain http URL")
    target = (parsed.hostname, parsed.port or 80)
    server = Server((args.listen_host, args.listen_port), Handler)
    server.target = target  # type: ignore[attr-defined]
    print(f"tcp forward :{args.listen_port} -> {target[0]}:{target[1]}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
