import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "perf"))
import ios_report


def write_session(root, name, scenario_events, frames=None, fixture="ios-perf-v1"):
    d = root / name
    d.mkdir(parents=True)
    (d / "events.jsonl").write_text(
        "".join(json.dumps(e) + "\n" for e in scenario_events), encoding="utf-8")
    (d / "frames.jsonl").write_text(
        "".join(json.dumps(f) + "\n" for f in (frames or [])), encoding="utf-8")
    (d / "session.json").write_text(json.dumps({
        "schema": 1, "sessionID": name, "startedUptime": 0, "startedAt": "2026-01-01T00:00:00Z",
        "deviceModel": "iPhone", "systemVersion": "27.2", "configuration": "Release",
        "fixture": fixture, "redactPaths": True,
    }), encoding="utf-8")
    return d


def span(name, t, duration, outcome="loaded", meta=None):
    return {"t": t, "type": "span", "name": name, "durationMs": duration,
            "meta": {"outcome": outcome, **(meta or {})}}


def mark(name, t, meta=None):
    return {"t": t, "type": "mark", "name": name, "meta": meta or {}}


def test_report_side_redaction_removes_live_paths(tmp_path):
    secret = "秘密の作者/秘密の作品"
    write_session(tmp_path, "drilldown-12345678-1234-1234-1234-123456789ABC", [
        span("bookq.ux.browseDrilldown", 2.0, 30, meta={"path": secret}),
    ])
    records = ios_report.load_sessions(tmp_path)
    rendered = json.dumps(records[0]["events"], ensure_ascii=False)
    assert secret not in rendered
    assert "sha256:" in rendered


def test_cover_values_are_bounded_by_cache_clear_marks(tmp_path):
    sid = "cover-load-12345678-1234-1234-1234-123456789ABC"
    write_session(tmp_path, sid, [
        span("bookq.ux.imageCoverLoad", 1.0, 999),  # initial warm load: excluded
        mark("bookq.ux.imageCacheCleared", 2.0),
        span("bookq.ux.imageCoverLoad", 3.0, 100),
        span("bookq.ux.imageCoverLoad", 4.0, 200),
        mark("bookq.ux.imageCacheCleared", 5.0),
        span("bookq.ux.imageCoverLoad", 6.0, 888),  # post-teardown clear: excluded
    ])
    records = ios_report.load_sessions(tmp_path)
    assert ios_report.cover_values(records) == [100, 200]


def test_cover_values_single_clear_uses_all_later_spans(tmp_path):
    sid = "cover-load-12345678-1234-1234-1234-123456789ABC"
    write_session(tmp_path, sid, [
        span("bookq.ux.imageCoverLoad", 1.0, 999),
        mark("bookq.ux.imageCacheCleared", 2.0),
        span("bookq.ux.imageCoverLoad", 3.0, 100),
        span("bookq.ux.imageCoverLoad", 4.0, 200),
    ])
    records = ios_report.load_sessions(tmp_path)
    assert ios_report.cover_values(records) == [100, 200]


def test_normalize_prefers_xctest_signpost_for_hard_metrics(tmp_path):
    write_session(tmp_path, "drilldown-12345678-1234-1234-1234-123456789ABC", [
        span("bookq.ux.browseDrilldown", 2.0, 80),
    ])
    records = ios_report.load_sessions(tmp_path)
    xmetrics = [{
        "displayName": "Duration (bookq.ux.browseDrilldown)",
        "identifier": "com.apple.dt.XCTMetric_OSSignpost-bookq.ux.browseDrilldown.duration",
        "unitOfMeasurement": "s",
        "measurements": [0.03, 0.04, 0.05],
    }]
    normalized = ios_report.normalize_metrics(records, xmetrics)
    assert normalized["drilldown.duration_ms"]["source"] == "xctest-signpost"
    assert normalized["drilldown.duration_ms"]["p90"] == 50
    assert normalized["drilldown.duration_ms"]["appCount"] == 1


def test_baseline_hard_regression_fails_and_warning_does_not():
    normalized = {
        "drilldown.duration_ms": {"p50": 200},
        "scroll.hitchTimeRatio": {"p50": 0.5},
    }
    baseline = {
        "hardGates": {"drilldown.duration_ms": {
            "baseline": 100, "polarity": "lower", "maxRegressionPct": 25, "minAbsDeltaMs": 20,
        }},
        "warningMetrics": {"scroll.hitchTimeRatio": {
            "baseline": 0.1, "polarity": "lower", "maxRegressionPct": 100, "minAbsDelta": 0.02,
        }},
    }
    rows = ios_report.compare_baseline(normalized, baseline)
    by_metric = {r["metric"]: r for r in rows}
    assert by_metric["drilldown.duration_ms"]["status"] == "fail"
    assert by_metric["scroll.hitchTimeRatio"]["status"] == "warning"


def test_missing_hard_metric_fails_but_missing_warning_only_warns():
    rows = ios_report.compare_baseline({}, {
        "hardGates": {"readerOpen.duration_ms": {"baseline": 100}},
        "warningMetrics": {"scroll.hitchTimeRatio": {"baseline": 0.1}},
    })
    by_metric = {r["metric"]: r for r in rows}
    assert by_metric["readerOpen.duration_ms"]["status"] == "fail"
    assert by_metric["readerOpen.duration_ms"]["reason"] == "missing"
    assert by_metric["scroll.hitchTimeRatio"]["status"] == "warning"


def test_fixture_hash_mismatch_is_explicit_error_and_skips_comparison(tmp_path):
    sessions = tmp_path / "sessions"
    write_session(sessions, "drilldown-12345678-1234-1234-1234-123456789ABC", [
        span("bookq.ux.browseDrilldown", 2.0, 30),
    ])
    baseline = tmp_path / "baseline.json"
    baseline.write_text(json.dumps({
        "fixture": {"id": "ios-perf-v1", "sha256": "0" * 64},
        "hardGates": {"drilldown.duration_ms": {"baseline": 100}},
    }), encoding="utf-8")
    manifest = tmp_path / "perf-fixture-manifest.json"
    manifest.write_text(json.dumps({
        "fixture_id": "ios-perf-v1", "fixture_sha256": "f" * 64,
    }), encoding="utf-8")
    rc = ios_report.main([
        "--app-container", str(sessions),
        "--output", str(tmp_path / "report" / "index.html"),
        "--json-output", str(tmp_path / "report" / "summary.json"),
        "--baseline", str(baseline),
        "--fixture-manifest", str(manifest),
    ])
    assert rc == 2
    summary = json.loads((tmp_path / "report" / "summary.json").read_text())
    assert summary["fixtureValidation"]["status"] == "error"
    assert summary["baselineComparison"] == []


def test_cli_writes_html_markdown_summary_and_sanitized_raw(tmp_path):
    secret = "秘密シリーズ/秘密巻"
    sessions = tmp_path / "sessions"
    write_session(sessions, "drilldown-12345678-1234-1234-1234-123456789ABC", [
        span("bookq.ux.browseDrilldown", 2.0, 30, meta={"path": secret}),
    ], frames=[{"t": 1.0, "dtMs": 16.7, "scroll": True}])
    out = tmp_path / "report" / "index.html"
    rc = ios_report.main([
        "--app-container", str(sessions),
        "--output", str(out),
        "--json-output", str(tmp_path / "report" / "summary.json"),
        "--baseline", str(tmp_path / "missing-baseline.json"),
    ])
    assert rc == 0
    combined = "\n".join(p.read_text(encoding="utf-8") for p in [
        out,
        tmp_path / "report" / "summary.json",
        tmp_path / "report" / "report.md",
        tmp_path / "report" / "raw" / "sessions" / "drilldown-12345678-1234-1234-1234-123456789ABC" / "events.jsonl",
    ])
    assert secret not in combined
    assert "sha256:" in combined
    assert (tmp_path / "report" / "raw" / "xctest-metrics.json").exists()


def test_cli_exit_2_on_hard_regression(tmp_path):
    sessions = tmp_path / "sessions"
    write_session(sessions, "drilldown-12345678-1234-1234-1234-123456789ABC", [
        span("bookq.ux.browseDrilldown", 2.0, 250),
    ])
    baseline = tmp_path / "baseline.json"
    baseline.write_text(json.dumps({"hardGates": {"drilldown.duration_ms": {
        "baseline": 100, "polarity": "lower", "maxRegressionPct": 25, "minAbsDeltaMs": 20,
    }}}), encoding="utf-8")
    rc = ios_report.main([
        "--app-container", str(sessions),
        "--output", str(tmp_path / "report" / "index.html"),
        "--json-output", str(tmp_path / "report" / "summary.json"),
        "--baseline", str(baseline),
    ])
    assert rc == 2


def test_cli_exit_0_on_scroll_warning_regression(tmp_path):
    sessions = tmp_path / "sessions"
    write_session(sessions, "scroll-12345678-1234-1234-1234-123456789ABC", [], frames=[
        {"t": 1.0, "dtMs": 100.0, "scroll": True},
        {"t": 1.1, "dtMs": 100.0, "scroll": True},
    ])
    baseline = tmp_path / "baseline.json"
    baseline.write_text(json.dumps({"warningMetrics": {"scroll.hitchTimeRatio": {
        "baseline": 0.01, "polarity": "lower", "maxRegressionPct": 100, "minAbsDelta": 0.02,
    }}}), encoding="utf-8")
    rc = ios_report.main([
        "--app-container", str(sessions),
        "--output", str(tmp_path / "report" / "index.html"),
        "--json-output", str(tmp_path / "report" / "summary.json"),
        "--baseline", str(baseline),
    ])
    assert rc == 0
    summary = json.loads((tmp_path / "report" / "summary.json").read_text())
    row = summary["baselineComparison"][0]
    assert row["metric"] == "scroll.hitchTimeRatio"
    assert row["status"] == "warning"
