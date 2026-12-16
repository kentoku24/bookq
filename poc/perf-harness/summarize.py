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


def frame_metrics(payload: dict[str, Any]) -> dict[str, Any]:
    frames = [f for f in payload.get("frames", []) if isinstance(f, dict)]
    dts = [float(f.get("dtMs", 0)) for f in frames if float(f.get("dtMs", 0) or 0) > 0]
    hz = float((payload.get("device") or {}).get("refreshHz") or 0)
    if hz <= 0:
        hz = float((payload.get("config") or {}).get("targetFrameRate") or 60)
    out = frame_stats(dts, hz)

    # Decision metrics are scoped to the deterministic input window rather
    # than diluted by launch/idle frames. Window end uses the last discrete
    # input when present; browse has one burst-start event for a fixed 20s
    # sweep sequence, so its window is scenario-derived.
    evts = sorted(events(payload), key=lambda e: float(e.get("t", 0)))
    inputs = [e for e in evts if e.get("type") == "input"]
    scenario = str(payload.get("scenario") or "")

    def input_start() -> float | None:
        if not inputs:
            return None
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
        if preferred:
            for e in inputs:
                if e.get("name") in preferred:
                    return float(e.get("t", 0))
        return float(inputs[0].get("t", 0))

    start = input_start()
    if start is not None:
        if scenario == "browse-scroll":
            end = start + 20.5
        elif scenario == "reader-open":
            end = start + 4.0
        else:
            end = max(float(e.get("t", 0)) for e in inputs if float(e.get("t", 0)) >= start) + 1.0
        window_dts = [
            float(f.get("dtMs", 0)) for f in frames
            if float(f.get("dtMs", 0) or 0) > 0 and start <= float(f.get("t", -1)) <= end
        ]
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
            first = sorted(exact, key=lambda e: float(e.get("t", 0)))[0]
            latencies.append((float(first.get("t", 0)) - tn) * 1000)
    return {
        "browseTileVisibleMedianMs": rnd(median(latencies)),
        "browseTileVisibleP95Ms": rnd(percentile(latencies, 95)),
        "browseTileVisibleCount": len(latencies),
    }


def latency_metrics(payload: dict[str, Any]) -> dict[str, Any]:
    evts = sorted(events(payload), key=lambda e: float(e.get("t", 0)))
    input_names = {"tap-forward", "tap-backward", "drag-commit", "programmatic-drag-forward-commit", "programmatic-drag-backward-commit", "programmatic-drag-commit", "tap-neighbor", "tap-tile"}
    visible = []
    settled = []
    for e in evts:
        if e.get("type") != "input" or e.get("name") not in input_names:
            continue
        t = float(e["t"])
        input_name = str(e.get("name") or "")
        pv = paired_mark_after(evts, t, "page-visible", input_name, e.get("index"))
        ps = paired_settled_after(evts, t, input_name, e.get("index"))
        if pv:
            visible.append((float(pv["t"]) - t) * 1000)
        if ps:
            settled.append((float(ps["t"]) - t) * 1000)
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
        "inputToSettledMedianMs": rnd(median(settled)),
        "inputToSettledP95Ms": rnd(percentile(settled, 95)),
        "inputToSettledCount": len(settled),
        "openDecomposition": decomposition,
    }


def counter_metrics(payload: dict[str, Any]) -> dict[str, Any]:
    counters = payload.get("counters") or {}
    numeric = {k: float(v) for k, v in counters.items() if isinstance(v, (int, float))}
    disk = numeric.get("imageDiskHits", 0)
    memory = numeric.get("imageMemoryHits", 0)
    failures = numeric.get("networkFailures", 0) + numeric.get("imageDecodeFailures", 0) + numeric.get("diskWriteFailures", 0) + numeric.get("diskFailures", 0)
    # Total demand is not directly logged for stock loads, so expose raw counts
    # rather than inventing a false hit-rate denominator.
    keys = [
        "imageNetworkBytes", "imageDiskHits", "imageMemoryHits", "imageDecodeFailures",
        "networkFailures", "cancelledRequests", "orphanedDecodes", "textureEvictions",
        "pinBlockedEvictions", "diskEvictions", "diskFailures", "diskWriteFailures", "unityDecodeMsTotal", "swiftuiDecodeMsTotal",
        "diskWriteMsTotal", "physFootprintBytes", "imageBytesBound",
    ]
    return {k: rnd(numeric.get(k, 0), 3) for k in keys if k in numeric or k.startswith("image")} | {
        "cacheHitObservations": disk + memory,
        "failureObservations": failures,
    }


def summarize_run(path: Path) -> dict[str, Any]:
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
    row.update(frame_metrics(payload))
    row.update(latency_metrics(payload))
    row.update(browse_tile_metrics(payload))
    row["counters"] = counter_metrics(payload)

    event_names = {str(e.get("name")) for e in events(payload)}
    input_names = {str(e.get("name")) for e in events(payload) if e.get("type") == "input"}
    invalid = []
    if "boot-failed" in event_names or "fixture-validation-failed" in event_names:
        invalid.append("boot-or-fixture-validation-failed")
    if int(row.get("frameCount") or 0) < 10:
        invalid.append("too-few-frame-samples")
    if int(row.get("inputWindowFrameCount") or 0) < 5:
        invalid.append("too-few-input-window-frame-samples")
    scenario = str(row.get("scenario") or "")
    if scenario.startswith("reader") or scenario == "memory-soak":
        if "reader-opened" not in event_names:
            invalid.append("reader-never-opened")
    if scenario == "browse-scroll" and "browse-content-ready" not in event_names:
        invalid.append("browse-content-never-ready")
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
    row["valid"] = not invalid
    if invalid:
        row["invalidReasons"] = invalid
    return row


def aggregate(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    groups: dict[tuple[Any, Any], list[dict[str, Any]]] = {}
    for row in rows:
        if row.get("seed") or not row.get("valid", True):
            continue
        groups.setdefault((row.get("arm"), row.get("scenario")), []).append(row)

    def values(key: str) -> list[float]:
        return [float(r[key]) for r in rows_for_group if isinstance(r.get(key), (int, float))]

    out = []
    for (arm, scenario), rows_for_group in sorted(groups.items(), key=lambda x: (str(x[0][0]), str(x[0][1]))):
        item: dict[str, Any] = {"arm": arm, "scenario": scenario, "runs": len(rows_for_group)}
        for key in [
            "p50Ms", "p95Ms", "p99Ms", "maxMs", "missedVsyncEquivalents", "deadlineOverrunRate",
            "inputToVisibleMedianMs", "inputToVisibleP95Ms", "inputToSettledMedianMs", "inputToSettledP95Ms",
            "browseTileVisibleMedianMs", "browseTileVisibleP95Ms",
            "inputWindowP95Ms", "inputWindowP99Ms", "inputWindowMissedVsyncEquivalents", "inputWindowMissedVsyncRate", "inputWindowDeadlineOverrunRate",
        ]:
            item[key + "MedianOfRuns"] = rnd(median(values(key)))
        for ckey in ["imageNetworkBytes", "imageDiskHits", "imageMemoryHits", "imageDecodeFailures", "networkFailures", "orphanedDecodes", "physFootprintBytes"]:
            item[ckey + "MedianOfRuns"] = rnd(median(float(r["counters"].get(ckey, 0)) for r in rows_for_group))
        out.append(item)
    return out


def markdown(rows: list[dict[str, Any]], agg: list[dict[str, Any]]) -> str:
    lines = [
        "# Unity/SwiftUI reader PoC perf summary",
        "",
        "Artifacts are fixture-only and path-redacted. `display callback interval` is a CADisplayLink/display-callback approximation, not proof of exact Metal present timing.",
        "",
        "## Aggregate by arm/scenario (median of runs)",
        "",
        "| arm | scenario | runs | input-frame p95 ms | input-frame p99 ms | input missed-vsync rate | input→visible med ms | network bytes | disk hits | memory hits | decode failures |",
        "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for r in agg:
        lines.append(
            f"| {r.get('arm')} | {r.get('scenario')} | {r.get('runs')} | {r.get('inputWindowP95MsMedianOfRuns')} | {r.get('inputWindowP99MsMedianOfRuns')} | "
            f"{r.get('inputWindowMissedVsyncRateMedianOfRuns')} | {r.get('inputToVisibleMedianMsMedianOfRuns')} | "
            f"{r.get('imageNetworkBytesMedianOfRuns')} | {r.get('imageDiskHitsMedianOfRuns')} | {r.get('imageMemoryHitsMedianOfRuns')} | {r.get('imageDecodeFailuresMedianOfRuns')} |"
        )
    lines += ["", "## Runs", "", "| file | arm | scenario | valid | frames | p95 ms | p99 ms | input→visible med ms |", "|---|---|---|---:|---:|---:|---:|---:|"]
    for r in rows:
        lines.append(
            f"| {r.get('file')} | {r.get('arm')} | {r.get('scenario')} | {r.get('valid')} | {r.get('frameCount')} | {r.get('p95Ms')} | {r.get('p99Ms')} | {r.get('inputToVisibleMedianMs')} |"
        )
    lines.append("")
    return "\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser()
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
            rows.append(summarize_run(path))
        except Exception as exc:
            skipped.append({"file": path.name, "error": str(exc)})
    agg = aggregate(rows)
    result = {"runs": rows, "aggregate": agg, "skipped": skipped}
    (args.directory / "summary.json").write_text(json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (args.directory / "summary.md").write_text(markdown(rows, agg), encoding="utf-8")
    valid_measured = [r for r in rows if r.get("valid") and not r.get("seed")]
    print(f"wrote {args.directory / 'summary.md'} ({len(rows)} runs, {len(valid_measured)} valid measured, {len(skipped)} skipped)")
    if not valid_measured:
        raise SystemExit(3)


if __name__ == "__main__":
    main()
