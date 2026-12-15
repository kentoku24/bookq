# ADR 0005: クライアント統一は server-first + targeted native capability とし、KMP/UI フレームワークを条件付き保留にする

- **ステータス:** 提案中
- **日付:** 2026-12-13
- **決定者:** bookq-maintainers
- **コード baseline:** `d4eb20300cfc84644af5b899be67873b5bda90d9` (origin/main, 2026-12-13)
- **evidence baseline:** parity `e180a63975991976a7f5d3ce36fec935799f9748` / pre-screening `52a322788614a276df2ade39668eed6b00f22480` / KMP PoC `11fc57eec109389fa8aa33e89d9e38050da9547b` / UI PoC `2b52dbabc87a8272dd5078aeba4b9c1650951344`
- **関連:** #723 / ADR 0002 (`0002-server-resolved-work-model.md`) / ADR 0003 (`0003-cross-runtime-contract-scope.md`) / ADR 0004 (`0004-pair-authority-invite-redesign.md`)
- **入力 evidence:** PR #724 (parity matrix), PR #725 (pre-screening), PR #726 (Track L KMP PoC), PR #727 (Track U UI PoC)

> 番号について: #723 の検討計画では本書を「ADR 0004」と呼んでいたが、main には既に `0004-pair-authority-invite-redesign.md` があるため、重複を避けて **ADR 0005** とする。

## Context

bookq は web (vanilla JS、ビルドステップなし)、iOS (Swift/SwiftUI)、Android (Kotlin/Jetpack Compose) の 3 クライアントを持つ。#723 の目的は、UI や OS 固有操作を各プラットフォームに適合させたまま、機能仕様・ドメインルール・データの意味を一致させ、仕様変更時の drift を減らすことである。

#723 の検討プログラムでは、parity ギャップを次の 3 種に分けた (PR #724):

- **drift 型**: 同じ規則の実装がずれたもの。server 解決・共有ロジック・conformance で解ける
- **capability 型**: 機能自体がないもの。ロジック共有だけでは解けない
- **意図的差異**: 統一するかどうかがプロダクト判断になるもの

事前選別 (PR #725) と 2 つの実機/連携 PoC (PR #726/#727) で、主要候補について文献上の知見ではなく bookq 固有の証拠を得た。さらに本 ADR の expert review で、初期ドラフトに含まれていた複数の設計前提 (spread server 化、KMP scoped adoption、iOS WebRTC 前提、product-behavior の分類) を修正した。

### Track L: KMP ロジック共有 PoC の結果

`android/core` の reader 関連閉包 (7 ファイル 1,110 行) を Kotlin Multiplatform の commonMain に載せたところ、修正は 2 行のみで、JVM と Kotlin/Native の両方でコンパイルできた。同一 conformance vectors が両ランタイムで全件合格し、Swift からの呼び出しも typed API / JSON facade の両方で 4/4 PASS だった (PR #726)。

この PoC が示すのは「KMP の機構が使える」ことと「`android/core` の純粋規則は比較的クリーン」ことである。一方で Track L の題材のうち章構成は ADR 0002 がサーバへ移す対象であり、見開きについては T01/#518 が **単独読書とペア読書は別モデル** という結果を出した。したがって Track L は KMP を却下する根拠ではないが、そのまま production 採用する根拠でもない。

### Track U: UI 共有 PoC の結果

CP08-J1 (Android 15 / Unisoc T620 / Mali / 90Hz) で、現行 Android を baseline に、同一 spec の最小リーダーを Flutter と Compose Multiplatform (CMP) で black-box 計測した (PR #727)。

| 指標 | 現行 Android baseline | Flutter PoC | CMP PoC |
|---|---:|---:|---:|
| tap CPU p99 | 19.49ms | **5.49ms** | 16.83ms |
| tap positive-overrun | 88.75% | **0.0%** | 78.70% |
| swipe CPU p99 | 19.78ms | **5.36ms** | 23.01ms |
| swipe positive-overrun | 91.14% | **0.12%** | 76.14% |
| total PSS | 56.2MB | **142.1MB** | **39.4MB** |
| APK size | 23.7MB | 15.8MB | **2.36MB** |

解釈上の注意:

- PoC は最小リーダーであり、shipping app と同機能ではない。frame 値は framework 性能の直接証拠としては使えず、full migration 後の予測値でもない。特に shipping app と最小 PoC の overrun 差を framework 差とみなしてはいけない
- Flutter は Mali/Impeller の文献リスクをこの端末・この負荷では表面化させず、少なくとも frame 性能の致命傷は観測されなかった。ただし memory headroom と full-feature 相当性は未検証である
- CMP は Flutter より数値が悪かったが、この非対称な比較だけでは framework 差とは言えない。CMP 判断の根拠は数値ではなく、Skiko/iOS の画像メモリ未検証、`HorizontalPager(reverseLayout=true)` で踏んだ framework/platform 固有の罠、運用コストである
- cold startup は TTFD の定義が 3 実装で揃っていないため順位付けに使わない
- Android 計測は quick tunnel 時代の経路で取得したが、frame CPU/overrun は端末内の描画時間であり、harness は reader 到達後に計測する。Cloudflare Tunnel 経路への変更が frame tail の順位を反転させるとは考えにくく、ADR 判断のための再計測は不要と判断する

iPhone (Ken's 17 / iOS 27.2.1) では Flutter・CMP とも release build + install + launch + グリッド表示まで確認した。ただしこれは起動 smoke であり、長時間読書や memory pressure の検証ではない。

### React / React Native の追加スクリーニング

React / React Native は Track U の実機 PoC 対象ではなかったが、Flutter/CMP と同じ「UI を別 framework に移す」候補としてデスク評価した。結論は、現時点で実機 PoC に進める情報価値が低いというものである。

- **React for web のみ**では iOS/Android の重複は減らない。既存 web は vanilla JS・ビルドステップなし・Service Worker オフライン契約を持ち、React 化は大規模書換と build pipeline 追加になる。統一効果より先に web 単体の移行コストだけが発生する。
- **React Native for iOS/Android**は native 2 プラットフォームの UI を 1 実装に寄せられる mature な選択肢で、`react-native-webrtc` は iOS/Android の data channel をカバーする。しかし web は別実装のままで、既存 SwiftUI/Compose 資産、外部ディスプレイ、offline、認証、macrobenchmark/baseline profile を捨てる。server-first migration で canonical content の重複が縮小する前提では、追加の big-bang UI migration を正当化しにくい。
- **React Native for Web / Expo**は multi-platform に見えるが、公式 compatibility table でも `Image` の HTTP headers 欠如、momentum scroll events 欠如、platform API の mock/未実装が残る。bookq のリーダーは画像取得・スクロール/ページング・offline cache が中心なので、最低公分母 UI ではなく platform 差し込みが多くなる。Service Worker offline と native filesystem offline は別物であり、単一 offline 実装にはならない。
- React Native はプラットフォーム標準 component に近い利点がある一方、bookq の reader はカスタム pager/画像表示が中心で、その利点が小さい。Flutter には少なくとも CP08-J1 と iPhone smoke の bookq 固有データがあるが、React Native には現時点で同等データがない。したがって実機 PoC を今すぐ追加する根拠はないが、Flutter を第一 fallback とし RN を下位に置く根拠もない。Flutter と React Native は unranked fallback candidates とし、再評価時は同じ full-feature vertical slice gate を適用する。

参考: React Native for Web compatibility (`https://necolas.github.io/react-native-web/docs/react-native-compatibility/`)、react-native-webrtc supported features / repository (`https://github.com/react-native-webrtc/react-native-webrtc`)。

### T01/#518 の確定結果: 見開きは server 解決しない

`spreadTables` を Work に含める条件だった T01/#518 は完了済みで、solo-spreads 10 件中 3 件、chapter-padding 9 件中 2 件が `build_spread_plan` と不一致だった。分類の結果、単独読書の正規は solo 側の `rebuildSpreads` 系、ペア読書の正規は `build_spread_plan` であり、**両者は別モデル**と確定した。したがって server が解決するのは作品/章/ページ参照などの canonical content までとし、viewport/page mode に依存する単独読書の見開き grouping は client-resident behavior として扱う。`solo-spreads` / `chapter-padding` vectors は rust-only にせず、クライアント横断 conformance として維持する。

### 入力 evidence の修正

本 ADR の作成中に origin/main を再検証し、PR #724 の capability 分類に 1 箇所誤りがあることを確認した。**iOS の QR スキャンは実装済み**である (`ios/Bookq/Sync/QRScannerSheet.swift`、`PairSheet.swift` から呼び出し、VisionKit `DataScannerViewController` を使用)。したがって Flutter が構造的に解消できる残りの大きな capability ギャップは QR スキャンではない。

さらに expert review で、iOS の UI_SYNC と webrtc-dc を同一のギャップとして扱っていた初期ドラフトの誤りが分かった。protocol は server-originated frame として UI_SYNC を server-ws で relay し、「SIGNAL/UI_SYNC/webrtc-dc は後回し可 — server-ws のみで機能完結」と定めている。実際、web と Android は UI_SYNC を server-ws で送受信する。したがって iOS parity に必要なのはまず **server-ws 上の UI_SYNC 実装**であり、WebRTC data channel は低遅延 transport optimization であって capability parity の前提ではない。

## Decision

**クライアント統一の主経路は server-first + targeted native capability とする。UI フレームワーク全面移行は採用せず、KMP は現時点で production 採用しない。**

具体的には次のように決める。

1. **web は vanilla JS を維持する。** Flutter web / CMP web / PWA-shell への置換は行わない。Playwright の振る舞いテスト資産、Service Worker オフライン契約、ビルドステップなしの運用を保全する。web は引き続き 3 クライアントの参照実装の一つであり、server 契約と semantic behavior spec に準拠する。

2. **canonical content の統一は ADR 0002 のサーバ解決を第一優先とする。** ただし T01/#518 で別モデルと確定した単独読書の見開き grouping は server に移さない。Work/tree を実装する前に、expert review で見つかった次の契約修正を ADR 0002 と OpenAPI/design docs に反映する:
   - canonical core (chapters/pageRefs)、pair manifest projection (core+offset+spreadTable+reader-sync digest)、REST representation projection (core+URLs+HTTP validator)、offline snapshot identity を分ける。REST Work digest を pair MANIFEST digest と一致させる gate は成立しないため廃止し、`ETag = digest` という ADR 0002 の初期記述は修正する
   - HTTP validator は完全な REST representation を対象にし、generation / visibility revision / schema version を含む
   - Work/tree が返す media URL は path-absolute same-origin の canonical URL とし、client は path を再エンコードしない。absolute URL、protocol-relative URL、userinfo、dot-segment traversal は拒否する
   - offline snapshot は `schemaVersion`、representation validator、取得時刻を持つ versioned envelope とし、unsupported envelope の扱いを定義する
   - full Work 応答で first paint が遅れる場合は pagination / first-chapter bootstrap / 既存 images endpoint との関係を #520 の schema freeze 前に決める
   - capability/version 検出は version 文字列の推測ではなく、additive な capability declaration によって行い、不足時は fail-closed にする

3. **hidden roots の semantics は server/client 実装より先に owner decision で固定する。** 現行 contract は、openapi.v1.yaml の「server-side exclusion の security contract」と reader-sync-protocol.md / ADR 0004 の「access control ではなく UI 利便性」が矛盾している。R1/R2/R3 のどれも、この矛盾を抱えたまま進めない。tree/search/Work/image/thumb/view/pair manifest/offline/cache/guest を含む route-by-route matrix を作り、hidden roots は owner decision により **UI filtering** とする。authorization boundary とみなさず、openapi.v1.yaml の security contract 表現は修正する。fail-closed は filtering correctness/availability の意味に限定し、cache/declassification 扱いを先に決める。

4. **iOS UI は SwiftUI、Android UI は Jetpack Compose を維持する。** CMP UI 共有と Flutter 全面移行は既定経路から外す。見た目と OS 固有操作はプラットフォーム適合を優先し、単一 UI 実装による強制一致は行わない。

5. **KMP は production 採用せず、条件付き follow-up に留める。** Track L は技術的実用性を示したが、server subtraction 後の残余対象が未計測であり、最大候補の pair-sync state machine は coroutine/Flow ↔ Swift async boundary が未検証で、web 実装も残る。現時点で toolchain (~1.7GB konan cache)、framework size (+7.1MB/arch 実測)、CI 増分を負う根拠はない。#529 で vectors 維持 / Rust reducer / KMP を同じ residual LOC・変更頻度・drift 履歴・interop コストで比較し、KMP が選ばれた場合だけ production pilot を行う。対象がなければ KMP を入れないことが成功結果である。

6. **capability ギャップは framework 移行ではなく、個別の native 投資で埋める。** iOS parity の第一対象は server-ws 上の UI_SYNC send/receive であり、WebRTC data channel ではない。WebRTC は測定された latency/品質上の必要がある場合だけ、transport optimization として timeboxed spike を行う。その場合も relay whitelist、relayEpoch、control frame trust boundary、guest UI_SYNC authorization を検証する。background download などの機能は、プラットフォーム制約とユーザー価値を個別に判断する。

7. **挙動一致は semantic outcome に限定し、見た目・入力閾値は platform-local に残す。** ADR 0003 が拒否した「4 実装を契約で縛る中間層」を復活させない。`product-behavior` は規則の置き場ではなく、「観測結果の一致が製品上必要か」という obligation attribute として扱う。対象はページが進んだか、章を跨いだか、位置が保存されたかのような data-visible outcome に限定し、アニメーション、flick 閾値、タップ領域の寸法、見た目は原則 platform-local とする。owner が一致を選んだ semantic outcome だけを共通 scenario ID と normative outcome を持つ machine-readable cases にし、各クライアントの本番経路テストが実行する。byte-match golden や screenshot 一致は要求しない。

8. **Flutter と React Native は棄却ではなく unranked fallback candidates として保持する。** ただし再評価 trigger は PoC harness の overrun 値ではなく、shipping app で再現・profiling されたユーザー可視 jank、capability 実装コスト、または product priority の明示的変更にする。再評価時は offline/pairing/image cache/auth/background lifecycle を含む full-feature vertical slice と memory/長時間読書計測を必須とする。

9. **CMP UI 共有は却下する。** 非対称 PoC の frame 数値を直接根拠にはしない。却下理由は、Skiko/iOS の画像メモリと prefetch リスクが未検証なこと、`reverseLayout`/RTL のような framework/platform 知識コストが実際に発生したこと、KMP logic 共有の成功が CMP UI の成功を意味しないことである。Skiko の問題が upstream で解消し、必要なら再度垂直 slice で検証されない限り UI 共有候補としては使わない。

## 成功指標への影響見込み

#723 の成功指標は共通コード率ではなく次の 4 点である。

| 指標 | server-first + targeted native capability の効果 | UI 全面移行との比較 |
|---|---|---|
| ① 同一ドメインテストケースの全クライアント合格率 | **高い**。canonical content は server 解決が web/iOS/Android 全てに効き、protocol golden は全ポートを通る。solo spread など残存する client-resident 規則は bounded vector で維持する | Flutter は native 2 本では強いが web は別実装のまま |
| ② 実装差異・不具合件数 | drift 型を構造的に減らす。semantic behavior scenario で意図しない観測結果差を減らす | native UI の一致は強いが、web との差は残り、移行期は不具合リスクが増える |
| ③ 仕様変更あたりの修正箇所数 | canonical content は server 1 箇所。client-resident 規則は残るが、KMP を無理に入れず実際の drift コストに応じて処理する | native 側は 1 箇所化できるが、web と server は別。全資産書換コストが先に発生する |
| ④ 仕様変更→反映リードタイム | server 変更は即時全クライアントに効く。ネイティブリリースが必要な変更は減る | native アプリの審査/配布を伴う変更は残る。移行期は二重保守で悪化し得る |

## Alternatives Considered

| # | 候補 | 判定 | 理由 |
|---|---|---|---|
| A | **#723 原案: KMP ロジック共有** | **現時点では production 採用しない。条件付き follow-up** | Track L で実用性を実証したが、server 移行後の残余対象が未計測。pair-sync は最大候補だが async interop が未検証で、web も残る。固定コストに見合うことが示された場合だけ #529 で採用する |
| B | **CMP UI 共有** | **却下** | Skiko/iOS 画像メモリと prefetch の主要リスクが未検証で、pager の RTL/reverseLayout 問題でも運用コストが確認された。非対称 PoC の frame 数値は直接根拠にしない。KMP logic の実用性とは分けて評価する |
| C | **Flutter 全面統一** | **既定経路では却下、fallback として保持** | web を置換できず完全統一にならない。既存ネイティブ資産を失い、full-feature memory/vertical slice が未検証。UI_SYNC は server-ws で native 実装できるため、capability を理由に全面移行する必要はない |
| D | **Rust 共有ライブラリ (FFI/wasm)** | **却下** | PR #725 のデスク評価通り。server 解決で共有対象が縮小し、web のビルドステップなし運用・FFI ツールチェーン・UniFFI 生成物管理の固定コストに見合わない。protocol 限定の再評価は #529 に委ねる |
| E | **PWA-shell** | **却下** | 既存ネイティブ実装を捨てて同等 capability を bridge で再獲得する純粋な後退。外部ディスプレイ・background download・認証で薄い殻にならない |
| F | **React for web** | **却下** | web だけを大規模書換し build pipeline を追加しても iOS/Android の重複は減らない。vanilla JS + no-build + SW offline 契約を失うだけで、#723 の主目的に効かない |
| G | **React Native for iOS/Android** | **既定経路では却下。Flutter と同順位の fallback candidate** | iOS/Android を寄せられるが web は残り、既存 SwiftUI/Compose・offline・外部ディスプレイ・認証・計測資産を放棄する。WebRTC plugin はあるが、UI_SYNC parity は server-ws で埋められるため framework 移行理由にならない。bookq 固有の実測もない |
| H | **React Native for Web / Expo による 3 平台統一** | **却下** | compatibility layer では画像 HTTP header、scroll event、platform API に欠落/mock があり、bookq の中心機能で platform 差し込みが多くなる。web SW offline と native offline は統合されず、完全単一実装にならない |
| I | **現状維持 + conformance 強化のみ** | **単独では却下、構成要素は採用** | drift を検知できても修正箇所数とリードタイムは減らない。capability ギャップも残る。ただし protocol golden 強化と bounded semantic behavior cases は本 ADR の一部として採用する |

## Consequences

### Positive

- server 解決は web を含む 3 クライアントに効くため、#723 の目的に最も直接寄与する。
- Track L の結果を無視せず、KMP を否定もせず、定量 gate 付きの選択肢として保持できる。不要な shared-core を先に作らない。
- 既存の iOS/Android UI、macrobenchmark/baseline profile、Keychain/Keystore、外部ディスプレイ、offline 実装を保全できる。
- UI framework の big-bang migration を避け、各段階を独立に merge/revert できる。
- UI_SYNC を server-ws で実装することで、最大の機能差を小さい native 投資に分解できる。
- Flutter を evidence 付きの fallback として保持できる。将来の再評価は憶測ではなく Track U の実測と full-feature slice から始められる。

### Negative / Risks

- web と native の UI 実装は残る。 semantic outcome を限定しても、視覚・入力閾値の差は platform-local として残る。
- canonical content の server 化は Work schema、offline migration、SW cache、capability skew、reading-position index stability を同時に設計しないと失敗する。単なる endpoint 追加ではない。
- hidden roots semantics は既存 contract が矛盾しており、owner decision がない限り R1-R3 を開始できない。
- pair-sync client state machine は最大の残存重複であり、web/iOS/Android の 3 実装が残り続ける可能性がある。#529 での判断を先送りしすぎないこと。
- KMP を deferred としたため、iOS/Android の純粋規則の一部は当面 2 実装のまま残る。これは toolchain 固定コストを避ける意図的な trade-off である。

### Not Doing

- Flutter/CMP/React/React Native への UI 全面移行
- web のフレームワーク置換、PWA-shell 化、ビルドステップ導入
- `android/core` の一括 KMP 化
- 現時点での production KMP 採用
- ADR 0002 のサーバ移行対象となる ReaderWork 系規則の KMP 化
- T01/#518 で No-Go となった `spreadTables` の Work manifest への同梱、および solo/pair 見開きモデルの強制統合
- iOS UI_SYNC parity を理由とした WebRTC 必須化
- CMP iOS memory pressure の追加検証 (本決定では投資しない。upstream 解消後の再評価時には必須)

## #723 完了条件への回答

1. **「3 クライアントの共通化対象と個別実装対象が整理されている」** — canonical content は server、wire byte 一致は protocol、solo spread など残存する client-resident conformance は bounded vector、認証情報・Keychain/Keystore・OS API・UI/lifecycle は native、見た目・入力閾値は platform-local、data-visible semantic outcome は共通 scenario、KMP は定量 gate 付き follow-up と整理した。
2. **「共通仕様・テストケースの管理方針が決まっている」** — OpenAPI は wire shape の正本、server 側に寄った規則は Rust 単体テストに収束、protocol 規則は 1 つの golden を全ポートが本番入口から実行する、semantic behavior は共通 scenario ID + normative outcome、platform-local は各 runtime の test で固定する。新しい契約インフラは最小限にし、独立したクライアントテストの寄せ集めを conformance とみなさない。
3. **「Reader を題材にした PoC の結果から、KMP 採用可否と次の段階が判断できる」** — KMP は技術的に可能だが、現時点で production 採用はしない。次の段階は ADR 0002/0003 の契約修正、hidden roots owner decision、Work capability/schema 設計、server-first migration、iOS UI_SYNC over server-ws、#529 での pair-sync 状態機械判断である。

## Product-owner decision points

1. **hidden roots は UI filtering と決定。** authorization boundary ではないため、「security contract」表現を削除し、tree/search/Work/media/pair/offline/cache/guest で filtering correctness と直接アクセス許容の意味を揃える。
2. **semantic behavior の一致範囲。** data-visible outcome だけを一致対象にし、ページ送り視覚・flick 閾値・アニメーションを platform-local / 意図的差異として残すか。個別に例外を昇格するか。
3. **client/server compatibility policy。** user-configured server に対し、単一バージョン support window、minimum-server error、migration removal deadline をどう設定するか。
4. **WebRTC は optional transport optimization として扱う。** server-ws の実測 latency/品質で必要性が示された場合だけ行う。UI_SYNC parity とは切り離す。

## Re-evaluation triggers

次のいずれかが起きた場合、本 ADR の UI/KMP 方針を再評価する。再評価時は CMP ではなく Flutter と React Native を同じ条件で比較し、offline/pairing/image cache/auth/external display を含む full-feature vertical slice と memory/長時間読書計測を必須とする。どちらも採用しないことを成功結果にしてよい。

1. shipping app で再現・profiling されたユーザー可視 jank が native optimization の bounded experiment で解消できない
2. server-ws UI_SYNC 実装後も、測定された latency/品質上の必要から WebRTC が必要になり、その native 実装コストが明確に過大だと判明した
3. server-first migration 完了後も、semantic behavior drift がユーザー影響のある頻度で残る
4. #529/residual inventory で KMP の定量 gate を満たす対象が見つかった (この場合は UI 方針ではなく scoped sharing を再評価する)
5. プロダクトオーナーが「見た目のプラットフォーム適合」より「native UI の完全一致」を優先すると明示的に決めた
6. web を置換してもよいという前提条件が変わった

## References

- PR #724 — `docs/client-unification/parity-matrix.md` (`e180a63975991976a7f5d3ce36fec935799f9748`)
- PR #725 — `docs/client-unification/pre-screening.md` (`52a322788614a276df2ade39668eed6b00f22480`)
- PR #726 — `docs/client-unification/poc-kmp-logic.md` (`11fc57eec109389fa8aa33e89d9e38050da9547b`)
- PR #727 — `docs/client-unification/poc-flutter.md` / `docs/client-unification/poc-cmp.md` (`2b52dbabc87a8272dd5078aeba4b9c1650951344`)
- ADR 0002 — server-resolved work model
- ADR 0003 — cross-runtime contract scope
- ADR 0004 — pair authority / invite redesign
- `docs/architecture/semantics-inventory.md`
- #518-#529 — work-model task series
