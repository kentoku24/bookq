# Hidden roots visibility matrix 草案

- **Status:** draft / owner review
- **Date:** 2026-12-13
- **Decision premise:** hidden roots は **UI filtering** であり、authorization boundary ではない
- **Related:** ADR 0005 / client-unification migration roadmap R0/R3

## 0. 原則

hidden roots は browse/search UI から見えにくくする利便性機能であり、認可境界ではない。したがって:

- server/media endpoint は hidden root を理由に principal の権限を変えない
- direct URL / deep link / pair manifest / offline copy のアクセス可否は、既存の認証・guest grant・folder scope だけで決める
- cache purge や revocation として扱わない
- OpenAPI の “security contract” 表現は削除し、「filtering correctness」と「degraded behavior」を定義する
- UI filtering であっても、表示対象を誤るとユーザー体験上の privacy 期待を裏切るため、filtering correctness はテストで固定する

## 1. Actor model

| actor | 意味 | hidden roots に対する原則 |
|---|---|---|
| admin | ユーザー管理権限を持つ member | hidden set の read/write ができる候補。write permission を admin-only にするかは未決 |
| member | 通常認証ユーザー | direct access は認可上は hidden に依存しない。browse/search では filtering が効く |
| guest | grant/capability で限定アクセスするユーザー | hidden roots は revoke 机制ではない。grant scope と expiry が authorization。browse UI では filtering する |
| unauthenticated | 未ログイン | 既存認証基盤に従う。hidden roots とは独立 |

**Decision:** hidden set write は admin-only とし、member には許さない。guest は share 元ユーザの権限を継承する。UI filtering でも library-wide shared state なので、最終的には管理操作として扱う。

## 2. Route × behavior matrix

| surface | actor | filtering behavior | direct access / degraded behavior | notes |
|---|---|---|---|---|
| `GET /api/v1/tree` visibility omitted | all authenticated clients | **unfiltered legacy default** を恒久維持 | hidden を返しても authorization 違反ではない | frozen old client 互換。新 client は省略せず mode を送る |
| `GET /api/v1/tree?visibility=apply` | member/admin/guest UI | hidden roots 配下を tree から除外 | visibility store が読めない場合は unfiltered に黙って落とさず `503 visibility_unavailable` を返す | authorization ではなく filtering correctness の fail-fast。UI は error/retry を表示 |
| `GET /api/v1/tree?visibility=annotate` | admin / inherited guest | hidden marker 付きで返す | member には許さない。guest は share 元ユーザがこの権限を持つ場合だけ利用可 | show-all/unhide UI 用。直接アクセス許可とは別 |
| search default | member/admin/guest UI | browse と同じく hidden roots 配下を結果から除外 | `include_hidden` があっても authorization ではなく UI 上の include 指示 | 現行 search filtering と方向を揃える |
| search `include_hidden` | admin / inherited guest | hidden を含めてよい | member には許さない。guest は share 元ユーザがこの権限を持つ場合だけ利用可 | self-service bypass は authorization ではなく UI filtering の明示切替 |
| `GET /api/v1/work` | member/admin/guest | hidden root 配下でも direct open を拒否しない | response に visibility state/revision を含め、browse UI 側は非表示にできる | Work は content access API であり filtering boundary ではない |
| `/image` `/thumb` `/view` | member/admin/guest | hidden root を理由に 403/404 へ変えない | 既存 auth/guest grant/folder scope のみで判定 | offline/deep link を壊さない。authorization を名乗らない |
| pair manifest / reader-sync | member/guest pair participants | hidden root を理由に manifest  access を変えない | pairing/invite/grant の trust modelだけで判定する | hidden roots は pair access control ではない |
| offline download/store | member/admin | hidden 後も既存 download を purge しない | visibility revision を metadata に保持し、UI の列挙では隠す。direct open は許可 | UI filtering なので cache purge は不要。ユーザーが期待するなら別機能として「delete download」を提供 |
| web SW/browser cache | member/admin/guest | hidden stateで cache authorization を変えない | account/server scoped cache は別途必須。visibility revisionは freshness/ETag用 | hidden だけを理由に purge しない |
| guest grant | guest | hidden/unhide は grant を revoke しない | expiry/revocation/folder scope で制御 | hidden roots をアクセス制御に使えないことを明記 |
| hidden set write API | member/admin | admin-only。guest は share 元ユーザの権限を継承 | write は library-wide stateのため audit/confirmation UX を検討 | mixed-version 移行期間を定義する |

## 3. Response/cache contract

1. `visibility=apply|annotate` を受け取った response は `visibilityMode` と `visibilityRevision` を echo する
2. old server が param を無視した場合、新 client は echo 不在を検出して minimum-server/degraded UX に進む
3. visibility revision は hide/unhide/write で単調増加し、ETag/cache validation に含める
4. cache key は raw URL だけでなく account/server/work identity と visibility revision を考慮する。ただし hide を理由に既存 cache を消さない
5. `403 path is hidden` のような authorization 風 response は使わない。filtering できない場合は route に応じて `503 visibility_unavailable` か、filteringしない direct access semantics を明示する

## 4. Migration semantics

- omitted visibility の unfiltered default は frozen old client のため恒久的に残す
- 新 client は初回から `visibility=apply` を送る
- server は response echo があるまで mixed-version client が filteringされたと誤解しないようにする
- search/tree/browse/open/deep-link/offline/pair の regression matrix を作り、UI filtering と authorization を混同しないことを test 名でも明確にする

## 5. Decisions

1. hidden set write は admin-only とし、member には許さない。guest は share 元ユーザ (admin/member) の権限を継承する。member 由来 share の guest は write/show-all 権限を持たず、admin 由来 share の guest は継承する。移行期間と UI/server enforcement の順序は R3 で定義する
2. visibility store unavailable 時に `apply` は unfiltered に degrade せず、`503 visibility_unavailable` で fail-fast にする。全フォルダが突然見えることを防ぐ。これは authorization ではなく filtering correctness/availability の選択である
3. `annotate/include_hidden` は admin 権限とし、member には許さない。guest は share 元ユーザの権限を継承し、admin 由来 share の場合だけ利用できる
