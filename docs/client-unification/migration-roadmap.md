# クライアント統一 移行ロードマップ

- **ステータス:** 提案中
- **作成:** 2026-12-13 · **コード baseline:** `d4eb20300cfc84644af5b899be67873b5bda90d9` (origin/main)
- **前提決定:** ADR 0005 (`docs/adr/0005-client-unification-strategy.md`) — server-first + targeted native capability。KMP/UI フレームワークは条件付き保留
- **親 issue:** #723 · **関連 work-model tasks:** #518-#529

本書は ADR 0005 の採択方向を、依存関係・ゲート・リスク・ロールバックを持つ移行計画に落とす。実装 issue ではない。各 Phase は独立にマージ・切り戻しできる単位に分け、big-bang migration を避ける。

## 0. 目標アーキテクチャ

規則の **置き場** と、観測結果を一致させる **conformance obligation** は別の軸として扱う。

| 領域 | 置き場 | conformance / クライアントの役割 |
|---|---|---|
| canonical content (作品/章/ページ参照/表紙) | **viewer-rs** (ADR 0002) | server が解決。client は再解釈しない |
| resolved tree / visibility-aware browse model | **viewer-rs** | semantics は R0 の owner decision に従う。client は結果を描画する |
| wire shape / API model | **OpenAPI + codegen** | generated type / contract に従う |
| byte 一致が必要な reader-sync protocol | **protocol golden 1 本** | rust/js/swift/kotlin の全ポートが同じ cases を本番入口で実行する |
| solo spread grouping / chapter padding | **client-resident** | T01/#518 No-Go のため server に移さない。既存 vectors で cross-client conformance を維持する。viewport/page mode は native input |
| tap/turn policy など mobile client-resident の純粋規則 | **native。KMP は条件付き follow-up** | 現時点で KMP production 化しない。残存計測と #529 で判断する |
| cache inventory / download lifecycle / Keychain/Keystore / camera / external display | **native / platform-local** | OS 流儀で実装。共有しない |
| UI の見た目・OS 固有操作・flick/animation 閾値 | **native / web 個別** | platform-local。強制一致しない |
| data-visible semantic outcome | **client 個別実装 + semantic behavior cases** | owner が一致を選んだ項目だけ共通 scenario ID + normative outcome で検証する |

Flutter/CMP による UI 全面統一は目標状態に含めない。Flutter は ADR 0005 §Re-evaluation triggers の fallback である。

## 1. 全体シーケンス

```text
R0 contract decisions + spec corrections ─→ R1 server Work/tree contract ─→ R2 Work 消費
        │                                  └→ R3 resolved tree/visibility
        └→ R5 semantic behavior convergence

R4 protocol golden 統合 (独立)
R6 capability parity (iOS UI_SYNC over server-ws を先に実装)
R2/R3 後の残存棚卸し ─→ R7 optional sharing decision (#529/KMP/Rust/vectors) ─→ R8 再評価
```

重要な順序制約:

- hidden roots は **UI filtering** と owner decision 済みだが、deployed split contract migration として扱う。#521/#522/R2/R3 前に、tree default/search/image/view/pair/offline/guest/member/admin の route × actor matrix と mixed-version behavior を必須にする
- Work schema は first-paint / size / offline identity / capability floor を決めてから freeze する
- solo-spreads / chapter-padding vectors は server 化しないため削除しない
- vector から client language を外すのは、legacy reconstruction を含む実装を削除する同じ PR でのみ行う

## Phase R0: contract decisions と spec corrections

**目的**: 実装前に、後で不可逆になる wire/schema/cache/security semantics を固定する。

### 作業

1. **hidden roots owner decision** は UI filtering と決定済み。route-by-route matrix 草案は `docs/client-unification/hidden-roots-visibility-matrix.md` とし、残 open decision を詰める。少なくとも次を埋める:
   - tree / search / Work / image / thumb / view / pair manifest / offline / cache / guest
   - `visibility=apply` / `annotate` / `include_hidden` の意味
   - hidden roots は UI filtering と決定済み。authorization ではないことを route ごとに明文化する
   - fail-closed は filtering correctness/availability のどの observable behavior (status/body/cache invalidation) を意味するか
   - hide 後の既存 cache/offline copy の purge/declassification 方針
   - openapi.v1.yaml の security contract 表現を削除し、reader-sync-protocol.md/ADR 0004 と UI filtering  semantics を揃える
2. **ADR 0002 の修正**を spec に反映する:
   - reader-sync content digest、HTTP representation validator、offline snapshot identity の 3 者を分ける
   - `ETag = digest` をやめ、完全な REST representation に対応する validator を使う
   - offline snapshot は `schemaVersion` + representation validator + `fetchedAt` を持つ versioned envelope にする
3. **ADR 0003 の修正**を spec に反映する:
   - 規則の置き場と一致義務を分ける
   - `product-behavior` は置き場ではなく obligation attribute とする
   - platform-local のまま残すもの、semantic scenario で縛るもの、vector で縛るものを明示する
4. **capability/compatibility policy** を決める:
   - user-configured server を前提に、additive な capability declaration を設ける
   - version 文字列から capability を推測しない
   - minimum-server error、support window、legacy migration removal deadline を owner が決める
5. **semantic behavior spec** を作る。対象は data-visible outcome に限定する。scope 草案は `docs/client-unification/semantic-behavior-scope.md` とする:
   - ページが進む/戻る、章を跨ぐ/跨がない、位置が保存/復元される、work が開ける等
   - アニメーション、flick 閾値、タップ領域寸法、見た目は原則 platform-local
   - owner が一致を選んだ項目は `api/product-behavior-cases.json` (仮) のような 1 ファイルに scenario ID/input/action/normative semantic outcome/client production entry point/runner/CI command を持たせる。抽象 action のみを harness が解釈する形にせず、実際の gesture/navigation path を通す
6. parity matrix を修正し、iOS QR scan を実装済みに直す。matrix v2 の未検証項目を pinned ref で再検証する
7. baseline metric を記録する。vector 言語数、pair state machine LOC、未決 behavior 差異数、capability gap 数、offline store 形式を残す

### Exit criteria

- hidden roots UI filtering matrix が owner 承認済みで、route ごとの意味が矛盾していない
- ADR 0002/0003 への修正案が spec レベルで確定している
- capability declaration と support window が定義されている
- semantic behavior cases がある場合、各項目に scenario ID/input/action/normative outcome と、web/iOS/Android どの test が実行するかの acceptance matrix がある

### Rollback

- docs/spec のみ。未採用なら後続を止める。実装済み server/client には影響しない

## Phase R1: server contract / domain 基盤 (T02/T04/T05)

**目的**: canonical content の server-resolved model を、cache/security/compatibility を含めて成立させる。#518/#519 は完了済み。T01/#518 は **No-Go (solo/pair は別モデル)** で確定したため、Work schema に `spreadTables` を含めない。

### 作業と依存

| task | 内容 | 依存 | 主な exit gate |
|---|---|---|---|
| #520 T02 | OpenAPI に `GET /api/v1/work` を追加 | #519 済 + R0 contract decisions | api-breaking/codegen-drift/schemathesis 緑。以下の Work contract gate を全て満たす |
| #521 T04 | `domain::work` 新設、REST/WS が同一 content core を使う | #520 | WS MANIFEST と REST が同じ canonical core (chapters/pageRefs) を使い、pair manifest digest は pair projection 内で不変、REST validator は REST representation 内で一貫。digest 一致は要求しない。reader-sync golden 無変更 |
| #522 T05 | `domain::library` 新設、tree 解決済みフィールド + visibility | #519 + hidden roots decision | R0 matrix と同じ semantics。fail-closed の observable meaning が tests で固定される |

### Work contract gate (#520/#521)

- `spreadTables` を含めない。solo spread grouping は client-resident のまま
- reader-sync content digest、HTTP representation validator、offline snapshot identity を分ける
- HTTP validator は完全な REST representation から計算し、generation / visibility revision / schema version を含む。reader-sync digest は protocol identity として残す
- 各 page は server 解決済みの canonical `url` / `thumbUrl` を持つ。URL は path-absolute same-origin のみとし、absolute URL、protocol-relative URL、userinfo、dot-segment traversal を reject する。space、非 ASCII、`#`、`?`、`%` を含む encoding examples を OpenAPI/vectors に入れる
- client は path から media URL を再構成しない。offline cache key は raw URL 文字列ではなく stable identity (`work folder` + page identity / snapshot identity) にする
- Work response size、最大作品 fixture、first-paint budget を定義する。full Work で first paint が budget を超えるなら pagination / first-chapter bootstrap / 既存 images endpoint との併用を schema freeze 前に選ぶ
- capability declaration を additive に公開し、client は不足時に fail-closed する。version 文字列から推測しない
- tree response では visibility mode と revision を echo し、client は old server が `visibility=apply` を黙って無視したことを検出できるようにする

### 注意

- server 変更は加算的に行い、旧 iOS/旧 PWA shell を壊さない
- native は user-configured server URL を持つため、「server を先に deploy する」だけでは new client + old server を防げない。R0 の support window と minimum-server error に従う
- Work 取得で 1 RTT 増える trade-off は R2 の performance gate で判断する。ここで憶測最適化しない

### Rollback

- route 除去または PR revert。reader_sync 側はロジック移動のみで振る舞い不変であることを golden で証明する
- source PR を revert しても installed native app は戻らない。server rollback window 中は `/api/v1/work` を互換維持するか、minimum-server policy に従って明示的に fail するかを release runbook で決める

## Phase R2: Work manifest 消費 (T06-T08)

**目的**: web/iOS/Android の作品組み立て重複を削除する。保留されていた client tasks を解除する。

### 順序

1. **#523 T06 (web)** を最初に行う。ただし理由は「skew がない」ではなく、同じ server revision から配信されるため検証と rollback を最速で行えるからである。web は Service Worker/cache があるため skew が実在し、専用 gate が必要である
2. **#524 T07 (iOS)** と **#525 T08 (Android)** は #521 後に並行可。server API への silent fallback は持たない。offline store migration のための legacy reconstruction は期限付き互換機構として明示的に残す

### 共通 gate

- 章構成・章境界・ページ順が既存 UI と一致。見開き grouping は client-resident の solo model で一致
- **reading-position invariant:** migration 前後で `index -> media identity` が変わらない。代表的な pre-migration reading position が同じページに解決されることを vector/fixture で検証する
- offline 済み作品は versioned envelope の Work snapshot から開ける。envelope は `schemaVersion` + representation validator + `fetchedAt` を持ち、unsupported/ stale の判定が一箇所で定義される
- 既存 leaf-based offline store は versioned migration/backfill を持ち、offline-only upgrade fixture で検証する。legacy reconstruction の removal deadline/release を決め、期限なしの二重経路にしない
- web offline store は account/server scope を持つ。unscoped legacy record は migration 時に owner を確認できなければ quarantine/purge し、guest や別 account から列挙・開放できないことを test する
- guest grant 経由の Work/画像は IndexedDB/Cache Storage/native offline store に永続化しない。guest revocation 後に再利用できないことをテストする
- canonical URL を fetch/cache/auth に使う前に same-origin rule を client 側でも検証する。iOS の `imageData(url:)` のように Bearer を unconditional に付ける経路は修正し、cross-origin redirect では auth を落とす
- web SW について、cache-name/version bump、旧 shell + 新 server、新 shell + cached old Work/tree、hide/unhide 後の cache invalidation を fixture/test で検証する。per-work cache bucket を canonical URL から乱暴に推測しない
- 「タップ → 1 ページ目表示」が非悪化。T06 前に metric、cold/warm、比較条件、許容閾値/統計ルールを定義し、deterministic CI budget と実機 timing を区別する。full Work 待ちで first paint が serial化しないことを確認する
- server が古い場合に黙って旧経路へ戻らない (web は同 rev、native は capability/error UX と support window に従う。ただし fail-closed で即時 brick せず、owner が定めた移行 window 中は legacy reconstruction + 明示 warning で degrade し、window 後に fail-closed へ移行する)
- server 化された vector の client language は legacy reconstruction を含む実装削除と同じ PR で外す。solo-spreads / chapter-padding は #518 No-Go のため残す

### Rollback

- 各 client PR を revert。server endpoint は加算的なので残してよいが、installed native app は source revert では戻らない。release runbook は rollback window の endpoint 維持または明示 fail を定義する

## Phase R3: 解決済みツリー / visibility 消費 (T09-T11)

**目的**: path 合成・lookup・cover 解決・visibility 読み取り述語を client から削除する。開始条件は R0 の hidden roots matrix が承認されていることである。

### 順序

#522 の後、**#526 (web) / #527 (iOS) / #528 (Android)** を並行して進められる。visibility は library-wide shared state なので、3 クライアントの切替順序によってユーザー可視状態が変わらないよう、`visibility=apply` 未対応 client との混在期間を明示する。

### 共通 gate

- tree/Work/image/thumb/view/search/pair/offline/cache/guest で hidden roots の意味が R0 matrix と一致する
- fail-closed の observable meaning が matrix どおりに成立する。UI filtering を選んだ場合に authorization のように見せず、authorization を選んだ場合は cache/offline/deep-link まで一貫させる
- 通常 browse は `visibility=apply`、show-all/unhide UI は `annotate` または同等の opt-in を使う経路を定義し、hide → show all → unhide を guest/offline を含めてテストする
- hidden roots が guest 画面に出ない既存 invariant を regression test で維持する。ただし stock UI を隠すだけを authorization の証明とみなさない
- path を opaque として扱い、client 側で合成・分解・再エンコードしない。media request は Work/tree が返す canonical URL を使う
- `path-lookup` / `encode-path` の client 言語は実装削除と同じ PR で外す。encoding rule は server canonical URL の contract/vectors として残す
- unfiltered default を恒久に残す場合は理由と sunset criterion を書く。残さない場合は移行期間と切替方法を書く

### Rollback

- client PR を revert。server の optional fields / opt-in visibility は残しても旧 client を壊さない

## Phase R4: protocol golden の統合

**目的**: ADR 0003 の決定を完了し、canonical-json / manifest-digest / frame-validate の 3 規則について、rust/js/swift/kotlin が同じ golden を読む状態にする。server migration と独立で、すぐ着手できる。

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
3. 各 port が実行した case ID を出力し、golden の case set と diff が空であることを assert する。skip/件数抜けを検出する
4. 各 port に deliberate-break canary を 1 つ入れ、harness が実際に失敗できることを確認する
5. 上記ができるまでは現行 `test_vectors_declaration.py` 方式を弱体化しない。文字列参照チェックは補助として残し、実行検証が揃ってから削除する
6. iOS 側の AsyncAPI/frame 照合不足は Android の `PairSpecTest` 相当として扱い、過剰な新 infra は作らない

### Exit / rollback

- exit: 4 port が同じ commit の同じ golden を読み、全ケースを本番入口で実行し、件数/skip assert と canary が成立する
- rollback: harness PR を revert。golden ファイルの加算自体は残してよい

## Phase R5: semantic behavior convergence

**目的**: owner が一致を選んだ data-visible semantic outcome だけを、意図しない drift から守る。見た目・入力閾値は対象にしない。

### 作業例

- ページ turn が semantic 上どの index/chapter に到達するか
- 章跨ぎ policy の outcome (cross/clamp) と、その policy が input として明示されているか
- reading position の保存/復元 outcome
- work open/close、download 状態などのユーザー可視状態遷移
- web metadata search の退役/復活の方向確定
- 既定画像パス (`/image/` vs `/view/`) の意味統一

### 非対象

- アニメーション時間、曲線、視覚的な重なり、flick 閾値、タップ領域寸法、OS 固有ジェスチャ。これらは platform-local で、特定の不具合報告があった場合だけ個別に semantic outcome へ昇格する

### Exit / rollback

- exit: 「一致させる」項目ごとに共通 scenario ID と normative semantic outcome があり、3 クライアントの本番経路 test/検証がその ID/outcome に対応付けられている。client ごとの独立した期待値の寄せ集めは合格にしない
- rollback: 見た目・入力挙動の変更は feature flag または PR revert。spec 自体は残る

## Phase R6: capability parity

**目的**: framework 移行ではなく、必要な capability を個別に native で埋える。まず transport optimization と機能 parity を分ける。

### 6.1 iOS UI_SYNC over server-ws (parity の第一対象)

protocol 上、UI_SYNC は server-originated frame として server-ws で relay され、webrtc-dc は不要である。iOS は現在 inbound `UI_SYNC` を落とすため、まず server-ws 経由の send/receive を実装する。

- inbound/outbound frame parse/validation を protocol どおり実装し、 browseGeneration tagging capability、outbound tag、consumer fence、stale-tagged/untagged post-commit frame の golden injection test を実装する。Android 実装をそのままコピーせず web の fence/seed/unlock semantics と照合する
- member/guest の relay 規則、browse generation、rate limit、shared browse open/close を既存 golden/contract tests に沿って確認する
- web/Android との相互接続を dev 環境で検証する
- WebRTC がなくても機能 parity が成立することを示す

### 6.2 WebRTC data channel (optional transport optimization)

server-ws の実測 latency/品質で必要性が示された場合だけ timeboxed spike を行う。media track は対象外。

検証項目:

- web または Android peer との data channel roundtrip
- signaling upgrade/downgrade と fallback
- app lifecycle (background/foreground) 時の close/resume 挙動
- peer remove/replace 後に旧 DataChannel からの queued frame を注入し、relayEpoch/authorization fence で reject されること
- DC inbound が sequenced-op whitelist に限定され、control frame / server-originated frame を注入できないこと
- guest の UI_SYNC が DC 経由で server-ws の authorization を迂回しないこと
- dependency/binary size/build コスト

spike 失敗は Flutter trigger ではなく、「WebRTC transport optimization を採用しない」という結論として扱う。Flutter 再評価は ADR 0005 の trigger が独立に成立した場合だけ行う。

### 6.3 その他 capability の仕分け

| 機能 | 現状判断 | 次の行動 |
|---|---|---|
| iOS QR スキャン | **実装済み** | 実機/CI での regression 確認のみ。VisionKit 非対応端末は manual entry fallback を維持 |
| iOS background download | 未実装 | `URLSession.background` 等の native 実装コストとユーザー価値を評価。実装しないなら意図的差異として明文化 |
| web external display | ブラウザ制約で実質不可 | platform 差異として確定。native 側の独立進化を許容 |
| Android background download / 音量キー | 実装済みの platform 拡張 | 強制一致しない。必要なら他平台へ個別採用判断 |

### Exit / rollback

- exit: capability matrix が実装済み/意図的差異/未実装を正しく区別し、少なくとも iOS UI_SYNC over server-ws は結論が出ている
- rollback: UI_SYNC/WebRTC 実装は additive。切り戻しは送信/表示を無効化し server-ws baseline に戻すこと

## Phase R7: residual sharing decision (#529 / optional KMP)

**目的**: server subtraction 後に残った重複を、vectors 維持 / Rust reducer / KMP / native 個別維持のどれで処理するかを決める。**KMP production 化は既定ではない。**

### 7.1 棚卸しと gate

R2/R3 完了後に、残存重複を LOC・変更頻度・drift 履歴で棚卸しする。対象がなければ共有化しないことが成功結果である。KMP を選ぶ場合は次を全て満たす:

- server に移す規則ではない
- OS API / lifecycle / Keychain/Keystore / camera / display / cache inventory に直接依存しない、または expect/actual 境界が小さい
- 入力と出力が安定し、pure function または小さい state machine としてテストできる
- native 2 実装の差異がユーザー影響または保守コストとして実在する
- Kotlin/Native toolchain (~1.7GB の konan cache)、framework size (+7.1MB/arch 実測)、CI 増分に見合うことを LOC/変更頻度/drift 件数で示せる
- pair-sync のような async stateful 対象なら、coroutine/Flow ↔ Swift async boundary の spike が成功している
- secret/token を shared snapshot/log/telemetry/JSON dump/persist record に出さない hygiene gate がある

### 7.2 候補順位

1. **pair-sync client state machine** — 最大の残存重複候補。ただし #529 で vectors 維持 / Rust reducer / KMP / native 個別維持を比較する。web 実装も残るため、KMP で完全統一にはならない
2. **reader interaction / solo spread policy** — tap zone、chapter policy、turn target 計算、solo 見開き grouping の device-independent 部分。viewport/page mode 依存の入力境界を明示し、章構成など server 化対象は含めない
3. **offline planning rules** — server-resolved downloadable content に基づく保存対象決定と容量 preflight。cache inventory、download lifecycle、progress aggregation は device-local なので共有しない
4. **auth utilities** — PKCE/JWT claims は小さいが security-critical。最初の対象にはせず、crypto expect/actual の検証が揃ってから判断する

### 7.3 KMP が選ばれた場合の導入手順

1. 小さい対象で production pilot を作り、Android 側で先に消費する
2. JVM だけでなく Kotlin/Native compile を最初から CI に入れる。Track L で見つかった `Math.round`/`Charsets` 型の portability 問題は JVM では検出できない
3. iOS 統合は framework/XCFramework の配線、konan cache、CI 時間を計測してから行う
4. Swift 境界は typed API を基本とし、構造データや default arguments/boxing が痛い所は JSON facade を使う
5. parity tests が両 platform で緑になり、少なくとも 1 回の実機/dev 検証を通るまで native 旧実装を削除しない

### Exit / rollback

- exit: 共有対象が iOS/Android で 1 実装になり、mobile 間 drift が減ったことが tests/vectors で示せる。または、棚卸しの結果ゲートを満たす対象がないことを記録し、**共有化しないことを成功結果として R7 を完了**する
- rollback: KMP を導入した場合は framework 参照を外し、保持していた native 実装へ戻す。KMP module を残置しても runtime 影響はない

## Phase R8: 再評価と Flutter fallback

R1-R7 の完了後、または ADR 0005 の trigger 発生時に、成功指標を再計測する。Flutter fallback を再評価する場合は、Track U の最小リーダーではなく次を含む full-feature vertical slice を作る:

- image cache/offline download
- pairing (server-ws UI_SYNC、必要なら webrtc-dc または plugin boundary)
- external display / auth / background lifecycle
- 長時間読書 memory pressure
- cold/warm startup と binary size の distribution 形式を揃えた比較
- shipping app と同じ実運用機能での profiling

再評価で Flutter/React Native を選ばない限り、CMP を再度候補にしない。CMP の再評価は Skiko の画像メモリ/prefetch 問題が upstream で解消した場合に限る。Flutter と React Native は unranked candidates とし、同じ full-feature vertical slice 条件で比較する。

## 依存関係まとめ

| Phase | 直接依存 | 並行可能 | 備考 |
|---|---|---|---|
| R0 contract decisions | なし | R4/R6 調査 | hidden roots/capability/behavior taxonomy を決める |
| R1 server contract/domain | R0 | R4/R6 | #520/#521/#522。schema freeze 前に first-paint/size/capability を決める |
| R2 Work 消費 | #521 | T06 後に T07/T08 並行 | offline/SW/perf/security gates あり |
| R3 resolved tree | #522 | T09-T11 並行 | hidden semantics が前提 |
| R4 protocol golden | なし | 全 Phase | ADR 0003 follow-up。早いほどよい |
| R5 semantic behavior | R0 | R1-R6 | semantic outcome のみ。visual/threshold は対象外 |
| R6 capability parity | ADR 採択 | R1-R5 | iOS UI_SYNC over server-ws を先に。WebRTC は optional |
| R7 residual sharing | R2/R3 inventory | #529 は独立判断 | KMP は既定ではない |
| R8 reevaluation | R1-R7 または trigger | — | full-feature vertical slice 必須 |

## 成功指標と baseline

#723 の成功指標に沿って測る。共通コード率自体は目標にしない。

| 指標 | baseline (`d4eb2030`) | 目標 / 測り方 |
|---|---|---|
| `api/vectors/*.json` のうち `languages` が `["rust"]` 以外のもの | **5/6** (`work-chapters`, `solo-spreads`, `chapter-padding`, `path-lookup`, `encode-path`)。`positions-cases` は rust のみ | server 化できる `work-chapters` / `path-lookup` / `encode-path` だけを rust 側へ収束させる。ただし legacy reconstruction 削除まで client language を残す。#518 No-Go により `solo-spreads` / `chapter-padding` は意図的に multi-language conformance として残す |
| protocol golden の port 網羅 | rust は統合済み、swift は別形式、kotlin は定数、js はなし | 1 つの `api/reader-sync-cases.json` を rust/js/swift/kotlin が本番入口から実行し、case set diff が空 |
| pair-sync client 関連 LOC | 粗い合計 **10,384 行** (web pair UI/controller/sync 6,445 / iOS Sync 1,796 / Android core sync 2,143。UI 層を含むため T12/#529 で再計測) | #529 で正確に再計測し、vectors / Rust reducer / KMP / native 個別維持のコスト比較に使う |
| semantic behavior の未決差異 | 章跨ぎ・double-tap zoom など | R0 で全項目が「semantic match / platform-local / 意図的差異」に分類される。match のものは scenario ID と実行 test が紐付く |
| capability gap | iOS UI_SYNC 未実装、iOS webrtc-dc 未実装、iOS background DL 未実装。iOS QR scan は実装済み | UI_SYNC は server-ws で parity を取る。webrtc-dc は optional optimization。他は実装/意図的差異のどちらかに確定 |
| reading-position index stability | 未検証 | migration 前後で `index -> media identity` が変わらない vector/fixture を追加 |
| 仕様変更あたり修正箇所数 | canonical domain 規則は最大 4 runtime | server 解決後は Rust 1 runtime + 必要な描画調整。client-resident conformance は bounded vector で drift を検出する |
| shipping app のユーザー可視 performance | PoC harness では baseline overrun が高いが shipping 同機能ではない | shipping app / 実作品 / 対象端末で profiling し、native optimization bounded experiment の結果で判断する。PoC overrun を framework trigger に使わない |

## リスク登録

| リスク | 影響 | 緩和 |
|---|---|---|
| Work 取得の 1 RTT/full response が first paint を遅くする | 作品オープン悪化 | schema freeze 前に size/first-paint budget、pagination または first-chapter bootstrap を決める。T06 で閾値付き perf gate |
| Work response validator / offline snapshot identity の混同 | stale Work/cache を使う | content digest / HTTP validator / offline identity を分離。offline envelope に schemaVersion + validator + fetchedAt |
| 既存 offline store の migration 漏れ | upgrade 直後、特に offline で既存 download を開けない | versioned migration/backfill、offline-upgrade fixture、期限付き legacy reconstruction |
| web offline store が account/server unscoped | shared browser profile や logout 後に別ユーザーへ漏れる | migration 時に scope/quarantine/purge。account switch test |
| canonical URL が外部 origin を指す | Bearer token / cache poisoning | same-origin path-absolute のみ許可。client でも auth/cache 前に検証。cross-origin redirect で auth を落とす |
| new native client + old server | user-configured server で opening/filtering が壊れる | explicit capability declaration、response echo、minimum-server error、support window、rollback window |
| hidden roots semantics が矛盾したまま実装される | filtering/authorization の誤解、cache/offline の過剰/不足制御 | UI filtering decision を route-by-route matrix に落とす。matrix 承認前に R1-R3 を進めない |
| server-first が進みすぎて共有対象がほぼ消える | scoped sharing が空転 | これは成功シナリオ。#529/residual inventory で正直に判断し、KMP/Rust reducer を無理に使わない |
| semantic behavior spec が visual bikeshedding に拡大する | R5 が止まり platform 適合を壊す | data-visible outcome のみ対象化。visual/threshold は platform-local。個別 bug で昇格判断 |
| iOS WebRTC を UI_SYNC parity と混同する | 不要な依存と trigger を導入 | UI_SYNC over server-ws を先に実装。WebRTC は latency 実測に基づく optional optimization |
| 現行 Android の jank を PoC metric で誤診する | 間違った framework 判断 | shipping app/実作品で profiling されたユーザー可視 jankだけを trigger に使う |
| protocol golden harness がテスト内再実装を増やす | 見かけだけの conformance | 本番入口を呼ぶ規律。case set diff、skip assert、deliberate-break canary |
| parity 文書の陳腐化 (iOS QR scan の例) | 誤った投資判断 | matrix/roadmap 更新 PR では pinned ref と code evidence を必須にし、能力有無は呼び出し経路まで確認する |

## ロールバック原則

- 本 roadmap と ADR は docs-only で、自体に runtime rollback はない
- server endpoint/spec は加算的にし、旧 client を壊さない。client migration は PR 単位で revert 可能にする
- client 側旧実装は、新経路が parity tests と実機/dev 検証を通るまで削除しない
- legacy reconstruction は期限付きとし、無期限の二重経路にしない
- capability 実装は additive にし、失敗時は server-ws/manual entry/foreground DL など既存経路へ戻す
- Flutter/React Native fallback の再評価を行っても、full-feature vertical slice と memory 検証が完了するまでは本番移行を開始しない

## 最初の推奨順序 (優先度順、期限ではない)

1. evidence PR #724-#727 をマージし、#723 に ADR/roadmap の結論をコメントする
2. R0 hidden roots / capability / behavior taxonomy / ADR 0002/0003 修正を行う
3. R4 protocol golden 統合を開始する (独立で小さく、効果が確実)
4. iOS UI_SYNC over server-ws を実装し、WebRTC を parity 前提から外す
5. #520 → #521 を進め、Work schema/first-paint/offline identity/capability floor を確定する
6. #523 → #524/#525、#522 → #526-#528 を進める
7. 残存重複を再計測し、#529 で vectors / Rust reducer / KMP / native 個別維持を決める
