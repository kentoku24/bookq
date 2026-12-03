#!/usr/bin/env python3
"""Build the native-iOS tile UX performance report.

Inputs are intentionally plain files: an .xcresult bundle for XCTest metrics
and either a simulator app data container or a directory containing extracted
perf sessions. No xcodebuild state is required at report time.
"""
import argparse
import html
import json
import math
import os
import subprocess
import sys
import time
from pathlib import Path

SPANS = [
    "bookq.ux.initialGrid",
    "bookq.ux.browseDrilldown",
    "bookq.ux.readerOpen",
    "bookq.ux.imageCoverLoad",
    "bookq.ux.libraryTreeLoad",
    "bookq.ux.visibilityRefresh",
]
DIAGNOSTIC_PREFIXES = ("browse.levelQuery", "browse.selfTiles", "browse.leafPaths")
FIXTURE = "ios-perf-v1"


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


def load_sessions(root):
    """Return events, frames, metas from either an app data container or a
    directory already containing session folders."""
    root = Path(root)
    candidates = []
    if (root / "Library/Application Support/perf").is_dir():
        candidates = sorted((root / "Library/Application Support/perf").iterdir())
    elif (root / "events.jsonl").exists():
        candidates = [root]
    else:
        candidates = sorted(root.rglob("events.jsonl"))
    events, frames, metas = [], [], []
    for item in candidates:
        session = item if item.is_dir() else item.parent
        if not (session / "events.jsonl").exists():
            continue
        ev = read_jsonl(session / "events.jsonl")
        fr = read_jsonl(session / "frames.jsonl")
        events.extend(ev)
        frames.extend(fr)
        meta_file = session / "session.json"
        meta = {}
        if meta_file.exists():
            try:
                meta = json.loads(meta_file.read_text())
            except Exception:
                meta = {}
        meta.setdefault("sessionID", session.name)
        meta["eventCount"] = len(ev)
        meta["frameCount"] = len(fr)
        metas.append(meta)
    return events, frames, metas


def aggregate(events, frames):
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
    hitches = [v for v in scroll_dt if v > 33.4]
    frame_summary = {
        "frames": len(frames),
        "all": stats(all_dt),
        "scroll": stats(scroll_dt),
        "scrollHitchCount": len(hitches),
        "scrollHitchMs": sum(max(0, v - 16.7) for v in hitches),
    }
    return {"spans": spans, "diagnostics": diagnostics, "frames": frame_summary}


def flatten_metric_nodes(node, out, path):
    if isinstance(node, dict):
        # New xcresulttool schema: metric objects carry displayName/unit and
        # a measurements array. Some Xcode versions wrap them in summaries.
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
    # De-duplicate recursive wrappers by object content.
    unique, seen = [], set()
    for item in out:
        key = json.dumps(item, sort_keys=True, default=str)
        if key not in seen:
            seen.add(key)
            unique.append(item)
    return unique


def compare_baseline(agg, baseline):
    results = []
    if not baseline:
        return results
    refs = baseline.get("metrics", {})
    for name in ("bookq.ux.browseDrilldown", "bookq.ux.imageCoverLoad", "bookq.ux.readerOpen"):
        cur = agg["spans"].get(name, {}).get("p90")
        ref = refs.get(name, {}).get("p90")
        if cur is None or ref is None:
            continue
        ratio = cur / ref if ref else 0
        regress = ratio > 1.15 and cur - ref > 20
        results.append({
            "metric": name, "currentP90Ms": cur, "baselineP90Ms": ref,
            "ratio": ratio, "status": "fail" if regress else "pass",
        })
    return results


def render_html(out_path, agg, metrics, metas, baseline_cmp, xcresult):
    data = {
        "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "fixture": FIXTURE,
        "xcresult": str(xcresult) if xcresult else None,
        "sessions": metas,
        "aggregate": agg,
        "xctestMetrics": metrics,
        "baselineComparison": baseline_cmp,
    }

    def row_metric(name, s):
        label = html.escape(name.replace("bookq.ux.", ""))
        return (f"<tr><td>{label}</td><td>{s.get('count',0)}</td>"
                f"<td>{fmt(s.get('mean'))}</td><td>{fmt(s.get('p50'))}</td>"
                f"<td>{fmt(s.get('p90'))}</td><td>{fmt(s.get('max'))}</td></tr>")

    def fmt(v):
        return "—" if v is None else f"{v:.1f}"

    span_rows = "\n".join(row_metric(k, v) for k, v in agg["spans"].items())
    diag_rows = "\n".join(row_metric(k, v) for k, v in agg["diagnostics"].items())
    frames = agg["frames"]
    gate_rows = "".join(
        f"<tr class='{r['status']}'><td>{html.escape(r['metric'])}</td>"
        f"<td>{r['currentP90Ms']:.1f}</td><td>{r['baselineP90Ms']:.1f}</td>"
        f"<td>{r['ratio']:.2f}x</td><td>{r['status']}</td></tr>"
        for r in baseline_cmp) or "<tr><td colspan=5>No committed baseline comparison yet</td></tr>"
    metric_pre = html.escape(json.dumps(metrics, indent=2, ensure_ascii=False)[:20000])
    sessions = "".join(
        f"<li>{html.escape(str(m.get('sessionID')))}: {m.get('eventCount',0)} events, "
        f"{m.get('frameCount',0)} frames, {html.escape(str(m.get('configuration','?')))}, "
        f"{html.escape(str(m.get('systemVersion','?')))}</li>"
        for m in metas)
    payload = json.dumps(data, ensure_ascii=False).replace("</", "<\\/")
    body = f"""<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>
<title>bookq iOS tile UX perf</title>
<style>
:root{{color-scheme:light dark;font-family:-apple-system,system-ui,sans-serif}}body{{margin:24px;max-width:1180px}}
table{{border-collapse:collapse;width:100%;margin:12px 0 28px}}td,th{{border-bottom:1px solid #8884;padding:6px 8px;text-align:right}}td:first-child,th:first-child{{text-align:left}}
.card{{border:1px solid #8885;border-radius:12px;padding:16px;margin:12px 0}}.grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:12px}}
.big{{font-size:28px;font-weight:700}}.muted{{opacity:.68}}.fail td{{color:#d33;font-weight:700}}.pass td{{color:#187a2c}}pre{{white-space:pre-wrap;max-height:420px;overflow:auto;background:#8881;padding:12px;border-radius:8px}}
canvas{{width:100%;height:220px;border:1px solid #8884;border-radius:8px}}button,input{{font:inherit}}.warn{{color:#a66a00}}
</style>
<h1>bookq iOS tile UX performance</h1>
<p class=muted>Generated {html.escape(data['generatedAt'])} · fixture {FIXTURE} · measurement-only build flags</p>
<div class=grid>
<div class=card><div class=muted>scroll p90 frame interval</div><div class=big>{fmt(frames['scroll'].get('p90'))} ms</div><div class=muted>warning-only on simulator</div></div>
<div class=card><div class=muted>scroll hitches &gt;33ms</div><div class=big>{frames['scrollHitchCount']}</div><div class=muted>{frames['scrollHitchMs']:.0f} ms excess</div></div>
<div class=card><div class=muted>drilldown p90</div><div class=big>{fmt(agg['spans']['bookq.ux.browseDrilldown'].get('p90'))} ms</div></div>
<div class=card><div class=muted>reader-open p90</div><div class=big>{fmt(agg['spans']['bookq.ux.readerOpen'].get('p90'))} ms</div></div>
</div>
<h2>Scenario spans</h2><table><thead><tr><th>metric</th><th>n</th><th>mean ms</th><th>p50 ms</th><th>p90 ms</th><th>max ms</th></tr></thead><tbody>{span_rows}</tbody></table>
<h2>Baseline gate</h2><table><thead><tr><th>metric</th><th>current p90</th><th>baseline p90</th><th>ratio</th><th>status</th></tr></thead><tbody>{gate_rows}</tbody></table>
<h2>Frame distribution</h2><canvas id=chart width=1000 height=220></canvas><p class=muted>Blue: all frames. Orange: frames within 250ms of browse scroll movement. Values are frame-to-frame intervals in milliseconds.</p>
<h2>Diagnostics / suspected causes</h2><table><thead><tr><th>probe</th><th>n</th><th>mean ms</th><th>p50 ms</th><th>p90 ms</th><th>max ms</th></tr></thead><tbody>{diag_rows}</tbody></table>
<h2>Sessions</h2><ul>{sessions}</ul>
<h2>XCTest metrics raw extraction</h2><pre>{metric_pre}</pre>
<script id=perf-data type=application/json>{payload}</script>
<script>
const data=JSON.parse(document.getElementById('perf-data').textContent);
// The raw frame rows are not embedded in the JSON payload to keep the report
// compact; draw the aggregate percentile comparison as a deterministic chart.
const c=document.getElementById('chart'),ctx=c.getContext('2d');
ctx.clearRect(0,0,c.width,c.height);ctx.font='13px system-ui';
const rows=[['all',data.aggregate.frames.all],['scroll',data.aggregate.frames.scroll]];
const max=Math.max(40,...rows.map(r=>r[1].max||0));
rows.forEach((r,i)=>{{
 const y=35+i*70, x=90; ctx.fillStyle='#888';ctx.fillText(r[0],25,y+13);
 const vals=[['p50',r[1].p50],['p90',r[1].p90],['max',r[1].max]];
 vals.forEach((v,j)=>{{ const w=(v[1]||0)/max*820; ctx.fillStyle=i? '#e88324':'#2476e8';ctx.globalAlpha=.28+j*.25;ctx.fillRect(x,y+j*13,w,10);}});
 ctx.globalAlpha=1;ctx.fillStyle='#888';ctx.fillText('p50 '+fmtv(r[1].p50)+' / p90 '+fmtv(r[1].p90)+' / max '+fmtv(r[1].max)+' ms',x,y+52);
}});
function fmtv(v){{return v==null?'—':v.toFixed(1)}}
</script>
"""
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(body, encoding="utf-8")


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--xcresult")
    ap.add_argument("--app-container", required=True,
                    help="simctl data container root, extracted device container, or session directory")
    ap.add_argument("--output", default="ios/build/perf-report/index.html")
    ap.add_argument("--json-output", default="ios/build/perf-report/summary.json")
    ap.add_argument("--baseline", default="tests/perf/ios-baseline.json")
    ap.add_argument("--update-baseline", action="store_true")
    args = ap.parse_args(argv)

    events, frames, metas = load_sessions(args.app_container)
    agg = aggregate(events, frames)
    metrics = xcresult_metrics(args.xcresult)
    baseline = None
    if Path(args.baseline).exists():
        baseline = json.loads(Path(args.baseline).read_text())
    cmp_rows = compare_baseline(agg, baseline)

    if args.update_baseline:
        refs = {}
        for name in SPANS[:4]:
            p90 = agg["spans"].get(name, {}).get("p90")
            if p90 is not None:
                refs[name] = {"p90": p90}
        baseline = {"schema": 1, "fixture": FIXTURE, "environment": "simulator-release",
                    "metrics": refs, "updatedAt": time.strftime("%Y-%m-%d")}
        Path(args.baseline).parent.mkdir(parents=True, exist_ok=True)
        Path(args.baseline).write_text(json.dumps(baseline, indent=2, sort_keys=True) + "\n")
        cmp_rows = compare_baseline(agg, baseline)

    summary = {"schema": 1, "fixture": FIXTURE, "sessions": metas,
               "aggregate": agg, "baselineComparison": cmp_rows,
               "xctestMetricCount": len(metrics)}
    Path(args.json_output).parent.mkdir(parents=True, exist_ok=True)
    Path(args.json_output).write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n")
    render_html(Path(args.output), agg, metrics, metas, cmp_rows, args.xcresult)
    print(f"perf report: {args.output}")
    print(f"perf summary: {args.json_output}")
    failed = [r for r in cmp_rows if r["status"] == "fail"]
    if failed:
        print("performance gate failures:", file=sys.stderr)
        for r in failed:
            print(f"  {r['metric']}: {r['currentP90Ms']:.1f}ms vs baseline {r['baselineP90Ms']:.1f}ms", file=sys.stderr)
        return 2
    if not events:
        print("WARN: no in-app perf events found", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
