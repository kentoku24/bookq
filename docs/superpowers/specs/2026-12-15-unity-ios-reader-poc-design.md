# Unity iOS reader PoC — 設計

## 目的

既存 SwiftUI 製 iOS アプリの reader / browse におけるスクロール時の引っかかり、
画像の再読み込み、ページ送り中のフレーム落ちを、Unity が構造的に改善できるかを
**破棄前提の比較用 PoC** で実測する。ユーザーが選択した方針は「全面移行の即時承認」
ではなく、「まず最小 Unity reader を作り、既存アプリと計測比較してから決める」こと。

この文書は production migration の承認ではない。PoC の結果が良くても、全面 Unity
化・Unity as a Library・ネイティブ最適化のどれへ進むかは別途設計と承認が必要。

## 背景と現状の問題

現行 iOS アプリは SwiftUI 製で、reader 以外にも OAuth/PKCE、Keychain、offline
download、search/facets、hidden roots、dual-reader、外部ディスプレイを持つ。
今回の PoC はそのうち画像 UX に効く部分だけを切り出す。

調査で分かった性能上の主要因候補:

- 画像キャッシュはメモリ内 `NSCache` だけで、URLCache は API 層の
  `reloadIgnoringLocalCacheData` により再利用されない。NSCache の上限は
  512MB に引き上げ済みだが、process 再起動や eviction 後は network + decode の
  やり直しになり得る。
- reader は移動中 fast tier (`?w=1600`)、停止後 full tier に切り替える。full tier は
  `/view` に `?w=` を付けないため、JPEG/PNG/GIF では原本 pass-through になり、
  fast/full の二重取得・二重 decode が起こり得る。
- SwiftUI の cell mount/unmount と `@State` 更新に画像 decode・キャッシュ
  eviction が重なると、scroll/pager の frame に乗りやすい。
- Unity も素の `Texture2D.LoadImage` は同期的で、この API を使うだけでは
  解決しない。`DownloadHandlerTexture` の worker-thread decode か、native
  ImageIO/Metal texture 経路を検証対象にする必要がある。

## 実験としての原則

この PoC は「Unity」を測る前に、少なくとも次の独立変数を分離しなければならない。

1. renderer/runtime（SwiftUI/UIKit vs Unity）
2. image pipeline policy（memory-only / disk cache / dedup / priority / cancel）
3. rendition tier policy（fast+original double fetch vs normalized single tier）
4. measurement artifact（clock, vsync source, fixture, server cache）

そのため、同一バイナリ内の launch argument で pipeline を切り替えられるようにし、
次の arms を記録する。

| arm | renderer | pipeline | 主な用途 |
|---|---|---|---|
| `swiftui-stock` | SwiftUI | 現行 pipeline + instrumentation | 現状 baseline |
| `swiftui-optimized` | SwiftUI | compressed disk cache + normalized tier | 安いネイティブ修正でどこまで改善するか |
| `unity-parity` | Unity | memory-only・stock に近い tier policy の ablation | renderer 差の近似分離 |
| `unity-optimized` | Unity | disk cache + normalized tier + priority/cancel | Unity で作れる best-effort UX |

完全な 2x2 にはならない。Unity の decode/threading model は UIKit と本質的に異なり、
`unity-parity` でも残る confound はレポートに明記する。それでも ablation がないと
「Unity の勝ち」ではなく「disk cache の勝ち」を測るだけになる。

## Goals

1. 専用 TEST_MODE bookq サーバー・同一合成ストレスライブラリに対し、
   上記 arms を同じ操作シナリオで計測する。
2. Unity PoC は最小限の browse grid と reader を持つ。
   - browse: 仮想化された tile grid、縦スクロール、tile タップで reader を開く
   - reader: RTL page turn、tap zone、drag/swipe、continuous position による
     strip slide、prefetch、portrait single / landscape spread
3. 画像 pipeline は PoC の中心対象とする。
   - priority queue、coalescing、明示的な cancellation domain、memory texture cache
   - compressed bytes の disk cache（`optimized` pipeline のみ）
   - server normalized `/thumb?w=400` / `/view?w=1600` の利用（`optimized` tier policy）
4. 計測は両平台で同じ観測定義に揃える。CADisplayLink 相当の vsync callback、
   input callback、image bound、次の vsync での visible mark、memory、network bytes、
   cache hit/miss、decode failure を JSON export する。
5. C# へ移植する reader/tree/domain rules は既存 conformance vectors で先に検証する。

## Non-goals

- production feature parity（auth、offline、search、visibility、dual-reader、
  外部ディスプレイ、accessibility、日本語 text layout、設定 UI）
- server 側の性能改善や API 変更
- Unity の最終的なアプリ architecture の決定
- App Store 配布、CI 常設、signing/provisioning の整備
- PoC コードをそのまま production 化すること

## Anti-goals

- startup time だけで速さを主張する
- simulator だけで結論を出す（実機が使えない場合は結論を保留する）
- Unity 側だけ低解像度にして不公平に勝たせる
- server cache を片方だけ暖めた状態で cold/warm を比較する
- live library のフォルダ名を計測ログやレポートへ出す
- pipeline ablation のない「framework + cache + tier policy 全部入り」比較を
  Unity 単体の優位として解釈する

## 採用アプローチ

### 採用: 比較用 throwaway PoC + pipeline ablation

`poc/unity-reader/` に最小 Unity プロジェクトを作り、既存 SwiftUI アプリを
control arm として同じ fixture・同じ入力・同じ指標で比較する。両アプリで
`-perfPipeline stock|optimized` を受け取り、pipeline policy を切り替える。

### 不採用: いきなり全面 Unity リライト

既存アプリの機能面積が大きく、auth/offline/pair/external display の parity を伴う
全面移行は高コスト。画像 pipeline が本当に速いか未検証のまま commit するのは
リスクが高い。

### 不採用: 現時点での Unity as a Library

立ち上げは早いが、browse grid の scroll jank を解決しない。Unity runtime と
SwiftUI runtime が共存し、runtime unload/memory lifecycle の制約もある。比較 PoC
の結果次第で検討し直す余地はある。

## Security / measurement boundary

- 計測 server は専用インスタンスとし、`LIBRARY_DIR` は合成 fixture だけを指す。
  実ライブラリをマウントした dev pool 環境では計測しない。
- cloudflared/Funnel は使わない。simulator は loopback、実機は tailscale serve の
  HTTPS URL のみを使う。Unity PoC に `NSAllowsArbitraryLoads` を入れない。
- TEST_MODE では server 側 auth は bypass され、credential自体は不要。dummy tokenは
  既存 iOS app を Ready state に入れるための client-side 都合であり、秘密ではない。
  Unity側は parityのため同じ decorative headerを付けてよいが、auth実装の対象ではない。
  非 TEST_MODE serverでは real PKCE flowが必要であり、この PoC の API layerを reuse
  してはいけない。
- run 前に harness が `/api/v1/tree` を検査し、root が synthetic fixture の
  allowlist（`reader_stress`, `format_work`, `archive_work.zip`, `grid_work_*`）
  だけであることを確認する。違ったら測定しない。
- summarizer は URL/path を出さない。event schema には path ではなく synthetic
  index/page number を入れる。
- disk cache key は per-install random key を混ぜた keyed hash とし、teardown では
  app uninstall または cache directory delete を行う。

## Repository layout

- `poc/unity-reader/` — Unity project（throwaway）
- `poc/perf-fixture/` — deterministic stress library generator
- `poc/perf-harness/` — scenario driver / result collector / summarizer
- `ios/Bookq/Perf/` — SwiftUI control app の DEBUG-only measurement hooks
- `docs/reports/2026-12-15-unity-ios-reader-poc.md` — 最終比較レポート

Unity の `Library/`, `Temp/`, `Logs/`, `obj/`, build output は commit しない。
内蔵 SSD を埋めないよう、これらは external SSD 側の cache directory へ向ける。

## Unity project / device configuration

- Unity `6000.3.30f1`、iOS Build Support、IL2CPP、Metal
- `Application.targetFrameRate` は device native refresh rate に合わせ、
  ProMotion では 120 を狙う。`CADisableMinimumFrameDurationOnPhone` を Info.plist
  に入れ、configured rate を JSON export に記録する。
- rendering は UGUI ScrollRect に依存しない。browse/reader とも pooled quad /
  mesh tile で構成し、visible window だけを描画する。
- chrome/debug text は最小限。UX 評価は画像 motion が対象で、text layout は
  評価しない。
- Input System enhanced touch を第一候補にし、touch timestamp が取れない場合は
  callback 時刻を使う。input latency は gesture recognizer を含む近似値として
  報告し、frame pacing を primary metric とする。

## API / domain model

必要な endpoint は次だけ。

- `GET /api/v1/tree`
  - response は `{kind,nodes,generation}` envelope。cold index build中の 202 は
    `Retry-After` を見て retry する。`since` / `depth` / `path` / `visibility` は
    PoC では使わず、run 内では unconditional full treeを1回だけ fetch する。
  - gzip responseは `UnityWebRequest` が decompress することを smoke check で確認する。
- `GET /api/v1/images?folder=...`（tree に image children が無い fallback のみ）
- `GET /thumb/...?w=400`（browse cover。`thumb-sprite` は PoC では使わない）
  - `TreeNode.coverUrl` があればそれを使い、`?w=400` だけを付与する。無い場合だけ
    legacy `thumb` 名から `/thumb/<encoded path>?w=400` を組み立てる。
- `GET /view/...?w=1600`（reader page）
  - `/thumb` と `/view` の width normalization は別 rule。本 PoC が使う 400/1600 は
    両方で validな integerなので、共有 normalize helperで値を変えてはいけない。
  - response headers/content-type を smoke checkし、silent passthrough originalが
    返っていないことを確認する。
- `PUT /api/v1/reading-positions` は対象外

URL encoding は `encode-path.json` vector に従う。`TreeNode` と reader chapter/spread
の規則は BookqCore の `TreeModels.swift` / `BrowseModel.swift` / `ReaderModel.swift`
を参照し、PoC に必要な部分だけを C# に移植する。特に flattened name を split しない、
RTL、chapter concatenation、spread offset、spacer の扱いは conformance vector と照合する。

Unity Test Framework の EditMode tests は `api/vectors/` の少なくとも次を読む。

- `work-chapters.json`
- `chapter-padding.json`
- `solo-spreads.json`
- `encode-path.json`

これらが green でない build の measurement run は無効とする。`languages` へ `csharp`
を追加するかは repo contract への影響が大きいため、この PoC では追加せず、Unity
project 内の test だけで vector を消費する。

## Image pipeline state machine

URL ごとの request は少なくとも次の状態を持つ。

```
missing -> queued -> downloading -> decoding -> ready
   |          |           |             |
   +----------+--cancelled/superseded--+
                         |
                       failed
```

必須 invariant:

1. cancellation domainを分離する。network byte read は abort できるが、
   `DownloadHandlerTexture` の worker-thread decode は abort できない可能性がある。
   decode中の cancel は bind 禁止であり、orphaned decode として count する。
2. coalesced request は refcount を持つ。1人の consumer が cancel しても、他の
   waiter が残る限り fetch/decode は継続する。waiter が全員居なくなった時だけ
   network abort を試みる。
3. cell/spread には generation を付ける。completion が来た時に
   `request.generation != cell.generation` なら texture を bind してはいけない。
   cache への保存は許可する。
4. `failed` の自動 retry は PoC では行わない。failure は `imageDecodeFailures` /
   `networkFailures` に count し、run ごとの determinism を保つ。
5. visible または adjacent quad に bind されている texture は eviction できない。
   pin/refcount を持ち、pin-blocked eviction を count する。
6. disk write が commit されるまで、その entry を disk-hit source として数えない。
   disk write 時間は read path の時間と分けて記録する。
7. disk cache key は keyed hash + stored URL verification で collision を検出する。

Memory budget（固定値・run JSON に記録）:

- decoded texture total: 384 MiB
- reader prefetch: ahead 8 pages / behind 3 pages（既存仕様と同じ）
- compressed disk cache: 512 MiB
- network concurrency: 4
- browse thumb width: 400
- reader normalized width: 1600（既存 fast tier `PageTurnMath.fastPageWidth` と同じ）

## Tier policy

- `stock` pipeline:
  - SwiftUI は現行通り fast=`?w=1600` / full=`?w` なし。
  - Unity parity armも可能な範囲で同じ二段階を再現する。ただし webp/avif/gif の
    original decode は Unity では成立しないため、失敗は `imageDecodeFailures` に
    記録し、勝った扱いにしない。
- `optimized` pipeline:
  - 両平台とも full tier は `/view?w=1600` normalized renditionを使う。
  - fast/full の二重 fetch を避け、同じ URL を reuse する。
  - Unity は webp/avif/gif original を直接 decode する必要がない。server normalized
    output が JPEG/PNG であることを harness が content-type で検査する。

fixture は JPEG だけでなく PNG/WebP/GIF と zip archive を含める。これは tier policy が
passthrough boundary を本当に越えているかを検査するためであり、Unity が decode を
skipして得をするためではない。

## Reader controller state machine

reader visual state は少なくとも次を区別する。

```
idle -> chasing -> idle
idle -> dragging -> settling -> idle
```

- continuous spread position `pos` を single visual truth とする
- `posTarget`・drag state・animation/chase stateを分けて記録する
- settled は `dragging == false && pos == posTarget` の時だけ
- spread index は rebuild 後は無効な識別子なので、prefetch/cancelは page identity
  (`folder` + `name`) に紐付ける
- orientation/spread rebuild 時は既存 SwiftUI と同じく snapし、stale indexに紐付く
  visual-position workをcancelする
- tap は edge 30% / center 40%。default は左 tap forward
- drag 方向は右 drag forward（RTL）、release commit は既存 `PageTurnMath` を参考にする
- settled 時は high tier、motion 中は fast tier。ただし `optimized` では両者同一 URLを
  使い、tier flip による二重 fetch を起こさない

## Browse grid controller

- flattened leaf entries を固定高 cell の virtualized gridで描画する
- visible rows + small overdraw だけ GameObject を active にし、 scroll position
  に応じて pool を recycle する
- cover は `/thumb?w=400` を使う。multi-thumb spriteやcell croppingは行わない
- tile textは省略または最小 debug label。scroll 性能と image lifecycle が対象なので、
  production 相当の日本語 typography は扱わない

## Measurement definitions

### clock / frame source

- SwiftUI: DEBUG-only `PerfHarness` が `CADisplayLink` timestamp差を記録する。
- Unity: iOS native pluginが `CADisplayLink` を main runloopに登録し、timestamp差を
  ring bufferに入れる。C# はそれを読み、editor fallbackでのみ `Time.unscaledDeltaTime`
  を使う。reportではこれを「display callback interval」と呼び、Metal present の
  厳密な真値ではないことを明記する。
- frame sample の `dtMs` は `CADisplayLink.timestamp` 差を使うが、event と frame sample
  の causal ordering 用 `t` は callback receipt time (`CACurrentMediaTime` / native equivalent)
  を使う。`timestamp` は frame clock であり、直前に記録された input/image-bound より
  過去になり得るため、混ぜると page-visible が image-bound より先に見える。
- input timestampは各アプリ内 callback 時刻。gesture recognizer latencyを含む近似値
  なので、cross-runtimeの絶対比較は secondary metricとする。
- run JSON には refresh rate、targetFrameRate、device、OS、arm、pipeline、tier widths、
  prefetch radius、memory budgetを必ず含める。

### visibility

- `image-bound`: texture/UIImage が renderable object/stateに入った時点。
- `page-visible`: `image-bound` 後最初の display callback。texture readyではない。
  ただし input 時点で対象ページが既に memory-residentな場合は新しい `image-bound`
  が発生しないため、harnessは input/landing 時に visibility markだけを queueし、
  cache-hit latency を後続の tier upgradeと誤 pairingさせない。
- `page-settled`: reader stateが idle に戻り、対象 spreadが integer positionに落ちた後の
  最初の display callback。rapid burstで途中入力が次入力により interruptされた場合、
  その target は settleしない。summarizerは unrelated final settleへ pairingせず、
  targetが inferできる settled sampleだけを input→settled に使う。
- browse-scroll では tileが viewport/overdraw windowに入った時点を `tile-needed`
  として記録し、同じ tile index の次の `page-visible` までを tile visible latencyとする。

### fixed device posture

この第一弾 matrixでは orientation を portrait に固定する。portraitでは single-page mode、
landscapeでは spread modeになり、browse cell aspect/column数も変わるため、端末の置き方を
未制御のまま測ると renderer差ではなく posture差を計測する。perf build両側を portrait-only
にする。landscape spreadの production parity自体は実装対象だが、 performance matrixへの
追加は別 dimension として後続で行う。

### cache states

- `cold`: fresh app process + cleared app container。server rendition cacheは両 arm共通で
  事前に warm する。
- `warm`: 同一 install の second launch。disk cacheの効果を測る。
- `hot`: 同一 process内 revisit。memory cacheの効果を測る。

これらを混ぜない。特に SwiftUI stock には disk cacheが無いので、`warm` で劣るのは
予想される asymmetry であり、それ自体が「disk cache追加の価値」のデータになる。

### Event schema

```json
{
  "client": "swiftui|unity",
  "arm": "swiftui-stock|swiftui-optimized|unity-parity|unity-optimized",
  "scenario": "reader-tap|reader-swipe|browse-scroll|reader-open",
  "run": 3,
  "device": {"model": "unknown", "os": "unknown", "refreshHz": 120},
  "config": {
    "targetFrameRate": 120,
    "readerWidth": 1600,
    "thumbWidth": 400,
    "prefetchAhead": 8,
    "prefetchBehind": 3,
    "textureBudgetMiB": 384,
    "diskCache": true,
    "concurrency": 4
  },
  "events": [
    {"t": 123.456, "type": "input", "name": "tap-forward"},
    {"t": 123.470, "type": "frame", "dtMs": 8.3},
    {"t": 123.482, "type": "mark", "name": "page-visible", "index": 4}
  ],
  "counters": {
    "imageNetworkBytes": 0,
    "imageDiskHits": 0,
    "imageMemoryHits": 0,
    "imageDecodeFailures": 0,
    "networkFailures": 0,
    "orphanedDecodes": 0,
    "pinBlockedEvictions": 0,
    "unityDecodeMsTotal": 0.0,
    "diskWriteMsTotal": 0.0
  }
}
```

`unityDecodeMsTotal` は explicit decode APIがある armだけの per-arm metricとする。
SwiftUI の `UIImage(data:)` は lazy decodeなので、同じ decode-ms counterを作らない。
SwiftUI側の decode costは frame impactとして解釈する。

## Stress fixture

`poc/perf-fixture/make_fixture.py` は deterministic な合成ライブラリを生成する。
依存は PEP 723 header で `pillow==13.0.0` / `numpy==2.4.6` に pin する。

- `reader_stress/series/ch-01..ch-12`: sibling concatenation が効く raw depth 2。
  各 9 ページ、計 108 ページ。memory-soak の 100 forward turnsを末端 clampなしで
  実行できることが必須。JPEG 2000x3000、line pattern + deterministic noise +
  large page number。原作は reader width 1600 より大きくし、fast/full tier の
  ピクセルコスト差が実在しない fixture にならないようにする。
- `format_work`: jpg/png/webp/gif mixed pages。normalized `/view?w=` boundaryを検査する。
- `archive_work.zip`: deterministic flat zip。server archive extraction latencyを
  workloadに含める。
- `grid_work_001..grid_work_120`: browse scroll用。root-level leaf works。
- `fixture-manifest.json`: path, byte size, sha256 を記録し、run前に harness が
  fixture identityを検証できるようにする。

生成物は `/tmp/bookq-unity-perf-library` など repo 外に置き、commit しない。

## Measurement scenarios

同じ serverを両 clientが使う。server-side rendition cacheは両 client共通で warm に
してから測る。client-side cache は cold/warm/hot を別 runに分ける。run順は 4 armsを
同一 run/scenario内で交互にし、熱 throttling の偏りを減らす。authoritative runnerは
SwiftUI/Unityをまたいで arm順を deterministic rotationさせる。client別 shell runnerは
単側 debug用であって、採用判断の本測定には使わない。各 scenario は最低 5 runs。
連続 runの間に冷却時間を入れる。

1. **reader-open cold**: app launch → fixed chapter open。engine-ready / tree-loaded /
   first-image-bound / first-page-visible を分け、launch-to-visible だけで判断しない。
2. **reader-tap hot/warm**: 20 forward taps。display callback interval、input→page-visible、
   input→settled、cache hit率を取る。
3. **reader-swipe hot/warm**: 10 RTL forward swipes。drag追従中の frame intervalと
   画像欠け率を取る。
4. **browse-scroll cold/warm/hot**: grid を一定速度で 3 回 fling。frame interval、
   tile画像の visible latency、network bytes、cache miss、再表示時の再 fetch 有無を取る。
5. **memory soak**: reader を 100 page turns した後の `phys_footprint`、eviction数、
   pin-blocked eviction数を取る。

指標:

- display callback interval p50/p95/p99、missed-vsync equivalents
  (`max(0, dt/frameInterval - 1)`) と deadline超過率
- input→page-visible / input→page-settled（secondary、recognizer latency込み）
- cold open decomposition（engine-ready, tree-loaded, first image, first visible）
- network bytes、memory/disk cache hit ratio、decode failures、orphaned decodes
- `phys_footprint` after soak

simulator は開発用の sanity check、採用判断は physical iPhone が接続できた場合の
結果を優先する。現時点では `Ken's 17` が Xcode 上 offline なので、実機結果が得られな
ければレポートに明記して結論を保留する。

## Pre-registered decision gate

PoC だけで全面移行を決めない。次を事前に固定する。

1. **performance gate**: `unity-optimized` が `swiftui-stock` より、tap/swipe/scrollの
   input window中の missed-vsync rate を少なくとも 50% 削減し、p99 display callback
   intervalが 2 frame interval以内に収まる。
2. **attribution gate**: `unity-optimized` が `swiftui-optimized` よりも、p99 frame
   intervalまたは page-visible medianで少なくとも 30% 改善する。改善しない場合は、
   全面移行ではなくネイティブ最適化を優先する。
3. **ablation sanity**: `unity-optimized` が `unity-parity` より改善しなければ、
   効果は renderer ではなく pipeline policy にあると解釈する。
4. **UX correctness gate**: warm/hot経路で visible cellの再 fetch / re-decode による
   placeholder flickerがなく、conformance vector testsが greenで、decode failureを
   隠して得た勝ちではないこと。
5. **memory feasibility gate**: memory soak後の `phys_footprint` が 512 MiB以内。
   超えても性能が速い場合は rewrite不可とはせず、memory designの再検討課題とする。

5 runsは exploratory noiseを測る最低限であり、p99の統計的保証ではない。ばらつきが
大きい場合は「再現しない」と記録し、runsを増やしても良いが、thresholdは結果を見て
変えない。

## 既知のリスク

- Unity license activation が未完了。`unity auth login` はユーザーのサインインが必要。
- physical iPhone が offline。provisioning/profile も過去の PoC では blocker になった。
- `DownloadHandlerTexture` が decode 後の GPU upload まで worker thread に逃がせるかは
  ドキュメントだけでは確定できない。実測で確認する。
- compressed disk cache hitを `Texture2D.LoadImage` で処理すると main-thread jank
  になり得る。native ImageIO decode + `CreateExternalTexture` の実験 armが必要に
  なる可能性が高い。
- SwiftUI optimized armは UIImage lazy decodeを変えられないため、Unity optimizedと
  完全に同じ pipelineではない。この residual confoundは報告する。
- Unity の text/accessibility 周りを省略するため、PoC の見た目は production UXを
  示さない。performance signalのみを見る。

## Builder に残す判断

- exact cell sizeとoverdraw row数（run JSONに記録する）
- native ImageIO/Metal pluginを実装するかどうか（初期計測で bottleneckが出た場合だけ）
- XCUITest coordinate driverとshell script driverのどちらが安定か
- Unity Input System / legacy touchのどちらが timestampを取れるか

次は builder 判断にしない（事前固定済み）: prefetch radius、reader width、thumb width、
memory budget、disk cache size、concurrency、retry policy、cache cold/warm/hot定義、
decision threshold。
