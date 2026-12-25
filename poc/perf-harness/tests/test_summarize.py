"""Unit tests for the perf harness strict summarizer.

These tests exist because the measurement apparatus is itself software whose
bugs silently invalidate or bias the comparison. They run without any server,
device, or simulator: synthetic artifacts exercise one validation rule each.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import summarize


def frames_covering(end_t: float, dt_ms: float = 8.33, pos: float | None = None, start: float = 0.5):
    """Frames from `start` through `end_t` + margin so the strict input-window
    tail coverage check passes. Count derives from the input cadence."""
    n = int((end_t + 0.5 - start) * 1000.0 / dt_ms) + 2
    out = []
    for i in range(n):
        t = start + i * dt_ms / 1000.0
        frame = {"t": t, "startT": t - dt_ms / 1000.0, "frameT": t, "dtMs": dt_ms}
        if pos is not None:
            frame["pos"] = pos + i * 0.1
        out.append(frame)
    return out


def make_payload(scenario: str = "reader-tap", cache_state: str = "cold", arm: str = "swiftui-stock",
                 run: int = 1, client: str | None = None) -> dict:
    """A minimally valid artifact for the scenario. Input cadences satisfy the
    strict contracts: taps at 337ms, drags with 293ms duration and 517ms gaps."""
    client = client or ("unity" if arm.startswith("unity") else "swiftui")
    evts = [
        {"t": 0.5, "type": "mark", "name": "fixture-validation-ok"},
        {"t": 0.6, "type": "mark", "name": "engine-ready"},
        {"t": 0.7, "type": "mark", "name": "tree-loaded"},
    ]
    input_events = []
    if scenario in {"reader-open", "reader-tap", "reader-swipe", "memory-soak"}:
        evts.append({"t": 0.8, "type": "mark", "name": "reader-opened"})
    if scenario == "reader-open":
        input_events.append({"t": 0.65, "type": "input", "name": "open-reader", "index": 0})
    elif scenario in {"reader-tap", "memory-soak"}:
        count = 20 if scenario == "reader-tap" else 100
        input_events.append({"t": 1.0, "type": "input", "name": "programmatic-tap-burst", "index": 0})
        for i in range(count):
            t = 1.0 + (i + 1) * 0.337
            input_events.append({"t": t, "type": "input", "name": "tap-forward", "index": i, "target": i + 1})
            evts.append({"t": t + 0.05, "type": "mark", "name": "page-visible", "index": i + 1, "cacheHit": False})
    elif scenario == "reader-swipe":
        input_events.append({"t": 1.0, "type": "input", "name": "programmatic-swipe-burst", "index": 0})
        t = 1.5
        for i in range(10):
            input_events.append({"t": t, "type": "input", "name": "programmatic-drag-forward-begin", "index": i})
            commit = t + 0.293
            input_events.append({"t": commit, "type": "input", "name": "programmatic-drag-forward-commit", "index": i, "target": i + 1})
            evts.append({"t": commit + 0.05, "type": "mark", "name": "page-visible", "index": i + 1, "cacheHit": False})
            t = commit + 0.517
    elif scenario == "browse-scroll":
        evts.append({"t": 0.9, "type": "mark", "name": "browse-content-ready"})
        input_events.append({"t": 1.0, "type": "input", "name": "programmatic-scroll-sweeps", "index": 0})
        evts.append({"t": 1.0 + 19.8, "type": "mark", "name": "browse-scroll-sweeps-complete"})
        # Strict validation requires every tile needed after input to become
        # visible; synthesize a small fully-covered set.
        for idx in range(6):
            need_t = 1.2 + idx * 0.5
            evts.append({"t": need_t, "type": "mark", "name": "tile-needed", "index": idx})
            evts.append({"t": need_t + 0.05, "type": "mark", "name": "page-visible", "index": idx})
    if cache_state == "hot":
        if scenario in {"reader-tap", "reader-swipe", "memory-soak", "reader-open"}:
            evts.append({"t": 0.95, "type": "mark", "name": "reader-hot-priming-complete"})
        if scenario == "browse-scroll":
            evts.append({"t": 0.95, "type": "mark", "name": "browse-hot-priming-complete"})
    evts.extend(input_events)
    evts.sort(key=lambda e: e["t"])
    last_input_t = max((float(e["t"]) for e in input_events), default=1.0)
    # The strict input window extends past the last input: +1.0s settle tail
    # for reader scenarios, +20.5s for the fixed browse sweep window.
    if scenario == "browse-scroll":
        window_end = 1.0 + 20.5
    elif scenario == "reader-open":
        window_end = 0.65 + 4.0
    else:
        window_end = last_input_t + 1.0

    duration = {"reader-open": 10, "reader-tap": 40, "reader-swipe": 40, "browse-scroll": 40, "memory-soak": 45}[scenario]
    optimized = "optimized" in arm
    counters = {
        "elapsedSinceHarnessStartSec": duration + 0.5,
        "viewportWidthPoints": 402.0,
        "viewportHeightPoints": 874.0,
        "physFootprintBytes": 200_000_000,
        "counterWindowMeasured": 1,
    }
    if scenario == "browse-scroll":
        counters.update({"browseColumns": 3, "browseCellWidthPoints": 130.0, "browseRowPitchPoints": 130.0 * 1.5 + 8.0})
    if optimized:
        counters["diskEntriesAtStart"] = 0 if cache_state in {"cold", "hot"} else 5
        counters["imageDiskHits"] = 3 if cache_state == "warm" else 0
    if cache_state == "hot":
        counters["imageMemoryHits"] = 10
    if client == "unity":
        counters["managedLaunchArgCount"] = 20
        counters["nativeLaunchArgCount"] = 22
    return {
        "client": client,
        "arm": arm,
        "scenario": scenario,
        "run": run,
        "cacheState": cache_state,
        "device": {
            "model": "iPhone17,1", "os": "iOS 27.0", "refreshHz": 120, "nativeVsync": True,
            "thermalStateStart": 0, "thermalStateEnd": 0,
            "lowPowerModeStart": False, "lowPowerModeEnd": False,
        },
        "config": {
            "targetFrameRate": 120, "readerWidth": 1600, "thumbWidth": 400,
            "prefetchAhead": 8, "prefetchBehind": 3, "textureBudgetMiB": 384,
            "diskCache": optimized, "concurrency": 4 if optimized else 0,
            "nativeVsync": True, "cacheState": cache_state, "durationSec": duration,
            "buildConfiguration": "Release", "debugCompiled": False, "developmentBuild": False, "simulatorBuilt": False,
        },
        "events": evts,
        "frames": frames_covering(window_end, pos=0.0 if scenario.startswith("reader") else None),
        "counters": counters,
        # Strict validation requires the measured-window baseline artifact;
        # without it hot-run counters would be causally unattributable.
        "measuredCounters": dict(counters),
        "final": True,
    }


def write_payload(tmp_path: Path, payload: dict) -> Path:
    path = tmp_path / f"{payload['arm']}__{payload['scenario']}__run{payload['run']}__test.json"
    path.write_text(json.dumps(payload))
    return path


def summarize_payload(tmp_path: Path, payload: dict, forbid_simulator: bool = False) -> dict:
    return summarize.summarize_run(write_payload(tmp_path, payload), forbid_simulator=forbid_simulator)


# --- baseline validity -----------------------------------------------------

@pytest.mark.parametrize("scenario", ["reader-open", "reader-tap", "reader-swipe", "browse-scroll", "memory-soak"])
@pytest.mark.parametrize("cache_state", ["cold", "warm", "hot"])
def test_baseline_artifacts_are_valid(tmp_path, scenario, cache_state):
    row = summarize_payload(tmp_path, make_payload(scenario=scenario, cache_state=cache_state))
    assert row["valid"], row.get("invalidReasons")


@pytest.mark.parametrize("arm", ["swiftui-stock", "swiftui-optimized", "unity-parity", "unity-optimized"])
def test_all_arms_baseline_valid(tmp_path, arm):
    row = summarize_payload(tmp_path, make_payload(arm=arm))
    assert row["valid"], row.get("invalidReasons")


# --- build configuration fail-closed ---------------------------------------

def test_debug_build_configuration_invalid(tmp_path):
    payload = make_payload()
    payload["config"]["buildConfiguration"] = "Debug"
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]
    assert any("build-configuration-not-release" in r for r in row["invalidReasons"])


def test_missing_build_configuration_invalid(tmp_path):
    payload = make_payload()
    del payload["config"]["buildConfiguration"]
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]


def test_swiftui_debug_compiled_invalid(tmp_path):
    payload = make_payload()
    payload["config"]["debugCompiled"] = True
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]
    assert "swiftui-debug-compiled-artifact" in row["invalidReasons"]


def test_unity_development_build_invalid(tmp_path):
    payload = make_payload(arm="unity-optimized")
    payload["config"]["developmentBuild"] = True
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]
    assert "unity-development-build-artifact" in row["invalidReasons"]


def test_unity_simulator_development_build_accepted(tmp_path):
    """Unity iOS simulator players are always development builds (documented
    platform constraint), so a simulator harness artifact must not be
    invalidated for the thing it cannot avoid."""
    payload = make_payload(arm="unity-optimized")
    payload["config"]["developmentBuild"] = True
    payload["config"]["simulatorBuilt"] = True
    row = summarize_payload(tmp_path, payload)
    assert row["valid"], row.get("invalidReasons")


def test_unity_device_development_build_still_invalid(tmp_path):
    """A device-targeted player has no excuse: development means the build
    hygiene failed regardless of the simulator escape hatch."""
    payload = make_payload(arm="unity-optimized")
    payload["config"]["developmentBuild"] = True
    payload["config"]["simulatorBuilt"] = False
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]
    assert "unity-development-build-artifact" in row["invalidReasons"]


def test_forbid_simulator_rejects_simulator_built(tmp_path):
    """Device-matrix context: simulator-built artifacts can never be valid
    physical-device measurements."""
    payload = make_payload(arm="unity-optimized")
    payload["config"]["developmentBuild"] = True
    payload["config"]["simulatorBuilt"] = True
    row = summarize_payload(tmp_path, payload, forbid_simulator=True)
    assert not row["valid"]
    assert "simulator-built-artifact-in-device-matrix" in row["invalidReasons"]


def test_forbid_simulator_keeps_device_artifacts_valid(tmp_path):
    payload = make_payload(arm="unity-optimized")
    payload["config"]["simulatorBuilt"] = False
    row = summarize_payload(tmp_path, payload, forbid_simulator=True)
    assert row["valid"], row.get("invalidReasons")


def test_60hz_device_deadline_uses_hardware_max(tmp_path):
    """On fixed-60Hz hardware, perfect 16.7ms frames must not count as missed.
    A fixed-120Hz deadline would mark every physically possible frame as a
    miss and the metric would carry no signal."""
    payload = make_payload(arm="unity-optimized")
    payload["device"] = dict(payload.get("device") or {})
    payload["device"]["refreshHz"] = 60
    payload["config"]["targetFrameRate"] = 120  # stale self-report must not win
    # fabricate a perfect-60Hz frame stream across the input window
    frames = []
    t = 0.0
    while t < 40.0:
        frames.append({"t": t, "dtMs": 16.7, "frameT": t, "startT": t - 0.0167, "pos": 0.0})
        t += 0.0167
    payload["frames"] = frames
    row = summarize_payload(tmp_path, payload)
    assert row["valid"], row.get("invalidReasons")
    assert (row.get("inputWindowMissedVsyncRate") or 0) < 0.01
    assert abs((row.get("assumedFrameIntervalMs") or 0) - 1000.0 / 60.0) < 0.2


def test_gate_threshold_tracks_device_frame_interval(tmp_path):
    """Gate 1's p99 bound is 2 frame intervals at the device hardware max:
    33.3ms at 60Hz, not the hardcoded 16.67ms of the original 120Hz design."""
    # Build a complete 4-arm cell at 60Hz where unity-optimized p99 is ~20ms
    # (fails at 120Hz rules, passes at 60Hz rules) with 50%+ miss reduction.
    rows = []
    for arm, p99_target, miss in [
        ("swiftui-stock", 50.0, 0.30),
        ("swiftui-optimized", 40.0, 0.20),
        ("unity-parity", 45.0, 0.25),
        ("unity-optimized", 20.0, 0.10),
    ]:
        payload = make_payload(arm=arm)
        payload["device"] = dict(payload.get("device") or {})
        payload["device"]["refreshHz"] = 60
        frames = []
        t = 0.0
        i = 0
        while t < 40.0:
            dt = p99_target if i % 20 == 0 else 16.7  # 5% slow frames -> p99 near target
            frames.append({"t": t, "dtMs": dt, "frameT": t, "startT": t - dt / 1000.0, "pos": 0.0})
            t += dt / 1000.0
            i += 1
        payload["frames"] = frames
        counters = payload.get("measuredCounters") or {}
        counters["inputWindowMissedVsyncRate"] = miss
        rows.append((arm, payload))
    # summarize individually then evaluate gates over the rows
    summarized = []
    for arm, payload in rows:
        row = summarize_payload(tmp_path, payload)
        assert row["valid"], (arm, row.get("invalidReasons"))
        summarized.append(row)
    gates = summarize.evaluate_gates(summarized)
    g1 = gates["performanceGate"]
    cell = g1["cells"][0]
    assert cell.get("frameIntervalMs") and abs(cell["frameIntervalMs"] - 16.7) < 0.5
    # unity-optimized p99 (~20ms) must pass at 2x16.7ms but would have failed at 16.67ms
    assert cell["unityOptimizedP99Ms"] is None or cell["unityOptimizedP99Ms"] <= 2.0 * cell["frameIntervalMs"]


def test_missing_compile_facts_fail_closed(tmp_path):
    """An artifact too old to record compile-time facts cannot prove what it
    was built as; presence of the facts is part of the measurement contract."""
    payload = make_payload(arm="unity-optimized")
    del payload["config"]["developmentBuild"]
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]
    assert "unity-development-build-fact-missing" in row["invalidReasons"]

    payload = make_payload(arm="swiftui-optimized")
    del payload["config"]["debugCompiled"]
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]
    assert "swiftui-debug-compiled-fact-missing" in row["invalidReasons"]

    payload = make_payload(arm="unity-optimized")
    del payload["config"]["simulatorBuilt"]
    row = summarize_payload(tmp_path, payload, forbid_simulator=True)
    assert not row["valid"]
    assert "simulator-built-fact-missing" in row["invalidReasons"]


# --- thermal / low power invalidation --------------------------------------

def test_thermal_serious_invalid(tmp_path):
    payload = make_payload()
    payload["device"]["thermalStateEnd"] = 2
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]
    assert "thermal-state-serious-or-critical" in row["invalidReasons"]


def test_low_power_mode_invalid(tmp_path):
    payload = make_payload()
    payload["device"]["lowPowerModeStart"] = True
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]
    assert "low-power-mode-enabled" in row["invalidReasons"]


def test_missing_thermal_fields_invalid(tmp_path):
    payload = make_payload()
    del payload["device"]["thermalStateStart"]
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]


# --- input drop survivorship accounting ------------------------------------

def test_dropped_inputs_counted(tmp_path):
    payload = make_payload()
    # Remove every second page-visible mark: half the inputs drop.
    payload["events"] = [e for e in payload["events"]
                         if not (e.get("type") == "mark" and e.get("name") == "page-visible" and e.get("index", 0) % 2 == 0)]
    row = summarize_payload(tmp_path, payload)
    assert row["inputLatencyDroppedCount"] == 10
    assert row["inputLatencyDroppedRatio"] == pytest.approx(0.5, abs=0.01)
    # exactly half is not a majority → still valid, but counted
    assert row["valid"], row.get("invalidReasons")


def test_majority_dropped_invalid(tmp_path):
    payload = make_payload()
    payload["events"] = [e for e in payload["events"]
                         if not (e.get("type") == "mark" and e.get("name") == "page-visible" and e.get("index", 0) > 5)]
    row = summarize_payload(tmp_path, payload)
    assert not row["valid"]
    assert any("input-latency-majority-dropped" in r for r in row["invalidReasons"])


# --- hit/miss separation ---------------------------------------------------

def test_hit_miss_separation(tmp_path):
    payload = make_payload()
    for e in payload["events"]:
        if e.get("type") == "mark" and e.get("name") == "page-visible":
            e["cacheHit"] = (e["index"] % 2 == 0)
    row = summarize_payload(tmp_path, payload)
    assert row["inputToVisibleHitCount"] == 10
    assert row["inputToVisibleMissCount"] == 10


# --- position stall metric -------------------------------------------------

def test_position_stall_ratio_zero_when_moving(tmp_path):
    row = summarize_payload(tmp_path, make_payload())
    assert row["positionSampleCount"] > 0
    assert row["positionStallFrameRatio"] is not None
    assert row["positionStallFrameRatio"] < 0.5  # synthetic frames always move


def test_position_stall_ratio_high_when_frozen(tmp_path):
    payload = make_payload()
    for f in payload["frames"]:
        f["pos"] = 3.0  # position never advances despite input
    row = summarize_payload(tmp_path, payload)
    assert row["positionStallFrameRatio"] == pytest.approx(1.0, abs=0.01)


def test_position_absent_is_not_applicable(tmp_path):
    payload = make_payload(scenario="browse-scroll")
    row = summarize_payload(tmp_path, payload)
    assert row["positionStallFrameRatio"] is None
    assert row["valid"], row.get("invalidReasons")


# --- gate evaluation -------------------------------------------------------

def test_ablation_attribution_logic(tmp_path):
    """If unity-optimized does not improve over unity-parity, attribution must
    be renderer-runtime, not pipeline-policy (the inverted draft wording)."""
    rows = []
    for arm in ("swiftui-stock", "swiftui-optimized", "unity-parity", "unity-optimized"):
        rows.append(summarize_payload(tmp_path, make_payload(arm=arm, run=len(rows) + 1)))
    gates = summarize.evaluate_gates(rows)
    ablation = gates["ablationSanity"]["cells"]
    tap_cold = next(c for c in ablation if c["scenario"] == "reader-tap" and c["cacheState"] == "cold")
    # identical synthetic artifacts → no improvement → renderer attribution
    assert tap_cold["attribution"] == "renderer-runtime"


def test_gates_unevaluated_without_full_coverage(tmp_path):
    rows = [summarize_payload(tmp_path, make_payload(arm="swiftui-stock"))]
    gates = summarize.evaluate_gates(rows)
    assert gates["performanceGate"]["verdict"] == "unevaluated"


def test_attribution_gate_excludes_hot_latency(tmp_path):
    """The hot cache-state cell must not carry a latency-miss improvement term:
    hit-dominated page-visible measures wakeup quantization, not loading."""
    rows = []
    for arm in ("swiftui-stock", "swiftui-optimized", "unity-parity", "unity-optimized"):
        rows.append(summarize_payload(tmp_path, make_payload(arm=arm, cache_state="hot", run=len(rows) + 1)))
    gates = summarize.evaluate_gates(rows)
    hot_cells = [c for c in gates["attributionGate"]["cells"] if c["cacheState"] == "hot"]
    assert hot_cells
    assert all(c["latencyMissImprovement"] is None for c in hot_cells)


def _browse_row(arm: str, width: float, pitch: float, columns: float = 3.0) -> dict:
    return {
        "arm": arm,
        "scenario": "browse-scroll",
        "seed": False,
        "valid": True,
        "counters": {
            "browseCellWidthPoints": width,
            "browseRowPitchPoints": pitch,
            "browseColumns": columns,
        },
    }


def test_browse_geometry_float_noise_is_not_mismatch():
    """Sub-pixel layout-engine rounding (observed 0.024pt on-device) must not
    invalidate identical logical grids — that false-reject blocked every
    browse cell in the first physical rehearsal."""
    rows = [
        _browse_row("swiftui-stock", 114.33333333333333, 179.5),
        _browse_row("unity-parity", 114.309814453125, 179.4647216796875),
    ]
    summarize.validate_cross_artifact_consistency(rows)
    assert all(r["valid"] for r in rows)


def test_browse_geometry_structural_mismatch_still_invalid():
    rows = [
        _browse_row("swiftui-stock", 114.33, 179.5),
        _browse_row("unity-parity", 160.0, 250.0),  # landscape-class divergence
    ]
    summarize.validate_cross_artifact_consistency(rows)
    assert all(not r["valid"] for r in rows)
    assert all("browse-grid-geometry-mismatch-across-arms" in r["invalidReasons"] for r in rows)


def test_browse_geometry_column_count_mismatch_invalid():
    rows = [
        _browse_row("swiftui-stock", 114.33, 179.5, columns=3.0),
        _browse_row("unity-parity", 114.33, 179.5, columns=4.0),
    ]
    summarize.validate_cross_artifact_consistency(rows)
    assert all(not r["valid"] for r in rows)
