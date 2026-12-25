# Unity/SwiftUI reader PoC perf summary

Artifacts are fixture-only and path-redacted. `display callback interval` is a CADisplayLink/display-callback approximation, not proof of exact Metal present timing.

## Aggregate by arm/scenario (median of runs)

| arm | scenario | cache | runs | input-frame p95 ms | input-frame p99 ms | input missed-vsync rate | input→visible med ms | network bytes | disk hits | memory hits | decode failures |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| swiftui-optimized | browse-scroll | cold | 1 | 16.67 | 16.67 | 1.0 | None | 5398989.0 | 0.0 | 540.0 | 0.0 |
| swiftui-optimized | browse-scroll | hot | 1 | 16.67 | 16.67 | 1.0 | None | 0.0 | 0.0 | 648.0 | 0.0 |
| swiftui-optimized | memory-soak | cold | 1 | 16.67 | 16.67 | 1.0 | 12.32 | 77144491.0 | 0.0 | 1078.0 | 0.0 |
| swiftui-optimized | reader-open | cold | 1 | 16.67 | 25.48 | 1.15 | None | 6045331.0 | 0.0 | 0.0 | 0.0 |
| swiftui-optimized | reader-swipe | cold | 1 | 16.67 | 17.49 | 1.09 | 9.16 | 12515038.0 | 0.0 | 128.0 | 0.0 |
| swiftui-optimized | reader-tap | cold | 1 | 16.67 | 16.67 | 1.0 | 12.19 | 19603324.0 | 0.0 | 215.0 | 0.0 |
| swiftui-optimized | reader-tap | hot | 1 | 16.67 | 16.67 | 1.0 | 12.71 | 0.0 | 2.0 | 232.0 | 0.0 |
| swiftui-optimized | reader-tap | warm | 1 | 16.67 | 16.67 | 1.02 | 16.81 | 0.0 | 26.0 | 215.0 | 0.0 |
| swiftui-stock | reader-open | cold | 1 | 16.67 | 26.22 | 1.37 | None | 14630819.0 | 0.0 | 0.0 | 0.0 |
| unity-optimized | browse-scroll | cold | 1 | 16.67 | 16.67 | 1.0 | None | 5248672.0 | 0.0 | 525.0 | 0.0 |
| unity-optimized | browse-scroll | hot | 1 | 16.67 | 16.67 | 1.0 | None | 0.0 | 0.0 | 630.0 | 0.0 |
| unity-optimized | memory-soak | cold | 1 | 16.67 | 16.67 | 1.01 | 10.32 | 77144491.0 | 0.0 | 1078.0 | 0.0 |
| unity-optimized | reader-open | cold | 1 | 16.67 | 39.14 | 1.09 | None | 6045331.0 | 0.0 | 0.0 | 0.0 |
| unity-optimized | reader-swipe | cold | 1 | 16.67 | 33.36 | 1.11 | 13.3 | 12515038.0 | 0.0 | 95.0 | 0.0 |
| unity-optimized | reader-tap | cold | 1 | 16.67 | 29.75 | 1.03 | 10.31 | 19603324.0 | 0.0 | 215.0 | 0.0 |
| unity-optimized | reader-tap | hot | 1 | 16.67 | 16.67 | 1.0 | 9.71 | 0.0 | 2.0 | 232.0 | 0.0 |
| unity-parity | reader-open | cold | 1 | 16.67 | 31.21 | 1.12 | None | 14630819.0 | 0.0 | 0.0 | 2.0 |

Hit/miss note: `input→visible` medians mix two mechanisms. The hit/miss split below separates memory-hit wakeup latency from miss (fetch+decode) latency; hot cache-state hit latency measures input-processing quantization, not loading, and is excluded from the attribution gate's latency term.

| arm | scenario | cache | hit med ms | miss med ms | dropped inputs ratio | position stall ratio |
|---|---|---|---:|---:|---:|---:|
| swiftui-optimized | browse-scroll | cold | None | None | None | None |
| swiftui-optimized | browse-scroll | hot | None | None | None | None |
| swiftui-optimized | memory-soak | cold | 12.32 | None | 0.0 | 0.03 |
| swiftui-optimized | reader-open | cold | None | None | None | None |
| swiftui-optimized | reader-swipe | cold | 9.16 | None | 0.0 | 0.69 |
| swiftui-optimized | reader-tap | cold | 12.19 | None | 0.0 | 0.13 |
| swiftui-optimized | reader-tap | hot | 12.71 | None | 0.0 | 0.21 |
| swiftui-optimized | reader-tap | warm | 16.81 | None | 0.0 | 0.13 |
| swiftui-stock | reader-open | cold | None | None | None | None |
| unity-optimized | browse-scroll | cold | None | None | None | 0.16 |
| unity-optimized | browse-scroll | hot | None | None | None | 0.15 |
| unity-optimized | memory-soak | cold | 10.32 | None | 0.0 | 0.04 |
| unity-optimized | reader-open | cold | None | None | None | 1.0 |
| unity-optimized | reader-swipe | cold | 12.0 | 599.2 | 0.0 | 0.7 |
| unity-optimized | reader-tap | cold | 10.31 | None | 0.0 | 0.16 |
| unity-optimized | reader-tap | hot | 9.71 | None | 0.0 | 0.21 |
| unity-parity | reader-open | cold | None | None | None | 1.0 |

## Pre-registered gates

1. performance gate: **unevaluated** — unity-optimized vs swiftui-stock: missed-vsync reduction >= 50% AND unity-optimized input-window p99 <= 16.67ms, all measured cells
2. attribution gate: **unevaluated** — unity-optimized vs swiftui-optimized: >= 30% improvement in input-window p99 OR input-to-visible miss median (hot excluded from latency), any measured cell consistent — AND across cells
3. ablation sanity: no improvement of unity-optimized over unity-parity attributes the effect to renderer/runtime rather than pipeline policy

measured cells: 7 of 12 (scenario × cache-state). A gate is `unevaluated` until every cell has valid artifacts in all four arms; evaluation happens only over valid measured runs.

| gate cell | scenario | cache | reduction/improvement | verdict |
|---|---|---|---:|---|
| performance | reader-open | cold | missed-vsync reduction 0.2081, p99 39.14ms | fail |
| attribution | reader-open | cold | p99 -0.5361, latency-miss None | fail |
| ablation | reader-open | cold | pipeline improvement within unity 0.033 | pipeline-policy |


## Runs

| file | arm | scenario | cache | valid | invalid reasons | frames | p95 ms | p99 ms | input→visible med ms |
|---|---|---|---|---:|---|---:|---:|---:|---:|
| swiftui-optimized__browse-scroll__run313__20261218T105405.589044Z.json | swiftui-optimized | browse-scroll | cold | True |  | 1739 | 16.67 | 16.67 | None |
| swiftui-optimized__browse-scroll__run315__20261218T105537.828972Z.json | swiftui-optimized | browse-scroll | hot | True |  | 2480 | 16.67 | 16.67 | None |
| swiftui-optimized__memory-soak__run317__20261218T105721.793951Z.json | swiftui-optimized | memory-soak | cold | True |  | 2707 | 16.67 | 16.67 | 12.32 |
| swiftui-optimized__reader-open__run303__20261218T104824.676921Z.json | swiftui-optimized | reader-open | cold | True |  | 511 | 16.67 | 16.67 | None |
| swiftui-optimized__reader-swipe__run311__20261218T105246.294094Z.json | swiftui-optimized | reader-swipe | cold | True |  | 956 | 16.67 | 16.67 | 9.16 |
| swiftui-optimized__reader-tap__run-307__20261218T104957.383611Z.json | swiftui-optimized | reader-tap | warm | True |  | 875 | 16.67 | 16.67 | 12.44 |
| swiftui-optimized__reader-tap__run305__20261218T104908.489698Z.json | swiftui-optimized | reader-tap | cold | True |  | 876 | 16.67 | 16.67 | 12.19 |
| swiftui-optimized__reader-tap__run307__20261218T105015.001485Z.json | swiftui-optimized | reader-tap | warm | True |  | 875 | 16.67 | 16.67 | 16.81 |
| swiftui-optimized__reader-tap__run309__20261218T110045.643006Z.json | swiftui-optimized | reader-tap | hot | True |  | 1416 | 16.67 | 16.67 | 12.71 |
| swiftui-stock__reader-open__run301__20261218T104742.876863Z.json | swiftui-stock | reader-open | cold | True |  | 422 | 16.67 | 16.67 | None |
| unity-optimized__browse-scroll__run314__20261218T105448.408984Z.json | unity-optimized | browse-scroll | cold | True |  | 1913 | 16.67 | 16.67 | None |
| unity-optimized__browse-scroll__run316__20261218T105628.184821Z.json | unity-optimized | browse-scroll | hot | True |  | 2393 | 16.67 | 16.67 | None |
| unity-optimized__memory-soak__run318__20261218T105817.631824Z.json | unity-optimized | memory-soak | cold | True |  | 2679 | 16.67 | 16.67 | 10.32 |
| unity-optimized__reader-open__run304__20261218T104845.307554Z.json | unity-optimized | reader-open | cold | True |  | 589 | 16.67 | 16.67 | None |
| unity-optimized__reader-swipe__run312__20261218T105320.006295Z.json | unity-optimized | reader-swipe | cold | True |  | 979 | 16.67 | 20.76 | 13.3 |
| unity-optimized__reader-tap__run-308__20261218T105041.494628Z.json | unity-optimized | reader-tap | warm | True |  | 884 | 16.67 | 17.41 | 10.53 |
| unity-optimized__reader-tap__run306__20261218T104933.962002Z.json | unity-optimized | reader-tap | cold | True |  | 885 | 16.67 | 16.88 | 10.31 |
| unity-optimized__reader-tap__run308__20261218T105107.479218Z.json | unity-optimized | reader-tap | warm | False | input-latency-majority-dropped-19-of-20 | 886 | 16.67 | 17.82 | 1140.81 |
| unity-optimized__reader-tap__run310__20261218T105220.064729Z.json | unity-optimized | reader-tap | hot | True |  | 1412 | 16.67 | 16.67 | 9.71 |
| unity-parity__reader-open__run302__20261218T104805.876969Z.json | unity-parity | reader-open | cold | True |  | 584 | 16.67 | 16.67 | None |
