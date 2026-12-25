#!/usr/bin/env python3
"""Run the four-arm physical-device perf matrix with cross-renderer interleaving.

This is the authoritative device runner. The older per-client shell runners are
useful for debugging one side, but running them one after another assigns thermal
and server drift wholesale to a renderer. This runner rotates all four arms inside
every run/scenario cell group.

Usage:
  python3 poc/perf-harness/run_matrix_device.py <mac-http-backend-url> <udid> <out-dir> [runs] [cold|warm|hot]

It is intentionally synthetic-fixture-only. Do not point it at a real non-TEST_MODE
bookq deployment.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shlex
import socket
import subprocess
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
TEST_TOKEN = "e30.eyJzdWIiOiJwZXJmQGV4YW1wbGUuY29tIiwibmFtZSI6IlBlcmYiLCJleHAiOjk5OTk5OTk5OTl9.sig"
SWIFT_BUNDLE = "dev.bookq.reader.perf"
UNITY_BUNDLE = "dev.bookq.unitypoc"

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


def validate_seed_artifact(path: Path) -> None:
    """Fail closed when a warm/hot seed did not actually populate any cache.

    The measured artifact cannot tell whether its seed populated anything:
    strict validation inspects the measured artifact alone, so a seed whose
    boot failed would silently reclassify the cell as cold-in-warm-clothing.
    Cache-population proof is universal across scenarios: the seed opened
    content and bound images, and its boot did not fail.
    """
    try:
        payload = json.loads(path.read_text())
    except Exception as exc:
        raise RuntimeError(f"seed artifact unreadable: {path.name}: {exc}") from exc
    names = [str(e.get("name", "")) for e in payload.get("events", [])]
    if any("boot-failed" in n for n in names):
        detail = next((n for n in names if n.startswith("boot-error:")), "no detail captured")
        raise RuntimeError(
            f"seed boot failed in {path.name} ({detail}); the measured cell would be "
            "cold despite the warm/hot label — fix the cause rather than measuring through it")
    # Cache-population proof is universal across scenarios — browse seeds bind
    # cover images, reader seeds bind pages — whereas "opened"-style events are
    # reader-only and would falsely reject healthy browse seeds.
    bound = sum(1 for n in names if "image-bound" in n)
    if bound < 1:
        raise RuntimeError(
            f"seed artifact {path.name} shows no cache population "
            f"(image-bounds={bound}); warm/hot measurement would be meaningless")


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


def require_env(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        raise RuntimeError(f"required environment variable {name} is not set")
    return value


def unity_editor_bin() -> str:
    """Resolve the Unity editor binary without machine-specific hardcoding.

    UNITY_EDITOR_BIN is the supported override (required for non-standard
    installs such as external drives). Otherwise scan the standard Hub
    install locations; /Volumes is globbed because Hub allows custom install
    directories and the only wrong answer here is a silent miss.
    """
    override = os.environ.get("UNITY_EDITOR_BIN")
    if override:
        if Path(override).exists():
            return override
        raise RuntimeError(f"UNITY_EDITOR_BIN does not exist: {override}")
    candidates: list[Path] = []
    for base in [Path("/Applications/Unity/Hub/Editor")] + sorted(Path("/Volumes").glob("*/Unity/Hub/Editor")):
        if base.is_dir():
            candidates.extend(sorted(base.glob("*/Unity.app/Contents/MacOS/Unity")))
    if not candidates:
        raise RuntimeError(
            "Unity editor not found; set UNITY_EDITOR_BIN to the editor binary "
            "(e.g. <hub>/Editor/<version>/Unity.app/Contents/MacOS/Unity)")
    # Newest version last in sorted order; prefer it for reproducibility.
    return str(candidates[-1])


def artifact_arm_for(client: str, pipeline: str) -> str:
    if client == "unity" and pipeline == "stock":
        return "unity-parity"
    return f"{client}-{pipeline}"


ARMS = [
    ("swiftui", "stock"),
    ("unity", "stock"),
    ("swiftui", "optimized"),
    ("unity", "optimized"),
]


def log(message: str) -> None:
    print(message, flush=True)


def redacted_command(cmd: list[str], redactions: list[str] | tuple[str, ...] = ()) -> list[str]:
    out = []
    for part in [str(c) for c in cmd]:
        for secret in redactions:
            if secret:
                part = part.replace(secret, "<run-token>")
        out.append(part)
    return out


def run_cmd(cmd: list[str], *, env: dict[str, str] | None = None,
            log_file: Path | None = None, check: bool = True,
            redactions: list[str] | tuple[str, ...] = ()) -> subprocess.CompletedProcess:
    cmd = [str(c) for c in cmd]
    display_cmd = redacted_command(cmd, redactions)
    log("+ " + shlex.join(display_cmd))
    if redactions:
        result = subprocess.run(cmd, cwd=ROOT, env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        output = result.stdout or ""
        for secret in redactions:
            if secret:
                output = output.replace(secret, "<run-token>")
        if log_file:
            log_file.parent.mkdir(parents=True, exist_ok=True)
            with log_file.open("a", encoding="utf-8") as fh:
                fh.write(output)
        elif output:
            print(output, end="", flush=True)
    elif log_file:
        log_file.parent.mkdir(parents=True, exist_ok=True)
        with log_file.open("ab") as fh:
            result = subprocess.run(cmd, cwd=ROOT, env=env, stdout=fh, stderr=subprocess.STDOUT)
    else:
        result = subprocess.run(cmd, cwd=ROOT, env=env)
    if check and result.returncode != 0:
        detail = f" (see {log_file})" if log_file else ""
        # Failure classification must not require parsing a log file: the
        # locked-device retry keying off this exception only works when the
        # output tail travels inside it. Output here is already redacted in
        # the secrets path; commands without redactions do not capture output
        # at all, so nothing sensitive can leak through this tail.
        output_tail = ""
        if redactions and result.stdout:
            tail = result.stdout.strip().replace("\n", " ")[-400:]
            if tail:
                output_tail = f" — output tail: {tail}"
        raise RuntimeError(f"command failed with exit {result.returncode}: {shlex.join(display_cmd)}{detail}{output_tail}")
    return result


def socket_in_use(port: int) -> bool:
    probe = socket.socket()
    probe.settimeout(0.3)
    try:
        return probe.connect_ex(("127.0.0.1", port)) == 0
    finally:
        probe.close()


def kill_stale_harness_endpoints(port: int) -> int:
    """Kill orphaned perf-harness collector/forwarder processes bound to port.

    Matching is by exact harness script path in the command line, so an
    unrelated process occupying the port is never touched. Returns the number
    of processes killed. Needed because an aborted matrix leaves its endpoint
    children orphaned (ppid 1) and bound to the LAN interface — which the
    loopback-only socket_in_use probe cannot even see.
    """
    try:
        out = subprocess.check_output(
            ["lsof", "-nP", f"-iTCP:{port}", "-sTCP:LISTEN", "-Fp"], text=True,
            stderr=subprocess.DEVNULL)
    except subprocess.CalledProcessError:
        return 0
    killed = 0
    for line in out.splitlines():
        if not line.startswith("p"):
            continue
        try:
            pid = int(line[1:])
        except ValueError:
            continue
        try:
            cmdline = subprocess.check_output(
                ["ps", "-p", str(pid), "-o", "command="], text=True, stderr=subprocess.DEVNULL)
        except subprocess.CalledProcessError:
            continue
        if "perf-harness/collector_server.py" in cmdline or "perf-harness/tcp_forward.py" in cmdline:
            try:
                os.kill(pid, 15)
                killed += 1
                log(f"== reaped stale harness endpoint pid {pid} on port {port}")
            except ProcessLookupError:
                pass
    return killed


def lan_ip() -> str:
    override = os.environ.get("PERF_LAN_IP")
    if override:
        return override
    try:
        out = subprocess.check_output(["ipconfig", "getifaddr", "en0"], text=True).strip()
        if out:
            return out
    except Exception:
        pass
    raise RuntimeError("could not determine Mac LAN IPv4 on en0; set PERF_LAN_IP manually")


def url_ok(url: str, timeout: float = 3.0) -> None:
    with urllib.request.urlopen(url, timeout=timeout) as response:
        if response.status != 200:
            raise RuntimeError(f"{url} returned HTTP {response.status}")


def artifact_files(out_dir: Path) -> set[Path]:
    return {
        p for p in out_dir.glob("*.json")
        if (p.name.startswith("swiftui-") or p.name.startswith("unity-")) and "__run" in p.name
    }


def duration_for(scenario: str, cache_state: str) -> int:
    if scenario == "reader-open":
        return 10
    if scenario == "reader-tap":
        return 24 if cache_state == "hot" else 15
    if scenario == "reader-swipe":
        return 25 if cache_state == "hot" else 17
    if scenario == "memory-soak":
        return 45
    if scenario == "browse-scroll":
        return 40 if cache_state == "hot" else 32
    return 14


def scenarios_for(cache_state: str) -> list[str]:
    # Keep the authoritative matrix on the pre-registered cells. Cold reader
    # interaction runs would causally mix the initial reader-open corridor with
    # tap/swipe input traffic; the design reserves interaction latency for
    # warm/hot cache states and uses cold reader-open as its own scenario.
    if cache_state == "cold":
        return ["reader-open", "browse-scroll", "memory-soak"]
    if cache_state == "warm":
        return ["reader-tap", "reader-swipe", "browse-scroll"]
    return ["reader-tap", "reader-swipe", "browse-scroll"]


def reader_path_for(scenario: str) -> str:
    return "format_work" if scenario == "reader-open" else "reader_stress/series/ch-01"


def pid_from_launch_json(path: Path) -> int | None:
    try:
        data = json.loads(path.read_text())
    except Exception:
        return None
    found: list[int] = []

    def walk(value):
        if isinstance(value, dict):
            for key, child in value.items():
                lk = str(key).lower()
                if lk in {"pid", "processid", "processidentifier"}:
                    if isinstance(child, int):
                        found.append(child)
                    elif isinstance(child, str) and child.isdigit():
                        found.append(int(child))
                else:
                    walk(child)
        elif isinstance(value, list):
            for child in value:
                walk(child)

    walk(data)
    return found[-1] if found else None


def pid_for_bundle_from_processes(udid: str, bundle: str, work_dir: Path) -> int | None:
    """Best-effort devicectl process fallback when launch JSON schema changes."""
    out = work_dir / "devicectl" / f"processes-{bundle}.json"
    result = subprocess.run([
        "xcrun", "devicectl", "device", "info", "processes",
        "--device", udid, "--json-output", str(out),
    ], cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if result.returncode != 0:
        return None
    try:
        data = json.loads(out.read_text())
    except Exception:
        return None

    def pid_value(obj: dict) -> int | None:
        for key, value in obj.items():
            lk = str(key).lower()
            if lk in {"pid", "processid", "processidentifier"}:
                if isinstance(value, int):
                    return value
                if isinstance(value, str) and value.isdigit():
                    return int(value)
        return None

    def walk(value) -> int | None:
        if isinstance(value, dict):
            pid = pid_value(value)
            if pid is not None and bundle in json.dumps(value):
                return pid
            for child in value.values():
                found = walk(child)
                if found is not None:
                    return found
        elif isinstance(value, list):
            for child in value:
                found = walk(child)
                if found is not None:
                    return found
        return None

    return walk(data)


class DeviceApp:
    def __init__(self, client: str, bundle: str, app_path: Path):
        self.client = client
        self.bundle = bundle
        self.app_path = app_path
        self.pid: int | None = None


class MatrixRunner:
    def __init__(self, args: argparse.Namespace):
        self.server_url = args.server_url.rstrip("/")
        self.udid = args.udid
        self.out_dir = args.out_dir.resolve()
        self.runs = args.runs
        self.cache_state = args.cache_state
        self.out_dir.mkdir(parents=True, exist_ok=True)
        (self.out_dir / "devicectl").mkdir(exist_ok=True)
        self.collector_port = int(os.environ.get("PERF_COLLECTOR_PORT", "8765"))
        self.proxy_port = int(os.environ.get("PERF_PROXY_PORT", "8096"))
        self.lan = lan_ip()
        self.device_server_url = f"http://{self.lan}:{self.proxy_port}"
        self.upload_token = secrets.token_urlsafe(24)
        self.upload_url = f"http://{self.lan}:{self.collector_port}/upload/{self.upload_token}"
        self.collector: subprocess.Popen | None = None
        self.forwarder: subprocess.Popen | None = None
        self.apps: dict[str, DeviceApp] = {}

    def cleanup(self) -> None:
        for app in self.apps.values():
            self.terminate(app)
        for proc in (self.collector, self.forwarder):
            if proc and proc.poll() is None:
                proc.terminate()
        for proc in (self.collector, self.forwarder):
            if proc:
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()

    def prepare_endpoints(self) -> None:
        if not self.server_url.startswith("http://"):
            raise RuntimeError("server-url must be plain http; the raw forwarder does not terminate TLS")
        run_cmd(["python3", "poc/perf-harness/prepare_perf_server.py", self.server_url])
        for port in (self.collector_port, self.proxy_port):
            # An aborted matrix leaves its collector/forwarder orphaned
            # (ppid 1) and still bound to the LAN interface; the
            # finally-cleanup never runs on SIGKILL/pkill and the
            # loopback-only probe below cannot even see LAN-bound sockets.
            # Reaping is safe because the match is the exact harness script
            # path — never an unrelated process sharing the port.
            if kill_stale_harness_endpoints(port):
                time.sleep(0.5)
            if socket_in_use(port):
                raise RuntimeError(f"port {port} is already in use; kill the stale perf collector/forwarder first")
        collector_log = (self.out_dir / "collector.log").open("ab")
        forwarder_log = (self.out_dir / "tcp-forward.log").open("ab")
        self.collector = subprocess.Popen(
            ["python3", "poc/perf-harness/collector_server.py", "--out", str(self.out_dir),
             "--host", self.lan, "--port", str(self.collector_port), "--token", self.upload_token],
            cwd=ROOT, stdout=collector_log, stderr=subprocess.STDOUT)
        self.forwarder = subprocess.Popen(
            # The device can only reach the Mac over LAN, so this forwarder
            # must bind the LAN interface explicitly — the loopback default
            # exists to protect casual manual runs, not the device matrix
            # whose entire purpose is serving a physical client. Binding the
            # specific LAN address rather than 0.0.0.0 keeps the exposure as
            # narrow as the measurement allows.
            ["python3", "poc/perf-harness/tcp_forward.py", "--listen-host", self.lan,
             "--listen-port", str(self.proxy_port), "--target-url", self.server_url],
            cwd=ROOT, stdout=forwarder_log, stderr=subprocess.STDOUT)
        time.sleep(0.5)
        for name, proc in (("collector", self.collector), ("tcp forwarder", self.forwarder)):
            if proc.poll() is not None:
                raise RuntimeError(f"{name} failed to start")
        url_ok(f"http://{self.lan}:{self.collector_port}/health")
        url_ok(f"{self.device_server_url}/api/v1/version")
        log(f"device endpoints ready: server={self.device_server_url} upload=http://{self.lan}:{self.collector_port}/upload/<run-token>")

    def build_swift(self) -> None:
        path_file = self.out_dir / "swiftui-app-path.txt"
        if os.environ.get("SKIP_DEPLOY") != "1":
            env = os.environ.copy()
            env["BOOKQ_DERIVED_DATA"] = require_env("BOOKQ_DERIVED_DATA")
            env["BOOKQ_APP_PATH_FILE"] = str(path_file)
            env["BOOKQ_PERF_INFOPLIST"] = "1"
            env["BOOKQ_PERF_COMPILE"] = "1"
            log("== build/install SwiftUI control app once (physical device)")
            # Debug/-Onone frame data cannot support an adoption decision.
            # The authoritative matrix uses Release optimization with the
            # narrowly-scoped BOOKQ_PERF compilation flag for harness hooks.
            run_cmd(["./scripts/ios-device-deploy.sh", "--release", "--dev", "--no-launch", "--udid", self.udid], env=env)
        if not path_file.exists():
            raise RuntimeError(f"missing {path_file}; run without SKIP_DEPLOY first")
        app_path = Path(path_file.read_text().strip())
        if not app_path.is_dir():
            raise RuntimeError(f"missing built SwiftUI app: {app_path}")
        require_bundle_identifier(app_path, SWIFT_BUNDLE)
        self.apps["swiftui"] = DeviceApp("swiftui", SWIFT_BUNDLE, app_path)

    def build_unity(self) -> None:
        xcode_out = Path(require_env("UNITY_XCODE_OUT"))
        derived = Path(require_env("BOOKQ_UNITY_DERIVED_DATA"))
        project = xcode_out / "Unity-iPhone.xcodeproj"
        # The exported Xcode project is a snapshot of the C#/plugin sources.
        # Reusing it merely because the directory exists can silently measure
        # stale IL2CPP output; script-only regeneration is cheap after the
        # first import, so refresh it for every authoritative matrix unless
        # explicitly skipped for debugging.
        if os.environ.get("SKIP_UNITY_REGENERATE") != "1":
            log("== generate Unity iOS Xcode project")
            xcode_out.parent.mkdir(parents=True, exist_ok=True)
            unity_env = os.environ.copy()
            # A simulator-only shell export must never leak into the physical
            # matrix and silently produce a SimulatorSDK Xcode project.
            unity_env.pop("BOOKQ_UNITY_IOS_SDK", None)
            run_cmd([
                unity_editor_bin(), "-batchmode", "-projectPath", "poc/unity-reader",
                "-executeMethod", "PocBuild.BuildIos",
                "-logFile", str(self.out_dir / "unity-editor.log"),
                # PocBuild.BuildIos reads the output path from this env var; the
                # CLI has no dedicated output flag.
                "-quit",
            ], env={**unity_env, "BOOKQ_UNITY_XCODE_OUT": str(xcode_out)},
                log_file=self.out_dir / "unity-project-generation.log")
        if os.environ.get("SKIP_XCODE_BUILD") != "1":
            log("== xcodebuild Unity-iPhone (physical device)")
            run_cmd([
                "xcodebuild", "-project", str(project), "-scheme", "Unity-iPhone",
                "-configuration", "Release", "-destination", f"id={self.udid}",
                "-derivedDataPath", str(derived), "-allowProvisioningUpdates", "build",
            ], log_file=self.out_dir / "unity-xcodebuild.log")

        def setting(name: str) -> str:
            out = subprocess.check_output([
                "xcodebuild", "-project", str(project), "-scheme", "Unity-iPhone",
                "-configuration", "Release", "-destination", f"id={self.udid}",
                "-derivedDataPath", str(derived), "-showBuildSettings",
            ], cwd=ROOT, text=True)
            prefix = "    " + name + " = "
            for line in out.splitlines():
                if line.startswith(prefix):
                    return line[len(prefix):].strip()
            raise RuntimeError(f"xcodebuild setting missing: {name}")

        app_path = Path(setting("TARGET_BUILD_DIR")) / setting("FULL_PRODUCT_NAME")
        if not app_path.is_dir():
            raise RuntimeError(f"missing built Unity app: {app_path} (see {self.out_dir / 'unity-xcodebuild.log'})")
        validate_unity_framebuffer_patch(xcode_out)
        require_bundle_identifier(app_path, UNITY_BUNDLE)
        self.apps["unity"] = DeviceApp("unity", UNITY_BUNDLE, app_path)

    def install_fresh(self, app: DeviceApp) -> None:
        # Install over the top WITHOUT uninstalling. Cold-equivalence moved
        # in-app (both clients clear their image disk cache at boot unless the
        # launch is a warm measured run) because iOS resets the one-time Local
        # Network permission together with the container on uninstall —
        # verified on the physical device: uninstall+reinstall re-blocked LAN
        # traffic that an identical reinstall-free launch performed fine.
        # Per-cell uninstall would have demanded a manual prompt tap for every
        # matrix cell; install-over-the-top preserves granted permissions the
        # same way ordinary app updates do.
        self.terminate(app)
        run_cmd(["xcrun", "devicectl", "device", "install", "app", "--device", self.udid, str(app.app_path)])

    def terminate(self, app: DeviceApp) -> None:
        if app.pid is None:
            app.pid = pid_for_bundle_from_processes(self.udid, app.bundle, self.out_dir)
        if app.pid is None:
            return
        run_cmd([
            "xcrun", "devicectl", "device", "process", "terminate",
            "--device", self.udid, "--pid", str(app.pid), "--kill",
        ], check=False)
        app.pid = None

    def launch(self, app: DeviceApp, pipeline: str, scenario: str, run_index: int) -> int:
        duration = duration_for(scenario, self.cache_state)
        launch_json = self.out_dir / "devicectl" / f"launch-{app.client}-{pipeline}-{scenario}-run{run_index}.json"
        cmd = [
            "xcrun", "devicectl", "device", "process", "launch",
            "--device", self.udid,
            "--terminate-existing",
            "--json-output", str(launch_json),
            app.bundle, "--",
        ]
        if app.client == "swiftui":
            cmd.append("-perfHarness")
        cmd += [
            # Attested into the artifact and fail-closed validated by the
            # summarizer: only -configuration Release / BOOKQ_PERF Release
            # builds may produce authoritative measurements.
            "-buildConfiguration", "Release",
            "-perfPipeline", pipeline,
            "-perfScenario", scenario,
            "-perfRun", str(run_index),
            "-perfCacheState", self.cache_state,
            "-perfDuration", str(duration),
            "-perfUploadURL", self.upload_url,
            "-perfReaderPath", reader_path_for(scenario),
            "-testToken", TEST_TOKEN,
            "-serverURL", self.device_server_url,
        ]
        # A locked device rejects launches outright ("RequestDenied ... Locked").
        # Failing the whole multi-hour matrix on a transient lock is far worse
        # than pausing: the lock is operator-recoverable without losing anything,
        # so retry with loud logging for a bounded window before giving up.
        # The in-app idle-timer protection cannot cover no-foreground gaps
        # (build phases, install steps), so this is the resilience layer of
        # last resort; the primary defense remains auto-lock=Never on-device.
        max_locked_attempts = int(os.environ.get("LAUNCH_LOCKED_RETRY_COUNT", "20"))
        try:
            for attempt in range(max_locked_attempts + 1):
                try:
                    run_cmd(cmd, redactions=[self.upload_token])
                    break
                except RuntimeError as exc:
                    locked = "Locked" in str(exc) or "could not be, unlocked" in str(exc)
                    if not locked or attempt >= max_locked_attempts:
                        raise
                    wait = float(os.environ.get("LAUNCH_LOCKED_RETRY_SEC", "30"))
                    log(f"!! launch rejected: device is LOCKED — unlock it; retrying in {wait:.0f}s "
                        f"(attempt {attempt + 1}/{max_locked_attempts})")
                    time.sleep(wait)
        finally:
            if launch_json.is_file():
                launch_json.write_text(launch_json.read_text().replace(self.upload_token, "<run-token>"))
        app.pid = pid_from_launch_json(launch_json)
        return duration

    def launch_and_wait(self, app: DeviceApp, pipeline: str, scenario: str, run_index: int) -> None:
        before = artifact_files(self.out_dir)
        duration = self.launch(app, pipeline, scenario, run_index)
        expected_prefix = f"{artifact_arm_for(app.client, pipeline)}__{scenario}__run{run_index}__"
        # Collection grace, not measurement time: a slow tree-load or network
        # stall shifts the whole harness schedule, and the alternative is
        # aborting a multi-hour matrix over a late-but-valid artifact.
        deadline = time.monotonic() + duration + float(os.environ.get("ARTIFACT_GRACE_SEC", "60"))
        while time.monotonic() < deadline:
            new = artifact_files(self.out_dir) - before
            matches = [p for p in new if p.name.startswith(expected_prefix)]
            if matches:
                artifact_path = sorted(p.name for p in matches)[-1]
                log(f"== artifact received: {artifact_path}")
                if run_index < 0:
                    validate_seed_artifact(self.out_dir / artifact_path)
                    # Seed artifacts finish after the nominal input window, but
                    # compressed-cache persistence is intentionally write-behind.
                    # Give those detached writes a short drain window before
                    # killing the seed process; the measured warm run must not
                    # depend on whether the kill happened to win that race.
                    grace = float(os.environ.get("SEED_WRITE_DRAIN_SEC", "2"))
                    if grace > 0:
                        time.sleep(grace)
                self.terminate(app)
                return
            time.sleep(0.5)
        self.terminate(app)
        raise RuntimeError(f"no artifact arrived for {app.client}-{pipeline}/{scenario}/run{run_index}; aborting instead of producing a silent partial matrix")

    def run_cell(self, client: str, pipeline: str, scenario: str, run_index: int) -> None:
        app = self.apps[client]
        log(f"\n== matrix {client}-{pipeline} / {scenario} / run {run_index} / {self.cache_state}")
        expected_prefix = f"{artifact_arm_for(app.client, pipeline)}__{scenario}__run{run_index}__"
        existing = sorted(p for p in artifact_files(self.out_dir) if p.name.startswith(expected_prefix))
        if existing:
            # Deterministic resume: cell artifacts are keyed by (arm, scenario,
            # run index) and validation is content-based, so a completed cell
            # is safe to skip when an hours-long matrix is restarted after an
            # abort. Operators invalidate a flaky cell by deleting its artifact
            # and rerunning; a silently corrupted artifact never survives
            # because summarize validation is fail-closed on content, not names.
            log(f"== reusing existing artifact {existing[-1].name}; cell already measured")
            return
        if self.cache_state == "warm":
            # Negative run indices are excluded from aggregation. Mirror the
            # measured run number so repeated warm cells leave uniquely named,
            # auditable seed artifacts instead of a stream of ambiguous run-1 files.
            self.launch_and_wait(app, pipeline, scenario, -run_index)
        self.launch_and_wait(app, pipeline, scenario, run_index)

    def run_matrix(self) -> None:
        # Install each app once per matrix, not per cell. The binary never
        # changes during a matrix and cold-equivalence is in-app now, so a
        # per-cell install-over-the-top preserved nothing and cost ~30s of
        # no-foreground gap per cell — the dominant auto-lock exposure and
        # roughly half the total matrix wall-clock at 180 cells. Terminate +
        # relaunch still resets process state for every measurement.
        for app in self.apps.values():
            self.install_fresh(app)
        scenarios = scenarios_for(self.cache_state)
        for run_index in range(1, self.runs + 1):
            for scenario_index, scenario in enumerate(scenarios):
                offset = (run_index - 1 + scenario_index) % len(ARMS)
                ordered = ARMS[offset:] + ARMS[:offset]
                for client, pipeline in ordered:
                    self.run_cell(client, pipeline, scenario, run_index)
                    cooldown = int(os.environ.get("COOLDOWN_SEC", "10"))
                    if cooldown:
                        log(f"== cooldown {cooldown}s")
                        time.sleep(cooldown)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("server_url")
    parser.add_argument("udid")
    parser.add_argument("out_dir", type=Path)
    parser.add_argument("runs", type=int, nargs="?", default=5)
    parser.add_argument("cache_state", choices=["cold", "warm", "hot"], nargs="?", default="warm")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("runs must be >= 1")
    return args


def main() -> int:
    args = parse_args()
    runner = MatrixRunner(args)
    try:
        runner.prepare_endpoints()
        runner.build_swift()
        runner.build_unity()
        runner.run_matrix()
        for app in runner.apps.values():
            runner.terminate(app)
        # Device-matrix context: simulator-built artifacts can never be valid
        # physical-device measurements, so strict validation rejects them here
        # even though the same artifacts are legitimate in simulator smoke.
        run_cmd(["python3", "poc/perf-harness/summarize.py", "--forbid-simulator", str(runner.out_dir)])
        summary_path = runner.out_dir / "summary.json"
        summary = json.loads(summary_path.read_text())
        measured = [r for r in summary.get("runs", []) if not r.get("seed")]
        invalid = [r for r in measured if not r.get("valid")]
        if invalid:
            reasons = "; ".join(
                f"{r.get('file')}: {','.join(r.get('invalidReasons', []))}" for r in invalid[:8]
            )
            raise RuntimeError(
                f"perf matrix produced {len(invalid)}/{len(measured)} invalid measured artifacts; "
                "refusing to present a partial matrix as authoritative evidence. "
                + reasons)
        log(f"✅ perf matrix complete: {runner.out_dir / 'summary.md'}")
        return 0
    finally:
        runner.cleanup()


if __name__ == "__main__":
    raise SystemExit(main())
