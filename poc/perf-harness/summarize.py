#!/usr/bin/env python3
"""Summarize Unity/SwiftUI PoC perf JSON artifacts without exposing library paths.

Usage:
  uv run python poc/perf-harness/summarize.py output/unity-poc-runs/run-001
Writes summary.json and summary.md into the same directory.
"""
from __future__ import annotations

import argparse
import json
import math
from pathlib import Path
import statistics
from typing import Any, Iterable

REDACT_KEYS = {"url", "urls", "path", "folder", "coverUrl", "coverUrls", "baseUrl", "serverUrl"}


def sanitize(value: Any) -> Any:
    if isinstance(value, dict):
        return {k: ("<redacted>" if k in REDACT_KEYS else sanitize(v)) for k, v in value.items()}
    if isinstance(value, list):
        return [sanitize(v) for v in value]
    return value


def percentile(xs: list[float], q: float) -> float | None:
    if not xs:
        return None
    xs = sorted(xs)
    if len(xs) == 1:
        return xs[0]
    pos = (len(xs) - 1) * q / 100.0
    lo = math.floor(pos)
    hi = math.ceil(pos)
    if lo == hi:
        return xs[lo]
    return xs[lo] + (xs[hi] - xs[lo]) * (pos - lo)


def median(xs: Iterable[float]) -> float | None:
    xs = list(xs)
    return statistics.median(xs) if xs else None


def rnd(x: float | None, digits: int = 2) -> float | None:
    return round(x, digits) if x is not None else None


def frame_stats(dts: list[float], hz: float, prefix: str = "") -> dict[str, Any]:
    interval = 1000.0 / max(hz, 1.0)
    missed = sum(max(0.0, dt / interval - 1.0) for dt in dts)
    over = sum(1 for dt in dts if dt > interval * 1.5)

    def key(base: str) -> str:
        if not prefix:
            return base
        return prefix + base[0].upper() + base[1:]

    return {
        key("frameCount"): len(dts),
        key("assumedFrameIntervalMs"): rnd(interval, 3),
        key("p50Ms"): rnd(percentile(dts, 50)),
        key("p95Ms"): rnd(percentile(dts, 95)),
        key("p99Ms"): rnd(percentile(dts, 99)),
        key("maxMs"): rnd(max(dts) if dts else None),
        key("missedVsyncEquivalents"): rnd(missed, 2),
        key("missedVsyncRate"): rnd(missed / len(dts), 4) if dts else None,
        key("deadlineOverrunRate"): rnd(over / len(dts), 4) if dts else None,
    }


def input_window_bounds(payload: dict[str, Any]) -> tuple[float | None, float | None]:
    evts = sorted(events(payload), key=lambda e: float(e.get("t", 0)))
    inputs = [e for e in evts if e.get("type") == "input"]
    scenario = str(payload.get("scenario") or "")
    if not inputs:
        return None, None
    if scenario == "reader-open":
        preferred = {"open-reader"}
    elif scenario == "browse-scroll":
        preferred = {"programmatic-scroll-sweeps"}
    elif scenario == "reader-swipe":
        preferred = {"programmatic-swipe-burst", "programmatic-drag-forward-begin"}
    elif scenario in {"reader-tap", "memory-soak"}:
        preferred = {"programmatic-tap-burst", "tap-forward", "tap-backward"}
    else:
        preferred = set()
    start = None
    if preferred:
        for e in inputs:
            if e.get("name") in preferred:
                start = float(e.get("t", 0))
                break
    if start is None:
        start = float(inputs[0].get("t", 0))
    if scenario == "browse-scroll":
        end = start + 20.5
    elif scenario == "reader-open":
        end = start + 4.0
    else:
        end = max(float(e.get("t", 0)) for e in inputs if float(e.get("t", 0)) >= start) + 1.0
    return start, end


def frame_metrics(payload: dict[str, Any]) -> dict[str, Any]:
    frames = [f for f in payload.get("frames", []) if isinstance(f, dict)]
    dts = [float(f.get("dtMs", 0)) for f in frames if float(f.get("dtMs", 0) or 0) > 0]
    receipt_order_violations = 0
    frame_clock_order_violations = 0
    last_receipt = None
    last_frame_clock = None
    for frame in frames:
        try:
            receipt = float(frame.get("t"))
        except Exception:
            receipt = None
        try:
            frame_clock = float(frame.get("frameT") or frame.get("t"))
        except Exception:
            frame_clock = None
        if receipt is not None and last_receipt is not None and receipt < last_receipt - 0.000001:
            receipt_order_violations += 1
        if frame_clock is not None and last_frame_clock is not None and frame_clock < last_frame_clock - 0.000001:
            frame_clock_order_violations += 1
        if receipt is not None:
            last_receipt = receipt
        if frame_clock is not None:
            last_frame_clock = frame_clock
    # The deadline denominator is the device's *hardware maximum* frame rate.
    # Both clients record maximumFramesPerSecond (never the opportunistic
    # current rate) into device.refreshHz, so it cannot drop under load and
    # a renderer cannot look clean merely because the system throttled the
    # display. This also makes the measurement correct on fixed-60Hz hardware
    # (iPhone 13 mini), where a fixed-120Hz deadline would count every single
    # physically-possible frame as missed and the metric would carry no
    # signal. targetFrameRate remains only as a fallback for artifacts that
    # predate the device fact.
    hz = float((payload.get("device") or {}).get("refreshHz") or 0)
    if hz <= 0:
        hz = float((payload.get("config") or {}).get("targetFrameRate") or 60)
    out = frame_stats(dts, hz)
    out["receiptOrderViolations"] = receipt_order_violations
    out["frameClockOrderViolations"] = frame_clock_order_violations

    # Decision metrics are scoped to the deterministic input window rather
    # than diluted by launch/idle frames. Window end uses the last discrete
    # input when present; browse has one burst-start event for a fixed 20s
    # sweep sequence, so its window is scenario-derived.
    scenario = str(payload.get("scenario") or "")
    start, end = input_window_bounds(payload)
    if start is not None and end is not None:
        window_dts = []
        for f in frames:
            dt_ms = float(f.get("dtMs", 0) or 0)
            if dt_ms <= 0:
                continue
            frame_end = float(f.get("frameT") or f.get("t", -1))
            frame_start = float(f.get("startT", frame_end - dt_ms / 1000.0))
            # A main-thread hitch suppresses the very callbacks that would
            # measure it. Attribute any interval overlapping the input window,
            # including one whose delayed callback lands just after the end;
            # filtering only by callback end would censor the worst frames.
            if frame_start <= end and frame_end >= start:
                window_dts.append(dt_ms)
        out.update(frame_stats(window_dts, hz, prefix="inputWindow"))
        out["inputWindowStart"] = rnd(start, 4)
        out["inputWindowEnd"] = rnd(end, 4)
    return out


def events(payload: dict[str, Any]) -> list[dict[str, Any]]:
    return [e for e in payload.get("events", []) if isinstance(e, dict) and "t" in e]


def first_after(evts: list[dict[str, Any]], t: float, name: str, within: float = 4.0) -> dict[str, Any] | None:
    candidates = [e for e in evts if e.get("type") == "mark" and e.get("name") == name and float(e.get("t", 0)) >= t]
    candidates.sort(key=lambda e: float(e.get("t", 0)))
    if candidates and float(candidates[0].get("t", 0)) - t <= within:
        return candidates[0]
    return None


def paired_mark_after(
    evts: list[dict[str, Any]],
    t: float,
    name: str,
    input_name: str,
    input_index: Any,
    input_target: Any = None,
    within: float = 4.0,
) -> dict[str, Any] | None:
    """Pair an input with the closest plausible target-page mark.

    Tier upgrades can complete after the user has already advanced. Treating
    the chronologically next page-visible as the target would pair that stale
    upgrade with a later input. The automated reader inputs are directional,
    so use the input's pre-turn index to choose the nearest forward/backward
    page index instead.
    """
    candidates = [
        e for e in evts
        if e.get("type") == "mark" and e.get("name") == name
        and t <= float(e.get("t", 0)) <= t + within
    ]
    if not candidates:
        return None
    try:
        base = int(input_index)
    except Exception:
        base = -1
    indexed = []
    for e in candidates:
        try:
            indexed.append((int(e.get("index")), e))
        except Exception:
            pass
    exact_target = None
    try:
        exact_target = int(input_target)
    except Exception:
        pass
    if exact_target is not None:
        # Once the driver supplies a resolved landing page, adjacent/stale tier
        # completions are not acceptable substitutes. Omit the sample rather
        # than assigning another page's visibility latency to this input.
        exact = [(idx, e) for idx, e in indexed if idx == exact_target]
        if exact:
            return sorted((e for _, e in exact), key=lambda e: float(e.get("t", 0)))[0]
        return None
    forward = "forward" in input_name or input_name == "tap-neighbor"
    backward = "backward" in input_name
    if indexed and base >= 0 and forward:
        ahead = [(idx, e) for idx, e in indexed if idx > base or (input_name == "tap-neighbor" and idx >= base)]
        if ahead:
            nearest = min(idx for idx, _ in ahead)
            return sorted((e for idx, e in ahead if idx == nearest), key=lambda e: float(e.get("t", 0)))[0]
    if indexed and base >= 0 and backward:
        behind = [(idx, e) for idx, e in indexed if idx < base]
        if behind:
            nearest = max(idx for idx, _ in behind)
            return sorted((e for idx, e in behind if idx == nearest), key=lambda e: float(e.get("t", 0)))[0]
    return sorted(candidates, key=lambda e: float(e.get("t", 0)))[0]


def paired_settled_after(
    evts: list[dict[str, Any]],
    t: float,
    input_name: str,
    input_index: Any,
    input_target: Any = None,
    within: float = 4.0,
) -> dict[str, Any] | None:
    """Pair settle only with the input's actual target page when inferable.

    Rapid taps intentionally interrupt earlier turn animations, so most input
    targets never reach `pos == posTarget` idle. Pairing those inputs to the
    final unrelated settle would fabricate multi-second latencies. In single
    page mode forward/back targets are adjacent page indices; when spread
    grouping makes that inference impossible, omitting the sample is safer
    than reporting a false one.
    """
    try:
        base = int(input_index)
    except Exception:
        return None
    target = None
    try:
        target = int(input_target)
    except Exception:
        target = None
    if target is None:
        if "forward" in input_name:
            target = base + 1
        elif "backward" in input_name:
            target = base - 1
        elif input_name == "tap-neighbor":
            target = base
        else:
            return None
    candidates = [
        e for e in evts
        if e.get("type") == "mark" and e.get("name") == "reader-settled"
        and t <= float(e.get("t", 0)) <= t + within
    ]
    exact = []
    for e in candidates:
        try:
            if int(e.get("index")) == target:
                exact.append(e)
        except Exception:
            pass
    if not exact:
        return None
    return sorted(exact, key=lambda e: float(e.get("t", 0)))[0]


def browse_tile_metrics(payload: dict[str, Any]) -> dict[str, Any]:
    if str(payload.get("scenario") or "") != "browse-scroll":
        return {}
    evts = sorted(events(payload), key=lambda e: float(e.get("t", 0)))
    starts = [e for e in evts if e.get("type") == "input" and e.get("name") == "programmatic-scroll-sweeps"]
    if not starts:
        return {"browseTileVisibleCount": 0}
    start = float(starts[0].get("t", 0))
    latencies = []
    needed_indices = set()
    visible_needed_indices = set()
    for need in evts:
        if need.get("type") != "mark" or need.get("name") != "tile-needed":
            continue
        tn = float(need.get("t", 0))
        if tn < start:
            continue
        try:
            idx = int(need.get("index"))
        except Exception:
            continue
        needed_indices.add(idx)
        candidates = [
            e for e in evts
            if e.get("type") == "mark" and e.get("name") == "page-visible"
            and tn <= float(e.get("t", 0)) <= tn + 4.0
        ]
        exact = []
        for e in candidates:
            try:
                if int(e.get("index")) == idx:
                    exact.append(e)
            except Exception:
                pass
        if exact:
            visible_needed_indices.add(idx)
            first = sorted(exact, key=lambda e: float(e.get("t", 0)))[0]
            latencies.append((float(first.get("t", 0)) - tn) * 1000)
    coverage = len(visible_needed_indices) / len(needed_indices) if needed_indices else 0
    return {
        "browseTileVisibleMedianMs": rnd(median(latencies)),
        "browseTileVisibleP95Ms": rnd(percentile(latencies, 95)),
        "browseTileVisibleCount": len(latencies),
        "browseTileNeededUniqueCount": len(needed_indices),
        "browseTileVisibleUniqueCount": len(visible_needed_indices),
        "browseTileVisibilityCoverage": rnd(coverage, 4),
    }


def latency_metrics(payload: dict[str, Any]) -> dict[str, Any]:
    evts = sorted(events(payload), key=lambda e: float(e.get("t", 0)))
    input_names = {"tap-forward", "tap-backward", "drag-commit", "programmatic-drag-forward-commit", "programmatic-drag-backward-commit", "programmatic-drag-commit", "tap-neighbor", "tap-tile"}
    visible = []
    visible_hits = []
    visible_misses = []
    settled = []
    eligible_inputs = 0
    negative_latency_count = 0
    dropped_inputs = 0
    for e in evts:
        if e.get("type") != "input" or e.get("name") not in input_names:
            continue
        eligible_inputs += 1
        t = float(e["t"])
        input_name = str(e.get("name") or "")
        pv = paired_mark_after(evts, t, "page-visible", input_name, e.get("index"), e.get("target"))
        ps = paired_settled_after(evts, t, input_name, e.get("index"), e.get("target"))
        if pv:
            visible_ms = (float(pv["t"]) - t) * 1000
            if visible_ms < 0:
                negative_latency_count += 1
            visible.append(visible_ms)
            # Hit/miss separation: a memory-hit page-visible measures wakeup
            # quantization of the client's input processing, while a miss
            # measures actual fetch+decode. Aggregating them together compares
            # different mechanisms across arms, especially in hot cache state.
            if pv.get("cacheHit") is True:
                visible_hits.append(visible_ms)
            elif pv.get("cacheHit") is False:
                visible_misses.append(visible_ms)
        else:
            # Survivorship bias accounting: inputs whose target never became
            # visible drop out of the latency distribution. Because slower
            # arms drop more late responses, dropping is itself a (negative)
            # performance signal and must be counted, not silently discarded.
            dropped_inputs += 1
        if ps:
            settled_ms = (float(ps["t"]) - t) * 1000
            if settled_ms < 0:
                negative_latency_count += 1
            settled.append(settled_ms)
    marks: dict[str, float] = {}
    for e in evts:
        if e.get("type") == "mark" and e.get("name") not in marks:
            try:
                marks[str(e.get("name"))] = float(e.get("t", 0))
            except Exception:
                pass
    start = marks.get("engine-ready", marks.get("harness-start"))
    decomposition = {}
    if start is not None:
        for name in ["engine-ready", "harness-start", "tree-loaded", "reader-opened", "image-bound", "page-visible", "reader-settled"]:
            if name in marks:
                decomposition[name + "Ms"] = rnd((marks[name] - start) * 1000)
    return {
        "inputToVisibleMedianMs": rnd(median(visible)),
        "inputToVisibleP95Ms": rnd(percentile(visible, 95)),
        "inputToVisibleCount": len(visible),
        "inputToVisibleHitMedianMs": rnd(median(visible_hits)),
        "inputToVisibleHitCount": len(visible_hits),
        "inputToVisibleMissMedianMs": rnd(median(visible_misses)),
        "inputToVisibleMissCount": len(visible_misses),
        "inputLatencyEligibleCount": eligible_inputs,
        "inputLatencyDroppedCount": dropped_inputs,
        "inputLatencyDroppedRatio": rnd(dropped_inputs / eligible_inputs, 4) if eligible_inputs else None,
        "negativeInputLatencyCount": negative_latency_count,
        "inputToSettledMedianMs": rnd(median(settled)),
        "inputToSettledP95Ms": rnd(percentile(settled, 95)),
        "inputToSettledCount": len(settled),
        "openDecomposition": decomposition,
    }


def position_stall_metrics(payload: dict[str, Any]) -> dict[str, Any]:
    """Renderer-independent hitch evidence from per-frame content positions.

    The display callback interval measures runloop pacing, not motion: a
    callback can fire every 8.33ms while the strip position never advances
    (SwiftUI's chase is driven by Task.sleep, not vsync). While an input
    demands motion, frames whose content position does not change are stalls
    no matter how regular the callback clock looks. The workload inputs are
    identical across arms, so the no-advance ratio is comparable even though
    legitimate inter-input pauses are included in it.
    """
    input_start, input_end = input_window_bounds(payload)
    frames = []
    for frame in payload.get("frames", []):
        if not isinstance(frame, dict) or frame.get("pos") is None:
            continue
        try:
            frames.append((float(frame.get("frameT") or frame.get("t", 0)), float(frame["pos"])))
        except Exception:
            continue
    if input_start is not None and input_end is not None:
        frames = [(t, pos) for t, pos in frames if input_start - 0.5 <= t <= input_end + 0.5]
    if len(frames) < 2:
        return {"positionStallFrameRatio": None, "positionStallFrameCount": 0, "positionSampleCount": len(frames)}
    stall = 0
    epsilon = 1e-4
    for (_, prev_pos), (_, cur_pos) in zip(frames, frames[1:]):
        if abs(cur_pos - prev_pos) < epsilon:
            stall += 1
    pairs = len(frames) - 1
    return {
        "positionStallFrameRatio": rnd(stall / pairs, 4) if pairs else None,
        "positionStallFrameCount": stall,
        "positionSampleCount": len(frames),
    }


def counter_metrics(payload: dict[str, Any]) -> dict[str, Any]:
    counters = payload.get("counters") or {}
    raw = {k: float(v) for k, v in counters.items() if isinstance(v, (int, float))}
    measured_payload = payload.get("measuredCounters")
    measured = {
        k: float(v) for k, v in (measured_payload or {}).items() if isinstance(v, (int, float))
    } if isinstance(measured_payload, dict) else raw

    # Hot-cache priming happens in the same process before the measured input
    # burst. Workload counters therefore use a post-input-burst baseline when
    # the artifact provides one; otherwise hot runs would report priming traffic
    # as if it were caused by the measured interaction. Correctness/integrity
    # failures remain process-wide: a decode/transport/cache-write failure before
    # the burst can still invalidate or distort the measured state.
    input_window_keys = {
        "imageNetworkBytes", "imageDiskHits", "imageMemoryHits", "cancelledRequests",
        "orphanedDecodes", "textureEvictions", "pinBlockedEvictions", "diskEvictions",
        "diskKeyCollisions", "networkImageLoadMsTotal", "unityNetworkDecodeMsTotal",
        "unityDiskDecodeMsTotal", "swiftuiDecodeMsTotal", "diskWriteMsTotal", "imageBytesBound",
    }
    correctness_keys = {"networkFailures", "imageDecodeFailures", "diskFailures", "diskWriteFailures"}
    keys = [
        "imageNetworkBytes", "imageDiskHits", "imageMemoryHits", "imageDecodeFailures",
        "networkFailures", "cancelledRequests", "orphanedDecodes", "textureEvictions",
        "pinBlockedEvictions", "diskEvictions", "diskFailures", "diskWriteFailures", "diskWriteDrainTimeouts", "diskKeyCollisions", "diskEntriesAtStart",
        "networkImageLoadMsTotal", "unityNetworkDecodeMsTotal", "unityDiskDecodeMsTotal", "swiftuiDecodeMsTotal",
        "diskWriteMsTotal", "physFootprintBytes", "imageBytesBound",
        "configuredDurationSec", "elapsedSinceHarnessStartSec", "elapsedSinceEngineReadySec",
        "managedLaunchArgCount", "nativeLaunchArgCount", "launchArgSourceNative",
        "viewportWidthPoints", "viewportHeightPoints",
        "browseColumns", "browseCellWidthPoints", "browseRowPitchPoints", "browseOverdrawRows",
    ]

    def selected(key: str) -> float:
        source = measured if key in input_window_keys and key not in correctness_keys else raw
        return source.get(key, 0)

    numeric = {k: selected(k) for k in keys}
    disk = numeric.get("imageDiskHits", 0)
    memory = numeric.get("imageMemoryHits", 0)
    failures = (raw.get("networkFailures", 0) + raw.get("imageDecodeFailures", 0)
        + raw.get("diskWriteFailures", 0) + raw.get("diskFailures", 0)
        + raw.get("diskWriteDrainTimeouts", 0))
    # Total demand is not directly logged for stock loads, so expose raw counts
    # rather than inventing a false hit-rate denominator.
    return {k: rnd(v, 3) for k, v in numeric.items() if k in raw or k in measured or k.startswith("image")} | {
        "cacheHitObservations": disk + memory,
        "failureObservations": failures,
        "counterWindowMeasured": isinstance(measured_payload, dict),
    }


def summarize_run(path: Path, forbid_simulator: bool = False) -> dict[str, Any]:
    payload = sanitize(json.loads(path.read_text(encoding="utf-8")))
    row = {
        "file": path.name,
        "client": payload.get("client"),
        "arm": payload.get("arm"),
        "scenario": payload.get("scenario"),
        "run": payload.get("run"),
        "device": payload.get("device"),
        "config": payload.get("config"),
        "final": payload.get("final", True),
    }
    if isinstance(row.get("run"), int) and row["run"] < 0:
        row["seed"] = True
    config = payload.get("config") if isinstance(payload.get("config"), dict) else {}
    row["cacheState"] = payload.get("cacheState") or config.get("cacheState") or "unspecified"
    row.update(frame_metrics(payload))
    row.update(latency_metrics(payload))
    row.update(browse_tile_metrics(payload))
    row.update(position_stall_metrics(payload))
    row["counters"] = counter_metrics(payload)
    raw_counter_payload = payload.get("counters") or {}
    row["rawCounters"] = {
        k: float(v) for k, v in raw_counter_payload.items() if isinstance(v, (int, float))
    } if isinstance(raw_counter_payload, dict) else {}

    event_names = {str(e.get("name")) for e in events(payload)}
    input_names = {str(e.get("name")) for e in events(payload) if e.get("type") == "input"}
    invalid = []
    if "boot-failed" in event_names or "fixture-validation-failed" in event_names:
        invalid.append("boot-or-fixture-validation-failed")
    if "browse-image-quiescence-timeout" in event_names:
        invalid.append("browse-image-quiescence-timeout")
    if "reader-image-quiescence-timeout" in event_names:
        invalid.append("reader-image-quiescence-timeout")
    if int(row.get("negativeInputLatencyCount") or 0) > 0:
        invalid.append("negative-input-latency")
    if int(row.get("receiptOrderViolations") or 0) > 0 or int(row.get("frameClockOrderViolations") or 0) > 0:
        invalid.append("frame-clock-ordering-violation")
    if "fixture-validation-ok" not in event_names:
        invalid.append("fixture-validation-missing")
    if int(row.get("frameCount") or 0) < 10:
        invalid.append("too-few-frame-samples")
    if int(row.get("inputWindowFrameCount") or 0) < 5:
        invalid.append("too-few-input-window-frame-samples")
    duration_sec = config.get("durationSec")
    if not isinstance(duration_sec, (int, float)) or float(duration_sec) <= 0:
        invalid.append("duration-config-missing")
    else:
        raw_for_duration = payload.get("counters") or {}
        elapsed = None
        if isinstance(raw_for_duration, dict):
            for key in ("elapsedSinceHarnessStartSec", "elapsedSinceEngineReadySec"):
                value = raw_for_duration.get(key)
                if isinstance(value, (int, float)):
                    elapsed = float(value)
                    break
        if elapsed is None:
            invalid.append("duration-elapsed-missing")
        elif elapsed < float(duration_sec) - 0.25:
            # A short artifact can end before the post-input settle/cache tail
            # that latency pairing and frame attribution depend on. Late
            # finalization is less harmful because input-window metrics are
            # explicitly scoped, so only premature truncation is invalid here.
            invalid.append("artifact-truncated-before-configured-duration")
    scenario = str(row.get("scenario") or "")
    if scenario.startswith("reader") or scenario == "memory-soak":
        if "reader-opened" not in event_names:
            invalid.append("reader-never-opened")
    if scenario == "browse-scroll" and "browse-content-ready" not in event_names:
        invalid.append("browse-content-never-ready")
    if scenario == "browse-scroll" and "browse-scroll-sweeps-complete" not in event_names:
        invalid.append("browse-scroll-sweeps-incomplete")
    cache_state_for_priming = str(row.get("cacheState") or "")
    if cache_state_for_priming == "hot":
        if scenario in {"reader-tap", "reader-swipe"} and "reader-hot-priming-complete" not in event_names:
            invalid.append("reader-hot-priming-incomplete")
        if scenario == "browse-scroll" and "browse-hot-priming-complete" not in event_names:
            invalid.append("browse-hot-priming-incomplete")
    elif "reader-hot-priming-complete" in event_names or "browse-hot-priming-complete" in event_names:
        invalid.append("unexpected-hot-priming-for-cache-state")
    if scenario == "browse-scroll":
        needed_unique = int(row.get("browseTileNeededUniqueCount") or 0)
        visible_unique = int(row.get("browseTileVisibleUniqueCount") or 0)
        if needed_unique <= 0:
            invalid.append("browse-tiles-never-needed-after-input")
        elif visible_unique < needed_unique:
            invalid.append(f"browse-tile-visibility-incomplete-{visible_unique}-of-{needed_unique}")
        sweep_input = next((e for e in events(payload) if e.get("type") == "input" and e.get("name") == "programmatic-scroll-sweeps"), None)
        sweep_complete = next((e for e in events(payload) if e.get("type") == "mark" and e.get("name") == "browse-scroll-sweeps-complete"), None)
        if sweep_input is not None and sweep_complete is not None:
            sweep_elapsed = float(sweep_complete.get("t", 0)) - float(sweep_input.get("t", 0))
            if abs(sweep_elapsed - 19.8) > 0.5:
                invalid.append(f"browse-scroll-sweep-duration-{sweep_elapsed:.3f}")
    if scenario == "reader-open":
        required_inputs = {"open-reader"}
    elif scenario == "browse-scroll":
        required_inputs = {"programmatic-scroll-sweeps"}
    elif scenario == "reader-swipe":
        required_inputs = {"programmatic-swipe-burst", "programmatic-drag-forward-begin"}
    elif scenario in {"reader-tap", "memory-soak"}:
        required_inputs = {"programmatic-tap-burst", "tap-forward"}
    else:
        required_inputs = set()
    if required_inputs and not (input_names & required_inputs):
        invalid.append("scenario-input-missing")
    input_list = [e for e in events(payload) if e.get("type") == "input"]

    def input_count(name: str) -> int:
        return sum(1 for e in input_list if e.get("name") == name)

    # The deterministic fixture is large enough for the complete programmed
    # workload. A short/truncated input sequence is not a comparable sample,
    # and exact-target pairing is part of the measurement schema rather than
    # an optional convenience.
    expected_counts = {
        "reader-open": {"open-reader": 1},
        "browse-scroll": {"programmatic-scroll-sweeps": 1},
        "reader-swipe": {"programmatic-swipe-burst": 1, "programmatic-drag-forward-begin": 10, "programmatic-drag-forward-commit": 10},
        "reader-tap": {"programmatic-tap-burst": 1, "tap-forward": 20},
        "memory-soak": {"programmatic-tap-burst": 1, "tap-forward": 100},
    }.get(scenario, {})
    for name, expected in expected_counts.items():
        if input_count(name) != expected:
            invalid.append(f"scenario-input-count-{name}-{input_count(name)}-expected-{expected}")
    if scenario in {"reader-tap", "memory-soak"}:
        if any(e.get("name") == "tap-forward" and e.get("target") is None for e in input_list):
            invalid.append("reader-input-target-missing")
    if scenario == "reader-swipe":
        if any(e.get("name") == "programmatic-drag-forward-commit" and e.get("target") is None for e in input_list):
            invalid.append("reader-input-target-missing")
    ordered_input_times = [float(e.get("t", 0)) for e in input_list]
    if any(b < a - 0.000001 for a, b in zip(ordered_input_times, ordered_input_times[1:])):
        invalid.append("input-event-ordering-violation")
    if scenario in {"reader-tap", "memory-soak"}:
        tap_times = [float(e.get("t", 0)) for e in input_list if e.get("name") == "tap-forward"]
        burst_times = [float(e.get("t", 0)) for e in input_list if e.get("name") == "programmatic-tap-burst"]
        tap_diffs = [b - a for a, b in zip(tap_times, tap_times[1:])]
        if burst_times and tap_times:
            tap_diffs.insert(0, tap_times[0] - burst_times[0])
        if any(abs(diff - 0.337) > 0.002 for diff in tap_diffs):
            invalid.append("tap-cadence-contract-violation")
    if scenario == "reader-swipe":
        begins = [e for e in input_list if e.get("name") == "programmatic-drag-forward-begin"]
        commits = [e for e in input_list if e.get("name") == "programmatic-drag-forward-commit"]
        drag_durations = []
        for begin, commit in zip(begins, commits):
            drag_durations.append(float(commit.get("t", 0)) - float(begin.get("t", 0)))
        if len(drag_durations) != 10 or any(abs(diff - 0.293) > 0.002 for diff in drag_durations):
            invalid.append("swipe-drag-cadence-contract-violation")
        post_commit_diffs = []
        for previous_commit, begin in zip(commits, begins[1:]):
            post_commit_diffs.append(float(begin.get("t", 0)) - float(previous_commit.get("t", 0)))
        if len(post_commit_diffs) != 9 or any(abs(diff - 0.517) > 0.002 for diff in post_commit_diffs):
            invalid.append("swipe-post-commit-cadence-contract-violation")
    input_start, input_end = input_window_bounds(payload)
    if input_start is not None and input_end is not None:
        tail_covered = False
        for frame in payload.get("frames", []):
            if not isinstance(frame, dict):
                continue
            try:
                frame_end = float(frame.get("frameT") or frame.get("t", -1))
                dt_sec = float(frame.get("dtMs", 0) or 0) / 1000.0
                explicit_start = frame.get("startT")
                frame_start = float(explicit_start) if explicit_start is not None else frame_end - dt_sec
            except Exception:
                continue
            if frame_start <= input_end and frame_end >= input_end - 0.05:
                tail_covered = True
                break
        if not tail_covered:
            invalid.append("input-window-tail-not-covered")
    cache_state = str(row.get("cacheState") or "")
    if cache_state not in {"cold", "warm", "hot"}:
        invalid.append("cache-state-missing-or-unknown")
    arm = str(row.get("arm") or "")
    valid_arms = {"swiftui-stock", "swiftui-optimized", "unity-parity", "unity-optimized"}
    if arm not in valid_arms:
        invalid.append("arm-missing-or-unknown")
    if scenario not in {"reader-open", "reader-tap", "reader-swipe", "browse-scroll", "memory-soak"}:
        invalid.append("scenario-missing-or-unknown")
    run_value = row.get("run")
    if not isinstance(run_value, int) or run_value == 0:
        invalid.append("run-index-missing-or-zero")
    client = str(row.get("client") or "")
    if client == "swiftui" and not arm.startswith("swiftui-"):
        invalid.append("client-arm-mismatch")
    if client == "unity" and not arm.startswith("unity-"):
        invalid.append("client-arm-mismatch")

    # The arm/config tuple is the pre-registered measurement contract, not
    # informational metadata. A launch-argument regression must invalidate the
    # artifact rather than silently measuring a different workload.
    numeric_contract = {
        "targetFrameRate": 120,
        "readerWidth": 1600,
        "thumbWidth": 400,
        "prefetchAhead": 8,
        "prefetchBehind": 3,
        "textureBudgetMiB": 384,
    }
    for key, expected in numeric_contract.items():
        if float(config.get(key) or -1) != float(expected):
            invalid.append(f"config-contract-{key}")
    expected_concurrency = 0 if arm in {"swiftui-stock", "unity-parity"} else 4
    concurrency_value = config.get("concurrency") if "concurrency" in config else -1
    if int(concurrency_value) != expected_concurrency:
        invalid.append("config-contract-concurrency")
    expected_disk = "optimized" in arm
    if bool(config.get("diskCache")) != expected_disk:
        invalid.append("config-contract-disk-cache")
    if bool(config.get("nativeVsync")) is not True or bool((row.get("device") or {}).get("nativeVsync")) is not True:
        invalid.append("native-vsync-clock-missing")
    if client == "unity":
        managed_args = float((raw_counter_payload.get("managedLaunchArgCount") if isinstance(raw_counter_payload, dict) else 0) or 0)
        native_args = float((raw_counter_payload.get("nativeLaunchArgCount") if isinstance(raw_counter_payload, dict) else 0) or 0)
        if max(managed_args, native_args) <= 1:
            invalid.append("unity-launch-arguments-missing")
    counters = row.get("counters") if isinstance(row.get("counters"), dict) else {}
    raw_counters = row.get("rawCounters") if isinstance(row.get("rawCounters"), dict) else {}
    viewport_width = float(counters.get("viewportWidthPoints") or 0)
    viewport_height = float(counters.get("viewportHeightPoints") or 0)
    if viewport_width <= 0 or viewport_height <= 0:
        invalid.append("viewport-geometry-missing")
    if scenario == "browse-scroll":
        columns = float(counters.get("browseColumns") or 0)
        cell_width = float(counters.get("browseCellWidthPoints") or 0)
        row_pitch = float(counters.get("browseRowPitchPoints") or 0)
        if columns != 3 or cell_width <= 0:
            invalid.append("browse-grid-geometry-contract-violation")
        elif abs(row_pitch - (cell_width * 1.5 + 8.0)) > 0.05:
            invalid.append("browse-row-pitch-contract-violation")
    disk_hits = float(counters.get("imageDiskHits") or 0)
    memory_hits = float(counters.get("imageMemoryHits") or 0)
    disk_entries_at_start = float(counters.get("diskEntriesAtStart") or 0)
    if not bool(counters.get("counterWindowMeasured")):
        # Especially for hot runs, cumulative process counters include the
        # unmeasured priming pass. Without a measured-input baseline the raw
        # network/cache numbers are causally unattributable.
        invalid.append("measured-counter-window-missing")
    network_failures = float(raw_counters.get("networkFailures") or 0)
    if network_failures > 0:
        # The controlled server/fixture is part of the measurement apparatus;
        # image traffic that failed to reach it is not a valid renderer sample.
        invalid.append("network-failures-present")
    decode_failures = float(raw_counters.get("imageDecodeFailures") or 0)
    if "optimized" in arm and decode_failures > 0:
        # The optimized contract receives normalized JPEG/PNG renditions. A
        # decode failure means the format boundary or disk-cache bytes were
        # wrong; treating the run as a clean UX/performance sample would hide
        # exactly the correctness regression the gate is meant to catch.
        invalid.append("optimized-decode-failures")
    disk_io_failures = (float(raw_counters.get("diskFailures") or 0)
        + float(raw_counters.get("diskWriteFailures") or 0)
        + float(raw_counters.get("diskWriteDrainTimeouts") or 0)
        + float(raw_counters.get("diskKeyCollisions") or 0))
    if "optimized" in arm and disk_io_failures > 0:
        invalid.append("optimized-disk-cache-io-failures")
    if not row.get("seed"):
        # Within-run hits cannot prove initial coldness: a cold browse pass may
        # legitimately write and then reuse its own compressed entries. Initial
        # occupancy is the cache-state signal; warm behavior still needs hits.
        if cache_state in {"cold", "hot"} and "optimized" in arm and disk_entries_at_start != 0:
            invalid.append("fresh-cache-state-contained-persisted-entries")
        if cache_state == "warm" and "optimized" in arm:
            if disk_entries_at_start <= 0:
                invalid.append("warm-cache-started-without-persisted-entries")
            if disk_hits <= 0:
                invalid.append("warm-cache-produced-no-disk-hits")
        if cache_state == "hot" and memory_hits <= 0:
            invalid.append("hot-cache-produced-no-memory-hits")
    # Build-configuration hygiene is part of the measurement contract, not
    # informational metadata. Optimization level dominates frame cost, so a
    # Debug/-Onone artifact must never pass as an authoritative measurement.
    # debugCompiled (SwiftUI) and developmentBuild (Unity) are compile-time
    # facts that cannot be misreported by launch arguments; the configuration
    # echo is the runner's own attestation.
    build_configuration = str(config.get("buildConfiguration") or "")
    if build_configuration != "Release":
        invalid.append(f"build-configuration-not-release-{build_configuration or 'missing'}")
    # Compile-fact presence is itself required: an artifact from a binary too
    # old to record the fact cannot prove what it was built as, and fail-open
    # here would exactly reproduce the "Debug passes as valid" defect class.
    if client == "swiftui":
        if "debugCompiled" not in config:
            invalid.append("swiftui-debug-compiled-fact-missing")
        elif bool(config.get("debugCompiled")):
            invalid.append("swiftui-debug-compiled-artifact")
    # Unity iOS simulator players are ALWAYS development builds (documented
    # platform constraint: the Development Build setting applies to physical
    # device targets only). Rejecting development unconditionally would make
    # every simulator harness artifact invalid, so the compile-time
    # simulatorBuilt fact scopes the rule to device-produced artifacts. The
    # inverse direction is covered by --forbid-simulator for the device matrix.
    if client == "unity":
        if "developmentBuild" not in config:
            invalid.append("unity-development-build-fact-missing")
        elif bool(config.get("developmentBuild")) and not bool(config.get("simulatorBuilt")):
            invalid.append("unity-development-build-artifact")
    # Device-matrix context: a simulator-built artifact can never be a valid
    # physical-device measurement, and an artifact that cannot prove either
    # way (missing compile-time fact) fails closed as well.
    if forbid_simulator:
        if "simulatorBuilt" not in config:
            invalid.append("simulator-built-fact-missing")
        elif bool(config.get("simulatorBuilt")):
            invalid.append("simulator-built-artifact-in-device-matrix")

    # Thermal/power pressure clamps display rate and scheduler behavior on
    # physical devices. It is invisible in frame data but dominates cross-arm
    # comparison, so pressured runs are invalid rather than noisy.
    device_info = row.get("device") if isinstance(row.get("device"), dict) else {}
    thermal_values = [device_info.get("thermalStateStart"), device_info.get("thermalStateEnd")]
    if any(not isinstance(v, (int, float)) for v in thermal_values):
        invalid.append("thermal-state-missing")
    elif max(float(v) for v in thermal_values if isinstance(v, (int, float))) >= 2:
        invalid.append("thermal-state-serious-or-critical")
    if device_info.get("lowPowerModeStart") is True or device_info.get("lowPowerModeEnd") is True:
        invalid.append("low-power-mode-enabled")
    elif not isinstance(device_info.get("lowPowerModeStart"), bool) or not isinstance(device_info.get("lowPowerModeEnd"), bool):
        invalid.append("low-power-mode-state-missing")

    # Latency survivorship: inputs whose target never became visible are a
    # negative performance signal, not missing data. If most inputs drop, the
    # surviving latency distribution describes only the fast tail and the run
    # cannot represent the arm. Lower drop ratios are still reported as a
    # metric so cross-arm asymmetry is visible in the aggregate.
    eligible = int(row.get("inputLatencyEligibleCount") or 0)
    dropped = int(row.get("inputLatencyDroppedCount") or 0)
    if eligible > 0 and dropped * 2 > eligible:
        invalid.append(f"input-latency-majority-dropped-{dropped}-of-{eligible}")

    row["valid"] = not invalid
    if invalid:
        row["invalidReasons"] = invalid
    return row


def validate_cross_artifact_consistency(rows: list[dict[str, Any]]) -> None:
    """Fail closed when arms did not measure the same logical viewport/grid.

    Geometry is controlled by the same physical device posture, not by a
    per-renderer constant. Per-artifact checks can prove presence, but only a
    cross-artifact check catches one arm drifting into landscape/safe-area or
    logical-unit geometry that differs from the control.
    """
    measured = [r for r in rows if not r.get("seed")]
    viewports = set()
    for row in measured:
        counters = row.get("counters") if isinstance(row.get("counters"), dict) else {}
        width = counters.get("viewportWidthPoints")
        height = counters.get("viewportHeightPoints")
        if isinstance(width, (int, float)) and isinstance(height, (int, float)) and width > 0 and height > 0:
            viewports.add((round(float(width), 2), round(float(height), 2)))
    if len(viewports) > 1:
        for row in measured:
            row["valid"] = False
            row.setdefault("invalidReasons", []).append("viewport-geometry-mismatch-across-arms")

    browse = [r for r in measured if r.get("scenario") == "browse-scroll"]
    # Columns are a structural integer property and must match exactly. Cell
    # width/pitch are float layout outputs: the two renderers round sub-pixel
    # insets differently (observed 0.024pt on-device — 0.02%, far below one
    # physical pixel and far below the rendition-size quantization step), so
    # exact equality false-rejects identical logical grids. The confound this
    # check exists for is structural — orientation/safe-area drift diverges
    # geometry by tens of percent — so a 1% relative tolerance preserves the
    # guard while ignoring layout-engine float noise. Pre-measurement harness
    # correction; no authoritative data existed when this was written.
    browse_geometry_rows: list[tuple[dict[str, Any], float, float, float]] = []
    for row in browse:
        counters = row.get("counters") if isinstance(row.get("counters"), dict) else {}
        width = counters.get("browseCellWidthPoints")
        pitch = counters.get("browseRowPitchPoints")
        columns = counters.get("browseColumns")
        if all(isinstance(v, (int, float)) for v in (width, pitch, columns)):
            browse_geometry_rows.append((row, float(columns), float(width), float(pitch)))

    def browse_mismatch() -> bool:
        if len(browse_geometry_rows) < 2:
            return False
        cols = {round(c, 3) for _, c, _, _ in browse_geometry_rows}
        if len(cols) > 1:
            return True
        widths = [w for _, _, w, _ in browse_geometry_rows]
        pitches =[p for _, _, _, p in browse_geometry_rows]
        for vals in (widths, pitches):
            base = min(vals)
            if base > 0 and (max(vals) - base) / base > 0.01:
                return True
        return False

    if browse_mismatch():
        for row in browse:
            row["valid"] = False
            row.setdefault("invalidReasons", []).append("browse-grid-geometry-mismatch-across-arms")


def aggregate(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    groups: dict[tuple[Any, Any, Any], list[dict[str, Any]]] = {}
    for row in rows:
        if row.get("seed") or not row.get("valid", True):
            continue
        groups.setdefault((row.get("arm"), row.get("scenario"), row.get("cacheState")), []).append(row)

    def values(rows_for_group: list[dict[str, Any]], key: str) -> list[float]:
        return [float(r[key]) for r in rows_for_group if isinstance(r.get(key), (int, float))]

    out = []
    for (arm, scenario, cache_state), rows_for_group in sorted(groups.items(), key=lambda x: (str(x[0][0]), str(x[0][1]), str(x[0][2]))):
        item: dict[str, Any] = {"arm": arm, "scenario": scenario, "cacheState": cache_state, "runs": len(rows_for_group)}
        for key in [
            "p50Ms", "p95Ms", "p99Ms", "maxMs", "missedVsyncEquivalents", "deadlineOverrunRate",
            "inputToVisibleMedianMs", "inputToVisibleP95Ms", "inputToSettledMedianMs", "inputToSettledP95Ms",
            "inputToVisibleHitMedianMs", "inputToVisibleMissMedianMs",
            "inputLatencyDroppedCount", "inputLatencyDroppedRatio",
            "positionStallFrameRatio",
            "browseTileVisibleMedianMs", "browseTileVisibleP95Ms",
            "inputWindowP95Ms", "inputWindowP99Ms", "inputWindowMissedVsyncEquivalents", "inputWindowMissedVsyncRate", "inputWindowDeadlineOverrunRate",
        ]:
            item[key + "MedianOfRuns"] = rnd(median(values(rows_for_group, key)))
        for ckey in ["imageNetworkBytes", "imageDiskHits", "imageMemoryHits", "imageDecodeFailures", "networkFailures", "orphanedDecodes", "physFootprintBytes"]:
            item[ckey + "MedianOfRuns"] = rnd(median(float(r["counters"].get(ckey, 0)) for r in rows_for_group))
        out.append(item)
    return out


# --- Pre-registered decision gates -----------------------------------------
# The gates below are the computation form of docs/.../2026-12-15-unity-ios-reader-poc-design.md.
# They exist so the verdict is produced by the summarizer rather than by a
# human reading medians after the fact. All cells are evaluated explicitly and
# combined with AND: a single unmeasured or failed cell makes the gate
# "unevaluated" rather than passed.

GATE_SCENARIOS = ["reader-open", "reader-tap", "reader-swipe", "browse-scroll"]
GATE_CACHE_STATES = ["cold", "warm", "hot"]


def cell_key(row: dict[str, Any]) -> tuple:
    return (str(row.get("arm")), str(row.get("scenario")), str(row.get("cacheState")))


def median_of_valid(rows: list[dict[str, Any]], key: str) -> float | None:
    vals = [float(r[key]) for r in rows
            if r.get("valid") and not r.get("seed") and isinstance(r.get(key), (int, float))]
    return median(vals)


def evaluate_gates(rows: list[dict[str, Any]]) -> dict[str, Any]:
    """Pre-registered gate computation over valid measured artifacts.

    Effects decomposition per scenario x cache-state cell:
      renderer effect  = unity-parity - swiftui-stock        (stock-like pipelines)
      pipeline effect  = swiftui-optimized - swiftui-stock   (SwiftUI only)
                     / unity-optimized - unity-parity        (Unity only)
      interaction      = difference of those differences
    "Improvement" for frame metrics means smaller values in the better arm.
    """
    by_cell: dict[tuple, list[dict[str, Any]]] = {}
    for row in rows:
        by_cell.setdefault(cell_key(row), []).append(row)

    def cell_median(arm: str, scenario: str, cache: str, key: str) -> float | None:
        return median_of_valid(by_cell.get((arm, scenario, cache), []), key)

    cells = []
    for scenario in GATE_SCENARIOS:
        for cache in GATE_CACHE_STATES:
            record: dict[str, Any] = {"scenario": scenario, "cacheState": cache}
            measured_any = False
            for metric in ("inputWindowMissedVsyncRate", "inputWindowP99Ms", "inputToVisibleMissMedianMs", "inputToVisibleMedianMs", "positionStallFrameRatio"):
                cell_vals = {}
                for arm in ("swiftui-stock", "swiftui-optimized", "unity-parity", "unity-optimized"):
                    v = cell_median(arm, scenario, cache, metric)
                    cell_vals[arm] = v
                    if v is not None:
                        measured_any = True
                record[metric] = cell_vals
            intervals = []
            for arm in ("swiftui-stock", "swiftui-optimized", "unity-parity", "unity-optimized"):
                for row in by_cell.get((arm, scenario, cache), []):
                    if row.get("valid") and isinstance(row.get("assumedFrameIntervalMs"), (int, float)):
                        intervals.append(float(row["assumedFrameIntervalMs"]))
            # All artifacts in a matrix come from the same device, so the
            # frame interval is a cell constant; the median merely tolerates
            # mixed-device debugging sessions without masking them.
            record["frameIntervalMs"] = rnd(percentile(intervals, 50) if intervals else None, 4)
            record["measured"] = measured_any
            # A cell only counts as complete when every arm contributed the
            # primary frame metric — otherwise gate arithmetic compares a
            # subset of arms and the verdict would shift with coverage rather
            # than with renderer behavior.
            primary = record.get("inputWindowMissedVsyncRate") or {}
            record["complete"] = all(isinstance(primary.get(arm), (int, float)) for arm in
                                     ("swiftui-stock", "swiftui-optimized", "unity-parity", "unity-optimized"))
            cells.append(record)

    def improvement(cell: dict[str, Any], metric: str, better_arm: str, baseline_arm: str) -> float | None:
        """Fractional reduction of `metric` in better_arm vs baseline_arm.

        Zero baselines are defined explicitly because frame metrics can sit at
        the zero floor: both-zero means no effect (0.0), while a zero baseline
        with a nonzero better arm is a regression, clamped to -1.0.
        """
        vals = cell.get(metric) or {}
        base = vals.get(baseline_arm)
        better = vals.get(better_arm)
        if not isinstance(base, (int, float)) or not isinstance(better, (int, float)):
            return None
        if base <= 0:
            if better <= 0:
                return 0.0
            return -1.0
        return (base - better) / base

    # Gate 1 (performance): unity-optimized vs swiftui-stock — missed-vsync
    # rate reduced by >= 50% AND input-window p99 within 2 frame intervals
    # at the device's hardware maximum frame rate in every measured
    # reader/browse cell (33.3ms on fixed-60Hz hardware, 16.7ms on ProMotion).
    g1_cells = []
    for cell in cells:
        if not cell["complete"]:
            continue
        red = improvement(cell, "inputWindowMissedVsyncRate", "unity-optimized", "swiftui-stock")
        uo_p99 = (cell.get("inputWindowP99Ms") or {}).get("unity-optimized")
        interval = cell.get("frameIntervalMs")
        g1_cells.append({
            "scenario": cell["scenario"], "cacheState": cell["cacheState"],
            "missedVsyncReduction": rnd(red, 4) if red is not None else None,
            "unityOptimizedP99Ms": uo_p99,
            "frameIntervalMs": interval,
            "p99BoundMs": rnd(2.0 * float(interval), 3) if isinstance(interval, (int, float)) else None,
            "pass": bool(red is not None and red >= 0.5 and isinstance(uo_p99, (int, float))
                         and isinstance(interval, (int, float))
                         and uo_p99 <= 2.0 * float(interval)),
        })

    # Gate 2 (attribution): unity-optimized vs swiftui-optimized — >= 30%
    # improvement in p99 OR input->visible miss median. Hot cache-state is
    # excluded from the latency term by design: hit-dominated page-visible
    # latency measures wakeup quantization of input processing, not loading.
    g2_cells = []
    for cell in cells:
        if not cell["complete"]:
            continue
        p99_imp = improvement(cell, "inputWindowP99Ms", "unity-optimized", "swiftui-optimized")
        lat_imp = None if cell["cacheState"] == "hot" else improvement(cell, "inputToVisibleMissMedianMs", "unity-optimized", "swiftui-optimized")
        passed = (p99_imp is not None and p99_imp >= 0.3) or (lat_imp is not None and lat_imp >= 0.3)
        g2_cells.append({
            "scenario": cell["scenario"], "cacheState": cell["cacheState"],
            "p99Improvement": rnd(p99_imp, 4) if p99_imp is not None else None,
            "latencyMissImprovement": rnd(lat_imp, 4) if lat_imp is not None else None,
            "pass": bool(passed),
        })

    # Gate 3 (ablation sanity): pipeline effect inside Unity. If unity-optimized
    # does not improve over unity-parity, the optimized pipeline policy is not
    # what helps in Unity — so any advantage of unity-optimized over the SwiftUI
    # control is attributable to the renderer/runtime instead. The inverse
    # reading in an earlier draft of the design document was wrong.
    g3_cells = []
    for cell in cells:
        if not cell["complete"]:
            continue
        pipe_imp = improvement(cell, "inputWindowMissedVsyncRate", "unity-optimized", "unity-parity")
        attribution = None
        if pipe_imp is not None:
            attribution = "pipeline-policy" if pipe_imp > 0 else "renderer-runtime"
        g3_cells.append({
            "scenario": cell["scenario"], "cacheState": cell["cacheState"],
            "pipelineImprovementWithinUnity": rnd(pipe_imp, 4) if pipe_imp is not None else None,
            "attribution": attribution,
        })

    measured_count = sum(1 for c in cells if c["measured"])
    complete_count = sum(1 for c in cells if c["complete"])

    def verdict(cell_passes: list[bool]) -> str:
        # Fail-closed on coverage: a verdict is only meaningful when every
        # pre-registered scenario x cache-state cell has complete four-arm
        # data. Partial matrices are reported as diagnostics, never verdicts.
        if complete_count < len(cells) or not cell_passes or len(cell_passes) < len(cells):
            return "unevaluated"
        return "pass" if all(cell_passes) else "fail"

    g1_passes = [c["pass"] for c in g1_cells]
    g2_passes = [c["pass"] for c in g2_cells]
    return {
        "performanceGate": {"verdict": verdict(g1_passes), "cells": g1_cells,
                            "rule": "unity-optimized vs swiftui-stock: missed-vsync reduction >= 50% AND unity-optimized input-window p99 <= 2 frame intervals at device hardware max Hz, all measured cells"},
        "attributionGate": {"verdict": verdict(g2_passes), "cells": g2_cells,
                            "rule": "unity-optimized vs swiftui-optimized: >= 30% improvement in input-window p99 OR input-to-visible miss median (hot excluded from latency), any measured cell consistent — AND across cells"},
        "ablationSanity": {"cells": g3_cells,
                           "rule": "no improvement of unity-optimized over unity-parity attributes the effect to renderer/runtime rather than pipeline policy"},
        "measuredCellCount": measured_count,
        "completeCellCount": complete_count,
        "totalCellCount": len(cells),
    }


def markdown(rows: list[dict[str, Any]], agg: list[dict[str, Any]], gates: dict[str, Any] | None = None) -> str:
    lines = [
        "# Unity/SwiftUI reader PoC perf summary",
        "",
        "Artifacts are fixture-only and path-redacted. `display callback interval` is a CADisplayLink/display-callback approximation, not proof of exact Metal present timing.",
        "",
        "## Aggregate by arm/scenario (median of runs)",
        "",
        "| arm | scenario | cache | runs | input-frame p95 ms | input-frame p99 ms | input missed-vsync rate | input→visible med ms | network bytes | disk hits | memory hits | decode failures |",
        "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for r in agg:
        lines.append(
            f"| {r.get('arm')} | {r.get('scenario')} | {r.get('cacheState')} | {r.get('runs')} | {r.get('inputWindowP95MsMedianOfRuns')} | {r.get('inputWindowP99MsMedianOfRuns')} | "
            f"{r.get('inputWindowMissedVsyncRateMedianOfRuns')} | {r.get('inputToVisibleMedianMsMedianOfRuns')} | "
            f"{r.get('imageNetworkBytesMedianOfRuns')} | {r.get('imageDiskHitsMedianOfRuns')} | {r.get('imageMemoryHitsMedianOfRuns')} | {r.get('imageDecodeFailuresMedianOfRuns')} |"
        )
    lines += [
        "",
        "Hit/miss note: `input→visible` medians mix two mechanisms. The hit/miss split below separates memory-hit wakeup latency from miss (fetch+decode) latency; hot cache-state hit latency measures input-processing quantization, not loading, and is excluded from the attribution gate's latency term.",
        "",
        "| arm | scenario | cache | hit med ms | miss med ms | dropped inputs ratio | position stall ratio |",
        "|---|---|---|---:|---:|---:|---:|",
    ]
    for r in agg:
        lines.append(
            f"| {r.get('arm')} | {r.get('scenario')} | {r.get('cacheState')} | {r.get('inputToVisibleHitMedianMsMedianOfRuns')} | {r.get('inputToVisibleMissMedianMsMedianOfRuns')} | "
            f"{r.get('inputLatencyDroppedRatioMedianOfRuns')} | {r.get('positionStallFrameRatioMedianOfRuns')} |"
        )
    if gates:
        lines += ["", "## Pre-registered gates", ""]
        perf_gate = gates.get("performanceGate") or {}
        attr_gate = gates.get("attributionGate") or {}
        lines.append(f"1. performance gate: **{perf_gate.get('verdict', 'unevaluated')}** — {perf_gate.get('rule', '')}")
        lines.append(f"2. attribution gate: **{attr_gate.get('verdict', 'unevaluated')}** — {attr_gate.get('rule', '')}")
        lines.append(f"3. ablation sanity: {(gates.get('ablationSanity') or {}).get('rule', '')}")
        lines.append("")
        lines.append(f"measured cells: {gates.get('measuredCellCount', 0)} of {gates.get('totalCellCount', 0)} (scenario × cache-state). A gate is `unevaluated` until every cell has valid artifacts in all four arms; evaluation happens only over valid measured runs.")
        lines.append("")
        lines.append("| gate cell | scenario | cache | reduction/improvement | verdict |")
        lines.append("|---|---|---|---:|---|")
        for cell in perf_gate.get("cells", []):
            lines.append(f"| performance | {cell.get('scenario')} | {cell.get('cacheState')} | missed-vsync reduction {cell.get('missedVsyncReduction')}, p99 {cell.get('unityOptimizedP99Ms')}ms | {'pass' if cell.get('pass') else 'fail'} |")
        for cell in attr_gate.get("cells", []):
            lines.append(f"| attribution | {cell.get('scenario')} | {cell.get('cacheState')} | p99 {cell.get('p99Improvement')}, latency-miss {cell.get('latencyMissImprovement')} | {'pass' if cell.get('pass') else 'fail'} |")
        for cell in (gates.get("ablationSanity") or {}).get("cells", []):
            lines.append(f"| ablation | {cell.get('scenario')} | {cell.get('cacheState')} | pipeline improvement within unity {cell.get('pipelineImprovementWithinUnity')} | {cell.get('attribution') or 'unevaluated'} |")
        lines.append("")
    lines += ["", "## Runs", "", "| file | arm | scenario | cache | valid | invalid reasons | frames | p95 ms | p99 ms | input→visible med ms |", "|---|---|---|---|---:|---|---:|---:|---:|---:|"]
    for r in rows:
        reasons = ",".join(str(x) for x in r.get("invalidReasons", [])) or ""
        lines.append(
            f"| {r.get('file')} | {r.get('arm')} | {r.get('scenario')} | {r.get('cacheState')} | {r.get('valid')} | {reasons} | {r.get('frameCount')} | {r.get('p95Ms')} | {r.get('p99Ms')} | {r.get('inputToVisibleMedianMs')} |"
        )
    lines.append("")
    return "\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--forbid-simulator", action="store_true", help="device-matrix context: invalidate simulator-built artifacts (they can never be physical-device measurements)")
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    files = sorted(args.directory.glob("*.json"))
    files = [
        p for p in files
        if p.name not in {"summary.json"}
        and (p.name.startswith("swiftui-") or p.name.startswith("unity-"))
        and "__run" in p.name
    ]
    rows = []
    skipped = []
    for path in files:
        try:
            rows.append(summarize_run(path, forbid_simulator=getattr(args, "forbid_simulator", False)))
        except Exception as exc:
            skipped.append({"file": path.name, "error": str(exc)})
    validate_cross_artifact_consistency(rows)
    agg = aggregate(rows)
    gates = evaluate_gates(rows)
    result = {"runs": rows, "aggregate": agg, "gates": gates, "skipped": skipped}
    (args.directory / "summary.json").write_text(json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (args.directory / "summary.md").write_text(markdown(rows, agg, gates), encoding="utf-8")
    valid_measured = [r for r in rows if r.get("valid") and not r.get("seed")]
    print(f"wrote {args.directory / 'summary.md'} ({len(rows)} runs, {len(valid_measured)} valid measured, {len(skipped)} skipped)")
    if not valid_measured:
        raise SystemExit(3)


if __name__ == "__main__":
    main()
