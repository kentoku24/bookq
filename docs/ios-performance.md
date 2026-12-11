# iOS タイル UX パフォーマンス計測

この仕組みは **計測専用** です。`-perfSession` または `-perfHUD` が無い通常起動では、frame sampler・signpost・ファイル出力・HUD はすべて無効です。既存レイアウトの変更を避けるため、scroll 検出も 0 サイズの preference marker を使います。

## 計測対象

| scenario | signpost / event | 意味 |
| --- | --- | --- |
| initial grid | `bookq.ux.initialGrid` | 起動から root grid の最初の表示 |
| scroll | frame JSONL | drag/deceleration 中の frame interval。simulator では warning-only |
| drilldown | `bookq.ux.browseDrilldown` | folder tile tap から次 level の最初の表示 |
| cover load | `bookq.ux.imageCoverLoad` | cover の network/decode/first usable image |
| reader open | `bookq.ux.readerOpen` | leaf tile tap から最初の reader page image |
| diagnostics | `browse.levelQuery` / `browse.selfTiles` / `browse.leafPaths` / `bookq.ux.libraryTreeLoad` / `bookq.ux.visibilityRefresh` | 回帰の原因候補を切り分ける補助データ |

## 大型合成 fixture

`tests/fixtures/perf_tree.py` は deterministic な `ios-perf-v1` を生成します。既定形状は **72 series × 4 volumes × 3 pages = 864 pages** です。画像は 480×720 PNG で、複数 template への hardlink を使うため実 decode path を残しつつ disk を節約します。

```bash
python3 tests/fixtures/perf_tree.py /tmp/bookq-ios-perf/library
```

fixture shape を変える場合は fixture id も変え、baseline を混ぜないでください。CI の baseline comparison では `perf-fixture-manifest.json` の `fixture_id` / `fixture_sha256` を committed baseline と照合し、mismatch は性能 pass/fail ではなく explicit error として report を exit 2 にします。simulator fixture・physical device・live library は別母集団です。

## シミュレータ計測

TEST_MODE server を大型 fixture に向けて起動し、perf-only runner を実行します。

```bash
BOOKQ_TEST_MODE=true BOOKQ_STATE_DIR=/tmp/bookq-perf-state \
  LIBRARY_DIR=/tmp/bookq-ios-perf/library BOOKQ_WEB_DIR="$PWD/web" \
  BOOKQ_BIND=127.0.0.1:8080 ./rust/target/debug/viewer-rs &

IOS_PERF_ONLY=1 .github/scripts/ios-ui-test.sh http://127.0.0.1:8080
```

`IOS_PERF_ONLY=1` は `BookqPerf.xcscheme`（Release test action）を使い、`BookqUITests/PerfUITests` のみを実行します。通常の functional CI はこのテストを `XCTSkip` します。

perf scenario 名には実行順を示す numeric prefix が付いています。initial grid / drilldown / reader open を先に測り、その後 scroll、最後に cover load を測ります。CI では test 前に fixture generator の `--prewarm` が tree scan と全 series の multi-cover sprite rendition を温めます。したがって simulator gate は server-side cold generation throughput ではなく、client behavior の regression を測ります。cover load の意味は **client image cache cold / server thumbnail cache warm** です。server-side thumbnail generation 自体の初回コストを別途見たい場合は prewarm を外した local run 側の診断データで扱い、cover hard gate の母集団には混ぜません。cover test では先頭の cache clear を measurement boundary として一度だけ使い、iteration ごとの clear で in-flight fetch を cancel しません。これにより、cancel された長時間 sample が `failed` として除外されて母集団が軽く見える bias を避けます。

成果物:

- `ios/build/ios-test-results/tests.xcresult` — XCTest signpost metric を含む結果
- `ios/build/ios-test-results/perf-sessions/` — app 内 JSONL (`events.jsonl`, `frames.jsonl`)
- `ios/build/ios-test-results/perf-report/index.html` — standalone HTML report
- `ios/build/ios-test-results/perf-report/summary.json` — CI / trend 用 JSON
- `ios/build/ios-test-results/perf-report/report.md` — PR/CI summary 用 Markdown
- `ios/build/ios-test-results/perf-report/raw/` — sanitize 済み raw metrics/JSONL copy

別ディレクトリへ出力する場合:

```bash
IOS_PERF_ONLY=1 IOS_TEST_RESULTS=ios/build/ios-perf-results \
  .github/scripts/ios-ui-test.sh http://127.0.0.1:8080
```

検証後は `./scripts/sim-teardown.sh` を実行してください（runner 経由なら自動で呼ばれます）。

## report の再生成

simulator の app data container から直接再生成できます。

```bash
UDID=<simulator-udid>
CONTAINER=$(xcrun simctl get_app_container "$UDID" dev.bookq.reader data)
python3 scripts/perf/ios_report.py \
  --xcresult ios/build/ios-test-results/tests.xcresult \
  --app-container "$CONTAINER" \
  --output ios/build/perf-report/index.html \
  --json-output ios/build/perf-report/summary.json
```

## HUD / 手動実測

perf 起動では小さい HUD を表示できます。HUD は直近 frame interval、scroll 中 p90、event 数、flush 状態を表示し、manual use 中の体感と JSONL event を同じ時系列で追うためのものです。XCUITest の synthetic input と実指操作は同じ測定母集団として扱わず、実指操作は HUD/JSONL の手動観察として記録します。

simulator への手動 launch 例:

```bash
xcrun simctl launch booted dev.bookq.reader \
  -perfSession manual-$(date +%s) -perfHUD
```

flush は HUD を expand した `flush` ボタン、または perf UI test の hidden control が使います。ファイルは `flush` 完了時にのみ書かれるため、scroll 中の file I/O はありません。

## live library のプライバシー

live library では **必ず `-perfRedactPaths` を付けてください**。folder/work/path/URL は hash 化され、実フォルダ名は code・log・report・PR artifact に出ません。live fixture の folder 名を issue/PR/report に貼らない既存ルール (`tests/live/README.md`) をそのまま適用します。

```bash
xcrun simctl launch booted dev.bookq.reader \
  -perfSession live-manual -perfHUD -perfRedactPaths
```

物理実機では GitHub Actions が端末を操作できないため、正式な実機値は local scripted/manual measurement として扱います。`./scripts/ios-device-deploy.sh --release` で dev app を入れ、HUD と `-perfRedactPaths` を使って採取します。実機 report は simulator baseline と比較せず (`--no-baseline`)、truth ordering は `実機 Release > 実機 Debug > simulator Release` です。

## baseline

committed baseline は `ios/perf/baseline.simulator.json` です（CI gate 化は PR2）。canonical simulator Release run を検証した後にだけ、次の explicit command で更新します。CI や通常の report 生成から自動更新はしません。

```bash
python3 scripts/perf/ios_report.py \
  --app-container <perf-sessions-or-container> \
  --update-baseline
```

hard gate 対象は drilldown / cold cover load / reader open に限定し、scroll/hitch metric は simulator では warning-only です。実機値と simulator 値を同じ baseline に混ぜないでください。hard-gated metric が欠損した場合は fail、warning metric が欠損した場合は warning として扱われます。reader open は parallel page prefetch を伴うため simulator 上の分散が大きく、5 measured iterations の median を使います。また iteration 終了前に page fetch の drain を待ち、cache clear が次 iteration の network measurement を cancel/perturb しないようにします。

### Physical-device smoke

`scripts/perf/ios_device_measure.sh --server-url http://<mac-hostname>.local:8081` deploys the Release dev app, launches it with perf recording/HUD enabled, copies only the current `Library/Application Support/perf/<session>` through `devicectl`, and renders the same HTML report without comparing the simulator baseline. Plain HTTP is limited to synthetic TEST_MODE measurement on a Bonjour/unqualified LAN hostname; use trusted HTTPS for remote servers. Raw IP literals remain rejected because modern iOS ATS does not reliably allow them. The harness does not reset the installed app: it must not delete offline books or reading positions on a development device. Each run writes an isolated output subdirectory and fails if the copied session does not contain a completed library tree load. The device must be paired, trusted, unlocked, and kept awake; launch/copy failures are hard errors rather than silent skips. Automated physical XCUITest still depends on separate provisioning/bundle-id setup, so this harness is the explicit fallback.
