#!/usr/bin/env python3
"""Simulator-only sanity runner for the PoC perf harness.

This validates artifact production, launch-argument propagation, cache-state
mechanics, exact input shape, and the strict summarizer. Simulator frame rates
are not adoption evidence and must never feed the renderer decision.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
TEST_TOKEN = "e30.eyJzdWIiOiJwZXJmQGV4YW1wbGUuY29tIiwibmFtZSI6IlBlcmYiLCJleHAiOjk5OTk5OTk5OTl9.sig"
SWIFT_BUNDLE = "dev.bookq.reader.perf"

def validate_unity_framebuffer_patch(xcode_out: Path) -> None:
    """Fail closed if the exported Unity player kept a readable Metal backbuffer.

    The throwaway PoC patches generated Unity bootstrap sources because Unity
    6000.3 does not expose metalFramebufferOnly as stable public API. A silent
    template drift must invalidate measurement rather than handicap exactly the
    renderer under evaluation.
    """
    expectations = {
        xcode_out / "Classes/UI/UnityView.mm": 1,
        xcode_out / "Classes/Unity/DisplayManager.mm": 2,
    }
    for path, minimum_write_only_sites in expectations.items():
        if not path.exists():
            raise RuntimeError(f"Unity export missing framebuffer source: {path}")
        text = path.read_text(encoding="utf-8", errors="replace")
        readable_assignment = re.search(r"\.metalFramebufferOnly\s*=\s*0\s*,", text)
        write_only_count = len(re.findall(r"\.metalFramebufferOnly\s*=\s*1\s*,", text))
        if "UnityMetalFramebufferOnly()" in text or readable_assignment:
            raise RuntimeError(f"Unity export retained readable Metal framebuffer path in {path}")
        if write_only_count < minimum_write_only_sites:
            raise RuntimeError(f"Unity export write-only framebuffer patch incomplete in {path}")

UNITY_BUNDLE = "dev.bookq.unitypoc"

ARMS = [
    ("swiftui", "stock", "swiftui-stock"),
    ("unity", "stock", "unity-parity"),
    ("swiftui", "optimized", "swiftui-optimized"),
    ("unity", "optimized", "unity-optimized"),
]


def log(message: str) -> None:
    print(message, flush=True)


def run(cmd: list[str], *, check: bool = True) -> subprocess.CompletedProcess:
    result = subprocess.run([str(c) for c in cmd], cwd=ROOT, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if check and result.returncode != 0:
        raise RuntimeError(f"command failed ({result.returncode}): {' '.join(map(str, cmd))}\n{result.stdout}")
    return result


def bundle_identifier(app_path: Path) -> str | None:
    with (app_path / "Info.plist").open("rb") as fh:
        value = plistlib.load(fh).get("CFBundleIdentifier")
    return str(value) if value is not None else None


def require_bundle_identifier(app_path: Path, expected: str) -> None:
    try:
        actual = bundle_identifier(app_path)
    except Exception as exc:
        raise RuntimeError(f"cannot read bundle identifier from {app_path}: {exc}") from exc
    if actual != expected:
        raise RuntimeError(
            f"bundle identifier mismatch for {app_path}: expected {expected}, got {actual}; "
            "refusing to uninstall or launch the wrong app container")


def artifact_files(out_dir: Path) -> set[Path]:
    return {p for p in out_dir.glob("*.json") if "__run" in p.name}


def load_summarizer():
    path = Path(__file__).with_name("summarize.py")
    spec = importlib.util.spec_from_file_location("bookq_perf_summarize", path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load summarizer: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def free_port() -> int:
    import socket
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = int(sock.getsockname()[1])
    sock.close()
    return port


class SmokeRunner:
    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.out_dir = args.out_dir
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self.collector_port = free_port()
        self.upload_token = secrets.token_urlsafe(24)
        self.upload_url = f"http://127.0.0.1:{self.collector_port}/upload/{self.upload_token}"
        self.collector: subprocess.Popen | None = None
        self.run_index = args.run_start

    def next_run(self) -> int:
        self.run_index += 1
        return self.run_index

    def start_collector(self) -> None:
        log_path = self.out_dir / "collector.log"
        fh = log_path.open("ab")
        self.collector = subprocess.Popen([
            sys.executable, str(Path(__file__).with_name("collector_server.py")),
            "--out", str(self.out_dir), "--host", "127.0.0.1", "--port", str(self.collector_port),
            "--token", self.upload_token,
        ], cwd=ROOT, stdout=fh, stderr=subprocess.STDOUT)
        time.sleep(0.4)
        if self.collector.poll() is not None:
            raise RuntimeError(f"collector failed to start; see {log_path}")
        log(f"collector: http://127.0.0.1:{self.collector_port}/upload/<run-token> out={self.out_dir}")

    def stop_collector(self) -> None:
        if self.collector and self.collector.poll() is None:
            self.collector.terminate()
        if self.collector:
            try:
                self.collector.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.collector.kill()

    def simctl(self, *args: str, check: bool = True) -> subprocess.CompletedProcess:
        return run(["xcrun", "simctl", *args], check=check)

    def terminate(self, bundle: str) -> None:
        self.simctl("terminate", self.args.udid, bundle, check=False)

    def install_fresh(self, client: str) -> None:
        bundle = SWIFT_BUNDLE if client == "swiftui" else UNITY_BUNDLE
        app = self.args.swift_app if client == "swiftui" else self.args.unity_app
        self.terminate(bundle)
        self.simctl("uninstall", self.args.udid, bundle, check=False)
        self.simctl("install", self.args.udid, str(app))

    def launch(self, client: str, pipeline: str, scenario: str, cache_state: str,
               run_index: int, duration: int) -> None:
        bundle = SWIFT_BUNDLE if client == "swiftui" else UNITY_BUNDLE
        args = [
            "-buildConfiguration", "Release",
            "-perfScenario", scenario,
            "-perfPipeline", pipeline,
            "-perfCacheState", cache_state,
            "-perfRun", str(run_index),
            "-perfDuration", str(duration),
            "-perfUploadURL", self.upload_url,
            "-perfReaderPath", self.reader_path_for(scenario),
            "-testToken", TEST_TOKEN,
            "-serverURL", self.args.server_url,
        ]
        if client == "swiftui":
            args.insert(0, "-perfHarness")
        result = self.simctl("launch", self.args.udid, bundle, *args, check=False)
        if result.returncode != 0:
            raise RuntimeError(f"simctl launch failed for {bundle}: {result.stdout}")

    @staticmethod
    def reader_path_for(scenario: str) -> str:
        return "format_work" if scenario == "reader-open" else "reader_stress/series/ch-01"

    def launch_and_wait(self, client: str, pipeline: str, artifact_arm: str,
                        scenario: str, cache_state: str, run_index: int, duration: int) -> Path:
        before = artifact_files(self.out_dir)
        self.launch(client, pipeline, scenario, cache_state, run_index, duration)
        expected_prefix = f"{artifact_arm}__{scenario}__run{run_index}__"
        deadline = time.monotonic() + duration + float(os.environ.get("ARTIFACT_GRACE_SEC", "60"))
        while time.monotonic() < deadline:
            matches = [p for p in artifact_files(self.out_dir) - before if p.name.startswith(expected_prefix)]
            if matches:
                path = sorted(matches)[-1]
                log(f"   artifact: {path.name}")
                return path
            time.sleep(0.4)
        raise RuntimeError(f"no artifact for {artifact_arm}/{scenario}/run{run_index}")

    def run_case(self, client: str, pipeline: str, artifact_arm: str,
                 scenario: str, cache_state: str, duration: int) -> None:
        run_index = self.next_run()
        label = f"{artifact_arm}/{scenario}/{cache_state}"
        log(f"== {label}/run{run_index}")
        expected_prefix = f"{artifact_arm}__{scenario}__run{run_index}__"
        if any(p.name.startswith(expected_prefix) for p in artifact_files(self.out_dir)):
            log("   existing artifact reused")
            return
        bundle = SWIFT_BUNDLE if client == "swiftui" else UNITY_BUNDLE
        self.install_fresh(client)
        if cache_state == "warm":
            self.launch_and_wait(client, pipeline, artifact_arm, scenario, cache_state, -run_index, duration)
            time.sleep(float(os.environ.get("SEED_WRITE_DRAIN_SEC", "0.5")))
            # simctl launch does not replace an already-running process the way
            # the physical runner's `--terminate-existing` does. Stop only the
            # seed process; uninstalling here would destroy the very disk cache
            # the warm measured run is meant to inherit.
            self.terminate(bundle)
        self.launch_and_wait(client, pipeline, artifact_arm, scenario, cache_state,
                             run_index, duration)
        self.terminate(bundle)
        # Back-to-back cases otherwise launch into the previous install's
        # indexing/flush noise on a shared host. This cooldown is collection
        # hygiene only; measured windows never span cases.
        time.sleep(float(os.environ.get("SMOKE_CASE_COOLDOWN_SEC", "5")))

    def cases(self) -> list[tuple[str, str, str, str, str, int]]:
        optimized = [x for x in ARMS if x[1] == "optimized"]
        cases: list[tuple[str, str, str, str, str, int]] = []
        # Cold open across all four arms exercises stock/parity launch, fixture
        # validation, tier behavior, and launch-argument propagation.
        for client, pipeline, artifact_arm in ARMS:
            cases.append((client, pipeline, artifact_arm, "reader-open", "cold", 10))
        # Tap/input-window exactness across cold, warm seeding, and hot priming.
        for cache_state, duration in (("cold", 15), ("warm", 15), ("hot", 24)):
            for client, pipeline, artifact_arm in optimized:
                cases.append((client, pipeline, artifact_arm, "reader-tap", cache_state, duration))
        # One swipe pass per renderer validates the 293/517ms schema without
        # turning the smoke into a second full matrix.
        for client, pipeline, artifact_arm in optimized:
            cases.append((client, pipeline, artifact_arm, "reader-swipe", "cold", 17))
        # Browse validates virtualized tile pairing, wall-clock scroll extent,
        # hot priming, and cache-state counters.
        for cache_state, duration in (("cold", 32), ("hot", 40)):
            for client, pipeline, artifact_arm in optimized:
                cases.append((client, pipeline, artifact_arm, "browse-scroll", cache_state, duration))
        # A single soak per renderer validates long-run completion and memory
        # instrumentation without pretending simulator memory is decision data.
        for client, pipeline, artifact_arm in optimized:
            cases.append((client, pipeline, artifact_arm, "memory-soak", "cold", 45))
        return cases

    def run_matrix(self) -> None:
        for case in self.cases():
            self.run_case(*case)

    def summarize(self) -> int:
        result = run([sys.executable, str(Path(__file__).with_name("summarize.py")), str(self.out_dir)], check=False)
        print(result.stdout)
        summarizer = load_summarizer()
        rows = []
        for path in sorted(artifact_files(self.out_dir)):
            try:
                rows.append(summarizer.summarize_run(path))
            except Exception as exc:
                print(f"summary parse failed for {path.name}: {exc}")
                return 2
        summarizer.validate_cross_artifact_consistency(rows)
        measured = [r for r in rows if not r.get("seed")]
        invalid = [r for r in measured if not r.get("valid")]
        print(f"smoke strict validity: {len(measured) - len(invalid)}/{len(measured)} measured artifacts valid")
        if invalid:
            for row in invalid:
                print(f"INVALID {row.get('file')}: {','.join(row.get('invalidReasons', []))}")
            return 2
        return 0


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--udid", default=os.environ.get("BOOKQ_PERF_SIM_UDID"),
                        required="BOOKQ_PERF_SIM_UDID" not in os.environ,
                        help="UDID of the dedicated perf measurement simulator. No committed default: simulator UDIDs are machine-local. Set BOOKQ_PERF_SIM_UDID or pass --udid.")
    parser.add_argument("--server-url", default=os.environ.get("BOOKQ_PERF_SERVER", "http://127.0.0.1:8095"))
    parser.add_argument("--swift-app", type=Path, required=True,
                        help="Path to a Release-iphonesimulator BookqPerf.app build product (machine-local, no committed default)")
    parser.add_argument("--unity-app", type=Path, required=True,
                        help="Path to a Release-iphonesimulator BookqPoc.app build product (machine-local, no committed default)")
    parser.add_argument("--unity-xcode-project", type=Path, required=True,
                        help="Path to the Unity export root (the directory containing the .xcodeproj and Classes/) used for Metal framebuffer validation (machine-local, no committed default)")
    parser.add_argument("--out-dir", type=Path, default=Path(time.strftime("/tmp/bookq-perf-smoke-artifacts-%Y%m%d-%H%M%S")))
    parser.add_argument("--run-start", type=int, default=300)
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    for app in (args.swift_app, args.unity_app):
        if not app.is_dir():
            raise SystemExit(f"missing app bundle: {app}")
    try:
        require_bundle_identifier(args.swift_app, SWIFT_BUNDLE)
        require_bundle_identifier(args.unity_app, UNITY_BUNDLE)
        xcode_out = Path(args.unity_xcode_project)
        if xcode_out.suffix == ".xcodeproj":
            xcode_out = xcode_out.parent
        validate_unity_framebuffer_patch(xcode_out)
    except RuntimeError as exc:
        raise SystemExit(str(exc)) from exc
    prepare = run([sys.executable, "poc/perf-harness/prepare_perf_server.py", args.server_url], check=False)
    if prepare.returncode != 0:
        raise SystemExit(f"perf fixture server is not ready:\n{prepare.stdout}")
    # The smoke target is a dedicated native-app measurement simulator, not
    # the PWA Safari flow. Boot it explicitly so artifact validation cannot
    # silently depend on whatever happened to be running beforehand.
    preboot = run(["xcrun", "simctl", "list", "devices", "-j"], check=False)
    was_booted = False
    try:
        for devices in json.loads(preboot.stdout or "{}").get("devices", {}).values():
            for device in devices:
                if device.get("udid") == args.udid:
                    was_booted = device.get("state") == "Booted"
    except (ValueError, AttributeError):
        pass
    run(["xcrun", "simctl", "boot", args.udid], check=False)
    boot = run(["xcrun", "simctl", "bootstatus", args.udid, "-b"], check=False)
    if boot.returncode != 0:
        raise SystemExit(f"simulator {args.udid} did not boot:\n{boot.stdout}")
    runner = SmokeRunner(args)
    try:
        runner.start_collector()
        runner.run_matrix()
        return runner.summarize()
    finally:
        runner.terminate(SWIFT_BUNDLE)
        runner.terminate(UNITY_BUNDLE)
        runner.stop_collector()
        if not was_booted:
            # Leave the host as we found it: a booted measurement simulator
            # keeps consuming host CPU and diagnostics after the run.
            run(["xcrun", "simctl", "shutdown", args.udid], check=False)


if __name__ == "__main__":
    raise SystemExit(main())
