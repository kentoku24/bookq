import importlib.util
from pathlib import Path

_SPEC = importlib.util.spec_from_file_location(
    "ios_perf_report", Path(__file__).resolve().parents[1] / "scripts/perf/ios_report.py")
ios_report = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(ios_report)


def test_expected_frame_uses_max_refresh_rate():
    records = [{
        "meta": {"scenario": "scroll", "maxRefreshHz": 120},
        "events": [],
        "frames": [{"dtMs": 16.7, "scroll": True}] * 4,
    }]
    frames = ios_report.aggregate_records(records)["all"]["frames"]
    assert abs(frames["expectedFrameMs"] - 1000.0 / 120.0) < 0.01
    assert abs(frames["hitchThresholdMs"] - 12.5) < 0.01
    assert frames["maxRefreshHz"] == 120


def test_page_turn_first_image_excludes_preloaded_and_splits_tiers():
    records = [{
        "meta": {"scenario": "page-turn", "maxRefreshHz": 120},
        "frames": [],
        "events": [
            {"type": "span", "name": "bookq.ux.pageTurnFirstImage", "durationMs": 4.0,
             "meta": {"outcome": "firstImage", "preloaded": "1", "tier": "full"}},
            {"type": "span", "name": "bookq.ux.pageTurnFirstImage", "durationMs": 6.0,
             "meta": {"outcome": "firstImage", "preloaded": "1", "tier": "fast"}},
            {"type": "span", "name": "bookq.ux.pageTurnFirstImage", "durationMs": 40.0,
             "meta": {"outcome": "firstImage", "preloaded": "0", "tier": "full"}},
        ],
    }]
    normalized = ios_report.normalize_metrics(records, [])
    metric = normalized["pageTurnFirstImage.duration_ms"]
    assert metric["count"] == 1
    assert metric["p50"] == 40.0
    assert metric["preloadedExcludedCount"] == 2
    assert metric["preloadedExcludedByTier"] == {"full": 1, "fast": 1}
