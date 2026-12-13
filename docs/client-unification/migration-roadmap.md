# クライアント統一 移行ロードマップ

- **ステータス:** 提案中
- **作成:** 2026-12-13 · **Baseline:** `d4eb2030` (origin/main)
- **前提決定:** ADR 0005 (`docs/adr/0005-client-unification-strategy.md`) — server-first + scoped KMP + targeted native capability。UI フレームワーク全面移行は行わない
- **親 issue:** #723 · **関連 work-model tasks:** #518-#529

本書は ADR 0005 の採択方向を、依存関係・ゲート・リスク・ロールバックを持つ移行計画に落とす。実装 issue ではない。各 Phase は独立にマージ・切り戻しできる単位に分け、big-bang migration を避ける。

## 0. 目標アーキテクチャ

| 領域 | 置き場 | クライアントの役割 |
|---|---|---|
| ドメイン規則 (作品/章/ページ順/見開き/表紙/visibility/offline 集約) | **viewer-rs** (ADR 0002) | 解決済みモデルを描画する。再解釈しない |
| wire shape / API model | **OpenAPI + codegen** | generated type / contract に従う |
| byte 一致が必要な reader-sync protocol | **protocol golden 1 本** | rust/js/swift/kotlin の全ポートが同じ cases を読む |
| mobile client-resident の純粋規則 | **scoped KMP** (対象を限定) | iOS/Android で共有。OS API 依存は native 側に残す |
| 認証情報・Keychain/Keystore・camera・external display・background download | **native** | OS 流儀で実装。状態遷移だけ共通化を検討 |
| UI の見た目・OS 固有操作 | **native / web 個別** | プラットフォーム適合を優先 |
| ユーザーに見える操作挙動 | **product-behavior spec** | 個別実装だが同じ仕様表に準拠 |

Flutter/CMP による UI 全面統一は目標状態に含めない。Flutter は ADR 0005 §Re-evaluation triggers の fallback である。

## 1. 全体シーケンス

```text
R0 evidence correction + product-behavior spec ─┐
                                                ├→ R5 behavior convergence
R1 server domain (T02/T04/T05) ─→ R2 Work 消費 (T06-T08)
                              └→ R3 resolved tree/visibility (T09-T11)
R4 protocol golden 統合 (独立)
R6 capability parity (独立、ただし spike 結果で Flutter 再評価 gate)
R2+R3 後の残存棚卸し ─→ R7 scoped KMP 本番化 ─→ R8 再評価
```

R4/R6 は server migration と独立に進められる。R5 は R0 の仕様決定後であれば server migration と並行できる。R7 だけは R2/R3 で client-side 重複を削除した後でなければ対象を正しく選べない。

## Phase R0: evidence correction と product-behavior spec

**目的**: 実装に入る前に「何を一致させるか」を固定する。parity matrix はコード検証済みだが、ADR 作成時に iOS QR スキャン未実装という記述が誤りだったことが分かった。以降の parity 文書は「docs の写し」ではなく、その時点の pinned ref で再検証する。

### 作業

1. `docs/client-unification/reader-behavior-spec.md` (仮) を作成し、少なくとも以下を product owner が決める:
   - ページ送り視覚: スライド式 / スタック式 / 片側のみ意図的差異として残す
   - 章跨ぎ: clamp / cross / 操作種別ごとの扱い
   - double-tap zoom: 全環境で採用 / Android のみ意図的差異 / 不採用
   - タップゾーン、プログラム送りアニメ、flick 判定、overview/chrome 操作の一致範囲
2. matrix v2 の未検証項目 (PR #724 §7) を pinned ref で再検証する:
   - web のモメンタム送出/複数ページ送り
   - prefetch/keep の方向意味と 3 環境確定値
   - web メタデータ検索 view 退役の正方向
   - Android コミット閾値・ラバーバンド係数
3. capability matrix を修正する。iOS QR スキャンは実装済みなので capability gap から外し、VisionKit 非対応端末の fallback 品質だけ残す
4. baseline metric を記録する (下表「成功指標と baseline」)。少なくとも vector 言語数、pair state machine LOC、未決 behavior 差異数、capability gap 数を残す
5. spec 決定後に `docs/architecture/semantics-inventory.md` の分類を更新し、`product-behavior` に昇格した規則と platform-local のまま残す規則を区別する

### Exit criteria

- product-behavior spec が owner 承認済みで、各項目が「一致させる / platform-local / 意図的差異」のいずれかに分類されている
- 各項目に input/action/observable result と、web/iOS/Android どの test が守るかを示す acceptance matrix がある
- 以降の実装 PR が参照できるテスト観点表がある

### Rollback

- docs のみ。spec 未採用なら後続の R5 を止める。server migration には影響しない

## Phase R1: server domain 基盤 (work-model T02/T04/T05)

**目的**: drift 型ギャップの最大の根治経路である server-resolved work model を完成させる。#518/#519 は完了済み。残りは #520 (spec), #521 (domain::work + GET /api/v1/work), #522 (domain::library + resolved tree/visibility) を中心に進める。

### 作業と依存

| task | 内容 | 依存 | 主な exit gate |
|---|---|---|---|
| #520 T02 | OpenAPI に `GET /api/v1/work` を追加 | #519 済 | api-breaking/codegen-drift/schemathesis 緑 |
| #521 T04 | `domain::work` 新設、REST/WS が同一 manifest core を使う | #520 | WS MANIFEST と REST digest/chapters 一致、reader-sync golden 無変更 |
| #522 T05 | `domain::library` 新設、tree 解決済みフィールド + visibility | #519 | fail-closed、既存 tree 既定互換、Rust tests 緑 |

### 注意

- server 変更は加算的に行い、旧 iOS/旧 PWA shell を壊さない
- Work 取得で 1 RTT 増える trade-off は R2 の performance gate で判断する。ここで憶測最適化しない

### Rollback

- route 除去または PR revert。reader_sync 側はロジック移動のみで振る舞い不変であることを golden で証明する

## Phase R2: Work manifest 消費 (T06-T08)

**目的**: web/iOS/Android の作品組み立て重複を削除する。保留されていた client tasks を解除する。

### 順序

1. **#523 T06 (web)** を最初に行う。web は viewer-rs と同時配信されるため server/client rev skew がなく、shallow tree・offline IDB・performance の影響を最も直接に測れる
2. **#524 T07 (iOS)** と **#525 T08 (Android)** は #521 後に並行可。両者とも旧ロジック fallback を持たない

### 共通 gate

- 章構成・見開き・章境界が既存 UI と一致
- offline 済み作品は保存した Work JSON から開ける
- vectors の `languages` から削除した言語を外し、`test_vectors_declaration.py` 緑
- 「タップ → 1 ページ目表示」が非悪化 (各 issue の perf gate)
- server が古い場合に黙って旧経路へ戻らない (web は同 rev、native は明示エラー)

### Rollback

- 各 PR を revert。server endpoint は加算的なので残してよい。旧ロジックは git history から復元する

## Phase R3: 解決済みツリー / visibility 消費 (T09-T11)

**目的**: path 合成・lookup・cover 解決・visibility 読み取り述語を client から削除する。

### 順序

#522 の後、**#526 (web) / #527 (iOS) / #528 (Android)** を並行して進められる。visibility は library-wide shared state なので、3 クライアントの切替順序によってユーザー可視状態が変わらないよう、`visibility=apply` 未対応 client との混在期間を明示する。

### 共通 gate

- fail-closed がサーバで成立する。visibility state を読めない時に未フィルタ tree を返さない
- hidden roots が guest 画面に出ない既存 invariant を regression test で維持
- path を opaque として扱い、client 側で合成・分解・再エンコードしない
- `path-lookup` / `encode-path` の client 言語を vectors から外す

### Rollback

- client PR を revert。server の optional fields / opt-in visibility は残しても旧 client を壊さない

## Phase R4: protocol golden の統合

**目的**: ADR 0003 の決定を完了し、canonical-json / manifest-digest / frame-validate の 3 規則について、rust/js/swift/kotlin が同じ golden を読む状態にする。これは server migration と独立で、すぐ着手できる。

### 現状 (baseline `d4eb2030`)

| port | 状態 |
|---|---|
| rust | `api/reader-sync-cases.json` を読む |
| python / ws mock | 同じファイルを読む (検証用) |
| swift | `tests/fixtures/reader_sync_cases.json` の別形式を読む |
| kotlin | digest を test 定数に直書き |
| js | canonical/digest を直接叩く golden テストがない |

### 作業

1. `api/reader-sync-cases.json` に必要な関数別ケースを統合する
2. swift/kotlin/js に同ファイルを読む harness を作る。実装の本番入口を呼び、テスト内再実装は増やさない
3. 宣言検査を `test_vectors_declaration.py` と同じ方式で追加する
4. iOS 側の AsyncAPI/frame 照合不足は Android の `PairSpecTest` 相当として扱い、過剰な新 infra は作らない

### Exit / rollback

- exit: 4 port が同じ commit の同じ golden を読み、宣言検査が緑
- rollback: harness PR を revert。golden ファイルの加算自体は残してよい

## Phase R5: product-behavior convergence

**目的**: R0 で決めた仕様に従い、意図しない操作挙動差を消す。ここは server 化ではなく、各クライアント実装の調整である。

### 作業例 (実際の対象は R0 の owner 決定に従う)

- ページ送り視覚モデルの統一または明確な platform 差異化
- 章跨ぎ policy の統一 (`ChapterPolicy` のような入力として表現し、暗黙の分岐にしない)
- double-tap zoom の採否統一
- タップゾーン・プログラム送りアニメ・flick 判定の数値確定
- web metadata search の退役/復活の方向確定
- 既定画像パス (`/image/` vs `/view/`) の意味統一

### 並行して扱う性能課題

Track U は現行 Android baseline の positive-overrun が高いことを示した (tap 88.75% / swipe 91.14%)。native 維持を選んだ以上、これを「framework を変えない代償」として放置しない。behavior convergence と独立に、shipping implementation 内の画像 decode/cache/pager 処理を macrobenchmark で分解し、native optimization を行う。PoC との単純比較で結論を出さず、同機能での regression analysis を優先する。

### Exit / rollback

- exit: product-behavior spec の各項目が 3 クライアントの test/検証手順で確認できる
- rollback: 見た目・入力挙動の変更は feature flag または PR revert。spec 自体は残る

## Phase R6: capability parity

**目的**: framework 移行ではなく、必要な capability を個別に native で埋める。

### 6.1 iOS webrtc-dc / UI_SYNC (最大ギャップ)

1. **timeboxed spike**: data channel のみを対象に、iOS で WebRTC peer connection を張り、既存 server-ws signaling と接続できるかを検証する。media track は対象外
2. 検証項目:
   - web または Android peer との data channel roundtrip
   - signaling upgrade/downgrade と fallback
   - app lifecycle (background/foreground) 時の close/resume 挙動
   - dependency/binary size/build コスト
3. spike 成功時: `PairStore.swift` に webrtc-dc upgrade と UI_SYNC を実装し、protocol golden と pairing UI テストを拡張する
4. spike 失敗時: コスト原因を 定量化し、ADR 0005 の Flutter re-evaluation trigger に入力する

### 6.2 その他 capability の仕分け

| 機能 | 現状判断 | 次の行動 |
|---|---|---|
| iOS QR スキャン | **実装済み** (ADR evidence correction) | 実機/CI での regression 確認のみ。VisionKit 非対応端末は manual entry fallback を維持 |
| iOS background download | 未実装 | `URLSession.background` 等の native 実装コストとユーザー価値を評価。実装しないなら意図的差異として明文化 |
| web external display | ブラウザ制約で実質不可 | platform 差異として確定。native 側の独立進化を許容 |
| Android background download / 音量キー | 実装済みの platform 拡張 | 強制一致しない。必要なら他平台へ個別採用判断 |

### Exit / rollback

- exit: capability matrix が実装済み/意図的差異/未実装を正しく区別し、少なくとも iOS webrtc-dc は spike 結論が出ている
- rollback: WebRTC spike/実装は additive。切り戻しは signaling upgrade を無効化し server-ws に戻すこと

## Phase R7: scoped KMP evaluation / productionization

**目的**: server subtraction 後に残った iOS/Android 間の client-resident 重複だけを共有する。Track L は機構検証済みなので、ここでは対象選択と運用を誤らないことが主題である。

### 7.1 対象選択ゲート (必須)

R2/R3 完了後に、残存重複を LOC・変更頻度・drift 履歴で棚卸しする。対象がなければ KMP を導入しないことが正しい結果である。KMP 化の対象は次を全て満たすものに限る:

- server に移す規則ではない (ADR 0002 の対象外)
- OS API / lifecycle / Keychain/Keystore / camera / display に直接依存しない、または expect/actual 境界が小さい
- 入力と出力が安定し、pure function または小さい state machine としてテストできる
- native 2 実装の差異がユーザー影響または保守コストとして実在する
- Kotlin/Native toolchain (~1.7GB の konan cache)、framework size (+7.1MB/arch 実測)、CI 増分に見合う

### 7.2 候補順位

1. **pair-sync client state machine** — 最大の残存重複候補。ただし #529 で vectors 維持 / Rust reducer / KMP を比較して決める。本 roadmap は KMP ありきで #529 を潰さない。pair-sync を候補にする場合は、pure logic の Track L では検証していない coroutine/Flow ↔ Swift async boundary を小さい spike で先に確かめる
2. **reader interaction policy** — tap zone、chapter policy、turn target 計算など。UI/OS 非依存部分だけ。見開き・章構成など server 化対象は含めない
3. **offline planning rules** — 保存対象の決定、容量 preflight、集約状態の意味論。ファイル I/O や WorkManager/URLSession は native に残す
4. **auth utilities** — PKCE/JWT claims は小さいが security-critical。最初の対象にはせず、crypto expect/actual の検証が揃ってから判断する

### 7.3 導入手順

1. 小さい対象で production pilot を作り、Android 側で先に消費する
2. JVM だけでなく Kotlin/Native compile を最初から CI に入れる。Track L で見つかった `Math.round`/`Charsets` 型の portability 問題は JVM では検出できない
3. iOS 統合は framework/XCFramework の配線、konan cache、CI 時間を計測してから行う
4. Swift 境界は typed API を基本とし、構造データや default arguments/boxing が痛い所は JSON facade を使う (Track L の知見)
5. parity tests が両 platform で緑になり、少なくとも 1 回の実機/dev 検証を通るまで native 旧実装を削除しない

### Exit / rollback

- exit: 共有対象が iOS/Android で 1 実装になり、web を除く mobile 間 drift が減ったことが tests/vectors で示せる
- rollback: framework 参照を外し、保持していた native 実装へ戻す。KMP module を残置しても runtime 影響はない

## Phase R8: 再評価と Flutter fallback

R1-R7 の完了後、または ADR 0005 の trigger 発生時に、成功指標を再計測する。Flutter fallback を再評価する場合は、Track U の最小リーダーではなく次を含む full-feature vertical slice を作る:

- image cache/offline download
- pairing (webrtc-dc または plugin boundary)
- external display / auth / background lifecycle
- 長時間読書 memory pressure
- cold/warm startup と binary size の distribution 形式を揃えた比較

再評価で Flutter を選ばない限り、CMP を再度候補にしない。CMP の再評価は Skiko の画像メモリ/prefetch 問題が upstream で解消した場合に限る。

## 依存関係まとめ

| Phase | 直接依存 | 並行可能 | 備考 |
|---|---|---|---|
| R0 behavior spec | なし | R1-R6 | owner 決定が必要 |
| R1 server domain | #518/#519 済 | R0/R4/R6 | T04/T05 は既決のまま進める |
| R2 Work 消費 | #521 | T06 後に T07/T08 並行 | performance gate あり |
| R3 resolved tree | #522 | T09-T11 並行 | visibility 混在期間の扱いを明記 |
| R4 protocol golden | なし | 全 Phase | ADR 0003 follow-up。早いほどよい |
| R5 behavior convergence | R0 | R1-R6 | server migration と独立 |
| R6 capability parity | ADR 採択 | R1-R5 | iOS WebRTC spike が Flutter trigger |
| R7 scoped KMP | R2/R3 の残存棚卸し | #529 は独立判断 | server 対象を KMP 化しない |
| R8 reevaluation | R1-R7 または trigger | — | full-feature vertical slice 必須 |

## 成功指標と baseline

#723 の成功指標に沿って測る。共通コード率自体は目標にしない。

| 指標 | baseline (`d4eb2030`) | 目標 / 測り方 |
|---|---|---|
| `api/vectors/*.json` のうち `languages` が `["rust"]` 以外のもの | **5/6** (`work-chapters`, `solo-spreads`, `chapter-padding`, `path-lookup`, `encode-path`)。`positions-cases` は rust のみ | T06-T11 完了後 0-1。vector を消す時は client 実装削除と同じ PR で `languages` を更新 |
| protocol golden の port 網羅 | rust は統合済み、swift は別形式、kotlin は定数、js はなし | 1 つの `api/reader-sync-cases.json` を rust/js/swift/kotlin が読む |
| pair-sync client 関連 LOC | 粗い合計 **10,384 行** (web pair UI/controller/sync 6,445 / iOS Sync 1,796 / Android core sync 2,143。UI 層を含むため T12 で再計測) | #529 で正確に再計測し、vectors / Rust reducer / KMP のコスト比較に使う |
| product-behavior の未決差異 | ページ送り視覚・章跨ぎ・double-tap zoom など | R0 で全項目が「一致 / platform-local / 意図的差異」に分類される |
| capability gap | iOS webrtc-dc/UI_SYNC 未実装、iOS background DL 未実装。iOS QR scan は実装済み | webrtc-dc は spike→実装または明示的な Flutter 再評価。他は実装/意図的差異のどちらかに確定 |
| 仕様変更あたり修正箇所数 | ドメイン規則は最大 4 runtime | server 解決後は Rust 1 runtime + 必要な描画調整。client-resident は scoped KMP で最大 2 runtime (KMP + web) を目指す |
| Android frame overrun | baseline tap 88.75% / swipe 91.14% (PoC harness, shipping app) | native optimization の効果を同 harness で継続計測。目標値は behavior/性能 issue で設定し、ここでは捏造しない |

## リスク登録

| リスク | 影響 | 緩和 |
|---|---|---|
| Work 取得の 1 RTT が作品オープンを遅くする | web の主要操作が悪化 | T06 の perf gate、1 ページ目並列取得、viewport prefetch、ETag/304 |
| server-first が進みすぎて KMP 対象がほぼ消える | scoped KMP が空転 | これは成功シナリオ。#529 の残存計測で正直に判断し、KMP を無理に使わない |
| product-behavior spec が owner 決定待ちで止まる | R5 が遅延 | R0 を最初に行い、未決項目は server/capability 作業と並行させる |
| iOS WebRTC が zero-dependency 方針と衝突 | capability gap が残る | data channel-only spike で依存・サイズ・運用コストを定量。必要なら方針例外か Flutter trigger を owner が決める |
| 現行 Android の高 overrun が native 維持で残る | 低性能端末の体験が悪い | shipping app 内の profiling/optimization を別 track で行い、framework 判断と混ぜない |
| protocol golden harness がテスト内再実装を増やす | 見かけだけの conformance | ADR 0003 の「本番の入口を呼ぶ」規律を適用。新規の切り出し/逆算を認めない |
| parity 文書の陳腐化 (iOS QR scan の例) | 誤った投資判断 | matrix/roadmap 更新 PR では pinned ref と code evidence を必須にし、能力有無は呼び出し経路まで確認する |

## ロールバック原則

- 本 roadmap と ADR は docs-only で、自体に runtime rollback はない
- server endpoint/spec は加算的にし、旧 client を壊さない。client migration は PR 単位で revert 可能にする
- client 側旧実装は、新経路が parity tests と実機/dev 検証を通るまで削除しない
- KMP 共有化も native 実装を即削除せず、少なくとも 1 検証サイクルは両方を残す
- capability 実装は additive にし、失敗時は server-ws/manual entry/foreground DL など既存経路へ戻す
- Flutter fallback の再評価を行っても、full-feature vertical slice と memory 検証が完了するまでは本番移行を開始しない

## 最初の 30-60 日の推奨順序 (優先度順、期限ではない)

1. evidence PR #724-#727 をマージし、#723 に ADR/roadmap の結論をコメントする
2. R4 protocol golden 統合を開始する (独立で小さく、効果が確実)
3. #520 → #521 を進め、#523 の準備をする
4. R0 behavior spec の owner 決定を取る (並行)
5. iOS WebRTC data channel spike を行い、capability 投資 vs Flutter fallback の不確実性を潰す
6. #523 → #524/#525、#522 → #526-#528 を進める
7. 残存重複を再計測し、#529 と scoped KMP の production 対象を決める
