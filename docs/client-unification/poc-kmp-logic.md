# PoC 結果: KMP ロジック共有 (Track L) — Reader ページ構成計算

- **実施**: 2026-12-11 · **PoC ブランチ**: `ai/723-poc-kmp-logic` (main 非マージ、`poc/kmp-logic/`)
- **親 issue**: #723 「確認したいこと」①②③ への回答 · **入力**: pre-screening.md (PR #725)
- **検証機**: macOS arm64、Kotlin 2.4.21 (android/ と同一)、Gradle 9.8.2、Java 21、Xcode 27 系

## TL;DR

**KMP ロジック共有は実用ラインを大きく超えて動く**。android/core の reader ページ構成計算閉包 (7 ファイル 1,110 行) を verbatim コピーで KMP commonMain に載せ、**2 箇所の軽微な修正のみ**で JVM・Kotlin/Native 両方でコンパイルが通り、**同一 conformance vectors が両ランタイムで全件合格**した。iOS/macOS 向け dynamic framework もビルドでき、**Swift からの呼び出しは typed API・JSON facade 両経路で実証** (smoke 4/4 PASS)。interop の摩擦点は存在するが、facade パターンで回避可能なものばかりだった。

## 1. スコープと方法

#723 の指定題材「Reader のページ構成計算」に対し、android/core から**推移閉包**を抽出:

| ファイル | 役割 |
|---|---|
| `reader/ReaderWork.kt` | 章アセンブリ + 見開き構成 + タップゾーン (中心) |
| `reader/OverviewRules.kt`, `reader/ZoomState.kt`, `reader/ExtDisplay.kt` | reader 付随ルール |
| `browse/BrowseRules.kt` | ツリー参照・progressPct |
| `api/Models.kt`, `api/ImagePath.kt` | TreeNode モデル・パスエンコード |

計 7 ファイル 1,110 行。**java import ゼロ** — 抽出対象は最初からほぼプラットフォーム非依存だった (設計上の幸い。`core` が android 非依存に保たれていた #282 系の投資が効いている)。コピーは verbatim で行い、コンパイルが通らない箇所のみ最小修正する方針で「移植コスト」を実測した。

構成: 独立 Gradle プロジェクト `poc/kmp-logic/`。ターゲットは `jvm` (Android 相当)、`iosX64/iosArm64/iosSimulatorArm64` (framework 実証)、`macosArm64` (ホストでの高速 native 検証 — ObjC export の機構は iOS と同一)。

## 2. 移植で実際に必要だった修正 — 全量

verbatim コピー 1,110 行に対し、修正は **2 行のみ**:

| # | 箇所 | 問題 | 修正 |
|---|---|---|---|
| 1 | `BrowseRules.progressPct` | `Math.round(f)` は java.lang (JVM 専用) | `floor(f + 0.5f).toInt()` — **注意**: `kotlin.math.round` は half-to-even で意味が違う。half-up を保つには floor 式が必要 |
| 2 | `ImagePath.encodeSegment` | `Charsets.UTF_8` は JVM 専用 | `encodeToByteArray()` (common stdlib、byte 同一) |

**重要な工程上の発見**: これらは JVM テストでは**検出できない** (JVM ではコンパイルが通る)。ネイティブコンパイルを CI に入れて初めて表面化する類の portability バグであり、KMP 化するなら native コンパイルを早期に組み込むことが必須。逆に言えば、native コンパイルを通せば検出は**確実** (型エラーで止まる) — 静的に洗い出せる部類の問題で、実行時に化ける類ではない。

## 3. conformance vectors の実行実証 (確認したいこと②)

`api/vectors` の 4 ファミリ (work-chapters / solo-spreads / encode-path / path-lookup) を kotlin.test で port し、**同一ソースが jvmTest と macosArm64 (native) test の両方にコンパイルされ、両方で全件合格**:

```
JVM:          tests="4" failures="0" errors="0"
macosArm64:   [  PASSED  ] 4 tests.  (workChapters/soloSpreads/encodePath/pathLookup 各 OK)
```

テスト用の expect/actual shim は**ファイル読み込み + getenv のみ** (計 ~50 行。JVM は `java.io.File`、Apple 側は POSIX `fopen/fread` 12 行)。vectors が JSON なので kotlinx.serialization が common でそのまま読めた — YAML だった snakeyaml (JVM 専用) 依存の android 側テストより移植性は高い。

含意: 「1 ソース・複数ランタイム・1 ゴールデン」の配線は**追加コスト小**。残課題は CI 配線と、web (JS) 側の実行整備のみ。なお iOS には既に `ConformanceVectorsTests.swift` があるが、あれは **Swift 再実装を検証するもの**で、本 PoC が示すのは **Kotlin 共有実装そのものが両ランタイムで vectors を通る**こと — 後者は「実装が 1 つ」なので drift の余地が構造的に消える。

## 4. Swift interop の実測エルゴノミクス (確認したいこと①の核心)

macosArm64 framework (`BookqCoreKit`) をリンクし、Swift CLI から呼ぶ smoke を実行。**4/4 PASS**:

```
PASS: facade assembleChaptersJson returns pages: {"cross":false,"chapters":[{"name":"01",...}]}
PASS: facade rebuildSpreadsJson 5 imgs -> [[0,1],[2,3],[4]]
PASS: typed rebuildSpreads: 5 images spread -> 3 spreads
PASS: zoneAction(0.1, forwardLeft) is Turn(+1)
```

生成ヘッダ (4,153 行) から実測した interop の性質:

### 良かった点 (予想より良い)

- **`swift_name` 属性でプレフィックスが剥がれる**: ObjC レベルでは `BCKPageRef` だが Swift からは `PageRef` として見える。命名は実用的
- enum は `ReaderPageMode.spread` のようにクラスプロパティで自然に近い呼び方
- スカラー引数 (String/Bool/Int) のコンストラクタはそのまま使える: `PageRef(name:folder:isSpacer:)`
- `NSSet<KotlinInt>` は Swift では `Set<KotlinInt>` に橋渡しされる等、インポータの改善が見られる

### 摩擦点 (定量化済み、いずれも回避可能)

| 摩擦 | 実態 | 影響と対処 |
|---|---|---|
| **Kotlin のデフォルト引数は export されない** | `ReaderWork` は 12 引数全指定が必須 (`spreadOffset` 等にデフォルトがあっても) | 利用側が冗長になる。対処: Kotlin 側に convenience factory か facade を置く (1 行で済む) |
| **コレクション内の Int は boxing** | `List<Int>` → `Array<KotlinInt>`、`KotlinInt(int: 0)` の構築が必要 | ノイズ大。対処: 境界でプリミティブ配列や JSON を使う facade パターン |
| top-level 関数はファイルクラス経由 | `zoneAction` は `ReaderWorkKt.zoneAction(...)` | 些細だが見た目が悪い。facade object に移せば解消 |
| kotlinx.serialization の型が公開ヘッダに漏れる | `BCKKotlinx_serialization_jsonJson*` 等がヘッダに多数 | API 表面のノイズ。export する型を絞る設計 (internal 化) で低減可能 |
| sealed class は protocol + クラス群 | `ZoneAction` → protocol、`z as? ZoneActionTurn` で判定 | Swift の enum パターンマッチとは肌感が違う。許容範囲だが設計で密封度を選ぶべき |

### facade パターンの有効性

`ReaderPocFacade` (JSON in/out、~70 行) を commonMain に置き、Swift からは文字列のやり取りだけで章アセンブリと見開き構成の結果を得られることを実証。サーバ解決型モデル (ADR 0002) と相性が良く、**boxing/デフォルト引数問題を全て回避できる**。実務上は「hot path は typed API、構造データは facade」の使い分けが妥当という結論。

## 5. ビルド・サイズ計測 (確認したいこと③の素材)

本検証機は ~/.konan が既存 (1.7GB) でウォームキャッシュだった点に注意 — コールドではさらに大きい。

| 計測 | 値 | 備考 |
|---|---|---|
| jvmTest (初回、依存解決込み) | ~20s | |
| macosArm64 テスト (コンパイル+リンク+実行) | ~10s (ウォーム) | テスト自体は 2ms |
| release framework リンク 3 ターゲット (iosX64 除く 3) | 48s | iosArm64+iosSimulatorArm64+macosArm64 |
| framework サイズ (release、アーキ毎) | **7.1MB** | kotlinx.serialization 込み。アプリ全体では相対的に小さいがゼロではない |
| Kotlin/Native ツールチェーンのフットプリント | ~/.konan **1.7GB** | マシン毎に必要。CI ではキャッシュ必須 |

CI 影響の見積もり: ios.yml に KMP framework ビルドを足す場合、Gradle+konan のキャッシュが効けば数分級、効かなければ 10 分超の増加が見込まれる。macos runner 上で kotlin/native のキャッシュ keyed by konan version を張る設計が必要。

## 6. フル core 変換の残コスト見積もり

今回の閉包は最もクリーンな部分だった。android/core 全体 (20 ファイル 4,083 行) の KMP 化では以下が追加で効く — 調査で洗い出し済み:

| ファイル群 | 依存 | 対処とコスト感 |
|---|---|---|
| `auth/Pkce.kt` | `java.security.MessageDigest/SecureRandom`, `Base64` | expect/actual で SHA-256/CSRNG (Apple は CryptoKit/SecRandom)。小さいが暗号なので要慎重検証。中 |
| `auth/JwtClaims.kt` | `java.util.Base64` | `kotlin.io.encoding.Base64` (multiplatform) で解決可能。小 |
| `visibility/VisibilityRules.kt` | `java.text.Normalizer` (NFC), `Locale`, `synchronized`, `@Volatile` | NFC は expect/actual (Apple は Foundation)。並行性は `kotlin.concurrent.atomics` か状態設計の見直し。**最も手間**だが 275 行。中 |
| `sync/*` | kotlinx.coroutines (multiplatform 対応済み) | ほぼそのまま。ただし PairRtc は transport 非依存のはず — 要確認。小〜中 |
| `search/FacetRules.kt` 他 | `Normalizer` 系の残り | 同上。小 |

総量として **4,083 行 + shim 数百行** のスケールであり、framework 化・CI 配線を含めても「1 エピック」サイズに収まる見通し。browser 側 (JS) は含まない点に注意 — web への共有は transpile (Kotlin/JS) か server 側寄せの検討が別途要るが、#723 原案でも web は対象外。

## 7. 評価まとめ (ADR 0004 への入力)

| 論点 | 結果 |
|---|---|
| 移植コスト | **小**。クリーンな閉包は verbatim+2行。全体でも shim は限定 |
| Swift 連携の実用性 | **実用ライン**。摩擦点はあるが facade で回避可能、`swift_name` 等の成熟度は想像より高い |
| vectors 両ランタイム実行 | **実証済み・追加コスト小** |
| ビルド・CI | ウォームなら数十秒級。konan 1.7GB/マシンと CI キャッシュ設計が固定コスト |
| バイナリサイズ | +7.1MB/arch — iOS アプリのサイズ予算と相談 |
| 効かないもの (再確認) | iOS webrtc-dc 等の capability ギャップ、UI 挙動一致。これらは別手段が必要 (pre-screening §3 参照) |

**Rust FFI との比較 (確認したいこと③)**: 候補 D は pre-screening でデスク脱落済みのため UniFFI の試作は行わなかった。本 PoC で得た相関データ: Kotlin 側は `android/core` の資産を**そのまま**使えたのに対し、Rust では再実装が必要だった点、Kotlin/Native の ObjC export は追加ツールなしで動いた点 (UniFFI は proc-macro + bindgen 生成物の管理が増える)、CI が 1 言語増えない点 — の3点で、ドメインロジック共有については KMP が構造的に有利と判断する。

## 8. 残課題

- iosX64 framework は未検証 (シミュレータ Intel のみ対象、優先度低)
- iOS 実アプリへの組み込み方式 (XCFramework を SPM binaryTarget 化 or xcodeproj 直接埋め込み) は未実装 — 移行決定時の最初の作業
- Kotlin/JS ターゲットは未検証 (web 統合を将来検討する場合の論点)
- SKIE / Swift Export (Kotlin 2.x の experimental) は未評価 — 採用時に interop をさらに改善できる可能性
