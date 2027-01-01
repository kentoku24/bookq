# クライアント parity matrix — 機能・挙動の3環境比較

- **Baseline**: `d4eb2030` (origin/main, 2026-12-11) · **作成**: 2026-12-11
- **親 issue**: #723 (Web・iOS・Androidの機能仕様とUXの一貫性を高めるアーキテクチャを検討する)
- **関連**: `docs/architecture/semantics-inventory.md` (ドメイン規則台帳) · `docs/adr/0002` · `docs/adr/0003` · Epic #292 (Android) · #337 (iOS parent)

本書は 3 クライアント (web / iOS / Android) の**機能と挙動の差異**を棚卸しし、各ギャップを **drift 型 / capability 型 / 意図的差異**に分類する台帳である。技術選定 (KMP ロジック共有 / CMP / Flutter / 他) の評価は `pre-screening.md` で行い、本書はその分母となる事実を固定する。

## 0. 読み方と検証の信頼性

- 各セルの実装状況: **✓** 実装あり / **△** 部分実装 / **—** なし / **n/a** プラットフォーム非適用 / **?** 未検証
- 可能な限りコードを直接検証し `file::symbol` またはファイルパスで根拠を示す。docs のみが根拠の行は `(doc)` と記す — **docs は陳腐化している箇所が実際にあった** (§0.1)
- ドメイン規則レベル (flatten / spread 組成 / canonical-json 等) のランタイム別所在は `semantics-inventory.md` が正本。本書はその上流の**機能・挙動レイヤ**を対象とし、重複は最小化する

### 0.1 調査で判明した docs 陳腐化 (検証方法の根拠)

| 記述 | docs の主張 | コードの実態 |
|---|---|---|
| web タップゾーン | 左45%/中央10%/右45% (`core-features.md`) | **端30%/中央40%** (`app.js:3942` `zoneActionAt`) — iOS・Android と一致済み |
| iOS 隠しルート操作 UI | 「hide/unhide 操作 UI は Phase 5」(=未実装) (`ios-app.md`) | **実装済み** — `VisibilityStore::setHidden` が PUT を発行し Browse 各 view に配線済み (`ios/Bookq/Browse/LibraryView.swift` 等) |
| web モメンタム複数ページ送り | 速度×500px の送出式あり (`core-features.md`) | 現行コードに該当ロジックを確認できず (velocity は flick 判定用) — 詳細は §3.2 注記 |

`core-features.md` は `viewer.py` 時代 (Python 実装、#503 で削除済み) の起こし仕様で、タップゾーンのように**その後クライアント間で揃えられた箇所**が古いまま残っている。本書の結論はコード側を正とする。

## 1. クライアント概要

| | web | iOS | Android |
|---|---|---|---|
| 言語 / UI | vanilla JS (ビルドステップなし) + 単一 HTML shell | Swift / SwiftUI (依存ゼロ方針: URLSession/Keychain/CryptoKit/Vision のみ) | Kotlin / Jetpack Compose M3 |
| 規模 (本体) | ~18.4k行 (`web/static`、app.js 5.3k行 + ~20 modules) | ~8.5k行 (`ios/Bookq`) + 1.2k行 (`ios/Packages/BookqCore`、純粋規則) | ~14k行 (app 7.5k + core 3.9k + data 2.7k) |
| 到達経路 | Cloudflare Tunnel 経由のブラウザ (本番) | sideload / 実機インストール (`ios-device-deploy.sh`) | adb サイドロード (debug/release) |
| オフライン方式 | Service Worker precache + Cache Storage | ファイル保存 (`Documents/BookqOffline`) + ツリー snapshot | ファイル保存 + ツリー snapshot (Coil ディスクキャッシュ併用) |
| 認証 | cookie session (OAuth) | PKCE + Keychain (Bearer JWT) | PKCE + Keystore AES-GCM (Bearer JWT) |
| 性能実測基盤 | なし (perf probe のみ) | なし (計測基盤未整備) | **Macrobenchmark + Baseline Profile + perf-gate.sh** (CP08-J1) |
| テスト基盤 | pytest + Playwright 101 ファイル | BookqTests + BookqUITests (XCUITest) | :core JVM テスト + androidTest (CI エミュレータ) |

## 2. 機能ファミリ × プラットフォーム matrix

### 2.1 ブラウズ

| 機能 | web | iOS | Android | 備考 |
|---|---|---|---|---|
| タイル/リスト切替 | ✓ `app.js::viewMode` | ✓ +**カード**モード (3 種) | ✓ | iOS のカードは独自追加 (△差異) |
| multi-thumb グリッド/スプライト | ✓ `thumbs/resolveCover.js` | ✓ | ✓ | |
| 単一子 flatten・self-tile | ✓ (server tree 由来) | ✓ | ✓ | server 生成の投影 |
| scroll 位置保存/復元 | ✓ `browse/scroll.js` (decide 一元管理) | ✓ | ✓ `core/browse/ScrollDecision.kt` | |
| 階層戻りジェスチャ | ✓ 左右スワイプ | ✓ | △ システム back ジェスチャで代替 (Epic #292 §2.1) | 意図的 (OS 流儀) |
| pull-to-refresh | ✓ Safari 標準委譲 | ? | ? | |
| 「続きから」ピル | ✓ | ✓ | ✓ | |
| ツリー自動更新 (fill-poll) | ✓ 3s `?since=` 差分 | ✓ (doc) | ? | |
| URL ハッシュ直リンク | ✓ `#/view/..` `#/browse/..` | n/a | n/a | web 固有 |

### 2.2 検索 / facet

| 機能 | web | iOS | Android | 備考 |
|---|---|---|---|---|
| フォルダ内クライアントソート検索 | ✓ `browse/matchSort.js` | ✓ | ✓ | |
| メタデータ検索 (`/api/v1/search`) | △ library-wide の結果 view は**退役済み** (`search/facets.js` 冒頭注記) | ✓ `SearchModel` (global metadata search) | ✓ (M6 closed) | **drift 候補**: web が機能を縮退させた方向の差異。要確認 |
| facet フィルタ | ✓ `search/facets.js` | ✓ `FacetSheet` | ✓ `core/search/FacetRules.kt` | rule 15 (`search.facet-filter`) は台帳で「未決」 |
| サーバ側 facet 集約 | server-only (`search.rs`) | — | — | 投影のみ |

### 2.3 リーダー

| 機能 | web | iOS | Android | 備考 |
|---|---|---|---|---|
| ページャ視覚モデル | **スライド式** (strip translate) | **スライド式** (web と同モデル、旧スタック式を置換) | **スタック式** (物理めくり風+深度 scrim、`ReaderScreen.kt::stackTurn*`) | **意図的差異だが体験差の核心**。iOS は「めくったページがどこへ行ったか分かりにくい」ユーザ報告でスライド式に置換済み — Android と哲学が衝突 |
| 章跨ぎページ送り | スワイプ/キーは**章内 clamp** | **全操作で章跨ぎ可** (ユーザー要望で意図的) | スワイプ/キーは**章内 clamp** (`ReaderScreen.kt:621` `crossChapter=false`) | **意図的差異** (台帳 §5)。ただし読書体験上は最も顕著な差のひとつ |
| タップゾーン | 端30%/中央40% `app.js:3942` | 端30% (同) | 端30% `ReaderWork.kt::zoneAction` | **一致済み** (過去の drift は解消) |
| タップ方向切替 (tapForward) | ✓ 永続化? | ✓ セッション限定 (doc) | ✓ `ReaderController.kt` | 永続化挙動の差は要確認 |
| 見開き (spread) / spreadOffset | ✓ | ✓ | ✓ | 規則は台帳 7・8。0002 でサーバ解決予定 |
| landscape 隣ページプレビュー | **—** (web の `gapBefore()` は隣を覗かせない) | **✓ #496** | ? | iOS 独自先行機能。**capability/effort 型** |
| 章スコープスライダー | ✓ RTL | ✓ RTL (`VerticalSlider` 横置き時) | ✓ | |
| overview グリッド | ✓ `viewer/overview.js` | ✓ `OverviewView` (ピンチインでも開く) | ✓ M4 (ピンチイン対応) | |
| ズーム | 帯域モデル rest/zoomed/shrink、pinch (`viewer/zoom.js`)。**double-tap zoom なし** | pinch/pan のみ、**double-tap zoom なし** (doc 明記) | **double-tap zoom あり** `ZoomState.kt:30`「Android convention (**no web analog**)」+ Telephoto サブサンプリング | **意図的差異** (OS 流儀)。体験差に直結 |
| キーボード操作 | ✓ ←/→/F/Home/End/Esc | ✓ ←/→/Home/End/G (iPad/外付け) | ✓ ←/→ (`ReaderScreen.kt:621`) | |
| 連打ページ送り | ? | ✓ posTarget + 定速チェイス | ? | |
| モメンタム複数ページ送り | ? (旧 spec 記述、現行コード未確認) | — (flick 予測 50% のみ) | ? | 検証不足。現行 web は 1 swipe = 1 spread + flick 判定の模様 |
| prefetch / eviction | ahead 8 / behind 3、evict 14/6 (doc) | 前後保持 (数値は実装依存) | 先読み 前3/後8、保持 前6/後14 (Epic §2.3。「前/後」の方向意味は要コード確認) | 数値は platform-local (性能特性の関数) |

### 2.4 進捗同期

| 機能 | web | iOS | Android | 備考 |
|---|---|---|---|---|
| reading-positions PUT/GET | ✓ 2s デバウンス+バックオフ | ✓ 同 (leaf+章ローカル page) | ✓ `core/progress/ProgressBook` | server-authoritative (台帳 12)。ワイヤ一致 |
| 双方向引継ぎ (他端末で続き) | ✓ | ✓ | ✓ (F5 acceptance) | |

### 2.5 オフライン

| 機能 | web | iOS | Android | 備考 |
|---|---|---|---|---|
| 作品 DL (leaf 列挙→画像保存) | ✓ SW + Cache Storage | ✓ 状態機械 idle/listening/…/partial/complete | ✓ M5 | |
| 状態機械 UI (円ボタン) | ✓ `offlineControlsHtml` | ✓ `OfflineButton` (web parity と明記) | ✓ | |
| DL 中断/再開/部分保持 | ✓ | ✓ | ✓ | |
| **バックグラウンド DL** | **—** (ブラウザ制約。タブ閉鎖で停止) | **—** (foreground のみ。`URLSession.background` 不使用を確認) | **✓ WorkManager + 前景通知** (Epic Android 拡張) | **capability 型 + platform 拡張**。web はブラザ制約で原理的に困難 |
| オフライン起動 (snapshot) | ✓ SW precache + NetworkFirst | ✓ ツリー snapshot + boot probe 失敗でも `.ready` | ✓ snapshot-first コールド起動パイプライン | |
| ストレージ管理/上限 | ✓ quota modal | ✓ 設定画面に容量表示、上限超過で中断+toast | ✓ | |

### 2.6 ペア同期 (dual-reader) — **capability ギャップの最大の集中地**

| 機能 | web | iOS | Android | 型 |
|---|---|---|---|---|
| server-ws plane (CREATE/JOIN/MATCH/RESUME/STATE/TURN/…) | ✓ | ✓ `PairStore.swift` | ✓ M7 | parity |
| MANIFEST chunk 再構成 + digest 検証 | ✓ | ✓ | ✓ | protocol (台帳 16-18) |
| QR **表示** | ✓ | ✓ `QRImage` (PairSheet.swift:126) | ✓ ZXing | parity |
| QR **スキャン** (カメラ) | ✓ `pairUI.js` jsQR+getUserMedia | **— 未実装** (既知の制約に明記) | ✓ CameraX+ML Kit | **capability** (iOS)。Vision は依存許容済みなので effort 型に近い |
| **webrtc-dc 昇格** | ✓ | **— 未実装** `PairStore.swift` に "webrtc-dc / mirrored-browse not implemented" 明記 | ✓ stream-webrtc-android M8 | **capability** (iOS)。WebRTC スタックがなく、ゼロ依存方針と衝突 |
| **UI_SYNC ブラウズミラー** | ✓ | **— 未実装** | ✓ | **capability** (iOS)。webrtc-dc 派生 |
| 6桁コード参加 | ✓ | ✓ | ✓ | |
| leader+N followers | 未実装 (#360 open) | — | — | 全環境で未実装 |

### 2.7 外部ディスプレイ

| 機能 | web | iOS | Android | 型 |
|---|---|---|---|---|
| 外部ディスプレイ投影 | **—** (ブラウザのマルチスクリーン API は Safari 非対応で実質不可能) | ✓ USB-C、iOS 27+ `ExternalNonInteractiveAccessory`、native 4K 強制、solo リーダーのみ | ✓ Presentation API `ext/ExternalDisplayController.kt` + `ReaderPresentation.kt` | **capability** (web はプラットフォーム制約)。ネイティブ両者は独立実装だが機能 parity はある |

### 2.8 認証

| 機能 | web | iOS | Android | 備考 |
|---|---|---|---|---|
| OAuth フロー | cookie session | PKCE + ASWebAuthenticationSession + `bookq://` custom scheme | PKCE + Auth Tab/Custom Tab + HTTPS App Link (custom scheme から upgrade 済み) | 意図的差異: Android は App Link、iOS は legacy custom scheme |
| トークン保存 | cookie | Keychain 原子保存 | Keystore AES-GCM + noBackupFilesDir | platform 流儀 |
| refresh rotation / sessionExpired 検知 | n/a (cookie) | ✓ | ✓ | parity |
| TEST_MODE バイパス | ✓ | ✓ (`auth.user` 未注: testSeed) | ✓ | |

### 2.9 設定 / visibility (隠しルート)

| 機能 | web | iOS | Android | 備考 |
|---|---|---|---|---|
| 隠しルート hide/unhide 操作 | ✓ `browse/visibility.js` | ✓ `VisibilityStore::setHidden` (PUT) — **docs の「Phase 5 未実装」記述は陳腐化** | ✓ M6 | parity (library-shared グローバル、server 永続化) |
| 隠しルート表示トグル | ✓ | ✓ | ✓ | |
| 原本/正規化 (`/image/` vs `/view/`) 切替 | 既定 `/image/` (doc) | 既定 `/view/`、設定で切替 | 既定 `/view/`、設定で切替 | **drift 候補**: 既定値が web と native で逆。意図的か要確認 |
| admin UI (`/admin`) | ✓ (server が serve) | — | — | web のみ (server rendered) |

### 2.10 プラットフォーム拡張 (片側のみの機能)

| 機能 | 所在 | 型 |
|---|---|---|
| 音量キーでページ送り (opt-in) | Android のみ `ReaderScreen.kt:626` | platform 拡張 (意図的) |
| バックグラウンド DL | Android のみ (§2.5) | capability + 拡張 |
| landscape 隣ページプレビュー | iOS のみ (#496) | effort/capability (web には未移植) |
| カードビューモード | iOS のみ (3 モード目) | effort |
| debug FPS HUD / PerfTrace | Android のみ | 開発基盤 |
| macrobenchmark / baseline profile | Android のみ | 開発基盤 |

## 3. リーダー挙動パラメータ比較 (「挙動同一」ターゲット spec の素案)

UX 哲学「挙動は同一、見た目はプラットフォーム適合」における**挙動**の現状値。`platform-local` 規則 (ADR 0003 §4 で意図的に契約除外) でも、体験差としてユーザーに見えるものはここに列挙する — 統一範囲の判断材料。

### 3.1 確定値 (コード検証済み)

| パラメータ | web | iOS | Android | 一致? |
|---|---|---|---|---|
| タップゾーン | 端30%/中央40% | 端30%/中央40% | 端30%/中央40% | ✓ |
| ページ送り視覚 | スライド式 | スライド式 | **スタック式+scrim** | **✗ (意図的)** |
| 章跨ぎ (swipe/key) | clamp | **cross 可** | clamp | **✗ (意図的)** |
| プログラム送りアニメ | ? | posTarget 定速チェイス | ±8 spread 内 250ms cubic-bezier(0.25,0.1,0.25,1)「web `commitSwipeTurn` と同じ」、超過は即時 | △ 一部一致 |
| コミット閾値 | min(幅10%, 70px) (doc) | min(幅10%, 70pt) + flick 予測 50%「web touchend と同じ」(doc) | ? | ? |
| double-tap zoom | — | — | ✓ | **✗ (意図的)** |
| キー方向セマンティクス | RTL | RTL | RTL | ✓ |

### 3.2 注記

- **web のモメンタム送出**: `core-features.md` の「速度×500 で複数ページ送出」は現行コードで確認できず。現行は 1 swipe = 1 spread + flick 判定と思われるが、詳細は `web/static/viewer/gesture.js` / `app.js` の精読が必要 (matrix v2 の課題)
- prefetch/eviction 数値は性能特性の関数であり platform-local が妥当 (統一目標に含めないことを検討)
- chrome 配置 (iOS 横向きレール vs Android 上部バー) は「見た目」側で platform 適合の範囲 — ただし操作の発見可能性には影響する

## 4. ギャップの分類集計 (分析の核心)

### 4.1 drift 型 (共有ロジック/サーバ解決/conformance で解ける)

| ギャップ | 現状 |
|---|---|
| ドメイン規則の 4 ランタイム重複 (台帳の 19 規則) | ADR 0002/0003 が進行中の解決パス。vectors は drift 検知に有効だがコストは規則×ランタイムで増大 |
| protocol golden の穴 (swift は別ファイル、kotlin は定数直書き、js はテストなし) | 台帳 §3。統合未着手 |
| `search.facet-filter` の所在 (web+Android 2 実装、iOS はサーバ結果表示) | 台帳 rule 15「未決」 |
| web メタデータ検索 view 退役 vs iOS/Android は実装 | 方向が逆の drift — どちらが正か要決定 |
| 既定画像パス (`/image/` vs `/view/`) | 小さいがユーザー設定の意味が環境で変わる |

### 4.2 capability 型 (KMP ロジック共有では解けない — フレームワークの供給力か個別投資が必要)

| ギャップ | 原因 | Flutter/CMP での解消見通し |
|---|---|---|
| **iOS: webrtc-dc 未実装** | WebRTC スタック欠如 + ゼロ依存方針 | **Flutter: flutter_webrtc が iOS+Android を同時カバー** / CMP: iOS 側 WebRTC バインディングは依然個別工数 |
| **iOS: QR スキャン未実装** | effort (Vision は利用可) | Flutter: mobile_scanner 等 / CMP: expect/actual or AVFoundation 直接 (小工数) |
| **iOS: UI_SYNC ブラウズミラー未実装** | webrtc-dc 派生 | 同上 |
| **web: 外部ディスプレイ不可** | ブラウザプラットフォーム制約 (Safari) | **いずれの候補でも解消不能** — ネイティブ存続の根拠 |
| **web/iOS: バックグラウンド DL なし** | ブラウザ制約 / iOS 未投資 | Flutter: 両 OS の BG 制約内で統一実装可 / CMP 同 |
| **iOS: landscape 隣ページプレビューが web に未移植** | effort | UI 統一候補 (B/C) なら構造的に解消 |

### 4.3 意図的差異 (解消するかどうかは**ユーザーの意思決定**が必要 — 統一の神学問題)

| 差異 | 両側の根拠 |
|---|---|
| **ページ送り視覚: スライド式 (web/iOS) vs スタック式 (Android)** | iOS は「めくったページがどこへ行ったか分かりにくい」ユーザ報告でスタック式を**棄却**済み。Android はスタック式を意図的に設計。**哲学が正面衝突** — 挙動統一とはどちらか一方を選ぶこと |
| **章跨ぎ: iOS 全操作可 vs web/Android clamp** | iOS はユーザー要望で意図的に変更済み (台帳 §5) |
| **double-tap zoom: Android あり vs 他なし** | Android OS 流儀 (no web analog と明記) |
| chrome 配置 (iOS 横レール vs Android 上部バー) | 各 OS 流儀 + HIG/M3 |
| 認証コールバック (iOS custom scheme vs Android App Link) | platform 流儀 — 体験差は小さい |

## 5. 共通化対象 vs ネイティブ残留の仕分け (#723 完了条件① たたき台)

| 領域 | 仕分け | 根拠 |
|---|---|---|
| ドメイン規則 (台帳 19 規則) | **server 解決へ** (ADR 0002 継続) + 残存は共有対象 | server 側 T04/T05 は継続決定済み |
| protocol 規則 (canonical-json/digest/frame) | **共有 or golden 統合** | ワイヤ一致必須。共有コード化すれば golden 維持コスト自体が消える可能性 |
| リーダー挙動パラメータ (§3) | **要決定領域** — 挙動同一を掲げるなら共有パラメータ化/共有 UI 実装が必要。platform-local のままなら spec + テストで縛るしかない | UX 哲学と ADR 0003 §4 の緊張。ADR 0004 の核心論点 |
| API モデル/バリデーション/エラー意味 | 共有対象 (OpenAPI 契約の延長) | SpecConformance の仕組みは既存 |
| 認証情報・Keychain/Keystore | **ネイティブ残留** | #723 原則通り |
| 外部ディスプレイ・音量キー・BG DL | **ネイティブ残留** (ただし状態ロジックは共通化可) | OS 固有 API |
| オフラインストレージ実装 | **ネイティブ残留** (プランニング規則は共通化可) | ストレージ機構が OS 依存 |
| UI 部品の見た目 | **ネイティブ残留** (哲学確認済み) | 挙動は同一、見た目は platform 適合 |

## 6. 保存すべき資産・制約 (移行設計の境界条件)

| 資産/制約 | 内容 | 含意 |
|---|---|---|
| conformance vectors (`api/vectors/`) | 4 言語が読む golden。`test_vectors_declaration.py` が宣言検査 | ロジック統一が進むほど対象言語が減りコストは自然に下がる設計 (ADR 0003 の収束予定) |
| protocol golden (`api/reader-sync-cases.json`) | rust/python は読む。swift/kotlin/js は未統合 | 統合は独立して価値あり (候補 F でもやるべき) |
| OpenAPI + codegen (`api/`) | `scripts/api/codegen.sh`、api-breaking CI、spec-drift 検出 | 不変の正本。全候補で維持 |
| Playwright 101 ファイル (`tests/`) | web クライアントの振る舞いテスト資産 | **web を置換する候補はこの資産を大部分失う** — web 比較の最重要論点 |
| Android macrobenchmark 基盤 | black-box 計測 (UIAutomator 駆動) | **フレームワーク非依存で再利用可** — PoC の全候補を同一ハーネスで計測できる |
| CP08-J1 実測フロア | グリッド fling 新規行合成 ~32ms/p99 (Mali-G57 の物理) | ネイティブ Compose でさえこのフロア。**Flutter/CMP がこれを下回ることは期待できず、同等に達するかが生死** |
| SW オフライン契約 | precache + NetworkFirst + offline harness | web 置換時は全再実装 |
| TEST_MODE サーバ | 合成ツリー + OAuth バイパス | PoC でも利用 (認証を省略できる) |
| PKCE 契約 | RFC 8252、サーバ側契約固定 | 全候補で維持 |
| 単独 maintainer + AI 運用 | ツールチェーンの言語数増加は CI/メンテコストに直結 | Dart 新規導入 vs Kotlin 既存の重み付けに影響 |

## 7. matrix v2 に残した検証課題

1. web のモメンタム送出/複数ページ送りの現行実態 (`gesture.js`/`app.js` 精読)
2. prefetch/keep の方向意味 (Android Epic §2.3 の「前/後」) と実装値の 3 環境確定値
3. web メタデータ検索 view 退役の経緯と、iOS/Android 側の正方向の決定
4. タップ方向切替の永続化挙動の差 (iOS はセッション限定と doc)
5. Android コミット閾値・ラバーバンド係数の確定値
6. iOS ツリー自動更新・pull-to-refresh の実装確認
