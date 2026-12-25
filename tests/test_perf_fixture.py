"""Small-shape validation for the deterministic iOS perf fixture generator."""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent / "fixtures"))
import perf_tree  # noqa: E402


def test_perf_fixture_small_shape_deterministic(tmp_path):
    root = tmp_path / "library"
    manifest = perf_tree.build(root, series_count=2, volumes_per_series=2, pages_per_volume=2)
    assert manifest["fixture_id"] == perf_tree.FIXTURE_ID
    assert manifest["page_count"] == 8
    assert len(list(root.rglob("*.png"))) == 8
    assert not (root / ".perf-templates").exists()

    first = sorted(p.name for p in root.iterdir() if p.is_dir())
    assert first == ["性能シリーズ001", "性能シリーズ002"]
    assert (tmp_path / "library" / "perf-fixture-manifest.json").exists()

    # The same invocation is byte/manifest deterministic (timestamps are not embedded).
    root2 = tmp_path / "library2"
    manifest2 = perf_tree.build(root2, series_count=2, volumes_per_series=2, pages_per_volume=2)
    assert manifest == manifest2
    written = json.loads((root / "perf-fixture-manifest.json").read_text())
    assert written["fixture_sha256"] == manifest["fixture_sha256"]
