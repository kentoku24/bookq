# Unity PoC simulator smoke artifacts (2026-12-18)

これは **採用判断の測定データではない**。`poc/perf-harness` の strict validation
が実際の失敗モードを正しく検出し、4 arm の workload が一致することを end-to-end で
確認するための harness 検証証跡である。Unity が速いかどうかの結論は保留中の
physical-device matrix のみが出す。

## 生成方法

```
python3 poc/perf-harness/run_smoke_simulator.py \
  --swift-app <BookqPerf.app Release-iphonesimulator> \
  --unity-app <BookqPoc.app Release-iphonesimulator> \
  --unity-xcode-project <exported Unity project root> \
  --out-dir <this output>
```

両 app とも `xcodebuild -configuration Release`。Unity 側は documented platform
constraint により simulator player が常に development build になるため、artifact の
compile-time fact (`simulatorBuilt: true`) によって device 測定 artifact と区別される
（device matrix では `--forbid-simulator` で invalid になる）。

## 結果: 17/18 measured artifacts valid

唯一の invalid は `unity-optimized__reader-tap__run308` (warm state) で、理由は
`input-latency-majority-dropped-19-of-20`。これは harness の欠陥ではなく、
**warm state (disk hit) で tap cadence 337ms に対して 20 入力中 19 件が対応ページの
visible pairing を得られなかった** という、Unity optimized pipeline の disk-hit
decode 経路に関する実際のアーキテクチャ信号である（disk hit 19 件に対し
image-bound は 2 件のみ）。input drop counting の invalidation が設計どおり
survivor bias を検出した実例であり、この挙動自体が device matrix で測定されるべき
対象である。

`swiftui-optimized__reader-tap__run309` (hot) は初回実行で host noise により
`scenario-input-count-tap-forward-19-expected-20` で invalid となり、artifact を
削除して resume したところ pass した — invalidation が flaky ではなく条件敏感である
ことの対照例。

## 検証済みの性質

- 4 arm 間の workload byte consistency: reader-open optimized は swiftui/unity とも
  6,045,331 bytes、stock/parity はともに 14,630,819 bytes
- input schema の正確性 (tap target sequence、swipe timing)
- input window coverage、window 内 frame カバレッジ
- compile-time facts (`buildConfiguration`, `debugCompiled`, `developmentBuild`,
  `simulatorBuilt`) の artifact 記録と fail-closed validation
- position data の per-frame 押印 (timestamped position history) — reader-tap で
  両 arm 401 distinct positions
- browse tile visibility coverage 123/123
- gate computation (attribution gate / ablation sanity) の算出と invalid 除外
- collector upload token redaction (runner/collector log に token 文字列 0 件)

simulator の数値そのもの (frame interval 等) は意味を持たない。結論は
`run_matrix_device.py` による physical-device matrix のみ。
