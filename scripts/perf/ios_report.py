#!/usr/bin/env python3
"""Build and gate native-iOS tile UX performance reports.

The report consumes two plain artifact families:
* XCTest metrics extracted from an .xcresult bundle
* in-app perf JSONL sessions copied out of the app data container

It writes a self-contained HTML report, a Markdown summary, machine-readable
summary JSON, and sanitized raw copies suitable for CI artifact upload.
"""
import argparse
import hashlib
import html
import json
import math
import os
import re
import shutil
import subprocess
import sys
import platform
import time
from pathlib import Path

SPANS = [
    "bookq.ux.initialGrid",
    "bookq.ux.browseDrilldown",
    "bookq.ux.readerOpen",
    "bookq.ux.readerPageTurn",
    "bookq.ux.pageTurnFirstImage",
    "bookq.ux.imageCoverLoad",
    "bookq.ux.imagePageLoad",
    "bookq.ux.libraryTreeLoad",
    "bookq.ux.visibilityRefresh",
    "bookq.ux.bootProbe",
    "bookq.ux.connectivityProbe",
]
DIAGNOSTIC_PREFIXES = ("browse.levelQuery", "browse.selfTiles", "browse.leafPaths")
FIXTURE = "ios-perf-v1"
SENSITIVE_KEYS = {"path", "folder", "target", "url", "key", "tile", "work", "leaf"}
UUID_SUFFIX = re.compile(r"-[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$")

METRICS = {
    "initialGrid.duration_ms": {
        "label": "initial grid", "span": "bookq.ux.initialGrid", "scenario": "initial-grid",
    },
    "drilldown.duration_ms": {
        "label": "drilldown", "span": "bookq.ux.browseDrilldown", "scenario": "drilldown",
        "xctest": "bookq.ux.browseDrilldown",
    },
    "readerOpen.duration_ms": {
        "label": "reader open", "span": "bookq.ux.readerOpen", "scenario": "reader-open",
        "xctest": "bookq.ux.readerOpen",
    },
    "coverLoad.duration_ms": {
        "label": "cold cover load", "span": "bookq.ux.imageCoverLoad", "scenario": "cover-load",
    },
    "pageTurn.duration_ms": {
        "label": "reader page turn", "span": "bookq.ux.readerPageTurn", "scenario": "page-turn",
    },
    "pageTurnFirstImage.duration_ms": {
        "label": "page turn first image", "span": "bookq.ux.pageTurnFirstImage", "scenario": "page-turn",
    },
}


def git_value(args):
    try:
        return subprocess.check_output(["git"] + args, text=True,
                                       stderr=subprocess.DEVNULL).strip()
    except Exception:
        return "unknown"


def environment_metadata(server_kind):
    try:
        xcode = subprocess.check_output(["xcodebuild", "-version"], text=True,
                                        stderr=subprocess.DEVNULL).splitlines()[0].strip()
    except Exception:
        xcode = "unknown"
    return {
        "commit": os.environ.get("GITHUB_SHA") or git_value(["rev-parse", "HEAD"]),
        "branch": os.environ.get("GITHUB_HEAD_REF") or os.environ.get("GITHUB_REF_NAME") or git_value(["branch", "--show-current"]),
        "xcode": xcode,
        "hostOS": platform.platform(),
        "serverKind": server_kind,
    }


def pct(values, q):
    if not values:
        return None
    xs = sorted(values)
    rank = max(1, min(len(xs), math.ceil(q / 100 * len(xs))))
    return xs[rank - 1]


def stats(values):
    values = [float(v) for v in values]
    if not values:
        return {"count": 0}
    return {
        "count": len(values),
        "mean": sum(values) / len(values),
        "min": min(values),
        "p50": pct(values, 50),
        "p90": pct(values, 90),
        "max": max(values),
    }


def read_jsonl(path):
    rows = []
    try:
        for line in Path(path).read_text(encoding="utf-8").splitlines():
            if line.strip():
                rows.append(json.loads(line))
    except FileNotFoundError:
        pass
    return rows


def sha12(value):
    return "sha256:" + hashlib.sha256(str(value).encode("utf-8")).hexdigest()[:12]


def sanitize_obj(value, key=None):
    """Defense-in-depth redaction for report artifacts.

    The app redacts live paths before writing JSONL. The reporter applies the
    same rule again so a future instrumentation mistake cannot turn an HTML
    artifact or raw copy into a live-library leak.
    """
    if isinstance(value, dict):
        return {k: sanitize_obj(v, k) for k, v in value.items()}
    if isinstance(value, list):
        return [sanitize_obj(v, key) for v in value]
    if isinstance(value, str) and key and key.lower() in SENSITIVE_KEYS:
        return value if value.startswith("sha256:") else sha12(value)
    return value


def scenario_name(session_id):
    return UUID_SUFFIX.sub("", str(session_id or "unknown")) or "unknown"


def load_sessions(root):
    """Load session records from an app container or extracted session tree."""
    root = Path(root)
    candidates = []
    if (root / "Library/Application Support/perf").is_dir():
        candidates = sorted((root / "Library/Application Support/perf").iterdir())
    elif (root / "events.jsonl").exists():
        candidates = [root]
    else:
        candidates = sorted(root.rglob("events.jsonl"))

    records = []
    for item in candidates:
        session = item if item.is_dir() else item.parent
        events_path = session / "events.jsonl"
        if not events_path.exists():
            continue
        events = [sanitize_obj(e) for e in read_jsonl(events_path)]
        frames = read_jsonl(session / "frames.jsonl")
        meta_file = session / "session.json"
        meta = {}
        if meta_file.exists():
            try:
                meta = json.loads(meta_file.read_text())
            except Exception:
                meta = {}
        meta = sanitize_obj(meta)
        meta.setdefault("sessionID", session.name)
        meta["scenario"] = scenario_name(meta["sessionID"])
        meta["eventCount"] = len(events)
        meta["frameCount"] = len(frames)
        records.append({
            "session": session, "events": events, "frames": frames, "meta": meta,
        })
    return records


def aggregate_events(events, frames, max_refresh_hz=None):
    spans = {}
    for name in SPANS:
        vals = [e.get("durationMs") for e in events
                if e.get("type") == "span" and e.get("name") == name
                and e.get("durationMs") is not None
                and e.get("meta", {}).get("outcome") not in ("cancelled", "failed")]
        spans[name] = stats(vals)
    diagnostics = {}
    for e in events:
        name = e.get("name", "")
        if e.get("type") in ("measure", "mark") and (
                name.startswith(DIAGNOSTIC_PREFIXES) or "Cache" in name or "Deduped" in name):
            diagnostics.setdefault(name, []).append(e.get("durationMs", 0.0))
    diagnostics = {k: stats(v) for k, v in sorted(diagnostics.items())}

    all_dt = [f.get("dtMs", 0) for f in frames]
    scroll_dt = [f.get("dtMs", 0) for f in frames if f.get("scroll")]
    scroll_stats = stats(scroll_dt)
    # Expected frame interval comes from the display's max refresh rate when
    # recorded. Falling back to the session's measured p50 lets a slow UI
    # redefine its own deadline; using the max refresh rate keeps 120Hz
    # budgets honest even when the app only reaches 60Hz.
    if max_refresh_hz and float(max_refresh_hz) > 0:
        expected_frame = 1000.0 / float(max_refresh_hz)
    else:
        expected_frame = max(1.0, scroll_stats.get("p50") or 16.7)
    hitch_threshold = expected_frame * 1.5
    hitches = [v for v in scroll_dt if v > hitch_threshold]
    hitch_ms = sum(max(0, v - expected_frame) for v in hitches)
    scroll_total = sum(scroll_dt)
    frame_summary = {
        "frames": len(frames),
        "all": stats(all_dt),
        "scroll": scroll_stats,
        "maxRefreshHz": int(max_refresh_hz) if max_refresh_hz else None,
        "expectedFrameMs": expected_frame,
        "hitchThresholdMs": hitch_threshold,
        "scrollHitchCount": len(hitches),
        "scrollHitchMs": hitch_ms,
        "scrollHitchTimeRatio": hitch_ms / scroll_total if scroll_total else None,
    }
    return {"spans": spans, "diagnostics": diagnostics, "frames": frame_summary}


def aggregate_records(records):
    all_events = [e for r in records for e in r["events"]]
    all_frames = [f for r in records for f in r["frames"]]
    by_scenario = {}
    for r in records:
        scenario = r["meta"]["scenario"]
        bucket = by_scenario.setdefault(scenario, {"events": [], "frames": [], "sessions": 0})
        bucket["events"].extend(r["events"])
        bucket["frames"].extend(r["frames"])
        bucket["sessions"] += 1
    def refresh_rate(rows):
        hz = [int(r["meta"].get("maxRefreshHz") or 0) for r in rows]
        hz = [v for v in hz if v > 0]
        return max(hz) if hz else None

    scenario_records_map = {}
    for r in records:
        scenario_records_map.setdefault(r["meta"]["scenario"], []).append(r)
    return {
        "all": aggregate_events(all_events, all_frames, refresh_rate(records)),
        "byScenario": {
            name: {**aggregate_events(
                v["events"], v["frames"],
                refresh_rate(scenario_records_map.get(name, []))),
                "sessions": v["sessions"]}
            for name, v in sorted(by_scenario.items())
        },
    }


def flatten_metric_nodes(node, out, path):
    if isinstance(node, dict):
        if "displayName" in node and ("measurements" in node or "measurement" in node):
            item = dict(node)
            item["testPath"] = "/".join(path)
            out.append(item)
        name = node.get("name") or node.get("testName") or node.get("displayName")
        next_path = path + ([str(name)] if name else [])
        for key in ("children", "metrics", "tests", "testNodes", "summaries", "values", "testRuns"):
            val = node.get(key)
            if isinstance(val, list):
                for child in val:
                    flatten_metric_nodes(child, out, next_path)
            elif isinstance(val, dict):
                flatten_metric_nodes(val, out, next_path)
    elif isinstance(node, list):
        for child in node:
            flatten_metric_nodes(child, out, path)


def xcresult_metrics(xcresult):
    if not xcresult or not Path(xcresult).exists():
        return []
    cmd = ["xcrun", "xcresulttool", "get", "test-results", "metrics", "--path", str(xcresult)]
    try:
        raw = subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL)
        root = json.loads(raw)
    except Exception as e:
        return [{"error": str(e), "command": " ".join(cmd)}]
    out = []
    flatten_metric_nodes(root, out, [])
    unique, seen = [], set()
    for item in out:
        key = json.dumps(item, sort_keys=True, default=str)
        if key not in seen:
            seen.add(key)
            unique.append(item)
    return unique


def valid_span_values(events, span_name):
    return [e.get("durationMs") for e in events
            if e.get("type") == "span" and e.get("name") == span_name
            and e.get("durationMs") is not None
            and e.get("meta", {}).get("outcome") not in ("cancelled", "failed")]


def scenario_records(records, scenario):
    return [r for r in records if r["meta"]["scenario"] == scenario]


def cover_values(records):
    """Cold-cover spans after the explicit measurement-start cache clear.

    Current scenarios clear once before scrolling forward through unseen
    series. Older sessions cleared at every iteration boundary; for those,
    spans after the final teardown clear remain excluded.
    """
    vals = []
    for r in scenario_records(records, "cover-load"):
        clears = [e["t"] for e in r["events"]
                  if e.get("type") == "mark" and e.get("name") == "bookq.ux.imageCacheCleared"]
        spans = [e for e in r["events"]
                 if e.get("type") == "span" and e.get("name") == "bookq.ux.imageCoverLoad"
                 and e.get("durationMs") is not None
                 and e.get("meta", {}).get("outcome") not in ("cancelled", "failed")]
        if len(clears) >= 2:
            first, last = min(clears), max(clears)
            spans = [e for e in spans if first <= e.get("t", 0) <= last]
        elif len(clears) == 1:
            spans = [e for e in spans if clears[0] <= e.get("t", 0)]
        vals.extend(e["durationMs"] for e in spans)
    return vals


def normalize_metrics(records, xctest_metrics):
    normalized = {}
    xvals = {}
    for item in xctest_metrics:
        ident = str(item.get("identifier", "")) + " " + str(item.get("displayName", ""))
        measurements = item.get("measurements") or []
        for metric_id, spec in METRICS.items():
            wanted = spec.get("xctest")
            if wanted and wanted in ident and measurements:
                unit = item.get("unitOfMeasurement", "s")
                scale = 1000.0 if unit == "s" else 1.0
                xvals.setdefault(metric_id, []).extend(float(v) * scale for v in measurements)

    for metric_id, spec in METRICS.items():
        scenario = spec["scenario"]
        extra = {}
        if metric_id == "coverLoad.duration_ms":
            app_values = cover_values(records)
        elif metric_id == "pageTurnFirstImage.duration_ms":
            # Preloaded pages have near-zero wait regardless of decode speed;
            # keep them out of the comparable first-image latency metric.
            app_values = []
            preloaded_tiers = {}
            for r in scenario_records(records, scenario):
                for e in r["events"]:
                    if (e.get("type") == "span"
                            and e.get("name") == spec["span"]
                            and e.get("durationMs") is not None
                            and e.get("meta", {}).get("outcome")
                                not in ("cancelled", "failed")):
                        meta = e.get("meta", {})
                        if meta.get("preloaded") == "1":
                            tier = meta.get("tier") or "unknown"
                            preloaded_tiers[tier] = preloaded_tiers.get(tier, 0) + 1
                        else:
                            app_values.append(e["durationMs"])
            extra = {
                "preloadedExcludedCount": sum(preloaded_tiers.values()),
                "preloadedExcludedByTier": preloaded_tiers,
            }
        else:
            app_values = []
            for r in scenario_records(records, scenario):
                app_values.extend(valid_span_values(r["events"], spec["span"]))
        values = xvals.get(metric_id) or app_values
        normalized[metric_id] = {
            **stats(values),
            "label": spec["label"],
            "source": "xctest-signpost" if xvals.get(metric_id) else "in-app-jsonl",
            "appCount": len(app_values),
            **extra,
        }

    scroll_events = []
    scroll_frames = []
    scroll_records = scenario_records(records, "scroll")
    for r in scroll_records:
        scroll_events.extend(r["events"])
        scroll_frames.extend(r["frames"])
    scroll_hz = [int(r["meta"].get("maxRefreshHz") or 0) for r in scroll_records]
    scroll_hz = max([v for v in scroll_hz if v > 0], default=None)
    scroll_agg = aggregate_events(scroll_events, scroll_frames, scroll_hz)["frames"]
    ratio = scroll_agg.get("scrollHitchTimeRatio")
    normalized["scroll.hitchTimeRatio"] = {
        **stats([ratio] if ratio is not None else []),
        "label": "scroll hitch time ratio",
        "source": "in-app-jsonl",
        "scrollHitchCount": scroll_agg.get("scrollHitchCount", 0),
        "scrollHitchMs": scroll_agg.get("scrollHitchMs", 0),
    }
    normalized["scroll.p90FrameMs"] = {
        **stats([scroll_agg["scroll"].get("p90")] if scroll_agg["scroll"].get("p90") is not None else []),
        "label": "scroll p90 frame interval",
        "source": "in-app-jsonl",
    }
    return normalized


def load_fixture_manifest(path):
    if not path:
        return None
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except Exception as e:
        return {"_error": str(e)}


def validate_fixture_population(records, baseline, manifest):
    """Ensure a baseline comparison is within one fixture population.

    Synthetic and live measurements are deliberately separate populations. A
    hash/manifest mismatch is an explicit error rather than a misleading pass
    or fail against an incompatible baseline.
    """
    result = {"status": "not-applicable", "errors": [], "warnings": []}
    if not baseline:
        return result
    expected = baseline.get("fixture") or {}
    expected_id = expected.get("id")
    expected_sha = expected.get("sha256")
    result["expected"] = {"id": expected_id, "sha256": expected_sha}

    observed_ids = sorted({str(r["meta"].get("fixture") or "") for r in records})
    result["sessionFixtureIDs"] = observed_ids
    if expected_id:
        mismatched = [f for f in observed_ids if f != expected_id]
        if mismatched:
            result["errors"].append(
                f"session fixture {mismatched} does not match baseline fixture {expected_id}")

    if manifest is not None:
        result["manifest"] = {
            "id": manifest.get("fixture_id"),
            "sha256": manifest.get("fixture_sha256"),
        }
        if manifest.get("_error"):
            result["errors"].append(f"fixture manifest unreadable: {manifest['_error']}")
        else:
            if expected_id and manifest.get("fixture_id") != expected_id:
                result["errors"].append(
                    f"manifest fixture {manifest.get('fixture_id')} does not match baseline fixture {expected_id}")
            if expected_sha and manifest.get("fixture_sha256") != expected_sha:
                result["errors"].append(
                    "manifest fixture sha256 does not match baseline fixture sha256")
    elif expected_sha:
        result["warnings"].append("fixture manifest unavailable; hash not verified")

    result["status"] = "error" if result["errors"] else ("warning" if result["warnings"] else "pass")
    return result


def compare_baseline(normalized, baseline):
    results = []
    if not baseline:
        return results

    def compare_group(group_name, hard):
        for metric_id, rule in (baseline.get(group_name) or {}).items():
            cur = (normalized.get(metric_id) or {}).get("p50")
            ref = rule.get("baseline")
            row = {
                "metric": metric_id,
                "baseline": ref,
                "current": cur,
                "hard": hard,
                "status": "pass",
            }
            if cur is None:
                row["status"] = "fail" if hard else "warning"
                row["reason"] = "missing"
            elif ref is None:
                row["status"] = "fail" if hard else "warning"
                row["reason"] = "missing-baseline"
            else:
                ratio = cur / ref if ref else None
                delta = cur - ref
                allowed_ratio = 1 + float(rule.get("maxRegressionPct", 0)) / 100.0
                min_delta = float(rule.get("minAbsDeltaMs", rule.get("minAbsDelta", 0)))
                regress = ratio is not None and ratio > allowed_ratio and delta > min_delta
                row.update({"ratio": ratio, "delta": delta, "regression": regress})
                if regress:
                    row["status"] = "fail" if hard else "warning"
                    row["reason"] = "regression"
            results.append(row)

    compare_group("hardGates", True)
    compare_group("warningMetrics", False)

    # Backward compatibility with the PR1 bootstrap schema.
    refs = baseline.get("metrics", {})
    legacy_map = {
        "bookq.ux.browseDrilldown": "drilldown.duration_ms",
        "bookq.ux.imageCoverLoad": "coverLoad.duration_ms",
        "bookq.ux.readerOpen": "readerOpen.duration_ms",
    }
    for legacy, metric_id in legacy_map.items():
        ref = (refs.get(legacy) or {}).get("p90")
        cur = (normalized.get(metric_id) or {}).get("p50")
        if cur is None or ref is None:
            continue
        ratio = cur / ref if ref else 0
        regress = ratio > 1.15 and cur - ref > 20
        results.append({
            "metric": metric_id, "baseline": ref, "current": cur, "ratio": ratio,
            "delta": cur - ref, "hard": True,
            "status": "fail" if regress else "pass",
        })
    return results


def fmt(v, digits=1):
    return "—" if v is None else f"{v:.{digits}f}"


def metric_fmt(metric_id, v, digits=1):
    """Human display units for normalized metrics.

    Hitch ratio is stored as a unitless fraction for machine comparison, but
    one decimal place in the report turns meaningful 1–2% values into 0.0.
    """
    if metric_id == "scroll.hitchTimeRatio":
        return "—" if v is None else f"{v * 100:.2f}%"
    return fmt(v, digits)


def metric_rows(normalized):
    rows = []
    for metric_id, m in normalized.items():
        rows.append(
            f"<tr><td>{html.escape(metric_id)}</td><td>{html.escape(m.get('label',''))}</td>"
            f"<td>{m.get('count',0)}</td><td>{metric_fmt(metric_id, m.get('mean'))}</td><td>{metric_fmt(metric_id, m.get('p50'))}</td>"
            f"<td>{metric_fmt(metric_id, m.get('p90'))}</td><td>{metric_fmt(metric_id, m.get('max'))}</td>"
            f"<td>{html.escape(m.get('source',''))}</td></tr>")
    return "\n".join(rows)


def timeline_payload(records):
    payload = {}
    counts = {}
    for r in records:
        scenario = r["meta"]["scenario"]
        counts[scenario] = counts.get(scenario, 0) + 1
        key = scenario if counts[scenario] == 1 else f"{scenario} #{counts[scenario]}"
        times = [f.get("t", 0) for f in r["frames"]] + [e.get("t", 0) for e in r["events"]]
        t0 = min(times) if times else 0
        bucket = {"frames": [], "spans": [], "marks": []}
        bucket["frames"] = [
            [round((f.get("t", 0) - t0) * 1000, 2), round(f.get("dtMs", 0), 2), 1 if f.get("scroll") else 0]
            for f in r["frames"]
        ]
        for e in r["events"]:
            if e.get("type") == "span" and str(e.get("name", "")).startswith("bookq.ux"):
                end_ms = (e.get("t", 0) - t0) * 1000
                duration = e.get("durationMs") or 0
                bucket["spans"].append({
                    "start": round(end_ms - duration, 2), "end": round(end_ms, 2),
                    "name": e.get("name"), "duration": round(duration, 2),
                    "outcome": e.get("meta", {}).get("outcome", ""),
                })
            elif e.get("type") == "mark" and str(e.get("name", "")).startswith("bookq.ux"):
                bucket["marks"].append([round((e.get("t", 0) - t0) * 1000, 2), e.get("name")])
        payload[key] = bucket
    return payload


def render_html(out_path, normalized, agg, metrics, metas, baseline_cmp, warnings, records, xcresult, environment):
    data = {
        "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "fixture": FIXTURE,
        "xcresult": str(xcresult) if xcresult else None,
        "sessions": metas,
        "normalized": normalized,
        "aggregate": agg,
        "xctestMetrics": metrics,
        "baselineComparison": baseline_cmp,
        "timeline": timeline_payload(records),
        "environment": environment,
    }
    scroll = normalized.get("scroll.p90FrameMs", {})
    hitch = normalized.get("scroll.hitchTimeRatio", {})
    drill = normalized.get("drilldown.duration_ms", {})
    reader = normalized.get("readerOpen.duration_ms", {})
    page_turn = normalized.get("pageTurn.duration_ms", {})
    cover = normalized.get("coverLoad.duration_ms", {})
    initial = normalized.get("initialGrid.duration_ms", {})

    gate_rows = "".join(
        f"<tr class='{r['status']}'><td>{html.escape(r['metric'])}</td>"
        f"<td>{'hard' if r.get('hard') else 'warning'}</td><td>{metric_fmt(r['metric'], r.get('current'))}</td>"
        f"<td>{metric_fmt(r['metric'], r.get('baseline'))}</td><td>{fmt(r.get('ratio'),2)}</td>"
        f"<td>{html.escape(r.get('status',''))}</td><td>{html.escape(r.get('reason',''))}</td></tr>"
        for r in baseline_cmp) or "<tr><td colspan=7>No committed baseline comparison</td></tr>"

    span_rows = "\n".join(
        f"<tr><td>{html.escape(k.replace('bookq.ux.',''))}</td><td>{v.get('count',0)}</td>"
        f"<td>{fmt(v.get('mean'))}</td><td>{fmt(v.get('p50'))}</td><td>{fmt(v.get('p90'))}</td><td>{fmt(v.get('max'))}</td></tr>"
        for k, v in agg["all"]["spans"].items())
    diag_rows = "\n".join(
        f"<tr><td>{html.escape(k)}</td><td>{v.get('count',0)}</td>"
        f"<td>{fmt(v.get('mean'))}</td><td>{fmt(v.get('p50'))}</td><td>{fmt(v.get('p90'))}</td><td>{fmt(v.get('max'))}</td></tr>"
        for k, v in agg["all"]["diagnostics"].items())
    sessions = "".join(
        f"<li>{html.escape(str(m.get('scenario')))}: {html.escape(str(m.get('sessionID')))} — "
        f"{m.get('eventCount',0)} events, {m.get('frameCount',0)} frames, "
        f"{html.escape(str(m.get('configuration','?')))}, iOS {html.escape(str(m.get('systemVersion','?')))}</li>"
        for m in metas)
    warning_items = "".join(f"<li>{html.escape(w)}</li>" for w in warnings) or "<li>none</li>"
    metric_pre = html.escape(json.dumps(metrics, indent=2, ensure_ascii=False)[:20000])
    payload = json.dumps(data, ensure_ascii=False).replace("</", "<\\/")
    scenarios = sorted(data["timeline"])
    options = "".join(f"<option>{html.escape(s)}</option>" for s in scenarios)

    body = f"""<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>
<title>bookq iOS tile UX perf</title>
<style>
:root{{color-scheme:light dark;font-family:-apple-system,system-ui,sans-serif}}body{{margin:24px;max-width:1180px}}
table{{border-collapse:collapse;width:100%;margin:12px 0 28px}}td,th{{border-bottom:1px solid #8884;padding:6px 8px;text-align:right}}td:first-child,th:first-child{{text-align:left}}
.card{{border:1px solid #8885;border-radius:12px;padding:16px;margin:12px 0}}.grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(190px,1fr));gap:12px}}
.big{{font-size:28px;font-weight:700}}.muted{{opacity:.68}}.fail td{{color:#d33;font-weight:700}}.pass td{{color:#187a2c}}.warning td{{color:#a66a00}}pre{{white-space:pre-wrap;max-height:420px;overflow:auto;background:#8881;padding:12px;border-radius:8px}}
canvas{{width:100%;height:230px;border:1px solid #8884;border-radius:8px}}select{{font:inherit;margin:0 0 8px}}small{{opacity:.7}}
</style>
<h1>bookq iOS tile UX performance</h1>
<p class=muted>Generated {html.escape(data['generatedAt'])} · fixture {FIXTURE} · measurement-only build flags · paths/URLs are hash-redacted in report artifacts<br>commit {html.escape(str(environment.get('commit','unknown'))[:12])} · branch {html.escape(str(environment.get('branch','unknown')))} · {html.escape(str(environment.get('xcode','unknown')))} · server {html.escape(str(environment.get('serverKind','unknown')))}</p>
<div class=grid>
<div class=card><div class=muted>initial grid p90</div><div class=big>{fmt(initial.get('p90'))} ms</div><div class=muted>n={initial.get('count',0)}</div></div>
<div class=card><div class=muted>scroll p90 frame</div><div class=big>{fmt(scroll.get('p90'))} ms</div><div class=muted>warning-only</div></div>
<div class=card><div class=muted>scroll hitches</div><div class=big>{hitch.get('scrollHitchCount',0)}</div><div class=muted>{fmt((hitch.get('p90') or 0)*100,2)}% hitch time</div></div>
<div class=card><div class=muted>drilldown p90</div><div class=big>{fmt(drill.get('p90'))} ms</div><div class=muted>{drill.get('source','')}</div></div>
<div class=card><div class=muted>cover load p90</div><div class=big>{fmt(cover.get('p90'))} ms</div><div class=muted>cold-cache scroll</div></div>
<div class=card><div class=muted>reader-open p90</div><div class=big>{fmt(reader.get('p90'))} ms</div><div class=muted>{reader.get('source','')}</div></div>
<div class=card><div class=muted>page-turn p90</div><div class=big>{fmt(page_turn.get('p90'))} ms</div><div class=muted>n={page_turn.get('count',0)} paced turns</div></div>
</div>
<h2>Baseline gate</h2><table><thead><tr><th>metric</th><th>kind</th><th>current p50/value</th><th>baseline</th><th>ratio</th><th>status</th><th>reason</th></tr></thead><tbody>{gate_rows}</tbody></table>
<h2>Interactive timeline</h2><label>scenario <select id=scenario>{options}</select></label><canvas id=frames width=1000 height=230></canvas><p><small>Frame intervals. Orange points are scroll-active. Red horizontal line is 33.4ms; purple ticks below are tree polls, green ticks are visibility refreshes.</small></p><canvas id=waterfall width=1000 height=230></canvas><p><small>Span waterfall (relative session time). Colors distinguish initial/drilldown/reader/cover/tree/visibility/image work.</small></p>
<h2>Normalized metrics</h2><table><thead><tr><th>metric</th><th>label</th><th>n</th><th>mean</th><th>p50</th><th>p90</th><th>max</th><th>source</th></tr></thead><tbody>{metric_rows(normalized)}</tbody></table>
<h2>Scenario spans (all sessions combined)</h2><table><thead><tr><th>metric</th><th>n</th><th>mean ms</th><th>p50 ms</th><th>p90 ms</th><th>max ms</th></tr></thead><tbody>{span_rows}</tbody></table>
<h2>Diagnostics / suspected causes</h2><table><thead><tr><th>probe</th><th>n</th><th>mean ms</th><th>p50 ms</th><th>p90 ms</th><th>max ms</th></tr></thead><tbody>{diag_rows}</tbody></table>
<h2>Warnings</h2><ul>{warning_items}</ul>
<h2>Sessions</h2><ul>{sessions}</ul>
<h2>XCTest metrics raw extraction</h2><pre>{metric_pre}</pre>
<script id=perf-data type=application/json>{payload}</script>
<script>
const data=JSON.parse(document.getElementById('perf-data').textContent);
const frameCanvas=document.getElementById('frames'),waterfall=document.getElementById('waterfall'),select=document.getElementById('scenario');
const palette={{'bookq.ux.initialGrid':'#7c3aed','bookq.ux.browseDrilldown':'#2563eb','bookq.ux.readerOpen':'#059669','bookq.ux.readerPageTurn':'#0891b2','bookq.ux.imageCoverLoad':'#ea580c','bookq.ux.libraryTreeLoad':'#9333ea','bookq.ux.visibilityRefresh':'#16a34a','bookq.ux.bootProbe':'#db2777','bookq.ux.connectivityProbe':'#65a30d','bookq.ux.imagePageLoad':'#ca8a04'}};
function draw(){{const sc=select.value,t=data.timeline[sc]||{{frames:[],spans:[],marks:[]}};drawFrames(t);drawSpans(t)}}
function setup(c){{const x=c.getContext('2d');x.clearRect(0,0,c.width,c.height);x.font='11px system-ui';return x}}
function drawFrames(t){{const x=setup(frameCanvas),W=frameCanvas.width,H=frameCanvas.height,pad=34;if(!t.frames.length){{x.fillText('no frame samples',pad,30);return}}const maxT=Math.max(...t.frames.map(f=>f[0]),1),maxV=Math.min(500,Math.max(40,...t.frames.map(f=>f[1])));x.strokeStyle='#888';x.beginPath();x.moveTo(pad,10);x.lineTo(pad,H-24);x.lineTo(W-8,H-24);x.stroke();const y33=H-24-33.4/maxV*(H-40);x.strokeStyle='#dc2626';x.beginPath();x.moveTo(pad,y33);x.lineTo(W-8,y33);x.stroke();x.fillStyle='#888';x.fillText('33.4ms',pad+4,y33-3);for(const f of t.frames){{const px=pad+f[0]/maxT*(W-pad-14),py=H-24-Math.min(f[1],maxV)/maxV*(H-40);x.fillStyle=f[2]?'#ea580c':'#2563eb';x.globalAlpha=f[2]?.9:.35;x.fillRect(px,py,1.6,1.6)}}x.globalAlpha=1;for(const m of t.marks){{const px=pad+m[0]/maxT*(W-pad-14);x.fillStyle=m[1].includes('Tree')?'#9333ea':'#16a34a';x.fillRect(px,H-20,2,12)}}
}}
function drawSpans(t){{const x=setup(waterfall),W=waterfall.width,H=waterfall.height,pad=116;if(!t.spans.length){{x.fillText('no spans',pad,30);return}}const min=Math.min(...t.spans.map(s=>s.start)),max=Math.max(...t.spans.map(s=>s.end),min+1);const rows=t.spans.slice().sort((a,b)=>a.start-b.start).slice(0,220);const laneH=Math.max(8,Math.min(16,(H-32)/Math.max(rows.length,1)));rows.forEach((s,i)=>{{const y=8+i*laneH,xx=pad+(s.start-min)/(max-min)*(W-pad-10),ww=Math.max(1,(s.end-s.start)/(max-min)*(W-pad-10));x.fillStyle=palette[s.name]||'#64748b';x.globalAlpha=s.outcome==='cancelled'?.25:.78;x.fillRect(xx,y,ww,Math.max(3,laneH-2));x.globalAlpha=1;if(i<24){{x.fillStyle='#888';x.fillText(s.name.replace('bookq.ux.','')+' '+s.duration.toFixed(0)+'ms',4,y+laneH-2)}}}});x.fillStyle='#888';x.fillText(((max-min)/1000).toFixed(1)+'s window',pad,H-4)}}
select.onchange=draw;draw();
</script>
"""
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(body, encoding="utf-8")


def render_markdown(path, normalized, baseline_cmp, warnings, metas):
    lines = [
        "# bookq iOS tile UX performance", "",
        "| metric | n | p50 | p90/value | source |", "|---|---:|---:|---:|---|",
    ]
    for metric_id, m in normalized.items():
        lines.append(f"| `{metric_id}` | {m.get('count',0)} | {metric_fmt(metric_id, m.get('p50'))} | {metric_fmt(metric_id, m.get('p90'))} | {m.get('source','')} |")
    lines += ["", "## Baseline gate", "", "| metric | kind | current | baseline | status |", "|---|---|---:|---:|---|"]
    if baseline_cmp:
        for r in baseline_cmp:
            lines.append(f"| `{r['metric']}` | {'hard' if r.get('hard') else 'warning'} | {metric_fmt(r['metric'], r.get('current'))} | {metric_fmt(r['metric'], r.get('baseline'))} | {r.get('status')} {r.get('reason','')} |")
    else:
        lines.append("| — | — | — | — | no baseline |")
    lines += ["", "## Warnings", ""]
    lines += [f"- {w}" for w in warnings] or ["- none"]
    lines += ["", "## Sessions", ""]
    lines += [f"- `{m.get('scenario')}` `{m.get('sessionID')}`: {m.get('eventCount',0)} events, {m.get('frameCount',0)} frames" for m in metas]
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def copy_raw(records, out_dir, metrics):
    raw = out_dir / "raw"
    if raw.exists():
        shutil.rmtree(raw)
    (raw / "sessions").mkdir(parents=True, exist_ok=True)
    for r in records:
        dest = raw / "sessions" / r["session"].name
        sanitized = {
            "session.json": json.dumps(r["meta"], indent=2, sort_keys=True) + "\n",
            "events.jsonl": "".join(json.dumps(e, ensure_ascii=False, sort_keys=True) + "\n" for e in r["events"]),
            "frames.jsonl": "".join(json.dumps(f, sort_keys=True) + "\n" for f in r["frames"]),
        }
        dest.mkdir(parents=True, exist_ok=True)
        for name, content in sanitized.items():
            (dest / name).write_text(content, encoding="utf-8")
    (raw / "xctest-metrics.json").write_text(json.dumps(metrics, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return raw


def update_baseline(path, normalized, metas, fixture_manifest=None, existing_baseline=None):
    hard = {}
    for metric_id in ("drilldown.duration_ms", "readerOpen.duration_ms", "coverLoad.duration_ms"):
        value = (normalized.get(metric_id) or {}).get("p50")
        if value is not None:
            hard[metric_id] = {
                "baseline": round(value, 3), "polarity": "lower",
                "maxRegressionPct": 25, "minAbsDeltaMs": 100,
            }
    warnings = {}
    ratio = (normalized.get("scroll.hitchTimeRatio") or {}).get("p90")
    if ratio is not None:
        warnings["scroll.hitchTimeRatio"] = {
            "baseline": round(ratio, 5), "polarity": "lower",
            "maxRegressionPct": 100, "minAbsDelta": 0.02,
        }
    first = metas[0] if metas else {}
    fixture_sha = ((fixture_manifest or {}).get("fixture_sha256")
                   or ((existing_baseline or {}).get("fixture") or {}).get("sha256")
                   or "")
    baseline = {
        "schema": 1,
        "fixture": {"id": FIXTURE, "sha256": fixture_sha},
        "generated": {
            "commit": os.environ.get("GITHUB_SHA") or os.environ.get("BOOKQ_COMMIT") or "local",
            "device": first.get("deviceModel", "unknown"),
            "ios": first.get("systemVersion", "unknown"),
            "configuration": first.get("configuration", "unknown"),
        },
        "hardGates": hard,
        "warningMetrics": warnings,
        "updatedAt": time.strftime("%Y-%m-%d"),
    }
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(baseline, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--xcresult")
    ap.add_argument("--app-container", required=True,
                    help="simctl data container root, extracted device container, or session directory")
    ap.add_argument("--output", default="ios/build/perf-report/index.html")
    ap.add_argument("--json-output", default="ios/build/perf-report/summary.json")
    ap.add_argument("--markdown-output")
    ap.add_argument("--baseline", default="ios/perf/baseline.simulator.json")
    ap.add_argument("--no-baseline", action="store_true",
                    help="disable baseline comparison for physical/live populations")
    ap.add_argument("--server-kind", default=os.environ.get("BOOKQ_PERF_SERVER_KIND", "synthetic-test"))
    ap.add_argument("--fixture-manifest",
                    help="perf-fixture-manifest.json for explicit baseline population validation")
    ap.add_argument("--update-baseline", action="store_true")
    args = ap.parse_args(argv)

    records = load_sessions(args.app_container)
    agg = aggregate_records(records)
    metrics = xcresult_metrics(args.xcresult)
    normalized = normalize_metrics(records, metrics)
    baseline_path = Path(args.baseline)
    baseline = None if args.no_baseline else (json.loads(baseline_path.read_text()) if baseline_path.exists() else None)
    fixture_manifest = load_fixture_manifest(args.fixture_manifest)
    if args.update_baseline:
        if args.no_baseline:
            raise SystemExit("--update-baseline cannot be combined with --no-baseline")
        update_baseline(baseline_path, normalized, [r["meta"] for r in records],
                        fixture_manifest=fixture_manifest, existing_baseline=baseline)
        baseline = json.loads(baseline_path.read_text())
    fixture_validation = validate_fixture_population(records, baseline, fixture_manifest)
    fixture_errors = fixture_validation.get("errors", [])
    cmp_rows = [] if fixture_errors else compare_baseline(normalized, baseline)
    environment = environment_metadata(args.server_kind)

    warnings = list(fixture_validation.get("warnings", []))
    if not records:
        warnings.append("no in-app perf sessions found")
    for r in cmp_rows:
        if not r.get("hard") and r.get("status") == "warning":
            warnings.append(f"warning metric {r['metric']}: {r.get('reason','missing or regressed')}")
    if (normalized.get("scroll.hitchTimeRatio") or {}).get("count", 0) == 0:
        warnings.append("scroll hitch metric missing; simulator scroll metrics remain warning-only")

    out = Path(args.output)
    json_out = Path(args.json_output)
    md_out = Path(args.markdown_output) if args.markdown_output else out.with_name("report.md")
    summary = {
        "schema": 1,
        "fixture": FIXTURE,
        "sessions": [r["meta"] for r in records],
        "normalized": normalized,
        "aggregate": agg,
        "baselineComparison": cmp_rows,
        "fixtureValidation": fixture_validation,
        "warnings": warnings,
        "xctestMetricCount": len(metrics),
        "environment": environment,
    }
    json_out.parent.mkdir(parents=True, exist_ok=True)
    json_out.write_text(json.dumps(summary, indent=2, sort_keys=True, ensure_ascii=False) + "\n", encoding="utf-8")
    render_html(out, normalized, agg, metrics, [r["meta"] for r in records], cmp_rows, warnings, records, args.xcresult, environment)
    render_markdown(md_out, normalized, cmp_rows, warnings, [r["meta"] for r in records])
    raw = copy_raw(records, out.parent, metrics)
    print(f"perf report: {out}")
    print(f"perf markdown: {md_out}")
    print(f"perf summary: {json_out}")
    print(f"perf raw: {raw}")

    if fixture_errors:
        print("fixture population errors:", file=sys.stderr)
        for error in fixture_errors:
            print(f"  {error}", file=sys.stderr)
        return 2

    failed = [r for r in cmp_rows if r.get("hard") and r.get("status") == "fail"]
    if failed:
        print("performance gate failures:", file=sys.stderr)
        for r in failed:
            print(f"  {r['metric']}: {fmt(r.get('current'))} vs baseline {fmt(r.get('baseline'))} ({r.get('reason','regression')})", file=sys.stderr)
        return 2
    for w in warnings:
        print(f"WARN: {w}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
