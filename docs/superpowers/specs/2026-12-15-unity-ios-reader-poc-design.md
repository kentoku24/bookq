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
- cloudflared/Funnel は使わない。simulator は loopbackを使う。physical matrixでは
  dev containerの loopback publishへ到達するため、測定中だけ Mac LAN上の一時 TCP forwarderを
  立てる plain HTTP経路を使ってよい。対象は synthetic fixtureと dummy tokenだけであり、
  real library/credentialを載せたserverへ向けてはいけない。Unity/SwiftUI perf buildには
  `NSAllowsArbitraryLoads` ではなく local-networking限定の ATS例外だけを入れ、collector /
  forwarder processは matrix終了時に停止する。artifact collectorは runごとの unguessable
  upload-token pathを要求し、8MiB上限・socket timeout付きの sequential serverとして動かす。
  tokenは runner/collector log、devicectl launch JSON、保存artifactへ平文で残さず、`<run-token>` にredactする。
  これは認証済みLANを作るためではなく、同一LAN上の無関係な送信が artifact filename待機へ
  混入するのを防ぐ measurement-integrity 対策である。SwiftUI perf buildは通常の開発版とは
  別の `dev.bookq.reader.perf` / `BookqPerf.app` とする。fresh-installで cacheを隔離しても
  `dev.bookq.reader.dev` の offline downloadや local stateを消さないためであり、runnerは
  install/uninstall前に built `.app` の `CFBundleIdentifier` を検証して不一致なら停止する。
  iOS Local Network privacyは unicast LAN
  accessにも適用され、MDM/devicectlから事前付与できない。matrix開始前に両計測app（perf SwiftUI / Unity PoC）の初回
  promptを人間が承認し、runnerの endpoint preflightで到達性を確認する。再installで
  permissionが消える端末挙動が確認された場合は、network blocked artifactを性能データと
  混同せず、cache-reset方式または manual approval手順を先に修正するまで matrixを停止する。
- TEST_MODE では server 側 auth は bypass され、credential自体は不要。dummy tokenは
  既存 iOS app を Ready state に入れるための client-side 都合であり、秘密ではない。
  Unity側は parityのため同じ decorative headerを付けてよいが、auth実装の対象ではない。
  非 TEST_MODE serverでは real PKCE flowが必要であり、この PoC の API layerを reuse
  してはいけない。
- perf launch では version/auth probe、health probe、visibility fetch/filter/judgment、
  reading-position sync、facet/search warm-up、pair resume などの production service
  traffic を両側とも measured workload から外す。tree/images/thumb/view 以外の API
  traffic は renderer比較の対象ではなく、Unity vertical slice に対応実装がない
  serviceを片側だけ走らせない。synthetic fixtureには hidden/offline workがないため、
  perf browseでは visibility/offline filteringそのものも bypassして entry集合を固定する。
- run 前に harness が `/api/v1/tree` を検査し、root が exactly 123個（`grid_work_001..120`
  120個 + `reader_stress` + `format_work` + `archive_work.zip`）、`reader_stress` の image数が
  108であることを確認する。allowlist外 rootや partial fixtureでも測定しない。加えて pinned
  manifestから選んだ sample fileの byte size/SHA256を `/image` original fetchで検証し、
  normalized `/view?w=1600` が JPEG/PNGを返すことを server preflightで確認する。
- summarizer は URL/path を出さない。event schema には path ではなく synthetic
  index/page number を入れる。
- disk cache key は per-install random key を混ぜた keyed hash とし、teardown では
  app uninstall または cache directory delete を行う。

## Repository layout

- `poc/unity-reader/` — Unity project（throwaway）
- `poc/perf-fixture/` — deterministic stress library generator
- `poc/perf-harness/` — scenario driver / result collector / summarizer
- `ios/Bookq/Perf/` — SwiftUI control app の measurement hooks。simulator sanity では
  DEBUG buildを使ってよいが、authoritative physical matrix は Release optimizationを
  必須とし、狭い `BOOKQ_PERF` compilation conditionだけで harness/token injectionを
  有効化する。-Onone buildの frame dataを採用判断に使わない。`BOOKQ_PERF` は
  throwaway measurement build専用の compile flagであり、production/release distribution
  buildへ残してはならない。
- `docs/reports/2026-12-15-unity-ios-reader-poc.md` — 最終比較レポート

Unity の `Library/`, `Temp/`, `Logs/`, `obj/`, build output は commit しない。
内蔵 SSD を埋めないよう、これらは external SSD 側の cache directory へ向ける。

## Unity project / device configuration

- Unity `6000.3.30f1`、iOS Build Support、IL2CPP、Metal
- `Application.targetFrameRate` は device native refresh rate に合わせ、
  ProMotion では 120 を狙う。`CADisableMinimumFrameDurationOnPhone` を Info.plist
  に入れ、configured rate を JSON export に記録する。
- rendering は UGUI ScrollRect に依存しない。browse/reader とも pooled quad /
  mesh tile で構成し、visible window だけを描画する。PoCは backbuffer readbackを
  行わないため、Metal write-only backbufferを有効化する。Unityの保守的なdefaultを
  そのまま採用して renderer比較を不利にしない。
- chrome/debug text は最小限。UX 評価は画像 motion が対象で、text layout は
  評価しない。
- physical matrixの deterministic workloadは programmatic input driverを使う。event名は
  `programmatic-*` または `tap-forward` 等の harness eventであり、生の touch timestampを
  主指標にしない。manual touch補助入力では Unity legacy touch / SwiftUI gesture callback時刻を
  使い、input latency は gesture recognizerを含む近似値として報告する。frame pacing を
  primary metricとする。
- iOS実機で Unity managed `Environment.GetCommandLineArgs()` は devicectl launch argumentsを
  受け取れないことがある。Unity PoCは `NSProcessInfo.processInfo.arguments` を返す native
  bridgeを持ち、managed argvより多い場合にそちらを使う。物理 matrix前に少なくとも simulator
  で scenario/pipeline/cacheState/run/upload URLが artifactへ反映されることを確認する。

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

必須 invariant（`optimized` arm。`stock` armは incumbent semanticsの controlであり、
cell generationによる stale-bind防止だけを両側で保つ。stockでは view/cell消失後の
network/decodeを abortしない挙動も比較対象に含める）:

1. cancellation domainを分離する。network byte read は abort できるが、
   `DownloadHandlerTexture` の worker-thread decode は abort できない可能性がある。
   decode中の cancel は bind 禁止であり、orphaned decode として count する。
2. coalesced request は refcount を持つ。1人の consumer が cancel しても、他の
   waiter が残る限り fetch/decode は継続する。waiter が全員居なくなった時だけ
   network abort を試みる。reader prefetch corridor が更新されたときは corridor
   外になった URL だけを cancelし、corridor内に残る in-flight request は継続する。
   全 corridor を毎ターン abort/restart すると、有用な cancellation ではなく
   churn を測ることになる。
3. cell/spread には generation を付ける。completion が来た時に
   `request.generation != cell.generation` なら texture を bind してはいけない。
   cache への保存は許可する。
4. `failed` の自動 retry は PoC では行わない。failure は `imageDecodeFailures` /
   `networkFailures` に count し、run ごとの determinism を保つ。
5. visible または adjacent quad に bind されている texture は eviction できない。
   pin/refcount を持ち、pin-blocked eviction を count する。
6. disk write が commit されるまで、その entry を disk-hit source として数えない。
   disk write は write-behindとし、input→visible critical pathで commit を待たない。
   disk write 時間は read path の時間と分けて記録する。ただし warm seed runでは
   process終了による commit raceを seed状態に混ぜないため、configured duration boundaryを
   記録した後・artifact finalize前に detached disk writeを短時間 drainする。drain timeoutは
   optimized runの disk-cache integrity failureとして invalidにする。
7. disk cache key は keyed hash + stored URL verification で collision を検出する。

Memory budget（固定値・run JSON に記録）:

- decoded texture total: 384 MiB
- reader prefetch: ahead 8 pages / behind 3 pages（既存仕様と同じ）
- compressed disk cache: 512 MiB
- network concurrency: 4（`optimized` armsの explicit queue。`swiftui-stock` / `unity-parity` は
  incumbentに近い unstructured schedulingを再現するため explicit capを付けず、artifactでは
  concurrency=0として記録する。Unity parity側は実装上も request coalescing/pumpを通るが、
  capが無限大なので queueing delay自体は除去される。残る implementation-shape confoundは reportへ明記する）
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

perf harness では reader も page image 自体に注目し、control arm の production-only
chrome / zoom wrapper / retry UI / external-display publish を measured surface から
外す。これらの機能自体は重要だが、この PoC が分離したいのは renderer + image pipeline
であり、Unity vertical slice に未実装の機能コストを framework差として数えないためである。

reader visual state は少なくとも次を区別する。

```
idle -> chasing -> idle
idle -> dragging -> settling -> idle
```

- continuous spread position `pos` を single visual truth とする
- mounted image window も control と合わせる。settled では現位置±1 spread、
  chase中は±3 spreadだけ実画像を active/load対象にし、それ以外は placeholder
  または inactive にする。offscreen でも texture fetch/pin が走る幅が renderer間で
  違うと cache pressure と frame cost を workload差で汚すためである。
- `posTarget`・drag state・animation/chase stateを分けて記録する
- settled は `dragging == false && pos == posTarget` の時だけ
- spread index は rebuild 後は無効な識別子なので、prefetch/cancelは page identity
  (`folder` + `name`) に紐付ける
- orientation/spread rebuild 時は既存 SwiftUI と同じく snapし、stale indexに紐付く
  visual-position workをcancelする。pooled slotは通常のページ送りでは stable identityを
  維持するが、mode rebuildで同じ spread番号のページ構成が変わる時だけ一旦 deactivateし、
  新しいページ構成へ必ず再bindする
- tap は edge 30% / center 40%。default は左 tap forward
- drag 方向は右 drag forward（RTL）、release commit は既存 `PageTurnMath` を参考にする
- settled 時は high tier、motion 中は fast tier。ただし `optimized` では両者同一 URLを
  使い、tier flip による二重 fetch を起こさない
- pooled viewは中心からの相対位置ではなく spread identityに安定対応させる
  （Unityでは candidate window幅と同じ pool sizeの modulo ring）。page turnのたびに
  全 resident viewが隣 slotへ付け替わる実装は、prefetch済みの正しい画像まで
  破棄して flickerと測定汚染を起こす。それでも別ページへ再割当てするときは
  旧 texture/pin/loadを即時 unbindし、placeholderへ戻す。旧画像を残せるのは
  同一ページ内の tier upgrade中だけである。別ページ画像を進行中ページとして
  描画するのは latency zero化ではなく correctness bugである。

## Browse grid controller

- flattened leaf entries を固定高 cell の virtualized gridで描画する。
  perf harness では両側とも production browse chrome・badge・progress・download
  control・typography を除き、fixed 2:3 cover のみを描画する。cell pitch/gapは
  SwiftUI control と同じ 8pt logical spacingに合わせ、renderer差を装飾差や
  scroll距離差と混ぜない。
- visible rows + small overdraw だけ GameObject を active にし、 scroll position
  に応じて reuse する。fixture が固定 123 entriesの throwaway PoCでは、Unity側は
  entry数ぶんの低コスト quad objectを事前生成して inactive化する実装でよい。
  rendering/binding/fetch は active windowに限定することが要件であり、無制限
  production library向けの本実装では固定サイズ pool recycleに戻す。Unityの overdraw
  は1 rowに固定する。
- SwiftUI perf gridも列数を固定3に揃える。端末幅による responsive column countは
  production UXの一部だが、この synthetic comparisonでは scroll distance/visible rows/
  fetch timingを左右する外生変数なので制御変数として固定する。LazyVStack の正確な
  preload distance は framework-internalで固定できないため、run JSONには unknown を
  示す `-1` を記録し、Unityの explicit 1-row overdrawとの residual confoundとして
  reportへ明記する。cell width / row pitch / viewport logical sizeは両側の run JSONに
  記録し、意図しない geometry driftを検出できるようにする。
- cover は `/thumb?w=400` を使う。multi-thumb spriteやcell croppingは行わない
- tile textは省略または最小 debug label。scroll 性能と image lifecycle が対象なので、
  production 相当の日本語 typography は扱わない

## Measurement definitions

### clock / frame source

- SwiftUI: harness opt-in時の `PerfHarness` が `CADisplayLink` timestamp差を記録する。
  simulator sanity では DEBUG を使ってよいが、physical matrix では Release + `BOOKQ_PERF`
  buildであることを前提にする。
- Unity: iOS native pluginが `CADisplayLink` を main runloopに登録し、timestamp差を
  ring bufferに入れる。C# はそれを読み、editor fallbackでのみ `Time.unscaledDeltaTime`
  を使う。reportではこれを「display callback interval」と呼び、Metal present の
  厳密な真値ではないことを明記する。
- frame sample の `dtMs` は `CADisplayLink.timestamp` 差を使う。frame sampleには
  callback receipt time `t` と display frame clock `frameT` を分けて保存し、
  `startT = frameT - dt` も記録する。event の causal ordering には receipt timeを使い、
  frame intervalが input windowと重なるかの判定には display frame clockを使う。
  `timestamp` は frame clockであり、直前に記録された input/image-bound より過去に
  なり得るため、混ぜると page-visible が image-bound より先に見える。逆に delayed
  callback receiptだけで window attributionすると、windowをまたいだ長い frameを
  censorしてしまう。
- input window frame attribution は `frame_start <= window_end && frame_end >= window_start`
  の overlap判定とする。p99/deadlineの denominatorは deviceが実際に露出した refreshHz
  ではなく、事前固定の targetFrameRate=120 を使う。ProMotionが熱/電力状態で60Hzへ落ちた
  こと自体を悪化として隠さないためである。
- manual input timestampは各アプリ内 callback 時刻。gesture recognizer latencyを含む近似値
  なので、cross-runtimeの絶対比較は secondary metricとする。deterministic workloadでは
  input event timestampを「scheduled user-input time」とし、driver task / engine Updateが
  実際に mutationを処理した時刻へ postdateしない。main-thread backlogや次フレームまでの
  待ちはユーザー応答性の一部なので latencyに含める。
- run JSON には refresh rate、targetFrameRate、device、OS、arm、pipeline、tier widths、
  prefetch radius、memory budget、configured durationを必ず含める。artifact final boundaryは
  frame delta積算ではなく event/frame clockと同じ wall clockで判定する。負荷時に update batchingや
  frame pacing差が測定窓そのものをずらすことを防ぐためである。summarizerは arm/scenario/run/
  cache-state/client整合、fixed config値、native display clock、launch argument presence、
  measured counter window、duration未到達、input-window tail coverage、frame clock ordering、
  exact input count/target、browse sweep completion/duration、browse tile visibility coverage、
  image-quiescence timeoutを検査し、欠けた artifact を aggregateへ混入させない。
  viewport logical sizeと browse column/cell/row-pitchは artifact単体の contractに加え、
  全 arm間でも一致を検査する。orientation/safe-area/logical-unit driftを renderer差と
  混同しないためである。scenario durationは input後の tailだけでなく startupと
  cache-state primingのばらつきも吸収する必要がある。browseの固定 20.5s input
  windowに対し、coldは startup遅延を吸収する 32s、hotはそこへ priming時間を
  加えた 40sを使い、多少遅れても artifact final boundaryが window tailを削らない
  ようにする。余分な idle tailは fixed input window外なので renderer比較の主指標を
  歪めない。

### visibility

- `image-bound`: texture/UIImage が renderable object/stateに入った時点。
- `page-visible`: `image-bound` 後最初の display callback。texture readyではない。
  ただし input 時点で対象ページが既に memory-residentな場合は新しい `image-bound`
  が発生しないため、harnessは input/landing 時に visibility markだけを queueし、
  cache-hit latency を後続の tier upgradeと誤 pairingさせない。
- `page-settled`（artifact上のevent名は `reader-settled`）: reader stateが idle に
  戻り、対象 spreadが integer positionに落ちた後の最初の display callback。rapid burstで
  途中入力が次入力により interruptされた場合、その target は settleしない。summarizerは
  unrelated final settleへ pairingせず、targetが inferできる settled sampleだけを
  input→settled に使う。
- programmatic turn inputは pre-turn pageを `index`、解決済み landing pageを `target`
  に持つ。targetが存在する input→visible pairingは exact targetだけを使い、隣接ページや
  stale tier upgradeの完了を代用しない。targetが無い legacy/manual inputだけ direction-based
  fallbackを使う。spacerをまたぐ chapter境界で方向だけから landing pageを誤推定しない
  ためである。
- browse-scroll では tileが viewport/overdraw windowに入った時点を `tile-needed`
  として記録し、同じ tile index の次の `page-visible` までを tile visible latencyとする。

### Unity texture creation defaults

`DownloadHandlerTexture` の default は readable + mip chainであり、upload costと
memoryを SwiftUI側より約33%増やす。PoCの page/cover textureは C# から pixel readback
せず、mipmap chainも利用しないため、`DownloadedTextureFlags.None` で作成する。
canonical memory accountingは width × height × 4のまま両平台共通とし、実メモリは
phys_footprintで観測する。

### fixed device posture

この第一弾 matrixでは orientation を portrait に固定する。portraitでは single-page mode、
landscapeでは spread modeになり、browse cell aspect/column数も変わるため、端末の置き方を
未制御のまま測ると renderer差ではなく posture差を計測する。perf build両側を portrait-only
にする。landscape spreadの production parity自体は実装対象だが、 performance matrixへの
追加は別 dimension として後続で行う。

### cache states

- `cold`: fresh app process + cleared app container。server rendition cacheは両 arm共通で
  事前に warm する。
- `warm`: 同一 install の second launch。disk cacheの効果を測る。authoritative runnerは
  measured cellの直前に同じ scenarioを負数 run indexの seedとして実行し、seed artifactをsummary集計から
  除外する。seed indexは対応する measured runの符号反転にし、複数cellのseed artifactを区別できるようにする。
  write-behind disk commitの競合で warm runの成否が変わらないよう、seed終了後に短い
  drain windowを置く。measured optimized artifactは `diskEntriesAtStart > 0` と少なくとも1件の
  disk hitを持たなければ invalidとする。image disk cache以外の persisted state
  （tree snapshot、reading position、visibility/offline state）は cache-state変数に含めず、
  perf modeでは復元・書込みを行わない。
- `hot`: 同一 process内 revisit。memory cacheの効果を測る。測定 inputを送る前に、readerでは
  20 forward + 20 backward turnsを input eventなしで行って初期ページへ戻り、browseでは1回の
  down/up sweepを input eventなしで行う。この priming自体は input windowに入れない。priming終了時に
  in-flight image requestまたは write-behind disk writeが残っている場合は image queueと disk writeが quiescentに
  なるまで待ってから measured inputへ進み、priming由来の completion/cache-writeを measured counterへ混入させない。readerではこの後に1sのidle lead-inを置く。
  measured artifactは少なくとも1件の memory hitを持たなければ invalidとする。
- `cold`/`hot` は fresh installまたは fresh processから始めるため、optimized artifactの
  `diskEntriesAtStart` は0でなければ invalidとする。cold browse run内で populateしたcacheを
  同じrun内で再利用すること自体は legitimateなので、hit countではなく初期 occupancyを見る。

これらを混ぜない。特に SwiftUI stock には disk cacheが無いので、`warm` で劣るのは
予想される asymmetry であり、それ自体が「disk cache追加の価値」のデータになる。

hot priming は測定 inputと同じ processで行われるため、network bytes/cache hit/eviction/
decode時間などの workload counterを run累積のまま解釈してはいけない。両 harnessは
scenario固有の measured input burst開始時（reader-openでは `open-reader`、tap系では
`programmatic-tap-burst`、swipe系では `programmatic-swipe-burst`、browseでは
`programmatic-scroll-sweeps`）に counter baselineを取り、configured durationの wall-clock
boundaryで freezeした cumulative `counters` との差分 `measuredCounters` を artifactへ書く。
warm seed determinismのための write-behind drainや artifact uploadは freeze後に行い、measurement windowを延長しない。
summarizerの network bytes/cache hit/eviction/pipeline timingは measuredCountersを使い、
transport/decode/disk-write failureは priming中の失敗も測定状態を汚し得るため cumulative countersで validity判定する。
freeze境界をまたいで unwindした correctness failureだけは post-freezeでも累積counterへ記録する。
measuredCountersが無いartifactは invalidとする。

### Event schema

```json
{
  "client": "swiftui|unity",
  "arm": "swiftui-stock|swiftui-optimized|unity-parity|unity-optimized",
  "scenario": "reader-open|reader-tap|reader-swipe|browse-scroll|memory-soak",
  "run": 3,
  "cacheState": "cold|warm|hot",
  "device": {"model": "unknown", "os": "unknown", "refreshHz": 120, "nativeVsync": true},
  "config": {
    "targetFrameRate": 120,
    "readerWidth": 1600,
    "thumbWidth": 400,
    "prefetchAhead": 8,
    "prefetchBehind": 3,
    "textureBudgetMiB": 384,
    "diskCache": true,
    "concurrency": 4,
    "cacheState": "cold|warm|hot"
  },
  "events": [
    {"t": 123.456, "type": "input", "name": "tap-forward", "index": 3, "target": 4},
    {"t": 123.482, "type": "mark", "name": "page-visible", "index": 4}
  ],
  "frames": [
    {"t": 123.470, "startT": 123.4617, "frameT": 123.470, "dtMs": 8.3}
  ],
  "counters": {
    "imageNetworkBytes": 0,
    "imageDiskHits": 0,
    "imageMemoryHits": 0,
    "imageDecodeFailures": 0,
    "networkFailures": 0,
    "cancelledRequests": 0,
    "orphanedDecodes": 0,
    "textureEvictions": 0,
    "pinBlockedEvictions": 0,
    "diskEvictions": 0,
    "diskWriteFailures": 0,
    "diskKeyCollisions": 0,
    "diskEntriesAtStart": 0,
    "networkImageLoadMsTotal": 0.0,
    "unityNetworkDecodeMsTotal": 0.0,
    "unityDiskDecodeMsTotal": 0.0,
    "swiftuiDecodeMsTotal": 0.0,
    "diskWriteMsTotal": 0.0,
    "physFootprintBytes": 0,
    "viewportWidthPoints": 0,
    "viewportHeightPoints": 0,
    "browseColumns": 0,
    "browseCellWidthPoints": 0,
    "browseRowPitchPoints": 0,
    "browseOverdrawRows": 0
  }
}
```

frame sampleは semantic eventと同じ `events` arrayへ混ぜず `frames` arrayへ保存する。
`frames[].t` は callback receipt time、`frameT` は display frame clock endpoint、`startT` は
`frameT - dt` である。`page-visible` / `reader-settled` の event timestampは最初の display
callback receipt timeなので frame clockそのものではない。display callbackは Metal presentの
厳密な真値ではなく、input→visibleは recognizer/callback latency込みの近似値として扱う。

`unityNetworkDecodeMsTotal` / `unityDiskDecodeMsTotal` は Unityでは network/file read完了と
worker-thread decode完了を分離できないため、厳密な decode-only時間ではない。`swiftuiDecodeMsTotal`
は optimized armが explicit eager decodeに使った時間で、stockの lazy decodeとは対称ではない。
これらは採用 gateの主指標にせず、frame impactと raw counterの補助 evidenceとして解釈する。
`physFootprintBytes` は process-wideで、memory-soak後の feasibility signalに使う。

## Stress fixture

`poc/perf-fixture/make_fixture.py` は deterministic な合成ライブラリを生成する。
依存は PEP 723 header で `pillow==13.0.0` / `numpy==2.4.6` に pin する。

- `reader_stress/series/ch-01..ch-12`: sibling concatenation が効く raw depth 2。
  各 9 ページ、計 108 ページ。memory-soak の 100 forward turnsを末端 clampなしで
  実行できることが必須。JPEG 2000x3000、line pattern + deterministic noise +
  large page number。原作は reader width 1600 より大きくし、fast/full tier の
  ピクセルコスト差が実在しない fixture にならないようにする。
- `format_work`: jpg/png/webp/gif mixed pages。normalized `/view?w=` boundaryを検査する。
- `archive_work.zip`: deterministic flat zip。archive pathing/cover resolutionが
  workload treeに混入することを確認する。server rendition cacheは事前に共有 warmingするため、
  この matrixでは zip extraction latencyそのものは renderer差の変数にしない。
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
   reader系scenarioでは背後の browse grid を両側とも非活性な黒背景にし、cover fetchを
   起こさない。reader計測へ browse画像の network/cache pressureを混入させないためである。
2. **reader-tap hot/warm**: 20 forward taps。display callback interval、input→page-visible、
   input→settled、cache hit raw countsを取る。
3. **reader-swipe hot/warm**: 10 RTL forward swipes。drag追従中の frame intervalと
   画像欠け率を取る。
4. **browse-scroll cold/warm/hot**: grid を一定速度で 3 回 down/up round trip。frame interval、
   tile画像の visible latency、network bytes、cache miss、再表示時の再 fetch 有無を取る。
   初期 viewport/overdraw cover fetchは startup trafficなので、両側とも image queueと write-behind disk writeが
   quiescentになってから1s lead-inを開始する。scroll driverは frame delta積算ではなく wall-clock deadlineを使い、
   hitch後は workloadを引き延ばさず次 motionを圧縮する。3 round trip完了 markerが無い artifactは
   truncated inputとして invalidにする。
5. **memory soak**: reader を 100 page turns した後の `phys_footprint`、eviction数、
   pin-blocked eviction数を取る。

Programmatic input cadenceは両側で同一にし、かつ frame gridと非整数倍にする。
tap間隔は337ms、swipe dragは293ms、次のswipeまでのpost-commit間隔は517msとする。
350/280/500msのような丸い間隔は60Hz/120Hzの表示周期と位相固定し、input直後に
display callbackが来る（または常に来ない）偏ったlatency分布を作るため禁止する。
さらに両側とも tap/drag commit eventには scheduled user-input timeを記録する。
UnityはUpdate境界でしか入力処理できず、SwiftUIもTask/main-actor scheduling遅延を
受けるため、mutation時刻へ postdateすると idle engineの擬似的な sub-millisecond
latencyや負荷中backlogの隠蔽が起きる。scheduled timeとの差を含めて測ることで、
物理タッチに近い因果関係を近似する。programmatic swipeの仮想 finger位置も
絶対 scheduleに固定し、driver resumeが遅れた場合は次motionを引き延ばさず
圧縮/欠落させる。input timestampだけを予定時刻へ戻し、描画中の指位置だけを
実処理時刻へ rebaseするとbacklogを隠蔽するため、summarizerは293ms dragと
517ms post-commit spacingの両方を検査する。

指標:

- display callback interval p50/p95/p99、missed-vsync equivalents
  (`max(0, dt/frameInterval - 1)`) と deadline超過率
- input→page-visible / input→page-settled（secondary、recognizer latency込み）
- cold open decomposition（engine-ready, tree-loaded, first image, first visible）
- network bytes、memory/disk cache hit raw counts、decode failures、orphaned decodes
  （request cancellation/coalescingと measurement probeで denominatorが一意に定まらないため、
   疑似 hit-rate を計算せず raw countと scenariosで比較する）
- `phys_footprint` after soak
- **position-per-frame stall ratio**（errata 2026-12-18追加）: 各 display callback で
  reader strip pos（Unity/SwiftUI双方）を採取し、input window中に位置が進まなかった
  frame の割合を集計する。display callback intervalは runloop pacingであって motionでは
  なく、SwiftUI chaseが Task.sleep駆動・Unity chaseが Update駆動という駆動方式差を
  「位置が実際に進んだか」という renderer非依存の指標で制御するため。browse scrollは
  SwiftUI側に安価な連続位置の取得手段がなく reader scenarioのみが対象（制限として明記）。
- **thermal state / low power mode**（errata 2026-12-18追加）: 実機ではthermal pressureが
  display rateと schedulerを歪めるが frame dataからは見えない。run開始/終了時の
  `NSProcessInfo.thermalState` と low power modeを両clientで記録し、serious以上または
  low power modeのrunは summarizerが invalidにする。
- **input drop counting**（errata 2026-12-18追加）: input→visible pairingで target pageが
  結局 visibleにならなかった input は survivor biasそのものであり、個数・割合を
  artifact metricとして必ず出す。過半数がdropした runは invalid。arm間でdrop率に
  非対称がある場合、latency medianの差は過小評価バイアスを含むものとして解釈する。
- **build configuration fail-closed**（errata 2026-12-18追加）: 最適化レベルは frame costを
  支配するため、runnerは `-buildConfiguration Release` を launch argとして注入し、
  SwiftUIは `#if DEBUG` compile-time factを、Unityは development-build flagを artifactに
  記録する。Releaseでない artifactは strict validationで invalid。
  compile-time fact の存在自体も必須とする（fact を記録しない旧バイナリは
  何としてビルドされたかを証明できず、absent=false 扱いは fail-open になる）。
  なお Unity の documented platform constraint として **iOS simulator の playerは
  常に development build になる**（Development Build 設定は物理デバイス targetにのみ
  適用される）。このため artifact は compile-time の `simulatorBuilt` factを持ち、
  development-build の invalidation は device 産 artifactにのみ適用し、逆方向に
  device matrix では `--forbid-simulator` で simulator 産 artifactを invalidにする。
  simulator smoke はあくまで harness 検証であり、採用判断の測定値ではない、という
  既存の規律と整合する。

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
   （**pre-measurement errata 2026-12-18**: latency項は hit/miss を分離し、miss latency
   のみを使う。hot cache state では page-visible の大半が memory hit であり、これは
   画像 load ではなく入力処理の起動量子化（Unity Update境界 / SwiftUI Task優先度）を
   測るため、renderer performance gateの証拠として使えない。hit latency は report されるが
   gate には入らない。）
(**pre-measurement errata 2026-12-22**: browse grid geometry の cross-arm 検証は
   完全一致ではなく relative tolerance (1%) で行う。実機 rehearsal で両 renderer の
   logical grid が構造的に同一 (3列・同 viewport) にもかかわらず cell width が
   0.024pt (0.02%, sub-pixel の float rounding 差) 異なるだけで全 browse cell が
   invalid になる偽陽性を確認した。rendition quantization step を遥かに下回る差であり
   測定への影響はない。structural divergence (orientation/safe-area drift は 30%+ の差)
   の検出能力は tolerance でも保持される。実装の正本は summarize.py
   `validate_cross_artifact_consistency`。)
3. **ablation sanity**: `unity-optimized` が `unity-parity` より改善しなければ、
   Unity 内で pipeline policy は効いていない。それでも `unity-optimized` が control を
   上回るなら、その差は pipeline policy ではなく renderer/runtime に起因すると解釈する。
   （**pre-measurement errata**: 初版は逆の「renderer ではなく pipeline policy にある」と
   書かれていたが論理が逆転していた。外部レビュー指摘により、実機 matrix 実測前の
   2026-12-18 に文言のみ修正した。threshold や数値の変更ではなく、帰属ルールの
   誤記訂正である。実装上の正本は `poc/perf-harness/summarize.py` の `evaluate_gates`。）
4. **UX correctness gate**: warm/hot経路で visible cellの再 fetch / re-decode による
   placeholder flickerがなく、conformance vector testsが greenで、decode failureを
   隠して得た勝ちではないこと。
5. **memory feasibility gate**: memory soak後の `phys_footprint` が 512 MiB以内。
   超えても性能が速い場合は rewrite不可とはせず、memory designの再検討課題とする。

5 runsは exploratory noiseを測る最低限であり、p99の統計的保証ではない。ばらつきが
大きい場合は「再現しない」と記録し、runsを増やしても良いが、thresholdは結果を見て
変えない。

## Controlled deviations（比較の制御変数として意図的に残している差異）

外部レビューで指摘された差異のうち、バグではなく測定設計上の意図的な選択であるものを
ここに固定する。いずれも「productionそのまま」ではなく「何を測るか」を優先した選択であり、
結果の解釈時に考慮する。

1. **texture/memory budget は両arm 384 MiB**（production SwiftUI の NSCache は 512 MiB）。
   cache capacityは hit/miss 比率を支配する競合変数なので、renderer比較では同一に揃える。
   production-matching の追加計測は exploratory として扱う。
2. **perf計測時の stock arm は bare `RemoteImageView`** であり、productionの
   `ZoomableScrollView` の zoom/retry chromeを載せない。Unity PoCは bare page quad で
   zoom/retry chromeを実装しないため、page描画経路を揃えるには chrome を外す必要がある。
   これは「production UX の再現」ではなく「page画像 pipelineのrendering cost」の比較で
   あるという設計の帰結。zoom等のchrome costは別途 production-matching の課題とする。
3. **Unity compressed-disk hit は file URL経由の `DownloadHandlerTexture`**。
   `Texture2D.LoadImage` は caller threadを同期blockするため、hit経路だけ意図的に
   network経路と同じ worker decodeに寄せている（既知のリスク節の残留 confound参照）。
4. **fixtureは synthetic であり実ライブラリの統計的代表ではない**。ページ寸法・
   ファイルサイズ・EXIF分布・形式mixは実ライブラリと異なる。fixture v2で実測値に
   基づく分布へ更新することを pre-matrix の残課題とする（下記）。
5. **計測 transport は cleartext HTTP/1.1 over raw TCP loopback/forward**。
   実利用は Tailscale HTTPS + HTTP/2 であり、h2 multiplexing・TLS offload・
   server側 HTTP/2優先度は計測されない。両client同一transportで renderer差は
   相殺されるが、絶対値の外挿はできない。fixture serverの h2対応は pre-matrix
   の任意課題とする。

## Pre-matrix remaining work（実機 matrix 前に完了させる課題）

2026-12-18 の外部レビュー（discussion #736 内の3件）を受けて確定した残課題。
いずれも実機 matrix の artifactを authoritative とみなすための前提条件。

- [x] fixture v2: 実ライブラリのページ寸法・バイトサイズ分布・EXIF orientation分布の
  統計を取り、synthetic fixtureを代表性のある分布へ更新する（fixture更新は測定前に
  凍結し、結果を見た後で変更しない）。
  **完了 2026-12-19**: 実ライブラリ全 scan（166,080 images、header-only probe、
  名前を出さない aggregate のみ — `poc/perf-fixture/library-stats-2026-12-18.json`）に
  基づき `make_fixture.py` を distribution-driven に書き換えた。実測分布の要点:
  中央値ページは 1125x1600（v1 の固定 2000x3000 は正規化有利に偏っていた — IER
  レビュー指摘の通り）、format mix は jpeg 60% / webp 29% / avif 10% / png 1.2%、
  EXIF orientation は実質 100% orient-1。fixture v2 の到達 fidelity:
  format mix jpeg 58.4% / webp 29.5% / avif 9.3%（per-chapter/work clustering で再現）、
  寸法 p50 1180x1610（target 1125x1600 — bucket rounding でやや重いが許容）、
  jpeg bpp p50 0.20（target 0.22）。EXIF は bulk population を real と同じく
  orient-1 のみとし、format_work に orientation-6 sentinel を1件残して
  decode path を sentinel で検証可能にした。暖機 URL はサーバ tree から導出する
  ように修正（extension 仮定は v2 で破綻した）。fixture は manifest-digest
  `c3d0d55d…` で凍結。
- [ ] optimized arm decode path: `OptimizedImageStore` は ImageIO thumbnail decode
  （single-pass、EXIF baked、off-main）へ移行済み — 2026-12-18対応済み。
- [ ] transport: 可能なら fixture serverに HTTP/2 (または h2c) を入れ、transport差を
  探索的に評価する。authoritative gateは現行 transportのまま固定し、外挿不可を明記する。

## Pre-measurement errata 2026-12-22: device-relative frame deadline

ユーザー指示により計測デバイスを iPhone 17 (ProMotion 120Hz) から iPhone 13 mini
(固定 60Hz) に変更した。**測定開始前の変更**であり、結果を見た後の調整ではない。

従来の設計は missed-vsync deadline を固定 120Hz targetFrameRate とし、
「system が負荷で 60Hz に落ちても renderer を免責しない」 anti-gaming の意図だった。
しかし固定 60Hz ハードウェアでは物理的に全フレームが 16.7ms 間隔となり、
120Hz deadline では全フレームが miss 扱いになって指標が無信号化する。

修正: deadline denominator は **hardware maximum frame rate** とする。
両 client は `device.refreshHz` に `UIScreen.main.maximumFramesPerSecond` 相当を
記録する (SwiftUI は元々そうだった、Unity は `Screen.currentResolution` の
opportunistic な現在値を記録していたため native bridge に `maximumFramesPerSecond`
を追加して修正)。hardware max は負荷で絶対に下がらないため anti-gaming 性は
保持される。ProMotion では 120 (= 従来通り)、13 mini では 60 となる。
gate 1 の p99 threshold も hardcoded 16.67ms から **2 frame intervals at device
hardware max** (60Hz では 33.3ms) の算出値に変更し、cell ごとに
`frameIntervalMs` / `p99BoundMs` を出力する。pytest 42/42。

なお 13 mini は 60Hz 固定のため、ProMotion 端末での 120Hz 挙動は本 matrix では
計測されない。結果の外挿にはその限界を明記する。

## Pre-measurement errata 2026-12-22: in-app cache clearing / install-once

設計の contingency (§セキュリティ: 「再installで permissionが消える端末挙動が
確認された場合は cache-reset方式に修正する」) が実機で現実化した。uninstall は
iOS Local Network 権限を container と共にリセットし (実機検証済み)、one-time
prompt は matrix の数秒間の launch 内に人間が応答できないため、per-cell fresh
install は無人運転不可能だった。以下の通り修正し、全て測定開始前の変更である:

1. **cold-equivalence は in-app clearing に移行**: 両 client は warm measured run
   (正の run index) 以外の起動時に自らの image disk cache を削除する。cold
   measured / warm seed / hot は全て empty-cache start となり、設計の
   `diskEntriesAtStart == 0` 不変条件はそのまま保持される。HTTP 層の混入は両
   client が cache 非依存 (urlCache=nil、fixture は cache header なし) のため
   存在しない。
2. **install は over-the-top で matrix 開始時に1回だけ**: install-over-the-top は
   権限を保持することを無操作で2回検証した。binary は matrix 中に不変であり、
   per-cell install は container を何もリセットしない純粋な overhead (~30s/cell、
   180 cell で matrix wall-clock の約半分) であり、さらに no-foreground gap と
   して auto-lock 露出の主因だったため撤廃した。process state は terminate +
   relaunch が cell ごとにリセットする。
3. **auto-lock 対策の二重化**: 両 app は perf harness 動作中に idle timer を
   無効化するが、no-foreground gap (install、cell 間) では効かない。launch は
   devicectl の Locked rejection を検出すると bounded window で retry し、
   運用前提として自動ロック「なし」を要求する。devicectl の biometric
   simulate はこの端末では非対応であり、programmatic な unlock は不可能 —
   初回の解除のみ人間の操作が必要である。

## 既知のリスク

- Unity license activation は完了したが、physical iPhone への install/launch/計測は
  ユーザー再開指示まで保留中。provisioning/profile も過去の PoC では blocker になった。
- `DownloadHandlerTexture` が decode 後の GPU upload まで worker thread に逃がせるかは
  ドキュメントだけでは確定できない。実測で確認する。Unity 6000.3.30f1の
  `DownloadHandlerTexture` は original GIF/WebPを decodeできないことを PlayMode boundary testで
  固定した。optimized armは normalized JPEG/PNGだけを受け取るためこの制限を隠さず、parity armの
  no-width passthrough failureは `imageDecodeFailures` に残す。
- compressed disk cache hitは `Texture2D.LoadImage` ではなく file URL経由の
  `DownloadHandlerTexture` に寄せたが、iOS実機で同じ worker-thread decode semanticsに
  なるかは未検証。native ImageIO decode + `CreateExternalTexture` の実験 armが必要に
  なる可能性は残る。
- Unity optimizedは `DownloadHandlerTexture.nativeData`
  を display path 上で managed byte arrayへコピーしてから write-behindへ渡す必要があり、
  Swift側の既存 `Data` にはない小さな追加コストになる。この residual confoundは報告する。
  （errata 2026-12-18: 初版の「SwiftUI optimized armは UIImage lazy decodeを変えられない」は
  不正確だった — `OptimizedImageStore` は ImageIO thumbnail decodeへ移行済み。decode方式の
  差異は残る: Unityは `DownloadHandlerTexture` の full-size worker decodeであり、ImageIO相当の
  client-side downsample経路を持たない。rendition bytesが display目的に right-sized済みの
  workloadではこの差は小さいが、gate解釈時に考慮する。）
- `phys_footprint` は process-wideで、SwiftUI controlは production object graphを持つ一方、
  Unity PoCは auth/offline/search/dual-reader等を持たない。memory feasibility gateは
  image workloadの総量を見る信号にはなるが、full production parity後の絶対メモリを
  意味しない。採用判断では cache/pin/eviction countersと併せて解釈する。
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
