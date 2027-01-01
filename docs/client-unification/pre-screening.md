# クライアント統一 事前選別 (pre-screening) — 候補フレームワークの証拠評価

- **作成**: 2026-12-11 · **Baseline**: `d4eb2030` (origin/main)
- **親 issue**: #723 · **入力**: `docs/client-unification/parity-matrix.md` (PR #724)
- **方法**: 候補 A–F を公開一次ソースの証拠で採点し、事前固定の kill criteria を機械的に適用する。実測が必要な論点は PoC (Track L/U) に送る — ここで憶測で殺さない

## 1. kill criteria (事前固定 — 評価前に定義したもの)

| # | 基準 |
|---|---|
| K1 | CP08-J1 (Mali-G57 / 90Hz) で画像主体のページ送りが実現**不能**な UI 共有候補は失格 — ただし「不能」は実測でのみ確定する。文献上のリスクは減点であり失格ではない |
| K2 | parity クリティカル機能 (ペア同期 webrtc-dc・外部ディスプレイ・オフライン・認証) のいずれかが**実現不能**な候補は失格 |
| K3 | web 置換を要するのに web 置換コストが統一利益を上回る web 案は失格 |
| K4 | ツールチェーン/連携の運用負荷が単独メンテ (+AI エージェント) を破綻させる候補は失格 |

成功指標 (#723): ①conformance 合格率 ②実装差異・不具合件数 ③仕様変更あたり修正箇所数 ④反映リードタイム。共通コード率は指標にしない。

## 2. 決定的論点の証拠

### 2.1 性能: Flutter Impeller × Mali GPU — **重大なリスクシグナル**

CP08-J1 は Mali-G57。Flutter の描画エンジン Impeller は Mali 系で複数の production 障害が報告されている (2025-2026):

| 証拠 | 内容 |
|---|---|
| [flutter/flutter#195767](https://github.com/flutter/flutter/issues/195767) | Mali-G31 (Vulkan なし): Impeller OpenGLES は Skia 比 **raster time 約 1.9x** の退行 (stable 3.44.3 で再現) |
| [flutter/flutter#193428](https://github.com/flutter/flutter/issues/193428) | MediaTek/Mali (vendor SDK<32): 3.47 で Vulkan を失い OpenGLES fallback → `libGLES_mali.so` 関連 **ANR 約 85 倍**の production 退行 |
| [flutter/flutter#195903](https://github.com/flutter/flutter/issues/195903) | Mali/PowerVR 低性能端末: surface 生成時にベンダー GLSL コンパイラ内でパイプライン構築が **5 秒超** → 起動/復帰 ANR |
| [flutter/flutter#187840](https://github.com/flutter/flutter/issues/187840) | Mali-G52: Vulkan fence failure / ErrorDeviceLost で描画停止 |

**評価**: CP08-J1 は Android 15 (vendor SDK ≥35) かつ Mali-G57 は Vulkan 1.1 対応なので、上記の最悪ケース (OpenGLES fallback 群) には**構造的に当たらない可能性が高い**。しかし Mali ドライバ品質は SoC ベンダー (Unisoc) 依存で、bookq の大画像ラスター負荷はまさに raster thread を叩く。**文献では殺せず K1 判定は Track U 実測に送る**。一方で、現行ネイティブ Compose は同一端末で既に実測フロア (grid fling p99 ~32ms、tap turn median 0.4ms) を確立済み — Flutter がこれを**上回ることは期待できず、同等に達するかどうか**が勝負。ハードルは高い。

### 2.2 性能: Compose Multiplatform iOS (Skiko) — **画像主体で顕著な粗さ (2026 年末時点)**

| 証拠 | 内容 |
|---|---|
| [mvpfactory.io (2026-06)](https://mvpfactory.io/blog/taming-compose-multiplatform-image-decoding-on-ios-skia-codec-pitfalls-nsimage/) | CMP iOS は Skia が画像を自前デコードし、**ImageIO/NSCache/OS メモリ圧力連携を全てバイパス**。画像主体リストでメモリ非制限増大 → OOM kill。回避にはカスタム ImageLoader + expect/actual の自前工数が必要 |
| [StackOverflow + ソース (CMP 1.10.3, 2026 末)](https://stackoverflow.com/questions/79950002/) | `LazyLayoutCacheWindow` の ahead prefetch は **Skiko (iOS) では PrefetchScheduler が no-op** — ビューポート先読みが効かない |
| [mvpfactory.io rendering](https://mvpfactory.io/blog/compose-multiplatform-s-skia-rendering-on-ios-profiling-metal-shader/) | texture atlas thrashing / Metal shader コンパイル stall で周期的フレーム落ち。整数倍スケール等の platform 個別チューニングが必要 |
| [duonary.com](https://duonary.com/blog/compose-multiplatform-ios-production-notes/) | rubber-band scroll・text selection・Dynamic Type・accessibility 等の iOS 流儀を自前で埋める責任が移る |

**評価**: bookq はまさに大画像主体のリーダーであり、メモリ圧力連携の欠如は構造的な問題 (作品を読み進めるほど蓄積する)。グリッドの先読み no-op はブラウズ体験に直撃。いずれも「API は stable だが画像主体アプリの性能工学は未成熟」であり、**CMP iOS をリーダーに採用する場合の修正工数は小さくない**。K1 判定は実測行きだが、文献上の減点は Flutter より大きい。なお指摘の多くは lazy-list/フィード文脈で、bookq のリーダーは自前ページャのため一部は直接当たらない — それでもメモリ管理問題は描画方式の性質であり避けられない。

### 2.3 capability 供給: ペア同期 (webrtc-dc) — **Flutter 優位が明確な論点**

| 候補 | 証拠 | 評価 |
|---|---|---|
| Flutter | [flutter_webrtc 1.7.0 (2026-11-27)](https://pub.dev/packages/flutter_webrtc) — data channel 全プラットフォーム対応、WebRTC **M150** (現行)、LiveKit ecosystem が backing、活発な maintenance | **iOS+Android を 1 実装でカバー**。iOS の最大 capability ギャップを構造的に解消 |
| KMP/CMP | [shepeliev/webrtc-kmp](https://github.com/shepeliev/webrtc-kmp) — data channel 対応だが WebRTC **M125** (2024 年代で停滞)、バージョンは全て pre-release、~300 stars の単一 maintainer プロジェクト。wasm ターゲットに data loss の open bug | 使えるが供給リスク。代替は expect/actual で iOS=WebRTC-SDK pod / Android=stream-webrtc の**個別バインディング** (bookq の必要は data channel のみで狭いが、iOS 側は新規工数) |
| ネイティブ維持 (A/F) | iOS は個別に WebRTC バインディングを書くか、capability ギャップを放置し続けるかの選択 | 共有では解けない |

### 2.4 capability 供給: 外部ディスプレイ

| 候補 | 評価 |
|---|---|
| Flutter | [external_display](https://pub.dev/packages/external_display) / [presentation_displays_hig](https://pub.dev/packages/presentation_displays_hig) 等のプラグインが iOS+Android をカバー (secondary FlutterEngine + method channel)。ただし小規模ベンダーで、現行 iOS 実装の `ExternalNonInteractiveAccessory` (iOS 27+) 相当のモダン API ではなく UIWindow-on-UIScreen 方式。**中工数だが実現可能** |
| KMP/CMP | expect/actual で platform API にフルアクセス。**iOS 側は現行 SwiftUI 実装のロジックをほぼ移植可能** (native 層は残る設計なので) — 最も低リスク |
| PWA-shell | WKWebView シェルが外部画面に別 WKWebView を載せる方式は可能だが、結局ネイティブブリッジ工数 — シェルが薄くない |

### 2.5 web の扱い — 置換コストの構造

| 論点 | 証拠/事実 |
|---|---|
| Flutter web wasm | **Safari 26.2+ 必須** ([docs.flutter.dev/web/wasm](https://docs.flutter.dev/platform-integration/web/wasm))。未満は dart2js+CanvasKit フォールバック。wasm マルチスレッド描画に COEP/COOP + cross-origin isolation が必要で、既存 SW/offline harness との両立検証が要る (viewer-rs のヘッダ追加自体は容易) |
| CMP web wasm | Kotlin/Wasm は Beta (2025-09 時点の公式ステータス)。production 採用の実績薄い |
| 既存 web 資産 | Playwright 101 ファイルの振る舞いテスト、SW precache 契約、offline harness、「ビルドステップなし」のデバッグ性、編集後再起動不要の運用。**これらは web 置換で全て失われるか再実装になる** |
| PWA/ストレージ | iOS Safari の ITP は非インタラクション 7 日で script-writable storage を削除 ([WebKit](https://webkit.org/blog/14403/updates-to-storage-policy/))。ただしホーム画面 PWA は別カウンタ、`navigator.storage.persist()` は 2025 修正で尊重される。WKWebView ベースの非ブラウザアプリは origin quota 15%/overall 20% 上限 |

**評価**: どの候補を選んでも **web 置換の利益がコストを上回るシナリオは見えない** — K3 により「web 置換を含む案」は全て失格。つまり **web は vanilla JS 維持が全候補の共通前提**になり、統一スコープは事実上ネイティブ 2 本 + web は conformance 準拠、という #723 原案の構図に収束する。web との体験差は「web が reference 実装であり続ける」ことで管理する (#292 と同じ構造)。

### 2.6 PWA-shell (候補 E) — デスク段階の分析

shell 案の趣旨は「ロジックを web に集めネイティブは殻にする」ことだが:

1. ネイティブアプリは**既に存在し全機能を実装済み**。殻に移行すると、動いているネイティブ実装を捨てて同等 capability (Keychain・外部ディスプレイ・BG DL・カメラ) を bridge 経由で**再獲得**する工数が発生 — 純粋な後退
2. 外部ディスプレイ等は結局ネイティブコードを要し「薄い殻」にはならない
3. オフライン閲覧の信頼性は native ファイル保存より WebKit ストレージポリシーに弱く依存 (§2.5)

**結論: 候補 E はデスク段階で脱落** (K2 相当: parity 機能の再実装コストが常に正で利益がない)。

### 2.7 Rust FFI (候補 D) — デスク段階の分析

- ADR 0003 alternative B の棄却理由 (web のビルドステップなし崩壊・FFI ツールチェーン 3 系統・リアクティブ状態に絡む重複は純粋関数化できない) は依然として正しい
- その上で #723 が要求する「KMP との比較」に答える形で整理すると: bookq のドメイン規則は ADR 0002 で**サーバに移動中**であり、クライアントに残る共有対象は protocol 3 規則 + 移行期の残差に縮小する。残りに対して Rust 共有 lib を導入する限界効用は小さく、KMP なら `android/core` の既存資産をそのまま持ち出せるのに対し Rust は書き換えになる
- **結論: 候補 D はデスク段階で脱落** (限界効用 < 導入コスト、K4 相当)。ただし protocol 規則に限った再評価は ADR 0003 の予定通り 0002 Phase 5 (#529) に委ねる

## 3. 採点マトリクス

凡例: ◎ 強い / ○ 可 / △ 弱い / ✗ 致命的 / — 対象外

| 評価軸 | A: KMP ロジック | B: CMP UI 共有 | C: Flutter | E: PWA-shell | F: 現状+spec |
|---|---|---|---|---|---|
| drift 型ギャップへの効果 | ◎ (ロジックが1実装に) | ◎ | ◎ | ○ | △ (conformance で検知止まり) |
| **capability 型ギャップへの効果** | **✗ 効かない** (iOS WebRTC は個別工数のまま) | △ (expect/actual で可能だが iOS WebRTC は個別工数) | **◎ flutter_webrtc 1実装で解消** | ✗ | ✗ |
| 性能リスク (CP08-J1/iOS) | ◎ ゼロ (native UI 不変) | ✗ Skiko iOS の画像パイプライン問題 (§2.2) | △ Mali 実績に重大リスク (§2.1)、実測必須 | ◎ native 相当 | ◎ ゼロ |
| web カバー | — (対象外、conformance で準拠) | △ wasm Beta | ✗ Safari 26.2+ フロア等 | ◎ web が正本 | — (web は現行維持) |
| 既存資産の保全 | ◎ android/core 直接再利用、UI 無変更 | ○ Android UI 資産は活きる、iOS UI は書換 | ✗ iOS+Android の全 UI/perf 資産を放棄 | ✗ | ◎ |
| 移行パス | ◎ 段階的・切戻し容易 | ○ A の延長で段階的だが iOS UI 書換は大きい | ✗ big-bang 的書換 | ✗ | ◎ |
| ツールチェーン/運用 (K4) | ○ Kotlin 既存、Gradle+iOS ビルド統合の複雑さは増す | △ 同左 + Skiko 依存 | △ Dart 新規、Flutter SDK 管理、Mali ドライバ調査の継続コスト | △ | ◎ |
| 成功指標①②③④への効果見込 | ○ drift 領域で改善 | ○ +挙動一致が構造保証 | ○ +capability 解消で②に最大効果 | △ | △ 検知は改善、解消コストは不変 |

## 4. kill criteria 適用結果

| 候補 | 判定 | 根拠 |
|---|---|---|
| E: PWA-shell | **脱落** (デスク) | §2.6 — 既存ネイティブ資産の放棄が純粋な後退 |
| D: Rust FFI | **脱落** (デスク) | §2.7 — サーバ解決で共有対象が縮小し限界効用が小さい。protocol 限定の再評価は #529 に委ね |
| C-web / B-web (web 置換を含む全案) | **脱落** (K3) | §2.5 — web は vanilla JS 維持が全候補の共通前提に収束 |
| B: CMP UI 共有 | **条件付き生存** | iOS 画像パイプラインの問題 (§2.2) は文献上大きな減点だが、一部は bookq の自前ページャ構造と無関係で、実測でのみ確定できる → Track U の対象とするかは §5 の通り要判断 |
| C: Flutter | **条件付き生存** | capability 供給で唯一 iOS ギャップを構造解消できるが、Mali 実績 (§2.1) が生死を分ける → Track U 実測必須 |
| A: KMP ロジック共有 | **生存** | リスク最小・段階的だが capability ギャップに効かない点は単独では目的未達 → Track L で連携実証 |
| F: 現状+spec | **生存** (比較基準) | null hypothesis として採点を継続 |

## 5. PoC への提言 (Phase 2 設計の入力)

1. **Track L (KMP ロジック連携) は確定実行**: 候補 A の核心機構 (KMP 化した `android/core` の Reader ページ構成計算を iOS Swift から呼ぶ) と vectors 3 言語実行の配線を検証。コスト・CI 影響を計測。これは #723 の完了条件③に直接回答する
2. **Track U (UI 性能実測) は Flutter のみを対象とすることを提案**: 
   - CMP-iOS (B) は §2.2 の証拠が既に強く負 (メモリ管理の構造的問題は計測せずとも分かる類) で、PoC コストを掛けてまで確かめる価値が薄い。flutter より先に検証する優先度がない
   - Flutter (C) は Mali-G57+Vulkan で「問題なく動く」可能性が十分あり、かつ capability 供給で唯一無二の価値を持つ。**動けば候选として非常に強く、動かなければ綺麗に死ぬ** — PoC の情報価値が最大
   - 同一 spec 最小リーダーを CP08-J1 で現行 Android baseline と比較計測する設計は計画通り
3. Track U の結果待ちの間に、候補 A+α (A に iOS WebRTC の個別実装を補完する形) と候補 C の「capability 解消 × リスク」の最終トレードオフは ADR 0004 で決着する

## 6. 誠実な不確実性の宣言

- §2.1/§2.2 の証拠はいずれも bookq 固有の負荷 (大画像の連続ラスター) を直接は測っていない。 Track U はこの空白を埋めるためにある
- CMP-iOS の負の証拠は lazy-list 文脈が主で、自前ページャの bookq リーダーへの適用外部分がある — ただしメモリ管理問題は描画方式固有で免れない
- Flutter は Vulkan パスで問題が出ない可能性が普通にある — §2.1 は「発生しうる」ではなく「発生した」障害の記録であり、端末依存の宝くじである点に注意
- webrtc-kmp は dead project ではなく、bookq の必要範囲 (data channel のみ) なら十分に動く可能性がある。§2.3 の評価は保守的なもの
