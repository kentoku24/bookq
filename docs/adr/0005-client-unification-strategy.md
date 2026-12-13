# ADR 0005: クライアント統一は server-first + scoped KMP とし、UI フレームワーク移行を見送る

- **ステータス:** 提案中
- **日付:** 2026-12-13
- **決定者:** bookq-maintainers
- **Baseline:** `d4eb2030` (origin/main, 2026-12-13)
- **関連:** #723 / ADR 0002 (`0002-server-resolved-work-model.md`) / ADR 0003 (`0003-cross-runtime-contract-scope.md`) / ADR 0004 (`0004-pair-authority-invite-redesign.md`)
- **入力 evidence:** PR #724 (parity matrix), PR #725 (pre-screening), PR #726 (Track L KMP PoC), PR #727 (Track U UI PoC)

> 番号について: #723 の検討計画では本書を「ADR 0004」と呼んでいたが、main には既に `0004-pair-authority-invite-redesign.md` があるため、重複を避けて **ADR 0005** とする。

## Context

bookq は web (vanilla JS、ビルドステップなし)、iOS (Swift/SwiftUI)、Android (Kotlin/Jetpack Compose) の 3 クライアントを持つ。#723 の目的は、UI や OS 固有操作を各プラットフォームに適合させたまま、機能仕様・ドメインルール・データの意味を一致させ、仕様変更時の drift を減らすことである。

#723 の検討プログラムでは、parity ギャップを次の 3 種に分けた (PR #724):

- **drift 型**: 同じ規則の実装がずれたもの。server 解決・共有ロジック・conformance で解ける
- **capability 型**: 機能自体がないもの。ロジック共有だけでは解けない
- **意図的差異**: 統一するかどうかがプロダクト判断になるもの

事前選別 (PR #725) と 2 つの実機/連携 PoC (PR #726/#727) で、主要候補について文献上の知見ではなく bookq 固有の証拠を得た。

### Track L: KMP ロジック共有 PoC の結果

`android/core` の reader 関連閉包 (7 ファイル 1,110 行) を Kotlin Multiplatform の commonMain に載せたところ、修正は 2 行のみで、JVM と Kotlin/Native の両方でコンパイルできた。同一 conformance vectors が両ランタイムで全件合格し、Swift からの呼び出しも typed API / JSON facade の両方で 4/4 PASS だった (PR #726)。

重要なのは、この PoC が「KMP の機構が使える」ことと「`android/core` の純粋規則は比較的クリーン」ことを示した点である。一方で Track L の題材のうち章構成は ADR 0002 がサーバへ移す対象だが、見開きについては T01/#518 が **単独読書とペア読書は別モデル** という結果を出し、Work manifest に `spreadTables` を含めないことが確定している。したがって Track L は **KMP を却下する根拠ではないが、ReaderWork をそのまま KMP 化する根拠でもない**。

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

- Flutter は Mali/Impeller の文献リスクをこの端末・この負荷では表面化させず、frame 性能は最も良かった。K1 (CP08-J1 実測失格) はクリアしている
- CMP は Flutter より frame overrun が明確に悪く、`HorizontalPager(reverseLayout=true)` で programmatic scroll が描画されない framework 固有の罠も踏んだ。RTL layout direction で回避できたが、共有 UI 層でも platform 知識が必要であることが分かった
- cold startup は TTFD の定義が 3 実装で揃っていないため順位付けに使わない
- PoC は最小リーダーであり、shipping app と同機能ではない。frame 値は「枠組み性能」の証拠であって、full migration 後の予測値ではない
- Flutter の total PSS 142.1MB は 3 実装中最大であり、画像主体の長時間読書での memory headroom は未検証。CMP iOS の画像 decode/cache/memory pressure も未検証のままである
- Android 計測は quick tunnel 時代の経路で取得したが、frame CPU/overrun は端末内の描画時間であり、harness は reader 到達後に計測する。Cloudflare Tunnel 経路への変更が frame tail の順位を反転させるとは考えにくく、ADR 判断のための再計測は不要と判断する

iPhone (Ken's 17 / iOS 27.2.1) では Flutter・CMP とも release build + install + launch + グリッド表示まで確認した。ただしこれは起動 smoke であり、長時間読書や memory pressure の検証ではない。

### T01/#518 の確定結果: 見開きは server 解決しない

`spreadTables` を Work に含める条件だった T01/#518 は完了済みで、solo-spreads 10 件中 3 件、chapter-padding 9 件中 2 件が `build_spread_plan` と不一致だった。分類の結果、単独読書の正規は solo 側の `rebuildSpreads` 系、ペア読書の正規は `build_spread_plan` であり、**両者は別モデル**と確定した。したがって本 ADR では、server が解決するのは作品/章/ページ参照などの canonical content までとし、viewport/page mode に依存する単独読書の見開き grouping は client-resident な product/presentation behavior として扱う。`solo-spreads` / `chapter-padding` vectors は rust-only にせず、クライアント横断 conformance として維持する。

### 入力 evidence の修正

本 ADR の作成中に origin/main を再検証し、PR #724 の capability 分類に 1 箇所誤りがあることを確認した。**iOS の QR スキャンは実装済み**である (`ios/Bookq/Sync/QRScannerSheet.swift`、`PairSheet.swift` から呼び出し、VisionKit `DataScannerViewController` を使用)。したがって Flutter が構造的に解消できる残りの大きな capability ギャップは、主として **iOS の webrtc-dc / UI_SYNC** であり、QR スキャンではない。この修正は Flutter の capability 優位性を弱める。

## Decision

**クライアント統一の主経路は「server-first + scoped KMP + targeted native capability」とする。UI フレームワークによる全面統一は採用しない。**

具体的には次のように決める。

1. **web は vanilla JS を維持する。** Flutter web / CMP web / PWA-shell への置換は行わない。Playwright の振る舞いテスト資産、Service Worker オフライン契約、ビルドステップなしの運用を保全する。web は引き続き 3 クライアントの参照実装の一つであり、server 契約と product-behavior spec に準拠する。

2. **canonical content の統一は ADR 0002 のサーバ解決を第一優先とする。** ただし T01/#518 で別モデルと確定した単独読書の見開き grouping は server に移さない。T04/T05 の server 側に続き、保留していた **T06-T08 (Work manifest 消費) と T09-T11 (解決済みツリー/visibility 消費) を解除して進める**。これは iOS/Android だけでなく web を含む 3 クライアント全部の drift を減らす唯一の経路であり、KMP だけでは届かない。

3. **iOS UI は SwiftUI、Android UI は Jetpack Compose を維持する。** CMP UI 共有と Flutter 全面移行は既定経路から外す。見た目と OS 固有操作はプラットフォーム適合を優先し、単一 UI 実装による強制一致は行わない。

4. **KMP は scoped adoption として採用する。** ただしこれは `android/core` の一括 KMP 化ではない。ADR 0002 でサーバに移る規則を KMP に移してはならず、server-first を適用した後に残る **client-resident で、OS API に依存せず、iOS/Android 間で同一であるべき規則**にだけ適用する。候補は reader interaction policy、単独読書の見開き grouping の device-independent 部分、offline planning、pair-sync client state machine などだが、個別対象は移行ロードマップのゲートで確定する。pair-sync 状態機械の扱いは既存の判断点 #529 で、vectors / Rust reducer / KMP を比較して決める。


KMP の scoped adoption は「恒久 shared-core を必ず作る」という意味ではない。Kotlin/Native toolchain、CI、framework size の固定コストに見合う対象が server-first 適用後に残る場合にだけ production 化し、残らなければ KMP コードを main に入れないことが正しい結果である。pair-sync 状態機械は最大候補だが、coroutine/Flow のような async stateful 境界は Track L の pure logic PoC では検証していないため、#529 で選ぶ前に小さい async interop spike を必要とする。

5. **capability ギャップはフレームワーク移行ではなく、個別の native 投資で埋める。** 最大の残存ギャップは iOS の webrtc-dc / UI_SYNC である。これを理由に全 UI を書き換える前に、iOS WebRTC data channel の timeboxed spike と、その後の UI_SYNC 実装を行う。iOS QR スキャンは既に実装済みであり、追加投資は不要 (または既存実装の品質改善のみ)。background download などの機能は、プラットフォーム制約とユーザー価値を個別に判断する。

6. **「挙動は同一、見た目はプラットフォーム適合」を product-behavior spec として明示する。** ADR 0003 は platform-local をクロスランタイム契約にしないと決めたが、タップゾーン、章跨ぎ、ページ送りの空間モデルなどは、単なる端末調整ではなくユーザーに見える製品挙動になり得る。本 ADR は ADR 0003 を補正し、**wire/protocol ではないが製品として一致させる挙動**を `product-behavior` という別分類で扱うことにする。byte-match golden の対象にはせず、**規則の置き場 (server/protocol/KMP/native) と、観測挙動を一致させるかの分類を分けた共通シナリオ表**で固定する。「一致させる」と分類した項目は、入力/操作/観測結果を持つ同じ normative scenario を各クライアントの本番経路テストが実行しなければならない。クライアントごとに別々の期待値を書くだけでは convergence とみなさない。意図的差異 (ページ送り視覚、章跨ぎ、double-tap zoom) の個別の値はプロダクトオーナーが spec 作成時に決める。

7. **Flutter は棄却ではなく fallback として保持する。** Track U の frame 結果は良好であり、将来「native 2 本の UI を本当に 1 本にする価値が、資産放棄と移行コストを上回る」と判断された場合の最有力候補とする。ただし現時点では、(a) web が残るため完全統一にならない、(b) 既存の iOS/Android 資産と platform integration を失う、(c) memory headroom と full-feature vertical slice が未検証、(d) 最大 capability ギャップを個別実装で埋めるほうが安い見込み、の 4 点から既定経路にしない。

8. **CMP UI 共有は却下する。** Android frame 性能が Flutter に明確に劣り、iOS 画像メモリの主要リスクが未検証で、pager の RTL/reverseLayout 問題でも platform 知識を必要とした。KMP logic 共有の成功は CMP UI 共有の成功を意味しない。Skiko の画像メモリ/prefetch 問題が upstream で解消し、必要なら再度垂直 slice で検証されない限り、UI 共有候補としては使わない。

## 成功指標への影響見込み

#723 の成功指標は共通コード率ではなく次の 4 点である。

| 指標 | server-first + scoped KMP の効果 | UI 全面移行との比較 |
|---|---|---|
| ① 同一ドメインテストケースの全クライアント合格率 | **高い**。server 解決は web/iOS/Android 全てに効き、protocol golden は全ポートを通る | Flutter は native 2 本では強いが web は別実装のまま |
| ② 実装差異・不具合件数 | drift 型を構造的に減らす。product-behavior spec で意図しない挙動差を減らす | native UI の一致は強いが、web との差は残り、移行期は不具合リスクが増える |
| ③ 仕様変更あたりの修正箇所数 | ドメイン規則は server 1 箇所。残る mobile-only 規則は 対象が残る場合は scoped KMP で 1 箇所化できる | native 側は 1 箇所化できるが、web と server は別。全資産書換コストが先に発生する |
| ④ 仕様変更→反映リードタイム | server 変更は即時全クライアントに効く。ネイティブリリースが必要な変更は減る | native アプリの審査/配布を伴う変更は残る。移行期は二重保守で悪化し得る |

## Alternatives Considered

| # | 候補 | 判定 | 理由 |
|---|---|---|---|
| A | **#723 原案: KMP ロジック共有** | **scoped adoption で採用** | Track L で実用性を実証。ただし server 移行対象を KMP 化しても重複は減らないため、適用範囲を client-resident 規則に限定する |
| B | **CMP UI 共有** | **却下** | Track U で frame overrun が Flutter より明確に悪く、iOS 画像メモリの最大リスクが未検証。reverseLayout 問題も運用コストの証拠。KMP logic の実用性とは分けて評価する |
| C | **Flutter 全面統一** | **既定経路では却下、fallback として保持** | Track U の frame 結果は強いが、web を置換できず完全統一にならない。既存ネイティブ資産の放棄、full-feature memory/vertical slice 未検証、capability ギャップは個別投資で安く埋められる見込み、のため現時点では書換を正当化できない |
| D | **Rust 共有ライブラリ (FFI/wasm)** | **却下** | PR #725 のデスク評価通り。server 解決で共有対象が縮小し、web のビルドステップなし運用・FFI ツールチェーン・UniFFI 生成物管理の固定コストに見合わない。protocol 限定の再評価は #529 に委ねる |
| E | **PWA-shell** | **却下** | 既存ネイティブ実装を捨てて同等 capability を bridge で再獲得する純粋な後退。外部ディスプレイ・background download・認証で薄い殻にならない |
| F | **現状維持 + conformance 強化のみ** | **単独では却下、構成要素は採用** | drift を検知できても修正箇所数とリードタイムは減らない。capability ギャップも残る。ただし protocol golden 強化と product-behavior spec は本 ADR の一部として採用する |

## Consequences

### Positive

- server 解決は web を含む 3 クライアントに効くため、#723 の目的に最も直接寄与する。
- Track L で実証した KMP の長所を、server と競合しない範囲に限定して利用できる。過剰な共有レイヤを先に作らない。
- 既存の iOS/Android UI、macrobenchmark/baseline profile、Keychain/Keystore、外部ディスプレイ、offline 実装を保全できる。
- UI framework の big-bang migration を避け、各段階を独立に merge/revert できる。
- Flutter を evidence 付きの fallback として保持できる。将来の再評価は憶測ではなく Track U の実測から始められる。

### Negative / Risks

- web と native の UI 実装は残る。挙動一致は構造的には保証されず、product-behavior spec とテストの運用負荷が残る。
- scoped KMP は「必要な残存重複が十分にあるか」に依存する。ADR 0002 が成功するほど KMP の対象は小さくなる。これは失敗ではなく、server-first の意図された効果である。
- pair-sync client state machine は最大の残存重複であり、web/iOS/Android の 3 実装が残り続ける可能性がある。#529 での判断を先送りしすぎないこと。
- iOS WebRTC data channel は zero-dependency 方針と衝突し得る。依存を受け入れるか、capability を諦めるか、Flutter fallback を再評価するかの decision point が残る。
- 現行 Android baseline の positive-overrun は高く、native 維持を選んだ以上、shipping app の性能改善は別途必要である。UI framework を変えないことが性能問題を解決しない。

### Not Doing

- Flutter/CMP への UI 全面移行
- web のフレームワーク置換、PWA-shell 化、ビルドステップ導入
- `android/core` の一括 KMP 化
- ADR 0002 のサーバ移行対象となる ReaderWork 系規則の KMP 化
- T01/#518 で No-Go となった `spreadTables` の Work manifest への同梱、および solo/pair 見開きモデルの強制統合
- CMP iOS memory pressure の追加検証 (本決定では投資しない。upstream 解消後の再評価時には必須)

## #723 完了条件への回答

1. **「3 クライアントの共通化対象と個別実装対象が整理されている」** — PR #724 §5 を基に、本 ADR で次の境界に確定する。ドメイン規則は server、ワイヤ byte 一致は protocol、mobile client-resident の純粋規則は scoped KMP、認証情報・Keychain/Keystore・OS API・UI/lifecycle は native 残留、見た目は platform-local、ユーザーに見える操作挙動は product-behavior spec。
2. **「共通仕様・テストケースの管理方針が決まっている」** — OpenAPI は wire shape の正本、ADR 0002 で server 側に寄った規則は Rust 単体テストに収束、protocol 規則は 1 つの golden を全ポートが読む、product-behavior は共通の normative scenario と semantic outcome を定め、各クライアントの本番経路テストがそれを実行する。byte-match golden や新しい契約インフラは増やさないが、独立したクライアントテストの寄せ集めを conformance とみなさない。
3. **「Reader を題材にした PoC の結果から、KMP 採用可否と次の段階が判断できる」** — KMP は技術的に採用可能である。ただし ReaderWork のドメイン解決部分は server に移すため production KMP 化せず、KMP は server subtraction 後の client-resident 規則に限定して採用する。次の段階は T04-T11 の server-first migration、product-behavior spec、iOS WebRTC spike、#529 での pair-sync 状態機械判断である。

## Re-evaluation triggers

次のいずれかが起きた場合、本 ADR の UI 方針を再評価する。再評価時は CMP ではなく Flutter を第一候補とし、offline/pairing/image cache を含む full-feature vertical slice と memory/長時間読書計測を必須とする。

1. iOS WebRTC / UI_SYNC の native 実装が、scoped spike で実用コストを大きく超えると判明した
2. server-first + scoped KMP 完了後も、product-behavior drift がユーザー影響のある頻度で残る
3. 現行 Android の frame overrun が native optimization で改善できない
4. プロダクトオーナーが「見た目のプラットフォーム適合」より「native UI の完全一致」を優先すると明示的に決めた
5. web を置換してもよいという前提条件が変わった

## References

- PR #724 — `docs/client-unification/parity-matrix.md`
- PR #725 — `docs/client-unification/pre-screening.md`
- PR #726 — `docs/client-unification/poc-kmp-logic.md`
- PR #727 — `docs/client-unification/poc-flutter.md` / `docs/client-unification/poc-cmp.md`
- ADR 0002 — server-resolved work model
- ADR 0003 — cross-runtime contract scope
- `docs/architecture/semantics-inventory.md`
- #518-#529 — work-model task series
