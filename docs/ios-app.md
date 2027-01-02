# iOS ネイティブクライアント (`ios/`)

SwiftUI + UIKit 製の iOS/iPadOS クライアント。iOS 17+、依存ゼロ（URLSession/
Keychain/CryptoKit/ImageIO/Vision のみ）。認証 + ブラウズ + 本リーダー
（spread/chapter/進捗同期）。2026-12 にリーダー・画像パイプライン・シェルを
全面的に書き直した（設計: `docs/superpowers/specs/2026-12-15-ios-reader-rewrite-design.md`）。

## 他のエントリーから取り込んだもの

Discussion #736 では複数のエージェントがこのクライアントを別々に作り直し、互いに
レビューした。ブランチ `ai/ios-reader-integrated` は、`ai/ios-reader-rewrite`
（ 6c80b476 ）に、他のエントリーの良い点と、レビューで見つかった不具合の修正を
取り込んだもの。取り込みはコピーではなく、このブランチの構造に合わせて書き直し、
レビューで相手の欠点とした点は持ち込んでいない。各コミットの本文に元のエントリーと
コミットを書いてある。

| 取り込んだもの | 元 | 主な場所 |
| --- | --- | --- |
| ブラウズのグリッドを UICollectionView + diffable にし、項目が変わってもグリッドを作り直さない。表紙の先読み、引き下ろして更新、検索を閉じたときの位置の復元 | `ai/ios-reading-experience-rewrite` c91d5d76、`ai/ios-reading-ux-rewrite` 9e322b88 | `Browse/BrowseGrid.swift`、`Browse/BrowseCover.swift`、BookqCore `BrowseGrid` |
| 画像の ETag 再検証、表紙とページで分けたメモリの予算、途中で終わっても消し切るディスクの消去、壊れたバイトからの立ち直り | `ai/ios-reading-ux-rewrite` 9e322b88、`ai/ios-reading-experience-rewrite` b1d5b0fb | `Images/`、BookqCore `ImageCachePolicy` |
| 先読みを直前にめくった向きへ寄せる、ばねの 1 歩を純関数にする、短いドラッグでもめくる、回転と再デコード失敗の回帰テスト、ジャンプ直後の仮のサムネイル | `ai/ios-reading-ux-rewrite` 9e322b88、`ai/ios-reading-experience-rewrite` c91d5d76 | `Reader/`、BookqCore `ReaderLayout` |
| 資格情報の世代ガードと発行元への束縛、Release でテスト用の注入を外す（と、それを CI で確かめる）、実機 deploy の bundle ID の確認 | `ai/ios-reading-ux-rewrite` 9e322b88、`ai/unity-ios-reader-poc` 9ba8c545 | `API/BookqAPI.swift`、`Auth/AuthManager.swift`、BookqCore `CredentialScope`、`scripts/` |
| パスを UTF-8 のバイト列で比べる（NFC と NFD の別フォルダを潰さない）。読書位置とオフラインの記録は新しい名前（v2）で保存し、v1 は書き換えない | `ai/ios-reading-ux-rewrite` 9e322b88 の ServerPathEncoding、`ai/unity-ios-reader-poc` のレビュー | BookqCore `ServerPath`、`Library/`、`Offline/` |
| `-perfMonitor` で有効にする計測（signpost・HUD・ログ）と、決定的な fixture | `ai/ios-reading-ux-rewrite` 9e322b88 の PerfMonitor、`ai/unity-ios-reader-poc` 9ba8c545 の perf-fixture | `Perf/`、BookqCore `PerfMetrics`、`scripts/ios-perf-fixture.py` |
| 長い日本語のパスでも保存できる固定長の名前、ダウンロードを始めたときのアカウントに結び付ける | `ai/ios-reading-ux-rewrite` 9e322b88 | `Offline/OfflineStore.swift`、BookqCore `OfflineStorageName` |
| オフラインの面のメモ、可視性の refresh を 1 本にする、接続状態を保つ | `ai/ios-reading-ux-rewrite` 9e322b88、`ai/ios-reading-experience-rewrite` b1d5b0fb | `Library/LibraryStore.swift`、`Visibility/`、`OnlineStatus.swift`、BookqCore `BrowseIndex` |

## ビルド

```
open ios/Bookq.xcodeproj        # Xcode 27+
python3 scripts/mac_lease.py run --device "iPhone 13" -- xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=iPhone 13' build
python3 scripts/mac_lease.py run --device "iPhone 13" -- xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=iPhone 13' test
```

プロジェクトは PBXFileSystemSynchronizedRootGroup（フォルダ自動同期）なので
`Bookq/` 配下にファイルを置くだけでビルド対象になる。

紙のめくりのシェーダ（`PageCurl.metal`）のビルドには Metal のコンパイラが要る。Xcode には
入っていないので、`missing Metal Toolchain` で止まったら 1 回だけ
`xcodebuild -downloadComponent MetalToolchain` を実行する（CI は無ければ自分で取得する）。

実機へは `scripts/ios-device-deploy.sh`（既定は開発版 `dev.bookq.reader.dev`、
`--prd` で通常版）。ビルドした .app の `CFBundleIdentifier` を読み、狙った
variant と違えば install・launch をせずに止める — override の取り違えで開発版の
ビルドが通常版を置き換え、通常版の Keychain・ダウンロード・進捗を開発中の
コードに渡すことを防ぐ。

## ドメイン規則パッケージ (`ios/Packages/BookqCore`)

シミュレータ不要の純粋な規則（`BrowseModel` / `BrowseIndex`（木の索引）/
`BrowseGrid`（グリッドの寸法・
表紙の先読み範囲・スナップショットの差分・スクロール位置の記憶）/ `ReaderWork` /
`Spreads`（見開きの組み）/
`PairModels` / `CanonicalJSON` / `ImageURL` / `ServerPath` / `TreeNode` /
`PairJoinCode` / `CredentialScope` / `CredentialOrigin` / `PerfMetrics`（性能の計測の区間・百分位）/
`PreviewPack`（巻の小さな絵のまとまりの切り分け））はローカル
SwiftPM パッケージ `BookqCore` に切り出してある（#282）。Xcode プロジェクト
は `XCLocalSwiftPackageReference` で参照し、`Bookq` / `BookqTests` ターゲット
がリンクする。UI に依存しないためシミュレータなしでテストできる：

```bash
swift test --package-path ios/Packages/BookqCore
```

`Bookq` スキームには入っていないので、CI では `ios-test-leg (unit)` がシミュレータの準備より先に
この `swift test` を走らせる（`.github/workflows/ios.yml` の "Run BookqCore tests"）。

ドメインのテストは言語共通テストケース（`api/vectors/*.json`、#280）を
`TestRepo` 経由の `#filePath` 相対パスで読む。Linux でも通ること
（CryptoKit/`CGFloat` を使わず純粋 Swift のみ）が条件。

### サーバーのパスはバイト列で比べる（`ServerPath`）

viewer-rs はディレクトリ名をバイト列のまま読み（`tree.rs` の `file_name()`）、
`/image/<path>` もデコードしたバイト列をライブラリのルートに `join` するだけで
（`serve.rs`）、Unicode の正規化はしない。Linux のサーバーでは、Mac から
コピーしたライブラリによくある NFC の「ガ」と NFD の「カ + U+3099」は別の
フォルダとして並ぶ。一方 Swift の `String` は `==`・ハッシュ・`hasPrefix` を
正準等価で比べるので、パスをキーにした辞書や集合はこの 2 つを 1 つに潰す
（実験で確認: `[String: …]` で 1 件になり、`JSONDecoder` で `[String: …]` に
読むと JSON のキーも 1 件になる。`url.path` も同じ。パーセントエンコードした URL・
`absoluteString`・URL をキーにした辞書は区別する）。潰れると、片方の読書位置が
もう片方を上書きし、オフラインの記録が混ざり、グリッドが重複 ID として片方を
落とし、リーダーが別の章を開く。

- 比べるときは `ServerPath.same` / `isDescendant` / `isSameOrDescendant` /
  `relative`（UTF-8 のバイト列で比べる）、分けるときは `ServerPath.components` /
  `parent` / `ancestors`（"/" のバイトで切る。`Character` 単位の `split` は "/" の
  直後に結合文字があると切らない）を使う。
- パスをキーにする入れ物は `ServerPathMap<Value>` / `ServerPathSet`
  （`ServerPathKey` がバイト列でハッシュ・比較する）。辞書・集合と同じ書き方で
  使え、取り出すパスは元のバイト列のまま。使っている所: `ReadingProgressStore`
  の読書位置、`ReaderNotesStore` のしおり、`OfflineStore` の記録とダウンロード中などの状態、
  `BrowseIndex` のフォルダの索引、`LibraryStore` の葉のメモ・親の索引・
  ダウンロードのまとめ、`ReaderSession` の
  寸法取得の記録、続きを読む棚、ブラウズのスクロール位置。`AspectRatioStore` は
  `ServerPathKey` をキーにする。
- `String` が要る所（保存するキー、グリッド・一覧の ID、ズーム遷移の ID、
  `ReaderPresentation` / `BrowseRoute` の同一性、`ProgressSync` の重複判定）は
  `ServerPath.key(path)` を使う。印字可能な ASCII（`%` を除く）はそのまま、
  それ以外のバイトは `%XX` にした ASCII 文字列で、ASCII だけのパスはパスそのもの
  （`folder|Series/vol1` のような ID は変わらない）。`ServerPath.path(forKey:)` で
  戻せ、この関数が書けない形（小文字の 16 進、不要なエスケープ、UTF-8 でない
  バイト）は受け付けない。UTF-8 のバイト列を保つキーにする考え方は
  ai/ios-reading-ux-rewrite（9e322b88）の `ServerPathEncoding`（base64）から
  取り込み、ID と保存した JSON が読めるようにエスケープを必要な所だけにした。
- サーバーへ送る URL（`ImageURL.encodePath`、クエリ値）はバイト列を保つ
  （`addingPercentEncoding` は保存されたバイトをそのままエスケープする）。
  セグメントは "/" のバイトで切る（JS の `split("/")` と同じ）。
- 例外: 非表示ルート（`VisibilityStore`）は web の `visibility.js` と同じく
  NFC + 小文字で照合する。非表示にしたルートの別の綴りも隠す方向（fail-closed）
  なので、わざと潰したままにしている。

## 開発用サーバーへの接続

シミュレータは Mac のネットワークを共有するため、ローカルの TEST_MODE
サーバーには `http://127.0.0.1:8080` で直接届く（ATS は loopback 対象外。`localhost` ではなく IPv4 固定にする — `localhost` が `::1` に解決される環境で別サービスが 8080 を掴んでいると別物に繋がる）:

```bash
BOOKQ_TEST_MODE=true LIBRARY_DIR=/path/to/images BOOKQ_BIND=127.0.0.1:8080 \
  SECRET_KEY=dev-not-a-secret \
  GOOGLE_CLIENT_ID=ci-dummy GOOGLE_CLIENT_SECRET=ci-dummy \
  BASE_URL=http://127.0.0.1:8080 BOOKQ_WEB_DIR=./web BOOKQ_STATE_DIR=/tmp/bookq-state \
  BOOKQ_THUMB_CACHE_DIR=/tmp/bookq-thumbs ./rust/target/debug/viewer-rs
```

起動時に `-serverURL` 引数を渡すと URL をプリセットできる
（NSArgumentDomain → @AppStorage）:

```bash
python3 scripts/mac_lease.py run --device <udid> -- xcrun simctl launch <udid> dev.bookq.reader -serverURL http://127.0.0.1:8080
```

実機からの接続には Tailscale アプリが必要（サーバーは tailnet 限定）。

## 認証

RFC 8252 PKCE（`app/auth_token.py` が契約）。`GET /auth/login?client=native`
`&code_challenge=<S256>&code_challenge_method=S256&state=<csrf>` →
ASWebAuthenticationSession（システムブラウザ）→ Google OAuth →
`bookq://auth?code=<one-time>&state=…` コールバック（state 照合必須）→
`POST /api/v1/auth/token` で `authorization_code` + `code_verifier` を交換し、
access JWT（1h）+ refresh（30d、rotation 付き）の pair を 1 Keychain item に
原子保存。全 API に `Authorization: Bearer` で付与し、401 → refresh → 1 回 retry
（single-flight coalescing）。API セッションは cookie storage を明示的に無効化
（Bearer 一本）。identity は JWT claims（`sub`/`name`/`picture`）由来の `AuthUser`
— `/api/me` のような検証 endpoint は存在しない。

refresh token はサーバーの `refresh-tokens.sqlite3` に残るため、再起動や再デプロイでは
失効しない（#690）。失効するのは、期限切れ、`SECRET_KEY` の変更、`/admin` での無効化、
`users remove` のとき。その後の refresh は 400/401 で拒否される —
これは確定的なセッション死亡として `AuthManager.onSessionExpired` が発火し、
`AppModel.sessionDidExpire()` が `.ready` → `.login` に遷移する
（Android `sessionExpired` parity。ネットワーク断・5xx では発火しない）。
foreground 復帰時は `AppModel.foregrounded()` が refresh を事前行使し、
失効したセッションをページをめくる前に検知する。
リーダー/ペアリーダーのページ画像は失敗時に目立つ ⚠️ +「再読み込み」ボタンを
表示し、タップでそのページだけ再取得する（グリッドのカバー類はバッジのみ）。
リーダーはそこに章内のページ番号と理由も出す（下の「画像と先読み」）。
失敗した画像は、アプリがオンラインに戻ったとき（`AppModel.onlineRecovered` →
`ImageRetry.networkReturned`。通信が 1 つ通るか、アプリを前面に戻すと戻る。回線の
監視はしない）に自分で読み直す。リーダーのページは、画面外で失敗した
あと現在ページになったときにも読み直す（`PageImageView.setPriority`）。
「このページは開けません」と出たページは、どちらでも読み直さない。
⚠ が出ている間に枠の大きさ・切り取り・紙の色・拡大の倍率が変わっても読み直さず、次に頼むときに
新しい大きさで頼む（`PageImageView.setRequest`・`setResolutionFactor`）。
DEBUG 起動では `-testToken` と併用する `-testRefreshToken <rt>` で refresh
経路を再現できる — TEST_MODE サーバーが発行していない値を渡すと refresh が
401 で拒否され、上記の sessionExpired → Login 遷移をそのまま検証できる。

native フローは TEST_MODE でも Google OAuth を通る（`?client=native` は
`_TEST_MODE` をバイパスしない）。dev 環境でのアプリ側フロー検証には
`AuthManager.testSeed(_:origin:)` フックか実 OAuth が必要。

テスト用のトークン注入（`-testToken` / `BOOKQ_TEST_TOKEN`、`-testRefreshToken`）、
`-uitestReset`（`BOOKQ_UI_TEST_RESET`）、放置で暗くなるまでの時間を縮める
`-idleSeconds <秒>`、ステータスバーのフェードを切る `-uitestNoStatusBarFade`、
`AuthManager.testSeed` は `#if DEBUG` の中にだけあり、Release ビルドには入らない。単体テストも UI テストも Debug で動くので、
これらを `#if DEBUG` の外へ出してもテストは落ちない。そこで CI（`ios.yml` の
「Check Release build has no test hooks」）が、Release のシミュレータ向けビルドの
`Bookq.app` の Mach-O に、`testSeed` / `injectedTestToken` /
`injectedTestRefreshToken` / `uitestResetRequested` / `wipeUITest*` /
`injectedIdleSeconds` / `uitestStatusBarFadeIsOff` のシンボル（`nm -U` を demangle したもの）と、
`BOOKQ_TEST_TOKEN` / `BOOKQ_TEST_REFRESH_TOKEN` / `BOOKQ_UI_TEST_RESET` /
`-testRefreshToken` / `-uitestNoStatusBarFade` とログの文字列が無いことを
`scripts/ios-release-hooks-check.sh` で確かめる。同じ検査を、テストが作った Debug の
`Bookq.app` には全部有ることとして流し（`--expect-present`）、関数や文字列の名前が
変わって検査が空振りしていないことも確かめる（どちらの向きでも、常に有るはずの
`AppModel` のシンボルと `BOOKQ_SERVER_URL` が見つからなければ失敗にする）。
`#if DEBUG` を外した Release では検査が落ちることも確かめた。15 バイト以下の文字列
（`-testToken`・`-uitestReset`・`-idleSeconds`）は -O で命令の即値になり、Release では有っても
見つからない（Release でも使う `-serverURL` も見つからない）ので、それを読む関数の
シンボルで見る。Release でも効くのは
`-serverURL` / `BOOKQ_SERVER_URL` だけで、下の origin の束縛により、注入した
接続先へ別のサーバーのトークンは送られない。

Android は #701 で HTTPS App Links callback に移行したが、iOS は引き続き
`bookq://auth` custom scheme を使う。サーバーは `redirect_mode=https` を付けない
legacy native flow を iOS 向けに残している。legacy flow は custom scheme の ownership
を証明できないため、長期的には iOS Universal Links / AASA への移行と legacy 停止が必要。

### 資格情報を別のサーバー・アカウントへ持ち出さない

トークンは 1 つの `TokenBox` を全 API クライアントが読む。サーバー切り替えや
再ログインで API クライアントを作り直しても、古いクライアントが要求・202 の
再試行・401 の refresh の途中で残っていると、新しいトークンを古いサーバーへ
（あるいは前のアカウントの書き込みを新しいアカウントで）送ってしまう。次の
仕組みで塞いでいる（考え方は ai/ios-reading-ux-rewrite 9e322b88 の
`credentialScopeValidator` と refresh の base URL 固定から取り入れた）。

- **世代（`CredentialScope`、BookqCore）**: `AuthManager.credentialScope` を、
  `AppModel.configureAPI()` が作り直すたびと、ログインが新しい組を入れる直前に
  進める（ログインから `didLogin()` の作り直しまでの間にも、前のセッションの
  クライアントが新しいトークンを読まない）。`BookqAPI` は作られた世代の
  `Lease` を持つ。Bearer は要求を組み立てるときではなく送る直前
  （`BookqAPI.send` → `authorize`）に付け、「世代がまだ現在か」と「トークンを
  読む」をロックの中で 1 手で行う。古い世代のクライアントは何も送らずに
  `APIError.staleCredentialScope` を投げる。401 の
  refresh は前後で世代を確かめ、古ければ refresh を始めず、refresh 後に古く
  なっていれば新しいトークンで再送しない（`AppModel.refreshAccessToken(for:)` も
  main actor 上で同じ確認をする）。作り直しをまたいだ `boot()` の結果は、
  phase も `bootError` も書かない。
- **origin への束縛（`CredentialOrigin`、BookqCore）**: トークンの組は発行した
  サーバーの origin（scheme・host・port）と一緒に Keychain に保存する。
  - 起動時の `restore` は、保存された origin が今のサーバーと違えば組を消す
    （`-serverURL` / `BOOKQ_SERVER_URL` はログアウトせずに接続先を変えるため）。
    origin を記録する前の組は今のサーバーのものとして引き継ぐが、URL を注入した
    起動では引き継がずに消す（どちらのサーバーの組か分からない）。
  - refresh の送り先は要求した時点のベース URL に固定し、それが組の origin と
    違えば交換しない（タスクが走る時点で読み直すと、その間のサーバー切り替えで
    古い refresh token を新しいホストへ送ってしまう）。同時の refresh は同じ
    資格情報の世代（`credentialEpoch`）のものだけに合流し、差し替え前の交換が
    死んだサーバーで止まっていても新しいセッションの refresh を待たせない。
  - ログインはブラウザを開く前の `credentialEpoch` を覚え、コードの交換から
    戻ったときに変わっていれば（`bookq://config` のディープリンクによる
    ログアウトと切り替えなど）組を捨てて `AuthError.superseded` にする。
  - `BookqAPI` は `baseURL` と同じ origin の URL にしか要求を送らない。画像
    パイプラインは常に最新のクライアントで取得するため、前のサーバーで組み
    立てた URL が届くことがあり、それは `APIError.foreignOrigin` で送らずに
    失敗させる。

## 構成

| パス | 役割 |
|------|------|
| `Bookq/BookqApp.swift`, `AppModel.swift` | ルーティング（onboarding→login→library）、リーダー表示の一本化（`openWork`）、画像パイプラインのスコープ管理 |
| `Onboarding/MainTabView.swift` | `TabView`（ライブラリ / ダウンロード。iOS 18 以降は `Tab` API と `.sidebarAdaptable`、iOS 17 は従来のタブバー）+ リーダー用の唯一の `fullScreenCover` |
| `Config/AppConfig.swift` | serverURL・原本/正規化切替（UserDefaults） |
| `Auth/` | ASWebAuthenticationSession + Keychain |
| `API/` | REST クライアント・encodeURIComponent 相当のパスエンコード・モデル |
| `Library/` | ツリー保持・ブラウズルール（flatten/self-tile/multiThumb）・階層の並べ替え・進捗・しおり・フォルダ名検索 |
| `Browse/` | ライブラリ（続きを読む棚・タイル・シリーズヘッダ）・検索結果・ダウンロード画面。グリッドは `BrowseGrid`（UICollectionView + diffable、セルは SwiftUI を `UIHostingConfiguration` で載せる）、表紙のリクエストは `BrowseCover` の 1 か所で組み立てる |
| `Offline/` | ダウンロードと自動保存。`OfflineStore`（記録とファイル、手動のダウンロード）、`AutoKeeper`（頼まれずに置く巻）、`Courier`（アプリを離れた後の続き）、`PageTransfers`（OS の転送）、`DeviceState`（回線・電池・空き） |
| `Images/` | `ImagePipeline`（actor。取得→ディスクキャッシュ→ImageIO 縮小デコード→メモリ LRU）、`PageRenderer`（枠の画素ちょうどに描く）、`RemoteImageView`、`AspectRatioStore`、`PreviewStore`（巻の全ページの小さな絵） |
| `Reader/` | `ReaderScreen`（入口）、`ReaderSession`（状態の唯一の持ち主）、`Engine/`（UIKit ページャ。`Engine/Curl/` が紙のめくり）、`Chrome/`（SwiftUI クローム・スクラバー・設定シート・一時表示）、`ReaderPreferences`、`OverviewView`、`ProgressSync`、`ZoomableScrollView`（ペアリーダー専用） |
| `Shade/` | `Vigil`（読んでいる人がいるかの見張り）、`WindowVigil`（窓ごとに 1 つ持たせる）、`IdleTimer`（端末の自動消灯）、`ShadeWindow`（アプリ全体に重ねる黒い窓）、`TouchWatcher`（触り始めを見張りに知らせる）、`WakingButton`（暗い間の最初の操作では起こすだけのボタン）。下の「暗い部屋」 |
| `External/` | 外部ディスプレイ投影（USB-C→モニタ）|`ExternalDisplayStore`=投影状態+モード選択、`ExternalDisplayView`=accessory 宣言+フルスクリーン描画 |
| `Perf/` | 起動引数で有効にする性能の計測（`PerfMonitor`・`PerfHUD`）。下の「性能の計測」 |

## リーダー

### 構成

```
ReaderScreen        SwiftUI 入口。ReaderSession を 1 回だけ作り、以下を重ねる
 ├ ReaderEngineView UIViewControllerRepresentable → ReaderPagerController (UIKit)
 │                  帯 (UIScrollView)。紙のめくりがオンなら、めくっている間だけ PageCurl (Metal) を重ねる
 ├ ReaderEndLayer   最後の巻の後の「終わりの面」(ReaderEndFace)。不透明な全画面
 ├ ReaderChrome     SwiftUI クローム。画面下端の 1 枚のパネル (ReaderPanel) に全部の操作を置く
 │                  (上から 題名 / 前後の章とページ数 / スクラバー / ボタン。
 │                  画面高 500pt 未満はボタンの段とその上の 1 段にまとめる)
 ├ ReaderTransientLayer   章名バナー・読み込み/エラー/空
 └ OverviewView     全画面のページ一覧 (sheet ではなく重ねる)
ReaderSession       @MainActor @Observable。読書状態の唯一の持ち主。
                    エンジンへは ReaderEngine プロトコルで命令する
ReaderPreferences   @MainActor @Observable。UserDefaults "bookq.reader.*"
```

純粋ロジック（`PagerStrip` の RTL/LTR スロット計算と指を離したときの行き先、
`PagerSpring` のめくりのばね、`tapIntent` の 30/40/30 ゾーン判定、`DecodeMath`、
`PrefetchPlan`、章移動）は `BookqCore/ReaderLayout.swift` にあり、`swift test` で
検証する。紙のめくりの形と動き（`PaperFold`・`CurlBook`・`LeafLayout`）も BookqCore にある。
つなげて読む巻の並びと、巻の間と終わりに出す文は `BookqCore/ReadingOrder.swift`
にある。パネルに出す操作の一覧と条件は `BookqCore/ReaderControl.swift`、置き場所の計算は
`BookqCore/ReaderPanelLayout.swift` にある。操作を足すときは `ReaderControl` に項目と出る条件を
足し、`ReaderPanel` にその描き方を足す（手が届く高さ・重なり・はみ出しは、足した項目も
`ReaderPanelLayoutTests` が全部の画面の大きさで確かめる）。操作のすぐ横を触っても何も
起きない。SwiftUI のボタンは 20pt ほど外の触りも拾うので、パネルの地が先に受け取る
（操作が増えて「閉じる」が端に寄ると、端を触っただけで本が閉じた）。

ボタンがパネルの中に開くもの（「見開きの組み」と「明るさ」）は `BookqCore/ReaderDrawer.swift` に
項目と高さを足し、`ReaderPanel` にその描き方を足す。開いているのは 1 つだけで
（`ReaderSession.openDrawer`、`toggleDrawer(_:)`）、操作を隠して出し直すと閉じた状態から始まる。
場所はボタンの段のすぐ上で、パネルは上へ伸びるので、開いてもボタンは動かない。画面高 500pt
未満では上の 1 段と入れ替わる。上の段に何も無いとき（読み込みの失敗や空の本）も 1 段分を
空けておくので、「明るさ」ではパネルの高さが変わらない。絵を並べる「見開きの組み」は 1 段より
高いので、そこでも上へ伸びる。

読み込みの失敗や空の本を知らせるカード（`ReaderMessageCard`）は画面の中央に出す。横向きの
スマートフォンのようにパネルと重なる大きさでは、上の安全領域とパネルの間の中央へ動かす
（`ReaderPanelLayout.cardMiddle`、パネルの上端は `ReaderPanelTop`）。そこにも収まらない大きな文字では
パネルに重ね、画面に収まらない文はボタンの上でスクロールする。ボタンの名前は切らず、並べて入らなければ
縦に積む。

### 紙のページめくり（`Reader/Engine/Curl/`）

設計: `docs/superpowers/specs/2026-12-25-ios-page-curl-design.md`

- **feature flag `ReaderPreferences.paperPageTurn`（既定オフ）で切り替える。** オフなら下の
  「ページ送り（帯）」だけが動き、紙のビューもジェスチャも作らず、シェーダもコンパイルしない。
  - 切り替え: 読書設定・アプリの設定の「操作 → 紙のようにめくる」。開いている本にもその場で効く
    （`ReaderPagerController.apply(paperPageTurn:)` → 帯の組み直し → `layoutCurl` が紙を用意するか外す）。
  - 起動引数でも切り替えられる: `-bookq.reader.paperPageTurn '<true/>'`（保存した値より優先。
    `YES` や `1` は文字列として届くので効かない）。
  - UI テスト全体を紙で流す: `TEST_RUNNER_BOOKQ_UI_TEST_PAPER=1 xcodebuild test …`。CI は既定の
    オフで流し、紙は `testPaperSwitchChangesTheOpenBook`・`testSpreadTurnsAsPaperInLandscape` が見る。
  - 既定をオンにするときは `paperPageTurn` の初期値を変える。
- オンのとき、ページは紙としてめくれる。指でつまんだ紙が付いてきて、途中で戻せる。飛んでいる紙と
  逆向きに引けばその紙をつかみ直し、同じ向きなら次の紙をつまむ。タップ・キー・
  VoiceOver では紙が 1 枚めくれ、連打では着地を待たずに次の紙が続く（同時に 6 枚まで）。
- **止まっている間は下の「ページ送り」の帯がそのまま画面に出ていて、紙の描画は無い。**
  めくり始めに、画面全体を覆う `CurlOverlayView`（`CAMetalLayer`）を重ね、帯はその下で
  すぐに行き先へ動かしておく。最後の紙が着地したら重ねたビューを隠す。ズーム・再デコード・
  スピナー・再読み込み・VoiceOver は帯の側だけが持つ。
- 重ねる最初のコマは `presentsWithTransaction` で出し、ビューの表示と帯の移動を同じ画面更新に
  そろえる。分けると、行き先のページや前回のめくりの絵が 1 コマだけ見える。着地したときの絵は
  帯と同じ（ページの位置は両方とも `ReaderSession.placement` と `SpreadView.frames` で決め、
  余白を詰めた範囲と紙の色も帯に合わせる。`CurlRendererTests`・`PageCurlTests`・
  `ReaderTrimTests` で固定）。
- オンでも、次のときは紙にせず、下の「ページ送り」の帯がめくる（`ReaderPagerController.curlsPages`）:
  Reduce Motion（タップは即時、指では滑る）、横向き単ページの隣ページ表示（`landscapePeek`）、
  長い縦ページと、その隣の見開きからめくるとき（`LongStripView` は紙の 1 枚にならない。隣の見開きでは
  スワイプを帯が受けるので、反対側へめくるときも帯になる）、シェーダを使えない端末、
  シェーダのコンパイルが終わるまで（初回だけ。メインスレッドでは待たない）。
- 縦向きでは、見開きの 2 ページの間（1 ページ目 → 2 ページ目と、その戻り）は帯が滑り、次の見開きへ
  移るときだけ紙がめくれる。実際の本では、向かい合うページの間に紙は無い。
  - どのページが向かい合うかは、横向きの見開きと同じ組み方（表紙・2 ページ分の絵・長い縦ページ・
    手での直しを含む）で決める（`ReaderWork.isOneOpening`）。横向きの単ページ表示は変えず、紙のまま。
  - 片側が相方のページのときは、紙と帯の両方がスワイプを待ち、引き始めの向きで受け手を決める
    （`ReaderPagerController.stripTakes`）。滑っている途中の帯は、どちらへ引いても帯が受ける。
    紙を持ち上げた指が元の位置を越えて相方の側へ戻っても、そちらの紙は持ち上がらない（`curlLifts`）。
  - 紙が降りる前に相方へのタップが来たら、紙をその場で着地させて滑り始める。滑っている間の連打は、
    見開きをまたいでも滑り続ける。
- 紙の形（`PaperFold`）: 平らな部分・曲がり・裏返った部分の 3 つ。曲がりは、紙を 2 枚の板で
  挟んだときの弾性曲線（曲率 ∝ √sin φ）。円筒にすると、平らな部分との境目に筋が出る。綴じ目は
  どう引いても浮かない（着地に近づくほど折り目は綴じ目と平行になり、曲がりは小さくなる）。
- 紙の順番と動き（`CurlBook`）: 臨界減衰ばね（ω = 12.5）。タップから約 0.12 秒で真ん中を越え、
  約 0.4 秒で平らになる。紙どうしは追い越さない。1 ページだけの見開き（表紙・章末）は、着く紙の
  裏と次に出る紙の表の両方に載るので、着地してから次の紙を出す。3 見開き以上の移動は 1 枚の紙で
  めくる。
- 表と裏（`LeafLayout`）: 見開きでは裏に次の見開きの 1 ページ目が載る。単ページでは裏は白紙で、
  表が薄く透ける。綴じ目は画面の端。大きさの違うページの間では、紙の大きさをめくりながら変える。
- 指を離したときに進むか戻るかは、下の帯と同じ規則（`PageTurnMath.commitDirection`）。規則で決まらない
  弱いフリックは、離したときの横速度が 200pt/s を超えればその向きへめくる（帯では UIKit のページングが
  めくっている操作。`PageCurl.commit`）。本の両端ではページ全体が抵抗つきで少しずれて戻る。
  最後のページから先へめくると、帯と同じく続きの巻か終わりの面へ進む。
- 描画（`PageCurl.metal`・`CurlRenderer`）: 1 回の描画パス、4× MSAA、奥行きバッファなし（奥から
  順に描く。重なった紙は同じ高さになるので、奥行きで比べるとちらつく）。頂点シェーダが紙を曲げ、
  フラグメントシェーダが陰影と、飛んでいる全部の紙の影を式で計算する。色は符号化された値のまま
  扱う（線形にして縮小すると、帯と入れ替わる瞬間にスクリーントーンの濃さが変わる）。
- テクスチャ（`CurlTextureStore`）: 帯が表示しているデコード済みの画像から、前後 1 見開きぶんを
  止まって 0.12 秒後に別スレッドで作っておく。代わりに出ている絵（縮小画像など）の範囲が枠と違うときは、
  帯と同じ位置に置いた絵にする（`CurlPicture`）。メモリ警告で捨て、次のめくりで作り直す。
- 画面を離れる・アプリが非アクティブになる・ピンチを始める・一覧や設定を開く・画面の大きさが
  変わるときは、飛んでいる紙をその場で着地させる。

### ページ送り（帯）

止まっているときの表示と、紙のめくりがオフのとき（既定）や紙にしないときのめくり。

- ページングは UIKit のネイティブ `UIScrollView`（`isPagingEnabled`）。スワイプは
  OS の慣性・バウンスそのまま。スロット幅は `viewport.width + 1px`
  （`ReaderPagerController.gutter(scale:)`。spread 間の溝は 1 デバイスピクセルで、
  見開きの 2 ページの間 `ReaderSession.pageGap(scale:)` と同じ。それより広いと、
  めくるたびに暗い帯が横切って見える）。spread s のスロットは `PagerStrip.slot(of:)`
  （RTL では右端が 0）。
- 指を離したときの行き先は web と同じ確定の規則（`PageTurnMath.commitDirection`）で
  決める（`PagerStrip.releaseSpread`）。予測移動量（ドラッグの移動量 + 離した速度を
  UIScrollView の通常の減速で投影した距離 `PageTurnMath.projectedDistance`）が
  スロット幅の 50% 以上のフリック、または移動量がスロット幅の 10% と 70pt の小さい方
  以上なら、その向きで離した位置の次の spread へ進む（スロットの半分まで引かなくても
  短いドラッグでめくれる）。`isPagingEnabled` のまま `scrollViewWillEndDragging` で
  `targetContentOffset` だけを差し替え、規則が確定しないときは UIKit のページングに
  任せる。行き先は指を離した時点で `ReaderSession` に伝える（`landing`）。帯が
  止まる前に叩いた 1 回は、画面の中央にまだ残っている面からではなく、行き先から数える。
  動いている帯を指で止めただけのとき（引かずに離したとき）は、同じ行き先へ進む。
- 紙にしないときのタップ・キー・VoiceOver のめくりは CADisplayLink 上の臨界減衰スプリング
  （`PagerSpring`、ω = 24。1 見開きが約 0.25 秒で見た目上着地し、約 0.35〜0.45 秒で
  止まる）で動かす。1 ステップは厳密解で、表示リンクが詰まっても 1 回に進めるのは
  1/30 秒ぶんまで（跳ばない）。連打は 1 回ごとに目標 spread を 1 つ進め、走っている
  スプリングの目標を差し替える（止まってから動き直さない。同じ向きの連打と逆向きへの
  差し替えでは目標を行き過ぎない）。3 spread 以上の跳躍は目標の隣まで瞬間移動してから
  動かす。Reduce Motion と `pageTurnAnimation=false` では即時切り替え。
  スライドで送るかどうかは、指が帯を引いている間（`isDragging`）だけ止める。
  `isTracking` では判定しない: 端のタップは、タップの認識器がまだ指を離す前の
  タッチの中で `turn` を呼ぶので、`isTracking` で止めるとタップのめくりだけが
  毎回即時切り替えになり、前へ進んだのか戻ったのかが見分けられなくなる
  （UI テスト `testTapTurnSlides` で固定）。
- タップ判定: どのゾーンも指を離した瞬間に反応する（ダブルタップを待たない）。ズーム中は
  端のタップは何もせず、中央のタップで 1 倍に戻す（`TapIntent.resetZoom`。web の zoom.js
  と同じ）。ダブルタップでのズームは入れていない（main の製品判断。PR #173 で依頼者が
  「ダブルタップで拡大は不要」とした。入れると中央の 1 回タップが 0.25 秒遅れる）。`tapForwardLeft`
  で左右の意味を入れ替える。指で内容を 8pt 以上動かしたタッチ、または離した瞬間の
  横速度が 200pt/s を超えるタッチはスワイプとみなし、タップとしては数えない
  （短いフリックでスワイプとタップが二重に、時に逆方向へめくれるのを防ぐ）。
  減速中の帯を止めるだけのタップは数える。
  タップは指ごとに数える（`TapTracker`。触れをそのまま渡す認識器は
  `FingerTapRecognizer`）。2 本の親指で交互に叩くと、1 本目が離れる前に 2 本目が
  触れる。`UITapGestureRecognizer` はこれを 2 本指の触れとみなしてどちらも数えない。
  触れてから 0.6 秒以上たって離れた指、20pt（拡大中は 12pt）を超えて動いた指、
  取り消された触れ、ピンチが始まった時に触れていた指、iPad の副ボタンのクリックは
  数えない。
- 巻の最後の spread での「次へ」は次の巻の先頭へ、最初の spread での「前へ」は前の巻の
  最後へ移る。移ると章名バナーに巻名を 1.5 秒出す。めくって壊れた巻を越えたときは
  「第3巻（第2巻は開けません）」を 4 秒出す（前後の章ボタンや一覧で越えたときは巻名だけ）。
- 最後の巻の最後の spread での「次へ」で終わりの面（`readerEndFace`、`ReaderEnd`）が全画面に
  出る。ページではないので、ページ番号と読書位置は最後の spread のまま変わらない。
  「前へ」で最後の spread に戻り、「次へ」で棚に戻る。めくっている親指の下に出るので、
  面が出てからと直前の「次へ」からの両方が 0.5 秒以上空いたときだけ棚に戻る
  （`TapBurstGuard`）。面のタップもページと同じ `FingerTapRecognizer` が指ごとに数える
  （2 本の親指の重なったタップを数え落とすと、叩き続けているのに 0.5 秒空いたことになる）。
  ピンチの指をタップに数えないのもページと同じ。面は 0.3 秒かけて滑り込むが、指を受ける
  `ReaderEndElement` は動かさず、最初から画面全体に置く（一緒に動くと、端のタップが別の区画に入る）。
  戻ると、新しい指はページが受け、もう触れている指だけを最後まで数える（重ねて叩いた
  「前へ」が 2 回とも効く）。
  タップ・スワイプ・キー・VoiceOver の増減はどれも
  `ReaderSession.turn` を通り、VoiceOver のエスケープは最後の spread に戻る。地の色と文字の色は
  ページのまわりと同じ（`ReaderBackground`。白い背景なら紙の色）で、紙を変えると一緒に変わる。
  最後の spread で離したスワイプが先へ進むかは、
  ほかのめくりと同じしきい値で `PagerStrip.releaseLeavesBook` が決める。帯は端で指の半分
  ほどしか動かないので、帯の位置ではなく指の移動量で判定する。
  最初の巻の最初の spread での「前へ」はハプティクスのみ。
- クロームは開いた直後だけ表示し、最初のページ送りで隠す。ステータスバーと
  ホームインジケータも連動して隠す。めくりと縦長ページの一段送りで隠すときだけは、ページが
  止まって 0.2 秒たってから隠す（`ReaderSession.followBars`）。続けてめくる間は残り、
  縦長ページを指で動かし始めるとその場で隠れる。
- 画面の中央（タップの中央区画と同じ、幅の 30〜70%）から下へスワイプすると本を閉じる
  （`CloseSwipe`、`ReaderPagerController.handleCloseSwipe`）。縦の動きが横の 2 倍以上のときだけ始まり、
  ページは指について下がる。離したとき、画面の高さの 20%（上限 140pt）まで下げているか、40pt 以上
  下げたうえで勢いの行き先が高さの半分に届けば閉じる。足りないとき、横へそれたとき
  （縦が横の 2 倍に満たない）、上へ戻しながら離したときは元の位置へ戻る。下げている間は、ほかの指で
  めくれない（ピンチにはなる）。画面の上端 60pt から始めた指は、通知センターを開く操作とみなして数えない。
  終わりの面でも同じ動きで閉じる（面は指について動かない）。次のときは効かない: 拡大中（指はパン）、縦長のページ（指はスクロール）、指でページをめくっている途中。
  端から始めた下スワイプは何もしない。ペアリーダーにはまだ無い。
- キーボード: ←/→（RTL では ←=次）、スペース / Shift+スペース、PageUp/PageDown、
  Home/End=章頭・章末、G=一覧の開閉（Shift の有無を問わない）、Esc=一覧→リーダーの順に閉じる、Enter=クローム。
- 縦=1 ページ、横=見開き（`landscapeSpread`）。横向きにすると読んでいたページを含む面、
  縦向きに戻すとその面の最初のページが出る。回転の途中に幅か高さが 0 の
  サイズや縦横どちらでもない途中のサイズを通っても、拡大用とページング用の
  scroll view は inset なし・等倍・現在 spread の位置で落ち着く（SwiftUI の viewport
  通知と UIKit の bounds 変更がどちらの順で来ても。`ReaderPagerControllerTests`）。
  章境にはスペーサーを入れて右ページ始まりに揃える（app.js と同じ式）。
- つなげて読む巻（`ReadingOrder`）: ツリーの同じノードの下に並ぶ、画像だけのフォルダ・
  書庫・PDF を、階層の深さを問わず棚の順でつなぐ。最上位の作品どうしと、画像とフォルダが
  混ざるフォルダはつながない。`LibraryStore.readingOrder(for:)` が、棚と同じ「壊れている」
  （`isBroken`）と「見える」（`isListed`）の判断を渡す。隠した巻は、並びにもバナーにも
  終わりの面にも出さない。開いた巻そのものは、どちらの判断にもかかわらず入れる。
  並びは本を開いたときに決め、最後の面で「次へ」めくったときにもう一度見る。その間に
  後ろの巻が棚に届いていれば、いまの面とページの通し番号を変えずに後ろへ足して
  （`ReaderWork.appending`）、終わりの面を出さずに続ける。
  ペア読書は、web・Android・サーバーと共通の `ReaderWork.chapters`（深さが 2 以上の
  ときだけつなぐ）を使う。
- 横向き単ページの隣ページ表示（#496、`landscapePeek`）: スロット幅を
  「現在ページの fit 幅 + 1px」にし、ページング用 scroll view を中央に置いて
  `clipsToBounds=false` にする。左右の余白に前後ページが見え、スワイプで帯ごと動く。
  隣のページは自分の縦横比で収めた大きさで、1px の間を空けて並べる（`placePeekSpreads`）。
  スクロールの計算は等幅のスロットのままで、帯の位置（spread の小数）から各ページの場所を
  決める。めくっても大きさは変わらない（以前は現在ページの幅に押し込んだので、縦長の隣の
  見開き画像が半分の大きさで見え、めくり終わった時に跳ねた）。動いている間に届いた
  ページの幅は、止まってから使う。
  スロット幅を組み直すのは現在ページ自身の縦横比が分かっているときだけ
  （`knownAspectRatio`）。未読み込みのページは直前に測った比で仮に置くので、幅の違う 2 枚の
  間ではその仮の比が描くたびに変わり、組み直しが終わらず固まっていた。
  余白に見えている隣ページをタップすると、タップのゾーンより先にそのページへ 1 つめくる。
  判定は、タップした位置がページング用 scroll view の bounds（画面上のスロット）の左右
  どちらの外か（`PagerStrip.turn(towardMarginOnLeft:)`。そこにページがあるときだけ）。
  めくりの途中で bounds が動いても、続けて叩いたタップが同じ向きにめくる
  （main の「見えているページをタップ」）。
  次のスワイプのために ±2 を作っておき、隣（±1）より外の画面は背景色の帯で覆う
  （`leftCurtain`・`rightCurtain`。左右それぞれ、隣のページの外側の端から画面の端まで。
  1 倍のときだけ出し、拡大中も、一覧へ向かう 1 倍未満のピンチ中も外す）。帯が無いと 2 つ先のページの端が画面の両端に細く出て、±1 だけを作ると
  めくり始めにそのページが端に急に現れていた。

### 見開きの組み（どのページが向かい合うか）

- 計算は `BookqCore/Spreads.swift`（`swift test`）。章ごとに、あり得る組み方のすべてに点を付けて
  いちばん高いものを選ぶ。点の元は `/api/v1/book` の `lean`（どちらの手のページに見えるか）と
  `join`（次のページへ絵が続くか）。横長のページ（幅が高さの 1.05 倍を超える）と縦長のページは
  1 枚で出し、相手の無いページは章の両端以外では減点する。何も手がかりが無ければ先頭から
  2 ページずつになる。別の章のページとは組まない。
- サーバーの `lean` と `join` は右開きの本として測った値なので、「左から右」では `lean` の符号を逆にし、
  `join` は使わない（`PairEvidence.direction`）。読む方向を切り替えたときも、手がかりが届いたときと
  同じく組み直す。
- 表紙として 1 枚で出すのは、手がかりの `parts` で最初の章の 1 ページ目だけ（`PairEvidence.covers`）。
  2 つ目以降の章と、手がかりの無い巻では 1・2 ページ目から組む。巻の計測が途中
  （`complete` が false）の間は、`lean` と `join` を使わない。
- 分かったことは `ReaderSession.evidence` と `strips` に集め、面を組むのは `ReaderWork.regrouped` だけ。
  開いた後に手がかり・縦長や横長のページ・直しが届いたら `ReaderSession.regroup()` が組み直す。
  余白の詰め方の変化も同じ 1 回で反映し、大きさと組が続けて 2 回変わらないようにする
  （待っているものがあるかは `isLayoutWaiting`）。
  めくり・ドラッグ・拡大の間は待つ。待たずに拡大を解いてすぐに反映するのは、このリーダーで
  組を選んだときと、見開きの表示や読む方向を切り替えたときだけ。別の窓で読む方向を
  切り替えたときは待つ（`followDirection`）。ページの並びと組は、組み直すまでどちらも前の
  方向のままで、並びに合わせるものは `prefs.direction` ではなく `ReaderSession.direction` を見る。
  読んでいるページは画面に残り、めくりとは数えず、読書位置も保存しない。拡大したまま「次へ」
  「前へ」を押したときは、組み直してから行き先を決め、組み直しだけで見えていなかったページが
  出たら、そこで止まる（飛ばさない）。
- パネルの「見開きの組み」（`readerPairsBtn`、見開きのときだけ）が、今の面と、ほかの組み方を
  絵で最大 4 つ並べる（`ReaderPairsDrawer`）。選ぶとその組が今の面になり、章の残りは直しに
  合わせて組み直される（`ReaderSession+Pairs.swift`）。終わりの面が出ている間は選べない。
- 組を選ぶこと・組み直すことは、読書位置を保存するきっかけにしない（下の「進捗」）。
- 途中で足した次の巻（`ReaderWork.appending`）にも、手がかりと直しをその場で当てる。
- 直しは、その次のページと組む・組まないの印として、しおりと同じ `ReaderNotesStore` に
  `pin/<章のパス>/<ファイル名>` = `"together"` / `"apart"` で持つ（`PageNote.pin`・`PagePin`）。
  食い違う前後の印は、この端末に無くても同時に消す（別の端末の古い印が後から届いても負けない）。
  「この巻の直しをすべて取り消す」は手がかりの `parts` にある全部の章、手がかりが無ければ
  今の章の印を消す。
- 章の前の空きページ（スペーサー）は通し番号のためだけにあり、向きでは変わらない。

### 縦長のページ（ウェブトゥーン）

- 幅 ≤ 高さ × 0.4 のページだけを縦長として扱う（`LongStrip.isLongStrip`）。寸法は
  `sizes`、`/api/v1/book` の手がかり（`BookFactsStore`）、復号した絵の実測のどれかで、
  分からないページは普通のページのまま。縦長のページの比は `lastAR` に入れない
  （隣の未知のページまで縦長に見える）。
- 幅は `min(画面の幅, max(画面の高さ × 0.9, 480))` pt、高さは縦横比どおりで、左右の中央に置く。
  縦にスクロールし、左右のスワイプはどの深さでもページをめくる。
- 「次へ」「前へ」のタップとキーは、ページの中の次の段・前の段へ動き、最後の段の次と最初の
  段の前でページをめくる。前のページへ戻ると最後の段から始まる。巻の最後のページでも同じで、
  最後の段の次の「次へ」で次の巻か終わりの面へ進み、終わりの面から戻ると最後の段に出る。
  左右のスワイプで巻の最後を越えるときは、深さを問わない（`turn(_:pastStrip:)`）。段の終わりは、コマの
  切れ目（`cuts`）が段の始まりから窓（画面の高さ）の 0.4〜1 倍にあればその中の最後の切れ目、
  無ければ窓の高さだけ進んだ所で、そのときは次の段の初めに窓の 15% を重ねる。止まる位置は
  段の中央を窓の中央に合わせた値。次の段は今見えている位置から数え、窓の 8% 以下しか
  動かない段は飛ばす（最後の段だけは残りが 2pt を超えれば飛ばさない）。
- 段の動きは 0.32 秒（`pageTurnAnimation=false` と Reduce Motion では動かさない。外部の画面も
  同じ設定に従う）。
  惰性で動いているページに触れた最初の指は、止めるだけでタップには数えない
  （`FingerTapRecognizer.stopsContent`）。その指が離れる前に触れた 2 本目は数える。
  UIKit は、少し滑ったタップや、ページを止めた指を、離れる時になってからドラッグとして
  知らせる。その時にはもう段が動き始めているので、段の動きを優先する。別の指が引いている
  ページをタップで送ったときと、惰性で動いているページで Home・End を押したときは、指や
  惰性からページを離す（`takeFromFinger`）。操作の表示を隠すのは、絵が 8pt を超えて動くか
  払われた、本当のドラッグだけ（`LongStripView.isDrag`）。タップに数える滑りは、中央では
  表示の切り替えになり、残った速さでページを動かさない。
  拡大はできず、ピンチインの一覧は開く。
- 余白は 4 辺から取り、紙は戻さない（下の「余白を詰める」）。幅・高さ・段・切れ目・片はどれも
  残した範囲で数える（`LongStrip.crop`）。
- 計算は `BookqCore/LongStrip.swift`（`swift test`）。見つけた縦長のページ・深さ・段の状態は
  `LongStripReading`、画面は `LongStripView`（`SpreadView` の中に 1 枚分を置く）。
- 見開きでは 1 枚で出す（`ReaderWork.longStrips`）。横向き単ページの
  隣ページ表示では、縦長のページの隣にも、縦長のページを隣としても、何も出さない。
  読んでいる途中で縦長だと分かったら組み直す（上の「見開きの組み」）。読んでいるページ自身が
  縦長だったときの「次へ」は、上端を見せるだけにする。
- 絵は同じ高さの片に分けて持つ（`ImageRequest.Target.piece`。片の高さは窓以下、横は
  `min(原本の残した幅, 表示の幅 × 画面の倍率)` 画素）。持つのは見えている範囲・次の 1 画面・前の
  半画面に掛かる片だけ（段が動いている間は、通り道と行き先に掛かる片。どちらも画面 5 枚分
  まで）で、離れた片はメモリのキャッシュからも外す（`keepPieces`）。ページを
  離れたら次に入る所の周りだけを残し、画面の大きさが変わったら前の大きさの片は残さない。形式に
  よっては 1 片のために全体を展開するので、片の復号は 1 つずつ行う。
- 紙の色が変わると、見えている片から 1 つずつ新しい色で描き直す。描き直すまでは前の色の
  片を出しておき、空白にしない。一時 2 枚になるのは描き直している 1 片だけなので、画面 5 枚分に
  収まる。通り道の片まで持つ段の動きの間は描き直さない。前の色の片はキャッシュに残さない
  （`LongStripView.isOutdated`、`ReaderSession.dropStripPieces`）。
- 開けないときは、片ごとではなくページ 1 つの失敗として扱う（下の「読めないページ」）。
  サーバーへもう 1 回頼むのは 1 つの片だけで、ほかの片は答えを待つ。番号・理由・
  「再読み込み」は、画面の中央に一番近い失敗した片に 1 組だけ出し、スクロールしても画面の
  中に置く（中央の片がまだ読み込み中なら、終わるまで出さない）。1 つの片が読めても失敗の
  回数は 0 に戻さない。段送りとめくりはそのまま動く。
- 深さ（絵の上端から画面の上端までの距離 ÷ 全高）は、向きや画面の大きさが変わっても同じ
  値のまま。余白を詰めても詰めなくても同じ所を指すように、ページ全体に対する割合で持つ
  （`LongStripReading.depthOnPage`。外部ディスプレイへ渡す値と端末の控えもこれ）。
  端末の `bookq_strip_depth_v1:<host>|<email>`（`StripDepthStore`、UserDefaults）に
  章ごとに 1 件、新しい 30 件まで控え、同じページから再開するときだけ使う。キーは本を
  開いた時のアカウントのもの（ログアウトではアカウントが先に変わり、読む画面は後から閉じる）。
  サインインの情報が無い間は読み書きしない。起動時に自動で開く本も同じ深さから始まる。
  サーバーへは送らず、段を送っても読書位置は保存し直さない。
- 控えは読書位置と一緒に動く。巻へ来て最初に位置を保存したときに控え、それからは止まるたび・
  段を送るたびに控え直す。位置を保存しない巻（のぞいただけ・通り過ぎた。「進捗」）の控えは
  変えず、離れた巻には離れたときの深さが残る。段だけを進めた巻は、中でめくった巻とは
  数えない。
- 段の移動と、縦長だと分かったときの組み直しは、めくりとして数えない（`ReaderOffers`。
  別の端末の続きの札も「戻る」も残る）。ただし段を 1 つでも進めるか、指か Home・End の
  キーで深さを動かした人は読み始めているので、別の端末の続きが届いても自動では移らず、
  札を出すだけにする（`readOn`。控えた深さからの再開・向きの変更・組み直しは数えない）。札から移った先が
  違うページなら最初の段から、今と同じページならその段のまま。
- 手がかりは `ReaderVolumes` から受け取る（`BookFactsStore` の `open`・`close` を持つのはここだけ。
  開いた章は本を閉じるまで開いたままなので、章を移っても頼み直さない）。前後の章の分も
  端末の控えから見る（`facts(for:)`）。
- 小さな絵（`PreviewStore`）はページ全体で 1 枚で、それぞれの片の枠が自分の所だけを出す
  （`PageImageView.backdrop`）。片が届いたらその場で（フェードなしで）置き換え、枠からも
  外す（透明な所のあるページで、粗い絵が透けない）。これにも紙の色が付き、紙が変われば
  付け直す。見えている片が届くか失敗するまで、
  ほかのページは頼み始めない。画面の外の片を待つことはしない（その片自身が止められて、
  互いに待ち合う）。
- ペアリーダーでは、縦長のページも全体を収めて表示する。

### ズーム・一覧

- spread 全体をズームする（見開きの両ページをまたいでパンできる）。最大 4 倍。
  ピンチとパンで拡大し、ズーム中の中央タップで 1 倍に戻す。めくると必ず 1 倍に戻る。
- ズーム中に内容の端を 60pt 越えて離すとその方向へめくる。
- 1.5 倍以上で止まると表示中のページを枠の画素数 × min(倍率, 3) で描き直す（1,200 万画素まで。
  `PageRenderer.zoomedSize`）。1 倍に戻すと枠ちょうどの絵に戻る。
  再デコードに失敗しても表示中の画像は消さない（⚠ と「再読み込み」は何も表示して
  いないページと、小さな絵だけが出ているページに出す。`PageImageViewTests`・
  `ReaderPreviewTests`）。
- 1 倍からのピンチイン（開始倍率 × 指の比率 ≤ 0.6）で一覧を開く。一覧は章見出し付き、
  章ローカル番号、現在ページを枠で強調、タップでアニメーションなしに着地。
  「しおりだけ」（`overviewMarksOnly`）で、しおりのあるページだけに絞る。開くたびに全ページから始まる。
- 拡大中はページャーのアクセシビリティ値に「拡大中」が入る（スワイプがパンになる
  ことを VoiceOver に伝える。UI テストはこれでピンチの拡大を確かめる）。
- `Info.plist` の `CADisableMinimumFrameDurationOnPhone` で、iPhone でも
  `CADisplayLink` を 120Hz で回す。

### 余白を詰める

- ページの置き方は `ReaderSession.placement(ofSpread:in:)`（`ReaderSession+Trim.swift`）の 1 か所で
  決める。画面の枠（`SpreadView`）、頼む絵（`pageRequest`）、先読み、横向き単ページの隣ページの幅が
  同じ答えを使う。別々に計算して 1 画素でもずれると、絵が画面側でもう一度引き伸ばされてにじむ。
  枠の端は必ず画面の画素の境目に置く。
- 計算は `BookqCore/PageTrim.swift`（`swift test`）。1 辺ごとに、詰める量の上限を巻全体から
  1 つ決め（余白が 1% を超えるページを小さい順に並べ、5 分の 1 番目の値 + 0.5%。12% まで。そういう
  ページが 4 分の 1 に満たない辺は 0）、各ページは自分の余白と上限の小さい方から 1.2% を残して
  詰める。画面に余りがある向きには紙を戻す。見開きの 2 ページは同じ高さで並べ、綴じ目側は
  詰めない。見開きの中で 1 枚だけのページは、0.8 倍より小さくならなければ組のときの倍率で置く。
- 余白は `/api/v1/book` の手がかり（`ReaderVolumes.facts(for:)`）の `trim` で、`complete` が真に
  なるまでは詰めない（読んでいる間に大きさが何度も変わる）。手がかりが無い巻と、設定
  「余白を詰める」がオフのときは、ページ全体を `ReaderWork.spreadFit` と同じ大きさで置く。
- 手がかりと設定はいつ届くか分からないので、動いている間は変えない。`PageTrims` は今の答えと次の答えを
  別に持ち、`adopt` するまでは全員が今の答えを使う（画面の枠・切り取り・縦長ページの配置・頼む絵・
  先読み・深さの記録）。待つのは、めくりのアニメーション、指でのドラッグと惰性、縦長ページの指の送り・
  惰性・段の動き、拡大している間とピンチの間（`ReaderPagerController.isMoving`）。止まるか拡大が
  解けたら、縦長ページ・見開きの組と同じ `ReaderSession.regroup` が全部を一度に入れ替える。
  待っている間に重なったら最後のものだけを使い、元に戻ったなら何も変えない。拡大したまま「次へ」「前へ」を
  押したときは、入れ替えてからめくる。
- 設定を別の窓で切り替えたときも同じ道で待つ。このリーダーの設定シートで切り替えたときは、拡大を解いて
  すぐに反映する（見開きや隣ページの設定と同じ）。
- 新しい手がかりは、一度でも答えを使った章すべてに効かせる（`ReaderVolumes.onFacts`）。巻が章ごとに
  分かれている本では、次の章のほかに、先読みの範囲に入った前の章と、本を開いた後で棚に届いた次の巻の
  手がかりも先に頼む（`leavesNearby`）。めくった後でページの大きさが変わらないようにするため。
- 縦長ページは片の切り方ごと変わるので、見えていた片の絵だけを正しい位置に残し（`LongStripRemains`）、
  画面の新しい片がそろったら外す。外した所に地の色が透けないよう、それまでに届いた片はフェードさせない。
  画面の外の片もそれまで作らない（画面 5 枚分に収めるため）。
- 詰めるのはリーダーの画面だけ。ページ一覧・スクラバー・外部ディスプレイ・ペアリーダーは
  余白ごと見せる。サーバーから届いたバイトは変えないので、設定を切り替えても頼み直さない。

### 画像と先読み

- ページは `ReaderSession.pageRequest(_:)` が唯一の組み立て場所。枠の画素数ちょうどと、見せる
  範囲を頼む（`ImageRequest.Target.exact`）。原本が小さければ Lanczos 法で拡大し、画素数が同じなら
  そのまま写す（`PageRenderer`）。縦横比が分かる前に頼んだ絵は、歪めずに枠に収めて出し、
  分かった縦横比の枠で頼み直す。寸法がどこからも分からない巻では、読めたページの縦横比を
  ほかのページの仮の比にする（`lastAR`。0.2% までの差は同じとみなす）。仮の比が変わったら先読みも
  頼み直す。一度描いたページは自分の比を持つので、1 ページを描くのは仮の比と自分の比の 2 回ほどで済む。
- 本来の絵が描けるまでの代役（同じページの別の大きさの絵、`/thumb`、小さな絵）は、枠が見せる
  範囲に合わせて置く（`PageImageView.fitImage`）。どの絵がページのどこを写しているかは
  `DecodedImage.crop` が持つ。余白を詰めた絵は、ページ全体を求める所（ページ一覧・外部
  ディスプレイなど）には使わない。
- 先読みはアニメーションするめくりを始めた時点（1 フレーム後。`scheduleTurnStartEffects`）と着地で
  `PrefetchPlan.pages(around:heading:)` を `ImagePipeline.prefetch` へ。直前にめくった向き（`ReaderSession.prefetchHeading`）に 4 spread、逆向きに
  2 spread を、近い順・めくった向きを先に並べる（前へ読むとき s, s+1, s-1, s+2, s-2,
  s+3, s+4、戻り読みのとき s, s-1, s+1, s-2, s+2, s-3, s-4）。向きはタップ・キー・
  スワイプでめくるたびに更新し、ページ一覧・スクラバー・章移動などのジャンプでは
  前向きに戻す。表示中 spread は `.high`、保持中の隣接は `.normal`、
  現在ページになった時点で `.high` に引き上げる（6 本のネットワーク枠を隣に奪われない）。
- 画面のページの読み込みが終わる（表示か失敗）まで、ほかのページの `/view`・`/image` は
  頼み始めない。ページャーが「まだ読み込み中」と答える間、セッションが
  `ImagePipeline.holdOtherPages()` の `PageHold` を持ち、`.high` でないページの取得は
  ネットワーク枠の列で待つ。既に出ている要求は続け、端末の中にあるページは読み、
  `/thumb` は待たせない。回線の速さは見ない。`PageHold` は参照が無くなれば終わるので、
  閉じたリーダーが止めたままにすることはない。本を閉じるときは、先読みと隣の面を
  取り消してから手放す（逆だと、待っていた分が閉じた瞬間に出る）。
- 読み込み中はページ枠と 0.3 秒遅れのスピナー、失敗時は ⚠ + 章内のページ番号 +
  理由 +「再読み込み」、届いたら 0.15 秒フェードイン（仮の画像も小さな絵も無いとき）。
- 読めないページ（`BookqCore.PageFailure`）: デコードできないバイトと 404・410・415・
  501 は「このページは開けません」、ほかの応答と応答なしは「このページは
  読み込めませんでした」。前者は何度頼んでも変わらないので、サーバーへ頼むのは本を
  1 回開くごとに 2 回まで（最初の 1 回と、`PageImageView` が続けて頼む 1 回）で、
  2 回目も駄目だったときに初めて表示する。先読みも表示も同じ回数に数え
  （`PageFailureLedger`、鍵はページの URL、時刻は見ない）、2 回を超えると `ImagePipeline` が
  通信せずに前回と同じエラーを返す。1 回増えるのは「再読み込み」を押したとき
  （`forgetUndecodable`）、0 に戻るのは読めたときと本を開き直したとき
  （`ReaderSession.load` → `reopenPages`）。表紙と縮小画像は数えない。回数を戻す
  きっかけが無く、2 回失敗した表紙がアプリの終了まで出なくなるため。ペア読書の
  ページも同じ理由で対象外で、表示のたびに取りに行く（`RemoteImageView.asksAnew`）。
  作品を選び直す・入り直す・「同期中」の帯から戻るなど、本を開いたと言える瞬間が
  1 つに決まらない。読み込みの途中で接続先かアカウントが変わると、新しい方で頼み直す。
  4 回続けて変わったら諦めて「このページは読み込めませんでした」にする（スピナーを残さない）。
  本は開いたままで、めくりも位置の保存も続く。VoiceOver には
  `readerPager` の値で「2 ページ目 このページは開けません」と伝える。文字と
  「再読み込み」は、枠の色に対して見やすい方の黒か白にする（`PageImageView.wordColor`。
  白い背景は紙の色になり、夜の紙では灰色の文字が沈むため）。
- メモリに無いページは、まずメモリにあるものを出す。同じ URL の別サイズのデコードが
  あればそれ、無ければ同じページの別のレンディション（ページ一覧の `/thumb?w=400`、
  スクラバーの `w=200`、ブラウズの表紙など、`ImagePipeline.cachedPlaceholder`）を
  仮の画像として出す。ページ一覧やスクラバーで遠くへ飛んだ直後も、枠ではなく
  粗い目的のページがすぐ見える。仮の画像のために取得はしない（2 段の取得は持ち込んで
  いない）。仮の画像はページそのものではないので、縦横比を報告せず（配置を
  動かさない）、性能の計測の「表示した」に数えず（`showsOwnImage`）、スピナーは
  出したままにし、ページの読み込みが失敗したら消して ⚠ の枠にする。拡大の再デコードは
  ページ自身のリクエストから決め、本物の画像が届いたらフェードなしで置き換える
  （`PageImageViewTests`、ページ一覧からのジャンプは `ReaderJumpPlaceholderTests`）。
  同じページかどうかは `BookqCore.ImagePageKey` で決める: ルート（`view`・`image`・
  `thumb`）の後ろのパスをパーセントエスケープを戻したバイト列で比べ、クエリは見ない
  ので、NFC と NFD の名前は別のページのまま。`thumb-sprite` は 1 ページではないので
  対象外。`ai/ios-reading-experience-rewrite` c91d5d76（高画質の読み込み中も軽い版を
  出し続ける）と `ai/ios-reading-ux-rewrite` 9e322b88 の考え方を、取得を増やさない形で
  入れた。
- 仮の画像も無いときは、サーバーが巻ごとにまとめて返す小さな絵
  （`GET /api/v1/book-previews`、幅 240 画素）を枠いっぱいに出す。順番は、同じページの
  別の大きさの絵、`/thumb` の絵、小さな絵。仮の画像と同じく「表示した」には数えず、
  縦横比も報告しない。違うのは 2 つで、スピナーを出さないことと、ページの読み込みが
  失敗しても消さずにページ番号・理由・「再読み込み」を重ねること（通信の無い所で開いた本も
  粗い絵で読める）。絵の色は何にでもなるので、重ねる文は枠の色の地を敷く。先読みを待って
  いる間と、待っているうちに要らなくなった要求は、「開けないページ」の回数に数えない。
  枠が空のうちに後から届けばその場で埋め、ページの絵が出ていれば何も変えない。紙の色が
  変われば、出ている小さな絵も付け直す（ページが届かないままの枠でも）。
  ページ一覧（`OverviewView`）とスクラバーの吹き出し（`ReaderScrubberBubble`）も、
  `/thumb` が届くまで同じ絵を出す（`ReaderThumbnail`、`RemoteImageView` の `standIn`）。
  展開した絵は 48 枚までで、長い一覧を送ると読んでいるページの分も手放す。向きの変更や
  回転などでページのビューを作り直すときは、近くのページの分を展開し直す
  （`ReaderSession.preparePreviews`）。
- 小さな絵の枠がページの枠と同じになるよう、巻の手がかり（`BookFactsStore`）にある
  ページの寸法を、章を開いた時点で `AspectRatioStore` に入れる。既に分かっている比は
  変えない。
- 章がどの巻に入るかと、巻の何枚目かは `BookFactsStore` の手がかりで決める。リーダーが
  開いた章は `ReaderVolumes` が 1 か所で `BookFactsStore` と `PreviewStore` に開き、
  本を閉じるまで開いたままにする（往復しても巻ごとに 1 回しか頼まない）。開くのは
  読んでいる章と、画面のページの読み込みが終わった後の次の章だけ。前の章は、先読みの範囲に
  入ったら手がかりだけを開く（余白を詰めた大きさに要る）。小さな絵は、読むか次に来るまで頼まない。
- UI テストでは確かめていない。ページの画像はページャー（1 つのアクセシビリティ要素）
  の中にあって XCUITest から見えず、仮の画像が見えている短い間をとらえるには
  テスト専用の表示と遅いネットワークが要るため、セッション・ページャー・ページの
  ビューをそのまま使う単体テスト（`ReaderJumpPlaceholderTests`）で確かめている。
- ページの縦横比: `/api/v1/images` の任意フィールド `sizes`（画像ヘッダから読んだ
  ページ寸法。サーバー側の変更 #735 で入る。このツリーのサーバーはまだ返さない）を
  `AspectRatioStore` に入れ、画像が届く前から正しい形で並べる。ツリーから組み立てた章は
  名前しか持たないため、開いた直後に現在の章と前後の章の一覧をバックグラウンドで 1 回ずつ
  取得する。寸法が欠けた返答（サーバーが計測中のフォルダ）は、その章に入ったときに 1 回
  だけ取り直す。`sizes` のキーそのものが無い返答は、このツリーのサーバーなら常に、#735 でも
  まだ測っていないフォルダでは来るので、最初の返答では決めない。一度もキーを送ってこない
  サーバーで、サーバーから届いた（ダウンロード済みの名前で代わりにしたものではない）普通の
  空でないフォルダの返答のうち、取り直しの返答にもキーが無ければ、そのリーダーのセッション
  ではもう聞かない（`ReaderSession.sizesUnavailable`）。取り直しは、最初の返答が届いた章に
  入ったとき。古いサーバーに聞くのは leaf ごとに最大 2 回（N 章で 2N 件。止まって送らなかった
  分は数え直す）。単章なら 1 件。先頭の章から順に読むと 3 件（ch1・ch2、ch2 に入ったときの
  取り直しで止まる）、途中の章から読むと 4 件。スクラバーや一覧で一度も聞いていない章へだけ
  飛び続けると、取り直しが起きるまで新しい章を 1 回ずつ聞く。最初の返答が届く前に入った章や、
  最初の要求が失敗した章は、2 回目も最初の要求として扱って止めないので、遅い・不安定な回線
  では 2N 件まで聞く。
  #735 でも計測が追いつかない（計測のジョブが埋まっている、ディスクが遅い）と止まりうるが、
  そのときはデコードで縦横比を覚える古いサーバーと同じ経路に落ちるだけで、次に開いたときに
  また聞く。前は章ごとに最大 2 回、何も得られない一覧を取っていた。一度でもキーを送って
  きたサーバー（#735）では止めない。書庫・PDF は寸法を測らないので最初から聞かない。寸法が無ければ従来どおりデコード時に学習し、デコードした比率がセルの
  配置と食い違うときだけ現在 spread を保ったまま再配置する。

### 進捗

- 保存は従来と同じ意味: 複数章なら leaf パス + 章ローカル page、単章なら開いた
  パス + index。着地から 500ms 後に `ReadingProgressStore.record`、scenePhase が
  非 active になったときと閉じたときに flush。ワイヤ（`sync.js` と同じ
  {folder,page,total,ts}、2s デバウンス+バックオフ）は不変。
- 別の巻へ移るときは、500ms を待たずに離れる巻の位置を保存し（最後の面からすぐ次の巻へ
  進んでも読了になる）、移った先の巻は次の保存でいちばん新しい記録にする。離れるときに
  保存しないのは次の 4 つ。
  - のぞいただけの巻（めくって入り、中で 1 度もめくらずに来た方へ戻った巻。指・タップ・
    キーで同じ）。そこに 500ms とどまれば通常の保存が働く。指が帯をつかんでから着地するまでは
    数えず（どちらへ引くかは中点を越えるまで分からない）、同じ面に戻ったら数え直す。中点を
    越えて先へ進む指は、とどまったのと同じに数える
  - ジャンプを続けて通り過ぎた巻
  - 別の端末の続きへ自動で移ったときの元の巻
  - 札で移って見ているだけの巻（下の `noteLook`）。札のページが最後の面なら、位置は動かさずに
    読了にはする
- 指でめくったときは着地した所で決めるので、途中で引き戻した指は何も変えない。非 active に
  なったときは、指を離して滑っているだけのスワイプは着地したとみなしてめくった先を、指が
  まだ触れていれば指を置く前のページを保存する（のぞいた巻から戻る途中か、まだ戻るかも
  しれないなら何も保存しない）。
- めくってから 500ms の間に同じ巻の新しい記録が別の端末から届いたときは、読んでいるこの
  端末の位置を保存する。
- 同じ巻の中で、保存してあるページにちょうど戻っただけのときは、その巻を新しくしない。
- 見開きの組を選んだとき・組み直したときは、記録も時刻も動かさない（選ぶ前のめくりの保存を
  待っている途中なら、選ぶ前のページで先に済ませる）。離れる・閉じるときの保存は、組を
  選ばなかったときと同じに決める。違うのは、章の最後のページが画面に出ているときだけで、
  めくらずに出たものでも、離れる・「次へ」で終わりの面へ進む・閉じるときに読了と記録する。
  すでに読了の記録はそのまま残す。組を選んだ後に別の端末から届いた記録には上書きせず、
  選ぶ前に届いていた記録には、めくったときと同じく上書きする（`ReaderSession.isUnmoved`）。
  のぞいただけの巻でも、500ms とどまって保存された後に最後のページが出たなら同じに扱う。
- 離れた巻と移った先の巻を同じミリ秒に保存することがある。いちばん新しくする記録は、
  ほかの記録と同じ時刻のときも 1 進める（`makeNewest`）。
- サーバーが受け取るまで、記録は端末に `unsent: true` で残る。`ProgressSync` は未送信の
  記録を `ts` の小さい順に 1 件ずつ、記録した時刻のまま送る。圏外で読んだ本は、アプリを
  終了しても次の同期で全部届く。400・404 などで断られた記録は次の `syncWithServer()` まで
  送り直さず、ほかの記録の送信は続ける。403 と、トークンの更新も断られた 401 の後は、
  次のログインかアプリの再起動まで何も送らない。更新に答えが無かっただけの 401（回線の失敗、
  5xx。サインインは残っている。`BookqAPI.isSignedIn`）は、ほかの通信の失敗と同じく間隔を
  空けて送り直す。`unsent` の無い記録（旧版が保存したもの）は、サーバーの一覧に無いものと
  一覧より新しいものだけを未送信とみなす。
- 新しい記録の `ts` は、端末の時計が戻っても同じフォルダの前の記録より大きくする
  （`ReadingProgressMath.nextTimestamp`。前の `ts` が 5 分以上先のときだけは時計の値）。
- 端末内の記録は `bookq_progress_v2:<host>|<email>`（UserDefaults）。
  `{"version":2,"entries":{<ServerPath.key(パス)>: {page,total,ts,title,lastVisible,unsent}}}`
  で、NFC と NFD の綴りのフォルダは別の記録になる。v2 が無いスコープは最初の読み込みで
  v1（`bookq_progress_v1:<scope>`、生のパスをキーにした JSON）を読んで v2 に書く。
  v1 は書き換えないので、古いビルドに戻しても v1 の時点の記録を読める。v1 の中で
  すでに 1 件に潰れていた記録は区別できないので 1 件のまま移す。スコープ以前の
  `bookq_progress_v1` は従来どおりアカウントの v1 キーへ移してから v2 にする。
  UI テストの初期化は `bookq_progress_v` で始まるキーをすべて消す。
  新しい順に 50 件まで残すが、未送信のものは 50 件を超えても捨てない。
- 開いている本の続きが別の端末から届くと（`ReadingProgressStore.adopted`）、まだ 1 度も
  めくっていなければそのページへ移り、めくった後や「最初から読む」で開いた本では
  札（`readerElsewhere`）で知らせる。別の作品は、端末のどの記録よりも新しいときだけ札を
  出す。移った後は「戻る」（`readerReturn`）で元のページへ戻れる。別の作品へ移ったときの
  戻り先は `AppModel` が次のセッションへ渡す（`ReaderHop`）。「戻る」で戻ったページは、
  端末に同じページの記録が残っていても、いちばん新しい記録として保存して送る
  （`ReadingProgressStore.makeNewest`）。同じ作品の札が出ている間に、この端末で札のページより
  先（同じ巻の先のページか、後の巻）まで読んでいたら、札で移っただけでは保存せず、次に
  めくったときに、いちばん新しい記録として保存する（`ReaderOffers.isReadPast`、
  `ReaderSession.noteLook`）。めくらずに閉じれば（段を送るのはめくりに数えない）、先まで
  読んだ位置も、そこの縦長のページの深さの控えも残る。札より先のページへめくって保存を
  待っている途中なら、札へ移る前に済ませる（のぞいただけの巻とジャンプした先は除く）。
  判断は `ReaderOffers`、札に出してよい本かは
  `LibraryStore.canOffer` が決める（壊れた巻は出さず、出ている間に壊れていると分かれば
  下げる。ライブラリの最上位に直接ある画像はパスが空で木の中に無いので、棚に「このフォルダを読む」の
  タイルが出て読めるかどうかで決め、名前もタイルと同じにする）。別の作品の札は、非表示の一覧をサーバーから取れている間
  （`VisibilityStore.isCurrent`）だけ出す。別の端末で隠した本の名前を出さないため。
  取れない間に届いた知らせは控えておき、取れた時点でもう一度判定する（その間に 1 度でも
  めくれば、開いている本のほうが新しいので捨てる）。出ていた札は見えなくするだけで、めくりは
  数え続け、取れたら戻す（新しい知らせを控えたら、古いほうの札は捨てる）。アカウントが
  替わったら全部捨てる。
  めくりは、タップ・キー・ジャンプは始めた時点で数える。指で引いたものは、着地した面（着地の
  前に次の指・操作・回転が入ったら、そのときの面）が元と違うときだけ、何面動いても 1 回と
  数える。指の替わり目は `scrollViewWillBeginDragging` が伝える。待っていた組み直しだけで新しいページが
  出て終わった「次へ」「前へ」（`regroupBeforeTurn`）も 1 回と数える。いまのページが縦長になっただけなら
  段の移動と同じ（`readOn`）、何も出なければ数えない。札と「戻る」は画面の
  上端に置き（操作は下端のパネル）、出た直後のタップは `TapBurstGuard` で無視する（札の
  2 度目のタップが、同じ場所に出た「戻る」に当たるため）。
- 外部ディスプレイへは、アニメーションするめくりを始めた時点（カウンタとほぼ同時。入力を
  受け付けたフレームのコミットの後に回すため 1 フレーム後。`scheduleTurnStartEffects`。
  外部ディスプレイが接続されているときだけ）・着地・アスペクト比判明・再構成のたびに
  `ExternalDisplayStore.Presentation`（読む方向を含む）を公開する。着地まで待っていたときは、
  タップのたびにモニタが約 0.4 秒遅れ、連打の間は前のページのまま止まっていた（main は
  めくりの開始時に公開していた）。

### しおり

- パネルの「しおり」（`readerBookmarkBtn`）は画面に出ている面が単位。面のどこにもしおりが
  無ければ最初のページに付け、1 つでもあれば面の全ページから外す
  （`ReaderSession+Bookmarks.swift`）。読書位置には触らない。
- しおりは `ReaderNotesStore` が、`/api/v1/reader-state` の鍵（`api/v1-semantics.md` の 11 節）・値・
  時刻・送信済みかどうかの組で持つ。鍵の種類は BookqCore の `PageNote` が決める。知らない種類の
  項目も、値を変えずに保存して送受信する。種類を足すときは `PageNote` に項目を足し、
  `value(_:of:)` で読み、`set(_:)` で書く（食い違う印を同時に消すような複数の変更は 1 回で渡す）。
  別の端末から届いた変更も `changes` で分かる。
- 端末内の記録は `bookq_notes_v1:<host>|<email>`（UserDefaults）。
  `{"rev":…,"notes":{<ServerPath.key(鍵)>: {value,ts,isSent}}}` で、`value` の無いものは外したしおり。
  UI テストの初期化は `bookq_notes_v` で始まるキーをすべて消す。
- `ReaderStateSync` が、起動・前面への復帰・接続の回復のたびと、変更の 2 秒後に同期する。
  `GET ?since=<前回の GET の rev>` が成功したときだけ、未送信のものを 200 件ずつ送る。
  同じ鍵は `ts` が新しい方を採る。
  - サーバーは 1 件でも受け付けない項目があると要求全体を 400 で断るので、半分に分けて送り直し、
    断られた 1 件を見つける。その 1 件は、起動・前面への復帰・接続の回復のときだけ送り直す。
  - ほかの失敗では何も捨てず、時間を空けた再送もしない。次の同期で同じ `ts` のまま送る。
- 一覧に出すのは、開いている本のしおりだけ（BookqCore の `BookmarkFilter`）。端末には隠した作品の
  しおりもあるので、ほかの作品のしおりは名前も件数も出さない。

### 読書設定（`ReaderPreferences`）

| キー（`bookq.reader.` + ） | 既定 | 意味 |
|---|---|---|
| direction | rtl | 読む方向。切り替えると tapForwardLeft も追従 |
| landscapeSpread | true | 横向きで見開き |
| tapForwardLeft | true | 左タップで次へ |
| pageTurnAnimation | true | タップ・キーのめくりをアニメーションする（紙のめくりがオンなら、これがオフでも指で引いた紙は付いてくる） |
| paperPageTurn | false | 紙のページめくり（feature flag、試験中）。オフなら帯が横に滑る |
| landscapePeek | true | 横向き単ページで前後ページを余白に見せる |
| background | black | black / gray / white（white はページの紙の色になる） |
| paper | auto | 紙の色。auto / white / cream / night。リーダーの「明るさ」で変える |
| shade | 0 | 「さらに暗く」。0〜1。リーダーの「明るさ」で変える |
| haptics | true | 章移動・本の端のハプティクス |
| trimsMargins | true | 余白を詰める（`PageTrim`） |

リーダー内の設定シート（`readerSettingsBtn`）とアプリの設定画面が同じ
`ReaderPreferencesSections` を使う。

### 暗い部屋（`Tone`・`Shade`・`Vigil`）

- **紙の色**: `Tone`（BookqCore）の段階 0〜8 が、白と黒の間を温かい色の紙と柔らかい墨の間へ
  置き換える。0 は原本のまま。「自動」は画面の明るさから段階を選び、
  `UIScreen.brightnessDidChangeNotification` で追う。色は復号の直後に付ける
  （`PaperTint.swift`）。段階は `ImageRequest.tone` で頼み、メモリのデコードも段階ごとに分かれる
  （別の段階の絵は代わりに出さない。棚の表紙のように元の色の小さな絵しか無いときは、
  紙の色を付けてから仮の画像にする。`ImagePipeline.cachedPlaceholder`。サーバーの小さな絵も
  同じで、`PreviewStore` は白いまま持ち、出すときに付ける。色を付けた絵は元の白い絵と一緒に消え、
  メモリ警告でも手放す。`PaperPrints`）。仮の画像が出ている間に紙が変わると、新しい紙の色の
  サムネイル、白いサムネイル、サーバーの小さな絵の順に探して付け直す（`PageImageView`）。
  バイト列は 1 つのままなので、段階が変わっても取り直さない。紙はアプリで 1 つの設定なので、
  iPad で並べたもう一方の窓のリーダーも追う（`ReaderSessionView`）。
  紙を変えても、位置とその保存は動かない。
  付くのはリーダーの中の絵（ページ・縦長のページの片・ページ一覧・スクラバーの吹き出し。読み進んだ次の巻も同じ）だけで、棚の表紙・
  「続きを読む」・外部ディスプレイ・ペア読書は 0 のまま。
- **さらに暗く**: `ShadeWindow` がステータスバーと警告（`VisibilityAlert` の窓）より上に黒い窓を
  重ね、アプリ全体を覆う。濃さは `Shade`（BookqCore）が決める（普段は値 × 0.7）。
  `RootView` に付けた `WindowVigil` が、場面ごとに 1 つずつ付ける。全画面表示が棚を窓から外しても
  付いたままにする（iOS 27 の `fullScreenCover` は外さないが、UIKit の全画面表示は外す）。
  SwiftUI は窓から外れた画面の描き直しをまもなく止めるので、値の変化は棚の `onChange` ではなく
  `ShadeWindow` が設定を直接見張って受け取る（背面へ回ったかは今も SwiftUI の `scenePhase` で受ける。
  いまのアプリに UIKit の全画面表示は無い。足すときはここも見直す）。一番上の窓なので、ステータスバーとホームインジケータの出し入れは、
  この窓が下の画面に代わって答える（ステータスバーは 0.3 秒でフェードする。UI テストだけは
  `-uitestNoStatusBarFade` で切る。フェードで最初に消えるときに UIKit が足すアニメーションの
  終わりを、まれに XCTest が操作のたびに待ち続けるため。ペア読書は `statusBarHiddenUnderShade` で伝える。
  接続が切れて真っ黒にする間は、ホームインジケータも隠す）。
- **見張り**: 1 人で読む画面が開いている間、`Vigil` が画面を点けたままにする。300 秒のあいだ
  触り・キー・ページめくり・縦長のページの段や縦の移動のどれも無ければ
  （終わりの面へ進む・そこから戻る、次の巻へ続くのもページめくりに数える）、4 秒かけて濃さ 0.86 まで暗くし、端末の自動消灯を
  許す。起こした触りは、指が全部離れるまで暗幕の窓が受け取り、下の画面には届かない。
  起こしたキーと VoiceOver の操作も何もしない。ページャーは `ReaderSession.spentOnWaking` で、
  パネル・ページ一覧・カード・設定のボタンと値は `WakingButton`・`Binding.wakingFirst` で
  確かめる（リーダーに操作を足すときはこれを使う。使わないと
  `VigilTests/testTheFirstCommandOnAnyControlOnlyWakes` が落ちる。押して初めて出る操作も
  たどって試す）。終わりの面はボタンを持たず、VoiceOver の操作を自分で受けて確かめる
  （キーはページャーが受ける）。VoiceOver のエスケープ（2 本指のスクラブ）は、終わりの面・ページ一覧・設定の
  シートがそれぞれ受けて確かめる。シートはシステムに任せると、確かめる前に閉じ始める。警告が出て
  いても、暗い間のキーは下のリーダーが受け、起きてから警告に戻す。別の端末の続きへひとりでに
  移ったときは、起こさず、300 秒も数え直さない。リーダーを閉じると `isIdleTimerDisabled` は開く前の値に戻る。見張りは窓ごとに別で（iPad では 2 つの窓に本を
  並べられる）、起きて読んでいる窓が 1 つでもあれば端末は消灯しない。最後の本が閉じるか、
  その窓が画面から消えると元の値に戻す（`IdleTimer`）。ペア読書では「さらに暗く」だけが効く。

## ライブラリ・シェル

- ルートは `TabView`（ライブラリ / ダウンロード、iPad ではサイドバーに切替可）。
  設定は従来どおりツールバーの `settingsBtn` からシート。
- リーダーの表示は `MainTabView` の `fullScreenCover(item:)` 1 か所に統一
  （`ReaderPresentation.solo(path:fromStart:)` / `.paired`）。利用者が作品を開く経路は全て
  `AppModel.openWork` を通る（ペア leader の OPEN_WORK、オフライン可読判定、
  非表示ルートの判定）。「最初から読む」（`fromStart`）はペアの OPEN_WORK にも渡り、
  共有の作品を最初のページで開く（`PairStore.pickWork(folder:fromStart:)`）。タイル・棚・シリーズカバーからは `.navigationTransition(.zoom)`
  で拡大遷移する（iOS 18 以降。Reduce Motion と iOS 17 では通常の遷移）。
- 本を閉じると、どこから開いた本でも、その本のタイルがある階層に戻る（`AppModel.showShelf(holding:)`。
  Web は `returnToBrowse`）。「続きを読む」・検索結果・ダウンロード・起動時の再開から開いたときは
  棚の階層を入れ替え、「戻る」で 1 段ずつ上がれるようにする。
  - 基準は開いた巻ではなく、閉じたときに読んでいた巻。階層は `LibraryStore.levels(holding:)` が木から
    求める（名前に `/` を含む節があるので、パスの文字列を切って求めない）。自分のページも持つフォルダは、
    「このフォルダを読む」のタイルがあるそのフォルダ自身。木から消えたフォルダは、残っている一番近い上の階層。
  - ペア読書は、ページが出ているときに閉じた場合だけ同じように動く。隠した作品、ログインや
    サーバーの切り替えで閉じたときは棚を動かさない。
- 起動すると、読みかけの本の前回のページを、棚を経由せずに開く。
  - 選ぶ規則は `BookqCore.ResumeOpenTarget.resolve`: 端末の記録のうち未読了で `ts` が最大の本。
    非表示の本、控えた木に無い本、画像の無い章が混じる本は飛ばして次を見る。同じ `ts` は
    パスのバイト列が小さい方。隣の巻と続けて表示する本は、その巻のどれかが非表示なら飛ばす。
  - 開くかどうかは `AppModel.bookToResume` が決める。サインインの情報が無い、このアカウントの
    非表示の一覧の控えが無い（圏外でも `failOpen` は使わない）、ペア読書の続きの控えがある
    （`PairStore.hasSeat`）、のどれかなら棚のまま。
  - 開くのはプロセスの最初の `boot()` だけ。`openReader` を `.ready` と同時に入れ、サーバーの
    応答は待たず、下からせり上がる動きも付けない。棚に戻して終えたことは覚えない。
- `openReader` は、ログインが切れても残り、同じアカウントで戻れば同じ本に戻る。続けて次の巻へ
  進んでいれば、切れたときに読んでいた巻に戻る（`AppModel.readerReads`。読んでいる間は
  `openReader` を書き換えない。別の名前は別のリーダーになる）。開いたときの
  サーバー（origin）とアカウントの組（`ReaderOwner`）を覚え、`didLogin()` と
  `serverURLChanged()` で別の組になっていれば閉じる。切り替えの後に閉じるリーダーは、
  次のアカウントの記録に位置を書かない（`ReaderSession.saveNow`）。
- リーダー表示中はツリーのポーリングを止める。foreground 復帰時は token refresh →
  画像スコープ確認 → 非表示の一覧の取得 → `progress.syncWithServer()`（single-flight。起動時も
  一覧の取得が先。`AppModel.syncPositions`）。サーバーの位置は最新の
  1 件だけでなく、フォルダごとに端末より新しいものを全部取り込む。ただし、残り 1 ページの
  位置で、隣の巻にもっと新しい位置があり、この端末に記録の無いものは取り込まない
  （見開きで読み終えた巻もこの位置になり、サーバーの位置からは区別できない。取り込むと、
  読み終えた巻が 1 冊ずつ「続きを読む」に戻る）。開いたままのリーダーは、自分がめくって
  いなければ保存しない（`ReaderSession.isUnmoved`。回転で見開きの先頭ページに移っただけの
  ときも、記録した後にページ数が変わった本を開いただけのときも同じ。「最初から読む」や
  「戻る」で開いたときは保存する）。別の端末で進めた位置を、置いてあっただけのページで上書きしないため。
- ライブラリ先頭: 「続きを読む」棚（`continueShelf`、カード `resume:<path>`、
  新しい順に最大 12 件。読み終えた章は同じ作品の新しいカードにまとめ、読みかけの
  作品は親フォルダが同じでも別カード。非表示ルートとツリーに無いものは除外）→
  「すべての作品」`N 件` → グリッド。
- 読了の判定は棚・シリーズヘッダ・タイル・ダウンロードで 1 つ
  （`BookqCore.ReadingProgressMath.isFinished`）。保存するページは再開するページ
  （めくって着地したときは見開きの先頭）なので、表示していた見開きの最後のページを
  `lastVisible` として端末内の記録だけに残し（サーバーには送らない。同じ位置では
  大きくなる方向にだけ更新する）、最後のページが表示されたかで判定する。
  `lastVisible` の無い記録（サーバーの位置、旧版の記録）は保存ページで判定する。
- ブラウズの面（オンラインは木そのもの、オフラインは木 + ダウンロードの記録から
  合成した節）は `LibraryStore` が 1 回作って持ち続ける。`BookqCore.BrowseIndex`
  がフォルダを合成パス（`ServerPathMap`、バイト列で比べる）で引けるようにし、
  `node(at:)`・階層の一覧・self タイル・フォルダ名検索はそこから答える。
  `leafPaths(under:)` の答えもパスごとに一緒に持つ（タイル・棚・シリーズ見出し・
  検索結果が描画のたびに呼ぶため）。以前はオフラインの間、呼ばれるたびに記録の数
  だけ木を辿って面を作り直し、葉のメモもしていなかった。
  - 捨てるのは、木が変わったとき、`offline` / `online` を差し替えたとき、オンラインと
    オフライン（接続中を含む）が切り替わったとき。オフラインの間は
    `OfflineStore.recordsRevision`（記録が変わるたびに増える）を見て、面に表れる
    変化（使える記録の増減、フォルダ・ページ名・表紙の変化。バイト列で比べる）の
    ときだけ作り直す。章を開くたびの `touchRead`（`lastReadAt` だけ）では作り直さない。
  - 考え方は ai/ios-reading-ux-rewrite の `BrowseIndex` と
    ai/ios-reading-experience-rewrite（b1d5b0fb）の `recordsRevision` から取り入れた。
    相手の欠点（`touchRead` のたびの索引と全セルの作り直し）は持ち込んでいない。
    古い答えを返さないことは `LibraryStoreTests` の `testOfflineSurface…` /
    `testOnlineOfflineSwitchRebuildsSurface` / `testTreeChangeWhileOfflineRebuildsSurface`
    で、索引が `BrowseModel` と同じ答えを返すことは `BrowseIndexTests` で確かめる。
- グリッド（`Browse/BrowseGrid.swift`）は UICollectionView + diffable data source。
  セルの中身は従来の SwiftUI（`BrowseTileCell` / `SelfTileCell`）を
  `UIHostingConfiguration` で載せ、棚・シリーズヘッダ・見出しも先頭のセルに入る。
  - 以前の行分割 `LazyVStack` は、項目が増減するたびに `.id(items)` でグリッドごと
    作り直していた（#390 の「タップが右隣に届く」対策。`.searchable` 配下の
    `LazyVGrid` でセルの当たり判定が描画位置とずれた）。いまはセルの枠を UIKit が
    決めるので当たり判定は枠そのもので、作り直しは要らない。項目 ID は
    `folder|<ServerPath.key(path)>` / `self|<…>`（検索結果は節 ID を前置）で固定。
    ASCII のパスはそのまま、NFC と NFD の綴りは別の ID になる（生のパスの ID では
    重複として片方が落ちていた）。
  - 更新は、ID の並びが変わったときだけ新しいスナップショットを当て（残るセルは
    移動するだけ）、同じ ID で表示内容（名前・表紙・子の数・メタデータ）が変わった
    項目だけ `reconfigureItems` で同じセルのまま設定し直す。`reloadItems` は使わない
    （押している指の下でセルが差し替わる）。進捗・ダウンロード・可視性・接続状態の
    変化はセル自身がストアを観測して描き直すので、コレクションビューには触れない。
    接続状態はセルが `OnlineStatusStore` を観測し、その値を
    `LibraryStore.tileUnavailable(…, isOnline:)` に渡して灰色にするかを決める
    （接続状態だけが変わったとき `LibraryStore` は何も publish しないので、
    以前は表示中のタイルが接続が切れても灰色にならなかった）。
  - タップは SwiftUI の `Button` のまま（ジェスチャなので、タイルから始めた
    ドラッグはスクロールになる。セル全体を覆う UIButton は `touchesShouldCancel`
    で取り消されない）。UIKit の選択は切ってある。
  - セル幅は端末のピクセルに切り捨て、列 × 幅 + 間隔が必ず幅に収まる
    （`BrowseGridGeometry`。丸めで 1 列減る幅が無い）。
  - セルの中（`UIHostingConfiguration`）からの提示には頼らず、一部ダウンロード
    済みの「続き / 削除」ダイアログは `OfflinePartialPromptAction` で階層のビューに
    渡して、そこから出す。環境オブジェクトとズーム遷移の名前空間はセルごとに
    注入する（タイルからリーダーへの拡大遷移はセルの中でも効く）。
  - SwiftUI は自分の ScrollView しかナビゲーションバーに知らせないので、
    グリッドは自分をナビゲーション項目の content scroll view に登録する。これが無いと
    下層の「この階層を検索」（引き下ろすと出る）が出せない。
- 表紙の先読み: 表示中の範囲の先 3 行（逆方向に 1 行）の表紙を、近い順に
  `ImagePipeline.prefetch` に渡す（`BrowsePrefetchPlan`、レイアウトのたびに計画し、
  同じ内容なら送らない）。リクエストはセルと同じ `BrowseCover`（表紙の寸法・URL・
  `RemoteImageView.imageRequest`）で組み立て、セルは `decodeSize` で同じ寸法を渡す
  ので、先読みしたデコードがそのままセルのキャッシュヒットになる。リーダー表示中と、
  グリッドがウィンドウから外れている間（リーダーのカバーや押し込んだ階層の下）は
  先読みしない（パイプラインの先読みの集合は 1 つで、リーダーのページや押し込んだ
  階層のグリッドが置き換える）。その間に送った集合は置き換えられたものとして扱い、
  ウィンドウに戻ったとき（`didMoveToWindow`）とリーダーが閉じたとき
  （`AppModel.readerPresentedChanges`。閉じたことで走る更新はこの報告より先に
  来ることがある）に、範囲が同じでも送り直す。以前は同じ範囲なら送らなかったので、
  リーダーを閉じた後や下の階層から戻った後は 1 行動かすまで先読みが無く、
  外れた階層の表紙の先読みも取り続けていた。
- 引き下ろして更新（各階層）と、⋯ メニューの「再読み込み」（`AppModel.reloadLibrary`）:
  サーバーにライブラリを調べ直させてから
  （`POST /api/v1/index/refresh`。断られても続ける。オフライン中は、先に木を取ってみて、
  サーバーが戻っていたときだけ頼む）、木を差分ではなく丸ごと取り直し、
  可視性も取り直す（`LibraryStore.reload`）。サーバーが読み直すのは、開いている階層だけでは
  なく蔵書全体。3 秒ポーリングなどの読み込み中に引いたときは、それが
  終わるのを待ってからもう一度取り直す（その読み込みは変更より前に出ていた
  かもしれない）。可視性も同じで、引く前に出ていた GET では済ませない
  （`refresh(afterChange: true)`）。
  - うまくいかなかったときは下のトーストで知らせる（`LibraryStore.Rescan`）。黙っていると、
    何も変わらなかったときと見分けが付かない。断られたか木が取れなければ「蔵書を読み直せません
    でした: 理由」、60 秒待っても（途中のプロキシが先に切ったときも）答えが無く、木は取れたなら
    「まだ読み直しています。終わると棚に出ます」。サーバーは途中で切られても最後まで読み直し、
    見つけた作品は 3 秒ごとの取得で棚に出る。答えが無いだけではオフラインにしない
    （`BookqAPI.send` の `hidesFailure`）。つながらなければ、続く木の取得で分かる。
  - 差し替えた作品の表紙も新しくする。URL は変わらないので、引くたびに 1 回だけ ETag で確かめ、
    変わっていれば画面の表紙をその場で差し替える（下の「ETag の再検証」）。確かめるのは新しい木が
    届いてから。先に確かめると、消えた巻を含むシリーズの合成表紙が、木が届くまで穴あきになる。
- 検索を閉じるとルートのスクロール位置に戻る。検索中はルートのグリッドが外れるので、
  外れるときに表示中の項目の ID と、その上端と画面上端の距離を記録し
  （`BrowseScrollAnchor`。位置番号は使わない）、作り直したグリッドで最初に残っている
  項目を同じ距離に置く。幅が決まるまでは復元を保留する。記録はアカウント・サーバー
  （`host|email`）ごとで、切り替え・ログアウトで消える。レイアウト切替と画面幅の変化
  （回転など）でも同じ仕組みで位置を保つ。
- タイル: 2:3 カバー + 下端の進捗バー、題名、親名、44pt のダウンロードボタン。
  長押しメニューは 読む / 最初から読む / ダウンロード・削除・停止 / 非表示・表示。
  「読む」は、階層ならシリーズヘッダの主ボタンと同じ巻を開く（`SeriesHeader.opening`）。
  削除は、ダウンロード画面と同じ確認（「題名 巻」を削除しますか？ と消える容量。
  `offlineDeleteConfirmation`）を挟む。グリッドのセルは UIKit がホストするので、確認は
  階層・検索の画面が出す（`OfflineDeletePromptAction`）。消す作品に書き込むダウンロード
  （同じパス・その下・範囲を含む上のパス）が走っている間は、どの経路（長押しメニュー・
  丸ボタンの一部ダウンロードのダイアログと 2 回タップ・ダウンロード画面）の削除も
  `OfflineStore.delete` が断り、「ダウンロード中のため削除できません」と知らせる。
  タイル/リスト/カード切替（永続化）、マルチサムネ、単一子 flatten、self-tile は従来どおり。
- シリーズヘッダ（`seriesHeader`）: 直下に作品がある階層の先頭。「N 冊」/「全 N 話」、
  読了数、主ボタン（`seriesPrimaryBtn`）は読み具合で変わる。読みかけの巻があれば
  「続きから読む (<leaf> p.N)」（いちばん新しいもの）、まだ 1 冊も読んでいなければ
  「読み始める (<最初の巻>)」、読み終えた巻があり読みかけが無ければ「次を読む
  (<最後に読み終えた巻より後の、最初の未読の巻>)」（後ろに無ければ全体で最初の未読の巻）、
  全部読み終えていれば「最初から読む」（`SeriesHeader.primary`）。先頭から探さないのは、
  端末に残る位置が新しい 50 件までで、前の巻が未読に見えることがあるため。
- 壊れた巻（`LibraryStore.isBroken`、`BrokenVolumeCheck`）: ツリーは、開けない書庫と
  PDF、画像の入っていない書庫、いまだけ読めない書庫を、どれも中身の無いフォルダとして
  返す（`BrokenVolumes.candidates`）。そのうち、`/api/v1/works` に `pages: 0` で載り、
  `/api/v1/book` が 404 を返したものだけを壊れた巻とする。問い合わせるのは候補がある
  ときだけで、ツリーが変わったとき・引き下げたとき・回線が戻ったとき・全表示モードに
  替えたときの 1 回ずつ。答えが無い間は判定を変えない。通常モードでは隠した巻のことを
  サーバーに聞かない。
  - 全ページが端末にある巻（手動・自動を問わない）は、壊れた巻として扱わない。一部だけでは
    壊れた巻のまま（残りのページはもう取れない）。圏外では、ほかの巻と同じく一部だけの写しでも読める。サーバーには
    どの巻のことも聞いておき、端末の写しは表示のたびに見る。写しがそろったり上限で
    消えたりすると、聞き直さずに表示が変わる。
  - 全ページの写しがある巻には、棚の木（`LibraryStore.browse`）でページ名を補う
    （`BrokenVolumes.fill`）。タイル・検索結果・冊数・「次を読む」・続けて読む並び・自動保存の
    「次の巻」は、これで普通の巻と同じになる。`LibraryStore.tree` はサーバーが返したまま。
    圏外では一部だけの写しにも補うので、総ページ数と読書位置は変わらない。
  - 木に無い章（壊れた書庫の中のフォルダ）はリーダーがページ一覧を聞く。サーバーは壊れた
    ファイルに 200 の空、その中のフォルダに 404 を返す。どちらも全ページの写しがあるとき
    だけ端末のページ名で開く（`ReaderSession.listing(forLeaf:)`）。判定が届く前も同じ。
  - 一覧が失敗したとき（時間切れ・5xx・圏外）は、1 ページでも端末にあれば、ダウンロード時に
    控えた全ページ名（`LeafRecord.names`）で開く。端末に無いページは「読めない」表示になる。
    端末にあるページだけを並べると総ページ数が減り、その長さで読書位置を上書きしてしまう。
  - 一覧と検索結果では元の場所に残り、名前の下に「ファイルが壊れていて開けません」が
    出て、押せない。続きを読む棚のカードは、ページ数の代わりに同じ文を出す。ほかの
    入口から開いても `AppModel.openWork` が同じ文を知らせて止める（通常モードで隠れて
    いる作品なら何も出さない）。シリーズヘッダの冊数と主ボタンには数えない。
- 並べ替え（⋯ メニューの「並べ替え」。全階層で共通、`AppConfig.browseSort` に残る）:
  - 「題名（読み順）」（既定。五十音順、数字は大きさ、英字の題名はかなの読み）、
    「届いた順」（配下の本の `added` の最大値）、「読んだ順」（配下の読書位置の時刻の最大値）。
    時刻の無いフォルダは末尾で題名順、同じ時刻は題名順、題名も同じならパスのバイト順
    （`BookqCore.BrowseSort`）。題名の空白と記号は数えないが、数字と数字の間では区切りに
    なる（「1・2の三四郎」は 12 ではない）。
  - 読みは端末に控え（`book-facts/<サーバーとアカウント>/readings.json`、`-uitestReset` で
    消える）、起動した直後の画面から前回の読みで並べる。控えが無い初回は、読みができるまで
    サーバーの順のまま。読みのまだ無い新しい名前は、できるまで末尾に置く。
  - 並びは `LevelOrders` が階層ごとに控え、フォルダの一覧・時刻・読みのどれかが変わった
    ときだけ並べ直す。描き直し（読書位置の保存など）では並べ直さない。
  - 並べるのはその階層のフォルダだけで、「このフォルダを読む」のタイルは最後に残る。
    検索結果と続きを読む棚の順は変えない。最上位以外で、画像だけのフォルダ（巻）が直下に
    ある階層は、どれを選んでもサーバーの順（巻の順）のまま。
  - `added` は `/api/v1/works` にしか無いので、「届いた順」を選んだときと、その間に新しい木
    （304 以外）が届いたときに 1 回ずつ読む（`ArrivalDates`）。読めなかった分は次に木の取得が
    成功したときに読み、それまでは前に読んだ時刻で並べる。フォルダごとの時刻だけは
    `arrivals.json` にも控えて同期で読み、最初の画面から届いた順で出す。一覧の控えは
    `BookFactsStore` と 1 つを共有する（`KeptWorks`、サーバーとアカウントごと。読み書きと
    集計は主スレッドの外）。`added` が 0 以下の本は時刻なしで、前の控えに時刻があれば
    それを残す（サーバーは、蔵書のドライブが外れている間 0 を返す）。
    全表示モードの間だけ `?hidden=only` も読む。こちらは端末に書かない。通常モードでは、
    「隠す」を解いた作品が通常の一覧に載るまでの代わりにだけ使う。
- 検索: サーバーのメタデータ検索（作品）に、ツリーのフォルダ名一致（NFC・大文字小文字
  無視・最大 100 件、「フォルダ名で一致」節）を加える。読みだけの一致は、書かれたとおりの
  一致が使わなかった残りの枠に入れる。フォルダ名一致はオフラインでも
  使える（ダウンロード済みの枝のみ）。名前は読みでも当たる: `しおかぜ`・`ｼｵｶｾﾞ`・
  `shiokaze` のどれでも「潮風の町」が見つかり、濁点・空白・記号の有無は問わない
  （`TitleIndex`。下層の「この階層を検索」も同じ規則で、パスの一部でも当たる）。
  読みは `CFStringTokenizer` で作るので、辞書に無い読み（「夜汽車」の `よぎしゃ`）では
  当たらない。読みは起動ごとに 1 回と、知らないフォルダ名が現れたときに、主スレッドの外で
  作り直す（`TitleReadings`）。読みの無い名前は書かれたとおりの部分一致で答え、終わったら表示中の
  検索のフォルダ名一致だけを照合し直す。サーバーへ送る検索語は打たれたままで、
  サーバーの結果の順も変えない。作者・タグのチップはフォルダ名一致にも当てる
  （`BrowseModel.matchesFacets`、web の `nodeMatchesFilters` と同じ規則で `subtree_facets` を
  見る。キーの中は OR、キーの間は AND。facets の無いフォルダは、チップがあるときは外す）。
  作品の検索がどうなったか（`SearchModel.serverStatus`）
  で結果の画面を出し分ける。失敗（エラー、索引の作成待ちで諦めた）は「作品の検索に
  失敗しました」と「再試行」、オフラインで飛ばしたときは「オフライン: ダウンロード済みの
  フォルダ名だけを検索しています」を添え、「一致する結果がありません」は検索して 0 件の
  ときだけに使う。
- ダウンロード画面: 作品単位にまとめ、カバー・ページ数・サイズ・状態（完了 / 2/10 冊 /
  一部 N% / ダウンロード中 N%）。完了は作品の全巻がそろったときだけで、足りない巻が
  あれば冊数を出す（下の階層の番外編などは別の行なので数えない）。状態の隣に、誰が入れたか
  （「ダウンロード済み」「自動保存」「ダウンロード済み・自動保存」。`DownloadGroup.originText`）。タップで開く（シリーズヘッダの主ボタンと同じ巻）、スワイプで削除（確認付き。ダウンロード中の
  作品は削除の代わりに停止）、上部に合計容量。
- ツリー自動更新: web の fill-poll 相当（3s 間隔・active 時のみ、`?since=<gen>` 差分）。
  手動「再読み込み」は引き下ろして更新と同じ。何も変わっていない取得では棚を
  描き直さない（長押しメニューを開いている間に項目が作り直され、押した操作が失われるため）。
- 隠しルート: トップレベルでフィルタ + 「隠しルートを表示」トグル（web の 全表示 相当）。
  - `VisibilityStore.refresh()` の GET は同時に 1 本。3 秒ポーリング・オンライン復帰・
    判定待ちの画面遷移が同時に呼んでも、出ている GET を待って同じ結果を使う
    （以前は呼ぶたびに GET を出し、後から返った古い応答も `allowDownrev` でそのまま
    当てはめていた）。
  - GET が出ている間に状態が変わったら（保存、全表示の切り替え、再試行、引き下ろし、
    409、保存後の収束）、その GET が返ったあとに 1 回だけ取り直す（`afterChange`。
    何回変わっても 1 回）。保存の前に出た GET が保存の後に返ったときは、その応答を
    当てはめずに取り直す（非表示にしたフォルダが一瞬戻らない）。
  - アカウントが変わったら進行中の GET を取り消し、新しいアカウントの refresh は
    それを待たない。古い応答は当てはめない（以前からの `accountEpoch`）。
  - 保存したスナップショットにはアプリ側のスコープ（`host|email`）も書き、boot・ログインでの
    照合と起動時の復元はそれで行う。応答の `owner` はサーバーだけが計算できる ID なので、
    メールアドレスとは一致しない（以前は比べていたので、起動のたびに非表示の一覧を捨て、
    最初の GET の前に回線が切れると非表示の作品が見えていた）。
  - 全表示では、非表示のフォルダに「非表示」、その下に「上位フォルダが非表示」、上に
    「配下に非表示」の印を出す（web と同じ）。
  - フォルダ名の検索結果は、サーバーの結果と同じく描画のたびに照合し直す
    （`LibraryStore.isListed`）。
  - 考え方は ai/ios-reading-ux-rewrite（9e322b88）の 99d8fc28・4b8a5209 から取り入れた。
- 接続状態（`OnlineStatusStore`）: `MainTabView` が表示のたびに `start()` を呼ぶ。
  すでにオンライン（再ログインで作り直したとき）なら何もしない — 以前は接続中に
  戻して確認をやり直し、その間はオフラインの表示規則（ダウンロード済みだけ・
  灰色のタイル）が当たっていた。そのときの取り直し（`onlineRecovered`）は `.task` の分岐が、
  オフラインから上がるときは `onChange(of: online.state)` が行い、二重には走らない
  （ai/ios-reading-ux-rewrite 1c92a733 から）。

## 画像パイプライン（`Images/`）

- `ImagePipeline`（actor）。読み順はメモリ → オフライン保存ファイル → ディスク
  キャッシュ → ネットワーク。main スレッドではデコードもファイル I/O もしない。
- 同じ URL の取得、同じ `ImageRequest` のデコードはそれぞれ 1 本にまとめる。
  取得したばかりでディスクへ書いている途中の URL は、書き終わりを待ってディスクから読む。
  待っている全員がキャンセルし prefetch でもないときだけ下のジョブを取り消す。
  並列上限はネットワーク 6・デコード 3、priority の高い順。
- 読み込みの途中で接続先かアカウントが変わると、進行中の取得は `.cancelled` で終わり、
  `RemoteImageView`（表紙、ページ一覧、ペア読書、外部ディスプレイ）は新しい方で
  頼み直す。3 回続けて変わったら諦めて、ほかの失敗と同じ ⚠ にする（ペア読書では
  「再読み込み」も出る）。読み込み中の見た目のまま残さない。
- ImageIO で表示サイズに縮小デコード（`CGImageSourceCreateThumbnailAtIndex`）。
  デコード前にヘッダから画素寸法を読み、`AspectRatioStore`
  （`Application Support/bookq-aspect-ratios.json`、キーは `url.path` なので
  `/view` と `/image` を同一視。メモリ上は `ServerPathKey` でバイト列として比べ、
  ファイルの形式は変えていない）に記録する。記録は閲覧したページのパスで、
  アカウントごとに分けていないので、「画像キャッシュを消去」とログアウトで
  ファイルごと消す（`AspectRatioStore.removeAll`）。
- メモリは `ImageMemoryCache`（上限 min(物理メモリ/8, 384MB)、メモリ警告で破棄）。
  表紙（`/thumb/`・`thumb-sprite`。ページ一覧のサムネイルも含む）に 1/4、ページ
  （`/view/`・`/image/`）に残りを割り当て、別々の `NSCache` に入れるので、大きな
  ページが表紙を追い出さない（`BookqCore.ImageCacheClass` / `ImageMemoryBudget`）。
  ページ（`ImagePageKey`）ごとに、メモリにデコードがある URL を最大 6 つ控えておき、
  リーダーのページの仮の画像を探すのに使う（`largestOtherRendition`）。
- ディスクは `Caches/BookqImages/<sha256(scope) 先頭16>/<sha256(url)>`、1.5GB 超で 80% まで
  古い順に削る（書き込み 32 回に 1 回、裏で確かめる）。scope は `host|email` —
  アカウント・サーバーごとに分かれる。
- ETag の再検証: ディスクのファイルは、サーバーの ETag と最後に確かめた時刻を
  拡張属性（`dev.bookq.image.etag` / `.validated`）に持つ。置き換えは一時ファイルからの
  改名なのでバイトと ETag が一緒に入れ替わり、読み込みは 1 つの開いたファイルから
  両方を読む。ディスクから読んだバイトが 24 時間を過ぎていたら
  （`BookqCore.ImageRevalidationPolicy`）、そのバイトをすぐ返して表示し、裏で
  `If-None-Match`（Bearer 付き、`BookqAPI.imageFetch`）を送る。304 なら時刻だけ
  進め、200 で中身が変わっていればバイトを差し替えてから、その URL のデコード済みの
  画像を捨てる。画面に出ている表紙とサムネイルは、新しい絵が届くまで古い絵を残して
  その場で差し替える（`ImageRetry.replaced`、`ImagePipeline.isCurrent`）。リーダーのページは、
  読んでいる間に絵が変わらないよう、次に読み込むときから新しい画像になる。
  確かめるのはディスクから読んだときだけで、メモリに残っている画像は確かめない。
  例外は棚を引き下ろした後（`ImagePipeline.askAgain`）: それより前に確かめたバイトは、24 時間
  たっていなくても、次にディスクから読んだときに確かめる。画面に出ている表紙とサムネイルは、
  メモリから出ていても 1 回ずつ確かめる（`recheck`。答えが無かったものは、次に画面に出たときに
  もう一度）。オフライン保存した巻の表紙は、保存したファイルから出るので、保存し直すまで
  変わらない。
  viewer-rs は `/image`・`/view`・`/thumb` の 200 に ETag を付け、一致する
  If-None-Match に認証の確認のあと 304 を返す（`serve.rs` / `thumbs.rs`）。
- 再検証は URL ごとに 1 本、専用の 2 枠（表示の取得と枠を取り合わない）、同時に
  64 本まで。サーバーに届かなかったとき（通信エラー、501 以外の 5xx、401/403/408/429、画像で
  ない 200）は、再検証を全体で止める（30 秒から倍々で最大 15 分、
  `RevalidationBackoff`）。止めは積むときだけでなく枠を取った直後にも確かめるので、
  起動直後などに一度に積まれて枠を待っていた再検証も、止めのあとは送らずに捨てる
  （時刻は進めないので、次にディスクから読んだときにまた確かめる）。止めがかかって
  いるあいだに返ってきた失敗（同時に出ていたもう 1 本）は数えず、止めを伸ばさない。
  どの画像の取得でもサーバーが答えれば再開する。404 や 501（書庫を中のファイル名の違う版に
  差し替えると、前の名前の表紙がこれになる）は
  その画像についての答えなので、バイトを残して時刻を進める。ETag の無いバイトは
  再検証しない。本を開いてから読めなかったページのバイトも再検証せず、下の
  「デコードできないとき」のとおり表示の中で取り直す。裏の確かめは画面に出ないので、
  「再読み込み」の 1 回をそれに使うと、直ったページが出ない。
- 古いバイトのデコードが新しいバイトの結果を上書きしないよう、メモリキャッシュは
  URL ごとの版を持つ。取得の前に版を控え、差し替えで版が進んでいたら、そのデコードは
  呼び出し元には返すがキャッシュには入れない。
- 端末の中のバイトがデコードできないとき（`ByteSource`）: オフライン保存のファイル
  なら、そのファイルには触らず、ディスクキャッシュ → ネットワークの順に読み直す。
  ディスクキャッシュのバイトなら、そのエントリがまだ同じバイトのときだけ消して
  （`ImageDiskCache.removeIfUnchanged`。比べて消すのを書き込みと同じロックの中で行う
  ので、再検証が直したばかりのバイトは消さない）、ネットワークから 1 回だけ取り直す。
  取り直したバイトは普通の取得と同じくディスクキャッシュに入るので、オフライン保存の
  ファイルが壊れたページも、次からはディスクキャッシュから出る。読む元は先へ進む
  だけなので、1 回の読み込みでネットワークへ行くのは多くて 1 回。ネットワークの
  バイトがデコードできなければそこで失敗にする。そのバイトもヘッダが画像らしければ
  ディスクキャッシュに入るので、URL と ETag の組（ETag が無ければ URL だけ）を
  「サーバーのバイトがデコードできない」印としてプロセスの間だけ覚える（エポックが
  進めば捨てる。`ServerPath.key` で比べる）。同じ組のディスクのバイトがデコード
  できなくても、消しも取り直しもせずに失敗にする。印が無いと、リーダーの先読みが
  着地のたびにそのページを全量取り直していた。ETag の違うバイト（サーバーで差し
  替わった版）には印は効かず、上の回復の経路を通る。⚠ の再読み込み
  （`PageImageView.retry` / `RemoteImageView`）は印を外してから読むので、サーバーで
  直ったファイルは利用者の操作 1 回につき 1 回だけ取り直せる
  （`ImagePipeline.forgetUndecodable`）。リーダーのページは、その前に自動で 1 回
  取り直す（上の「読めないページ」）。本を開き直したときも印を外す。取り消された読み込み（デコードの枠を
  待つ間のキャンセルなど）は `.decodeFailed` にならないので、印も付けず、消しも
  取り直しもしない。
  `ai/ios-reading-ux-rewrite` の `evictUndecodableBytes`（866a38fb、バイトが同じときだけ
  消す）とオフラインの壊れたファイルの扱い（58dbe1e0）、`ai/ios-reading-experience-rewrite`
  の壊れたディスクのファイルからネットワークへ戻る考え方（ee2c7833）を、こちらの
  データジョブの形に合わせて入れた。
- 小さな絵のまとまり（`PreviewStore`）は、要求の URL を鍵としてこのディスクキャッシュに
  入れる。サーバーとアカウントごとの分離、使用量、消去、古い順の整理は画像と同じ規則に
  なり、世代（`ImageDiskGeneration`）も共有するので、消去より前に頼んだまとまりが後から
  戻ってくることはない。切り分けは `BookqCore.PreviewPack`（長さが合わないまとまりは全体を
  捨てる）。控えがあれば通信を待たずに使い、ETag を付けて 1 回だけ確かめる。202 は
  `Retry-After` 秒、応答なし・429・5xx は 1・2・4・8・16・30 秒（以後 30 秒ごと）待って
  頼み直し、ほかの 4xx は本を閉じるまで頼み直さない。パイプラインの枠は使わない。
  展開は main の外で、先読みの範囲を先に済ませ、最大 48 枚を持つ。一覧に見えている
  ページは、出たときと消えたときに知らせ、枚数で切らずに 1 回ずつ展開する（大きい画面の
  一覧は 48 枚より多く見せる）。ダウンロードを消して
  その巻の章の記録が 1 つも残らなくなれば、控えも消す（`PreviewStore.follow`）。
- `configure`/`reset` で epoch を進め、それ以前に始まったジョブの結果はキャッシュに
  書かない。設定画面に画像キャッシュの容量と消去がある。
- 消去（`ImageDiskCache.clear`）は世代を進めてから、ルートを `BookqImages.trash-<uuid>`
  に改名して消す。改名した時点でキャッシュは空として読まれ、削除の途中でアプリが
  終わっても、次の起動の最初の `configure` で残りを消し切る。書き込みは一時ファイルから
  改名で置き、その改名を世代の確認と同じロックの中で行うので、消去より前に取得を
  始めた画像の書き込みが消去のあとに戻ってくることはない。
- `?w=1600` の「速い層」は廃止（`/view` は jpg/png では原本を返すため二重取得になっていた）。

## 性能の計測（`Perf/`）

読書体験の要になる区間を、起動引数で有効にしたときだけ測る。考え方は
ai/ios-reading-ux-rewrite 9e322b88 の `PerfMonitor` / `PerfHUD`（実行時に有効にする
計測、signpost、HUD）と、ai/unity-ios-reader-poc 9ba8c545 の `poc/perf-fixture`
（決定的な合成 fixture と、前提が合わなければ止める検査）から取り入れた。

### 有効にする

- 起動引数 `-perfMonitor`（`-perfMonitor NO` なら無効）か、環境変数
  `BOOKQ_PERF_MONITOR=1`。プロセスにつき 1 回だけ読む（`PerfSwitch`）。
  ```bash
  python3 scripts/mac_lease.py run --device <udid> -- xcrun simctl launch <udid> dev.bookq.reader -serverURL http://127.0.0.1:8080 -perfMonitor
  ```
  実機は Xcode のスキームの Arguments に `-perfMonitor` を足す。
- 付けない通常の起動では `PerfMonitor.shared` が nil で、各フックは
  `PerfMonitor.shared?.…` の nil の確認 1 回だけになる。表示リンク・HUD・signpost・
  集計はどれも動かない。めくりの同期経路（`ReaderSession.turn`、ばねの 1 ステップ）に
  入るのはこの確認だけ。
- 認証・テスト用の経路とはつながっていない。Release でも有効にできる（利用者と同じ
  ビルドを測るため）が、資格情報の注入（`-testToken` など）と `-uitestReset` は
  `#if DEBUG` の中のままで、`PerfSwitch` はそれらを読まず、それらも `PerfSwitch` を
  読まない。9e322b88 では `-perfSession` を付けると Release でもテスト用トークンの
  注入と `-uitestReset` が効いた。その形は持ち込んでいない（`PerfMonitorTests`）。
  Release のシミュレータ向けビルドで、`PerfSwitch` / `PerfMonitor` のシンボルと
  `BOOKQ_PERF_MONITOR` の文字列は有り、`injectedTestToken` / `testSeed` /
  `uitestResetRequested` / `wipeUITest*` のシンボルと `BOOKQ_TEST_TOKEN` /
  `BOOKQ_UI_TEST_RESET` の文字列は無いことを `nm` と `grep -a` で確かめた。
  後者は CI が `scripts/ios-release-hooks-check.sh` で毎回確かめる（上の
  「テスト用のトークン注入」の段落）。

### 測る区間

| 区間（HUD の名前） | 始まり | 終わり |
|---|---|---|
| めくり（`turn`）— 入力への応答 | タップ・キー・VoiceOver は `ReaderSession.turn` に入った時刻。スワイプは指を離した時刻（`PageCurl.dragEnded`、帯では `scrollViewWillEndDragging`。着地が別の spread のときだけ） | 行き先の spread の全ページのビットマップ（仮のサムネイルは数えない）がビューにあり、そのどれかが画面内に入った最初のフレーム。着地は含まない（紙が平らになるまで約 0.4 秒。帯では、タップ・キー・VoiceOver はばねの着地、約 0.25 秒、スワイプはページングの減速の着地） |
| 開く（`open`） | 作品を開くタップ（`AppModel.openWork` の入口。オフライン・非表示の判定を含む） | 開いた spread の全ページが画面に出た最初のフレーム |
| 表紙（`cover`） | ブラウズのセルが現れる（`collectionView(_:willDisplay:)`） | そのセルの表紙が画面に出た最初のフレーム（`RemoteImageView` が画像を置いたあと） |
| hitch（`hitch`） | — | 表示リンクの 1 フレームが、ディスプレイが約束したフレーム長の 1.5 倍以上かかったもの。標本はそのフレームの長さ。合計の遅れをフレームの時間で割った ms/s も出す。件数は起動からの累計で、棚の表示や本を開く間も含む。めくりの間だけの件数は `turning`、その間に数えたフレームの数は `turnFrames`（めくる入力から帯の着地まで、指で帯を動かしてから着地まで） |

- 「最初のフレーム」の時刻は、変化を置いたあとの最初の表示リンクのコールバックが
  準備するフレームの提示時刻（`targetTimestamp`）。めくりのばねの中で行き先が画面に
  入ったときは、そのコールバックのフレーム。コールバックが遅れて `targetTimestamp` が
  もう過ぎているときは、同じ周期で今より後の最初のリフレッシュにする
  （`FramePresentation`。負荷の高いシミュレータでは、遅れたコールバックの
  `targetTimestamp` がタップより前になり、めくりがすべて無効になっていた）。
  フェードイン（0.15 秒）は始まったフレームで数える。横向きの隣ページ表示
  （`landscapePeek`）では行き先が最初から余白に見えているので、warm のめくりは
  次のフレームで終わる。
- 紙がめくれている間は、行き先のページが重ねた絵の中に 1pt 以上見え、そのテクスチャが
  あることを「画面内」とする（`PageCurl.shows`）。下の帯は最初から行き先にいるので、
  それで判定すると必ず入力の次のフレームになってしまう。
- 帯を組んだ直後（`layoutStrip` の最後）にも開くの終わりを判定する。その前に帯の
  中の spread のページの frame を決める（`pagerScrollView.layoutIfNeeded()`。計測が
  有効なときだけ。決めなくても同じレイアウトパスの中で決まるので、出るフレームは
  変わらない）。開くページがメモリにある作品（閉じてすぐ開き直したとき）は
  `configure` の中で同期に描かれ、あとからページが届いたと知らせる呼び出しが来ない
  ため。frame が `.zero` のまま判定していたころは画面外と見なされ、open が 15 秒後に
  timedOut になるか、最初のめくりまでの時間が open として記録されていた。
- warm / cold: 始まった時点で画像が手元にあったか（めくり: 行き先のビットマップが
  もうビューにある。表紙: メモリキャッシュにある）。cold は取得かデコードを待った。
  数 ms の warm と数百 ms の cold を混ぜないよう、分けて p50 / p95 を出す。
- 終わりまで行かなかった区間は捨てるが、数える（遅い入力ほど分布から消えて速く
  見える偏りを避ける）: superseded（次のめくり・ジャンプが来た）、hidden（表紙が
  出る前にセルが画面外へ）、closed（リーダーを閉じた）、interrupted（アプリが前面を
  離れた）、timedOut（15 秒以内に出ない、または出たフレームが 15 秒より後）、
  overflow（同時に 256 を超えた）、invalid（時刻がおかしい）。
- 区間の対応付け・捨てる規則・百分位（nearest-rank。補間しない）は BookqCore の
  `PerfRecorder` / `PerfSummary` / `FrameHitchDetector` / `FramePresentation` /
  `PerfReport`（`PerfMetricsTests`）。百分位は指標ごとに直近 2048 件、件数は全件。
- アプリ側の印は最小限: `ReaderSession.turn` と `close`、`ReaderPagerController`
  （`PerfReaderProbe` として spread のビットマップと画面内かを答え、ページが届いた・
  帯を組んだ・帯が動いた・スワイプを離したときに知らせる）、`BrowseGrid` の
  `willDisplay` / `didEndDisplaying`、`RemoteImageView.present`、`AppModel.openWork`。

### 出力と見方

- HUD: 画面左下の小さな別ウィンドウ（タッチは下へ素通りし、アプリのレイアウト・
  セーフエリア・ステータスバーに関わらない）。めくり・開く・表紙・hitch の件数、
  p50、p95（ms）、warm / cold、捨てた数と、環境（リフレッシュレート・発熱・
  低電力モード）。0.5 秒ごとに、変わったときだけ、ページが滑っていない間に
  書き換える（書き換え自体がコマ落ちになるため）。アクセシビリティ
  識別子は `perfHUD`、value は機械可読の要約
  （`turn:n=…,p50=…,p95=…,warm=…,warmP95=…,cold=…,coldP95=…,drop=…,drop.<理由>=…;open:…;cover:…;hitch:…,msPerS=…,turning=…,turnFrames=…;env:hz=…,thermal=…,lowPower=…`）。
- ログ: 5 秒ごと（変わったとき）と前面を離れるときに、同じ要約を
  subsystem `dev.bookq.reader`・category `perf` の notice で出す。
  ```bash
  xcrun simctl spawn <udid> log stream --level info \
    --predicate 'subsystem == "dev.bookq.reader" AND category == "perf"'
  ```
- Instruments: os_signpost の区間 `PageTurn`（入力の種類 `command` / `swipe`）、
  `ReaderOpen`、`CoverShown`（`warm` / `cold`）と、イベント `Hitch`（長さ）。
  Instruments の「os_signpost」インストゥルメントで subsystem `dev.bookq.reader` を
  選ぶ（Logging テンプレートにも入っている）。区間の終わりには結果
  （`warm 12.3 ms`、`dropped superseded` など）が付く。Instruments の区間は変化を
  載せたフレームのコールバックの時点で閉じるので、HUD の値（そのフレームの
  提示時刻まで）より最大 1 フレーム短い。描画側の遅れと実際の提示は、同じ記録に
  Animation Hitches を重ねて確かめる。
- 計測の影響: 有効な間は表示リンクが 120Hz を要求し続け（ProMotion が下がらない）、
  HUD が書き換わる。数値は有効にした状態どうしで比べる。シミュレータの数値は Mac の
  負荷に引きずられ、実機の代わりにはならない。

### 自動での測り方と fixture

- `BookqUITests/PerfUITests` が `-perfMonitor` で起動し、作品を開いて、左タップで
  進み、右タップで戻り、スワイプで進み、HUD の要約を読む。CI（3 ページの fixture）では
  スモークテストで、開くとめくりが数えられたこと（標本か捨てた数）だけを確かめ、
  時間は検査しない。漫画らしいライブラリに向けると計測になり、要約が
  `PERF_SUMMARY …` としてログに出て xcresult にも添付される（`TURNS` 回進み、その
  半分戻り、`SWIPES` 回スワイプで進む。入力が最後の巻の終わりを越えると
  終わりの面に吸われるので、ページ数に収まるように選ぶ）:
  ```bash
  TEST_RUNNER_BOOKQ_UI_TEST_SERVER_URL=http://127.0.0.1:8112 \
  TEST_RUNNER_BOOKQ_PERF_DRILL='長編' TEST_RUNNER_BOOKQ_PERF_WORK='長編/第1巻' \
  TEST_RUNNER_BOOKQ_PERF_TURNS=20 TEST_RUNNER_BOOKQ_PERF_SWIPES=10 \
    python3 scripts/mac_lease.py run --device "iPhone 17" -- xcodebuild test -project ios/Bookq.xcodeproj -scheme Bookq \
      -destination 'platform=iOS Simulator,name=iPhone 17' \
      -only-testing:BookqUITests/PerfUITests
  ```
- めくりのコマ落ち: `scripts/ios-perf-turns.sh <蔵書> <シミュレータの UDID>`。
  蔵書は下の fixture。Release の最適化のままビルドし、`長編/第1巻` を 1 ページ目から
  開いて左端を 14 回・右端を 7 回、0.5 秒間隔で叩く計測を 3 回行う
  （`PerfUITests/testFrameDropsWhileTurning`）。3 回とも 21 回のめくりを数え、
  `8 / 24` で終わり、`turning` が 0、`turnFrames` が 210 以上なら終了コード 0。
  蔵書が違えば 2、Mac の 1 分平均の負荷が 5 分待ってもコア数以下に下がらなければ
  測らずに 3、それ以外は 1。サーバーは自分で起動して止め、シミュレータは作りも
  消しもしない（止まっていれば起動する）。入っている Bookq は計測用に置き換わり、
  サインイン・接続先・設定・ダウンロードは消える。
  めくっている間にテストから画面の要素を読むと、アプリのメインスレッドが 35〜50ms 止まり、
  それがコマ落ちに数えられる。叩く補助（`Fingers`）は、縦向きでは要素を読まない。
- めくっている間にさせないこと（どれも計測でコマ落ちになっていたもの）:
  - 棚の描き直し。読んだページはめくって 0.5 秒後に保存するので、続けてめくると次のめくりと
    重なる。リーダーが棚を覆っている間、`ReadingProgressStore` は棚に伝えず、ページが
    2 秒止まったとき（`ReaderSession.shelfDelay`）と、アプリを離れるとき・閉じるとき
    （`flush`）にまとめて伝える（`tellShelf`）。`entries` そのものはすぐ変わる。自動保存の
    計画（`AutoKeeper`）も同じ合図で立て直す。`ShelfWhileReadingTests`。
  - 読書位置の書き込み。同じ保存で全件を JSON にして UserDefaults へ書くと、1 回目は
    最大 14ms かかり、2 回目のめくりの出だしに重なった。リーダーが棚を覆っている間は、直列の
    キュー（`ReadingProgressStore.aside`）で書く。閉じるとき・アプリを離れるとき・
    読み直すときは、書き終わるのを待つ（`settle`）。`ShelfWhileReadingTests`。
  - ページの部品作り。同時に要る 6 面分を、本を開くときと向きを変えたときに作っておく
    （`ReaderPagerController.fillPool`）。見開きでは、1 ページだけの面にも 2 ページ分持たせる。「再読み込み」などの失敗の表示は、失敗したページに
    だけ付ける（`PageImageView.showOrHideFailure`）。
  - ステータスバーの出し入れ。iPad ではウインドウの中の高さが変わり、裏の棚もナビゲーション
    バーごと並べ直しになる。最初のめくりでクロームと同時に隠すと、2 フレーム目に 11〜14ms の
    仕事が重なった（60Hz の 1 フレームは 16.7ms）。ページが 0.2 秒止まってから隠す
    （`ReaderSession.barsDelay`）。`ShelfWhileReadingTests`。
- 決定的な fixture: `scripts/ios-perf-fixture.py`（依存は `uv` のスクリプト
  メタデータで Python 3.12・Pillow 13.0.0 に固定）。1200×1700 のグレースケール JPEG
  で、コマ枠・スクリーントーン・集中線・吹き出しを、パスの sha256 から作った種で
  描く（Python の `hash()` は使わない）。`長編/第1巻..第3巻`（24 ページ × 3）、
  `短編`（12 ページ、7 ページ目は見開き）、`作品01..作品24`
  （表紙用に 1 ページずつ）の 108 ファイル・約 56MiB。
  ```bash
  uv run scripts/ios-perf-fixture.py /path/to/empty-dir     # 作って検査
  uv run scripts/ios-perf-fixture.py --check /path/to/tree  # 既存の木を検査
  ```
  全ファイルのパスと sha256 から作った digest が、スクリプトに固定した値と一致しな
  ければ終了コード 2 で止まる（別の Pillow・libjpeg・Python で作った木で測った数は
  比べられない）。digest は macOS arm64 で固定した。意図して変えたときは
  `--print-digest` で作り直して固定し直す。

### コマ落ちの結果の読み方

シミュレータでめくりのコマ落ちを測ると、Mac を操作している間だけ落ちることがある。
操作していない間の 0 件は、直った証拠としては弱い。

直す前の main（`0f2bba0d`）を iPad Pro 13-inch (M5) のシミュレータで測った結果
（2026-12-30、1 回は 21 回のめくり）:

| Mac の状態 | 1 フレーム落ちた回 |
|---|---|
| 操作中 | 3 回中 2 回 |
| 操作していない | 6 回中 0 回 |
| 操作せず、CPU を 8 本使う（負荷 10.9。記録用のコードを足した版） | 3 回中 0 回 |

落ちた原因は、1 フレーム 16.7ms のうち 11〜14ms を使う処理だった（上の「めくっている間に
させないこと」のステータスバーと読書位置）。
この処理は、操作していない間も毎回動いていた。
操作していない間は残りの時間で間に合い、操作中は間に合わないことがあった。

直しを確かめるときは、次のようにする。

- 直す前と後の Release ビルドを、Mac を操作している間に 1 回ずつ交互に測って比べる。
  直す前の版でも落ちない回があるため、直した版の数回の 0 件だけでは決めない。
- シミュレータは先に起動し、負荷が下がってから測る。
  止まっていたシミュレータを測るたびに起動したときは、負荷が 50〜87 まで上がり、結果を
  判断に使えなかった。
- 始める前に `pgrep -x xcodebuild` で、ほかのテストが動いていないことを確かめる。
  同じシミュレータを別の作業のテストが使っていると、計測が途中で止められる。
- 落ちたら、すぐに端末のログから時刻を読む。
  約 15 分後には読めたが、1 時間半後には残っていなかった。
  ```bash
  xcrun simctl spawn <udid> log show --signpost --last 15m --style compact \
    --predicate 'subsystem == "dev.bookq.reader"' | grep -E 'Hitch|PageTurn'
  ```
  `Hitch` の時刻を直前の `PageTurn`（`begin`）と比べると、何回目のめくりの何 ms 後に
  落ちたかが分かる。
  本を開く前の `Hitch` は、めくりとは関係が無い。

### 測った値（2026-12-18、シミュレータ）

iPhone 17 シミュレータ（iOS 27.2、60Hz）、Debug ビルド、`viewer-rs`（debug ビルド、
TEST_MODE、127.0.0.1）、ライブラリは 1200×1700 の JPEG の漫画らしい合成ページ。
`PerfUITests` で 27 ページの巻を開き、左タップで 24 回進み、右タップで 12 回戻り、
スワイプで 10 回進んだ（入力の間隔は約 1 秒）。ホストは他の作業で load average が
400〜900 あり、hitch と表紙の時間はその影響を強く受けている。シミュレータの値で、
実機の代わりにはならない。

| 区間 | 件数 | p50 | p95 | 備考 |
|---|---|---|---|---|
| めくり | 46（warm 46、cold 0、捨てた 0） | 15.8 ms | 16.0 ms | 約 1 フレーム。入力から行き先が映り始めるまでで、着地ではない。1 秒間隔では先読みが間に合い、全件 warm |
| 開く | 1 | 248 ms | — | |
| 表紙 | 7（cold 7） | 5211 ms | 5217 ms | `-uitestReset` で端末のキャッシュを消し、サーバーも初回の `/thumb` 生成 |
| hitch | 91 | 34.5 ms | 148.8 ms | 116.5 ms/s、最大 2864 ms |

同じ条件で別の巻（23 ページ）を測った回では cold のめくりが 4 件あり、p50 166 ms・
p95 749 ms だった（その回は入力が巻の終わりを越え、読了カードに吸われた入力が
あったので、全体の件数は比べない）。

`scripts/ios-perf-fixture.py` の木（digest `7795c54c…`）で、`長編/第1巻`（24 ページ）を
左タップ 20 回・右タップ 10 回・スワイプ 10 回（load average 約 470）:

| 区間 | 件数 | p50 | p95 | 備考 |
|---|---|---|---|---|
| めくり | 40（warm 40、cold 0、捨てた 0） | 15.8 ms | 15.9 ms | |
| 開く | 1 | 149 ms | — | |
| 表紙 | 29（warm 16、cold 13） | 31.8 ms | 1387 ms | warm p95 33 ms、cold p50 432 ms・p95 1388 ms |
| hitch | 104 | 34.4 ms | 139.4 ms | 58.6 ms/s |

1 秒に 1 回ほどのめくりでは先読みが間に合い、どの回も入力の次のフレームで行き先が映り始めた（ばねの着地はその約 0.25 秒後。紙のめくりを入れる前の、帯が滑るめくりでの計測）。
cold のめくりを測るには先読みより速くめくる必要があり、XCUITest の入力の間隔
（約 1 秒）ではほぼ起きない。実機で指で速くめくるときに測る。

紙のめくり（`paperPageTurn` オン）では（2026-12-25）、同じ木と同じ操作を iPhone 18 Pro シミュレータ（iOS 27.2、60Hz、
Debug ビルド、load average は直近 1 分で 10、5 分で 46）で測った値。応答は帯のときと変わらない。

| 区間 | 件数 | p50 | p95 | 備考 |
|---|---|---|---|---|
| めくり | 40（warm 40、cold 0、捨てた 0） | 15.8 ms | 15.9 ms | 最大 32.4 ms |
| 開く | 1 | 105 ms | — | |
| hitch | 119 | 36.2 ms | 105.7 ms | 60.6 ms/s |

めくっている間の 1 コマの描画は、同じ描画コードを Apple Silicon の Mac で動かして測ると、CPU が 0.06 ms、
GPU が iPhone の画面で中央値 0.7 ms、iPad 13 インチの見開きで 1.5 ms（紙が 4 枚重なって最大 4.5 ms）。
実機では測っていない。

## オフラインDL（web parity: `offline-core.js` + `storeAdapter.js`）

- 作品タイル/行の右上円ボタン（`OfflineButton` = web `offlineControlsHtml` 相当）。
  状態機械: idle ↓ / listing 回転弧 / downloading 進捗リング+■ / stopping /
  partial ↓◯(アクセント色) / complete ✓(緑) / confirm-delete 🗑(赤) / deleting。
- タップ: idle→即DL / downloading→中断(部分保持→partial) / partial→
  「続きをDL or 削除」シート / complete→確認armed(3s)→再タップで削除。
- 列挙: leaf フォルダをツリーから展開（親が直接画像を持つ場合は自身も leaf）。
  各 leaf を `/api/v1/images?folder=` で listing → `/view/`（原本設定時 `/image/`）で
  `Documents/BookqOffline/<scope>/<leafDirectory(folder)>/<pageFile(name)>` へ逐次保存
  （名前の規則は BookqCore の `OfflineStorageName`）。
  - leaf のディレクトリ名は leaf のバイト列のパーセントエンコード（NFC と NFD の綴りは
    別のディレクトリ）。日本語は 1 文字 9 バイトになり、ファイル名の上限（APFS は
    正準分解した UTF-16 で 255。実測）を 29 文字ほどで超えて `createDirectory` が
    POSIX 63（File name too long）で失敗し「DL失敗」になっていたので、上限を超える
    ときだけ `+` と UTF-8 バイト列の SHA-256（16 進 64 桁）の固定長の名前にする。
    `+` はパーセントエンコードで必ず `%2B` になるので、どの leaf の名前とも重ならない。
    収まる名前は前と同じなので、既存のダウンロードは移動も改名もせずそのまま読め、
    古いビルドも同じ場所を見る。古いビルドは自分の記録（`works.json`）にある
    ディレクトリしか開かないので、`+` の名前を自分のものと取り違えない
    （ai/ios-reading-ux-rewrite の OfflinePathEncoding の考え方。全部をハッシュの名前に
    移して別のルートに置く形は、既存の保存の読み方が 2 通りになるので取らない）。
  - ページのファイル名は一覧のまま（アーカイブの `sub/p.jpg` はサブディレクトリ）。
    要素のどれかが上限を超えるか、空・`.`・`..` のときだけ、名前全体を同じ形の固定長の
    1 ファイルにする。サーバーのファイル名は収まるが、アーカイブのエントリーは収まら
    ないことがあり、`..` を含む名前は leaf の外（`works-v2.json` の隣）に書いていた。
    パス全体の上限（PATH_MAX 1024 バイト）は見ていない。
  - 1 つの leaf の一覧に、正規化だけが違う名前（NFC の「ガ.jpg」と NFD の「ガ.jpg」）が
    あると、APFS（正規化を区別しない）では同じ 1 ファイルになる。一覧のまま保存すると、
    2 つ目は 1 つ目のファイルを見つけて取得せずに保存済みと数え、オンラインでも 1 つ目の
    画像を出していた。そうした名前（`OfflineStorageName.normalizationTwins`。組の
    全部の綴り）だけを、名前全体の固定長の 1 ファイルに保存し、どれをそうしたかを
    記録の `hashedNames`（バイト列で比べる）に書く。`fileURL`・`downloadedNames`・
    `candidateFile`（`OfflineFileIndex` は leaf ごとの `hashedNames` を持つ）は記録に
    従って保存先を選ぶ。組の全部を固定長にするのは、一覧の順や、前のダウンロードが
    どちらの綴りを一覧のまま保存したかで行き先が変わらないようにするため。
    `hashedNames` の無い記録（それより前の記録・v1 から読んだ記録）は全部一覧のままの
    場所を見るので、既存のダウンロードは移動しない（組を含む古いダウンロードは、消して
    ダウンロードし直すと直る）。大文字小文字は畳まない（端末の APFS は区別する）。
  - `dirURL`・`fileURL`・`candidateFile`（`OfflineFileIndex`）・`pruneOrphans`・`delete`
    はどれも同じ関数で名前を引く。

  records は leaf 毎に `works-v2.json` へ永続化
  `{"version":2,"records":{<ServerPath.key(leaf)>: {folder,pageCount,cachedCount,bytes,names,…}}}`。
  v2 が無いスコープは最初の読み込みで v1 の `works.json`（生のパスがキー）を読んで
  v2 に書き、v1 は書き換えない（古いビルドに戻すと v1 の時点の記録が見える。その後の
  ダウンロードのファイルは古いビルドからは記録の無いディレクトリになるだけ）。
  逆の向き（新しいビルド→古いビルド→新しいビルド）では、古いビルドがその間に
  ダウンロードした作品は v1 にしか記録されない。v2 があるスコープでも読み込みのたびに
  v1 を読み、v2 に記録の無い leaf（バイト列で比べる）のうち、ディレクトリが実在して
  `cachedCount > 0` のものを、実際にあるページを数え直して v2 に取り込む（v1 は書き換えない。
  数え直さないと、削除して途中まで落とし直した作品が v1 の記録で「完了」に戻る）。これが無いと、その
  作品はタイル・ダウンロード一覧・設定の合計のどれにも出ず、消す操作もできないまま
  容量だけを使っていた。新しいビルドで消した作品はディレクトリも消えているので
  戻ってこない。v2 にある leaf は v2 の記録のまま（古いビルドが続きをダウンロード
  していても数は v2 のまま。読むときはファイルの実在で決まる）。
- スコープ（`host|email`）: 記録・ファイル・保存先は `lastScope`（`scopeChanged()` だけが
  動かす）のディレクトリで決める。`scopeProvider` が先に変わっても（トークン更新で
  アカウントが変わり、切り替えがまだ届いていない間）、保存は読み込んだスコープに行く。
  ダウンロードは始めたときのスコープに結び付く（`Job`: id・スコープ・そのディレクトリ。
  ai/ios-reading-ux-rewrite の 50a1ac52 の考え方）。`scopeChanged()` は追跡をやめて
  キャンセルするだけで待たないので、キャンセルが届くまでに返ってきたページと途中までの
  記録は、始めたスコープのディレクトリとその `works-v2.json` に書き、新しいスコープの
  記録とメモリには入れない（同じスコープに戻っていればメモリの記録に書く）。
  後片付け（ダウンロード中・進捗の表示、トースト）は、まだ追跡しているジョブだけが
  行うので、次のスコープで始めた同じパスのダウンロードを消さない。リクエストの前にも
  追跡を確かめるので、追跡が外れたジョブは次のアカウントの API を使わない。
- 読み出し: `ImagePipeline` が remote URL (`/view/`,`/image/`,`/thumb/`) を
  `OfflineFileIndex.candidateFile(for:)` で folder+name に戻してローカル優先。
  索引は `OfflineStore` が records とスコープの変化のたびに作り直すスナップショット
  （ロック付き）で、パイプラインはメインアクターを待たずに引き、ファイルの存在は
  読み込み（メインスレッド外）で確かめる
  （SW cache-first 相当。パスは `percentEncodedPath` を 1 回だけデコードするので
  `%` を含むファイル名も一致する）。Reader の leaf listing も `/api/v1/images`
  失敗時は record の names ∩ 実在ファイルで代替する。listing を 4 秒で打ち切って
  ダウンロード済みの名前で開くのは、章の全ページを保存してあるとき
  （`OfflineStore.isFullyDownloaded`）か、端末がオフラインのときだけ。オンラインで一部だけ
  保存した章は listing を 15 秒まで待つ（4 秒で打ち切ると、遅いサーバーでは保存済みのページだけの
  短い章を黙って開き、その短い総ページ数を読書位置に残していた。上限が無いと、状態がまだオンラインの
  まま回線が切れたときに、リクエストの既定の 60 秒まで待っていた）。
- ダウンロード中の描き直し: `OfflineStore` は `@Observable` で、ビューは読んだ
  プロパティが変わったときだけ描き直す。ダウンロードはページごとに `progressPct` を
  書くので、それを読むのは進捗リングを出しているボタン（`OfflineButton` はリングを
  出す間だけ読む）とダウンロード画面の行のバー（`DownloadRowProgress`）だけにする。
  ライブラリの階層・メニューの容量表示（`OfflineStorageMenuRow`）・リーダーは
  進捗を読まないので、ページでは描き直さない。`ObservableObject` だったときは、
  1 ページごとにストアを持つ全ビューが無効になり、各階層がグリッドを組み直して
  （`BrowseGridCoordinator.update`。全項目の signature・差分・header の reconfigure）、
  リーダーの下でも走り続けていた。シミュレータでの計測（1228 作品・Debug）では、
  ダウンロード中の hitch が待機で約 12 倍、読書で約 4 倍になり、速い回線ではダウンロード
  そのものも主スレッドで頭打ちになっていた（44.7 ページ/秒。観測をやめると 405）。
  オフライン中の階層の絞り込みは `recordsRevision` を読むので、記録が変われば描き直す。
- 主スレッドの外で行うこと: ページの保存（保存済みかの確認・取得・`createDirectory`・
  アトミックな書き込み）は `OfflineStore.savePage`（nonisolated）で行い、主スレッドに
  戻るのはページの数と進捗だけ。`works-v2.json` の書き込みは `OfflineRecordsWriter`
  （全ストア・全スコープで 1 本の直列キュー）が行う。書き込みは作った順に着き、
  まだ待っている書き込みは同じスコープの新しいもので置き換わる。記録を読む
  `readRecords`（起動・スコープの切り替え・別スコープへの記録）はキューを待ってから
  読むので、古いファイルを読まない。起動時の移行の書き込みと `pruneOrphans` は今までどおり
  書き終わるまで待つ。アプリがバックグラウンドに入るとき（`RootView`）もキューを待つ。
  `lastReadAt` は、画面に出た巻だけを、出るたびに書き換える（`touchRead(leaves:)`）。
- オフライン起動: ツリーは最終成功取得を Application Support に snapshot
  (`tree-<host>.json`)。boot probe（`/api/v1/version`）失敗でも snapshot があれば `.ready` で
  ライブラリを開き、ダウンロード済み作品を読める（web の SW cache parity）。
  バックグラウンド refresh 失敗はツリーが空の時だけエラー画面にする
  （stale ツリーがある限り閲覧継続 = web の SW NetworkFirst 相当）。
- ストレージ: 設定画面の「オフライン保存」に「ダウンロードした分」「自動で保存した分」
  「合計 N 作品・X MB」と「自動で置いておく量」。上限超過
  （ディスク溢れ）は中断して toast 表示（web の quota modal 相当の扱いは flag）。

### 自動保存（`AutoKeeper`）

読みかけの巻とその次の巻を、頼まれずに端末へ入れる。規則は BookqCore の純関数、状態は
`AutoKeeper`、ファイルと記録は `OfflineStore`（`LeafRecord.automatic`。項目の無い記録は手動）。
自動の巻も普通の記録なので、オフラインの棚・リーダー・画像パイプラインは区別せずに読む。
ダウンロードボタンだけは手動の記録しか見ず（`OfflineStore.downloaded`）、押すとその下の
自動の巻が手動に変わって、足りないページだけを取る。ボタンからの削除も手動の巻だけを消す
（`delete(onlyDownloads:)`）。ダウンロード一覧とメニューからの削除は、示している容量のとおり
両方を消す。

- 対象（`AutoKeepPlan`）: 続きを読むの先頭 3 枚の巻、続けてそれぞれの次の巻。次の巻は、
  リーダーがそのまま読み進む巻（`LibraryStore.readingOrder`）で、壊れた巻・ページの無い巻・隠した
  巻は飛ばす。読了のカードは次の巻だけ。隠した作品は全表示モードの間も数えず、非表示の一覧の
  控え（`VisibilityStore.hasSnapshot`）が無い間は何も取らない。リーダーを開いたまま次の巻へ
  移ったときも、位置を保存した後にページが 2 秒止まった時点で対象を選び直す（めくっている間に
  始めるとコマ落ちになる）。最後に読んだ時刻（`lastReadAt`）は、
  つないだ巻すべてではなく、画面に出た巻だけに付く。
  自動保存はトーストもログも出さない（隠した作品の名前が出ないように）。
- 条件（`AutoKeepPolicy`）: 1 ページごとに、オンライン・従量でない・省データでない・低電力
  モードでない・空きが足りている、を見る。空きは 500 MB を切ると止まり、1.5 GB に戻るまで
  再開しない。手動のダウンロードが動いている間は待つ。
- 上限（`AutoKeepRoom`、設定「自動で置いておく量」、既定 4 GB）: 自動の巻のページと、葉の記録が
  すべて自動の本の小さな絵を数える。達したら対象でも読書中でもない巻を最後に読んだのが古い順に
  95% まで消す。対象だけで 110% を超えるときは対象の後ろから消す。読書中とは、開いている
  リーダーの画面に出た巻のうち、次にどちらへめくっても先読みが届く範囲（前後 4 面）にページが
  ある巻（`ReaderSession.leaveFarVolumes`）。巻をつないで読み進んでも、離れた巻は消せるように
  なる。オフラインの間は離れた巻も読書中のままにし（消しても代わりは入らず、戻ると読めない）、
  オンラインに戻ってから次にめくったときに外す。ペアリーダーでは今の章と直前の章
  （`AppModel.followPairedReader`）。1 冊で上限を超える巻は消して、上限が変わるまで取り直さない。
  設定の使用量に小さな絵は入れない（「画像キャッシュ」に入っている）。隠した作品の巻は上限には
  数え、画面の使用量と一覧には出さない。
- 取るのは 1 枚ずつ。ページ名はツリーのものを使う（リーダーと同じ）。サーバーが渡せない
  ページは 2 回まで（`PageFailureLedger`）、壊れた巻（`LibraryStore.isDamaged`）は取らない。
  サーバーが答えないときは 30 秒から倍々で 30 分まで間を空ける。この失敗は
  `ConnectivityReporter` に伝えない（`isUnasked`。頼まれていない取得で棚がオフラインと
  オンラインを行き来しないように）。
- 計画を立て直すのは、木・非表示の一覧・回線・電池・上限が変わったとき、最後に読んだ巻か
  その読了が変わったとき（`AutoKeeper.Front`）、リーダーが閉じたか巻を離れたとき、読書位置を
  同期したとき、前面に戻ったとき。空けている間を切り上げるのは、回線・電池・上限が変わった
  とき、最後に読んだ巻かその読了が変わったとき、リーダーが閉じたか巻を離れたとき、前面に
  戻ったとき、いったんオフラインと決まった後でサーバーが見つかったときだけ
  （`replan(atOnce:)`）。取得中にこれが来たら、その前に出した要求の失敗では間を空けない。
- 「原本画像」の設定を変えても、端末に入った巻は手動の巻と同じく、入れたときの画像が出る。
- 利用者が消した巻と、上限に入らなかった巻は `auto-keep.json`（スコープのディレクトリ）に
  書き、前者は次に開く（ペアリーダーを含む）かダウンロードするまで取り直さない。

### アプリを離れた後（`Courier`）

背面に回ると、OS がくれる残り時間が 10 秒になるまでアプリが自分で取り、残りのページを
背面の `URLSession`（`dev.bookq.reader.pages`、`BackgroundTransfers`）に渡す。
前面と背面は `BookqApp` の `scenePhase` で知る（`AppModel.appPhaseChanged`）。全ウィンドウを
合わせた値なので、iPad でウィンドウを 1 枚閉じただけでは離れたことにならない。

転送が終わると、OS は画面を出さずにアプリを起動することも、メモリに残って止まっているアプリを
背面のまま起こすこともある。どちらでも届いた分を取り込むだけで、自動の取得も、控えにある
ダウンロードの再開も、ペアの席に戻るのも、前面へ出てから始める（すぐに止められるため）。

背面にいる間は、サーバーへの要求もトークンの更新も新しく出さない（`ScreenGate`）。401 なら
トークンを更新し、サーバーは頼まれた時点で古いトークンを消すので、答えの前に止められると
サインアウトになる。背面でも、OS がウィンドウをつなげば棚や読みかけの本が開き、起こされた
ときには再送を待つ時計（読書位置など）が切れている。

- 開くのは、`scenePhase` が `.background` でなくなったとき。`.inactive` では閉じない。
- 閉じるのは、離れるときの後始末が終わったとき（`Courier.goQuiet`）。残りの受け渡しと、読書位置・
  しおりの送信（残り時間が 15 秒を切るまで）を待ち、OS に時間を返す前に閉じる。OS が先に時間を
  打ち切ったときもそこで閉じる。すでに出ている更新だけは、残り 1 秒まで答えを待つ。
- 要求は `BookqAPI.send` の入口で待つ。更新はすべて `AppModel.renewSignIn` を通り、そこでも待つ
  （離れる前に出した要求の 401 が後から届くことがある）。待っているものは失敗にせず、前面へ
  出たときにそのまま出す。
- OS への「取り込み終わった」の返事は、出ている更新の答えの後にする（`transfersDelivered`）。
- `boot()` の確認（`/api/v1/version`）には 15 秒の期限があるので、待たせずに前面へ出たときに始める
  （`AppModel.probe`）。リーダーがページの一覧を待つ期限（過ぎたら端末に控えた一覧で開く 4 秒と
  15 秒）も、前面へ出てから数える。

受け渡しと再開の決まり:

- 渡すのは、進行中の手動のダウンロードと自動の対象のうち端末に無いページだけ。手動が先。
  3,000 枚と（空き − 1 GB）÷ 400 KB の小さい方まで。自動の分はさらに、上限の残り ÷ 400 KB まで
  （渡した後は誰も止められない）。残りには、対象でも読書中でもない自動の巻が空けられる分を足す
  （`AutoKeepRoom.spare`）。届いて上限に達したら、アプリの中と同じ順でその場で消す。自動の分には
  従量と省データの回線を使わせない。手動の分はどの回線も使う。
- 渡す直前に、まだ答えの無いアプリの要求を取り下げ（`OfflineStore.takeBackRequests`）、同じ
  ページをアプリと OS が同時に取らないようにする。取り下げた要求は、前面に戻ったら出し直す。
  401 の後の更新を待っている要求は取り下げても終わらないので、待つのは残り 3 秒まで。
- トークンは、渡すものがあれば離れてすぐに 1 回更新する。サーバーは更新を受けた時点で古い
  リフレッシュトークンを消すので、答えを受け取る前に止められるとサインアウトになる。だから残りが
  15 秒を切っていたら更新を送らず、送ったら（ほかの要求が 401 で始めた更新も含めて）、渡し
  終えた後も答えが来るか残り 1 秒になるまで背面の時間を返さない（`Courier.isRenewing`）。
- 残り 3 秒までに更新の答えが無いか、圏外で更新できないときは、手元のトークンのまま渡す。
  転送は回線が戻るまで OS の中で待つので、期限内に戻れば届き、切れていれば 401 になるだけで、
  渡さなかったときより悪くならない。401 が 1 件でも返ったら残りを取り消し、次に前面へ戻るまで
  送り直さない。
- 進行中のダウンロードと、取りかけの巻のページ名は、離れた時点で `transfers.json`（スコープの
  ディレクトリ）に書く。回線が切れても、OS がその場でアプリを止めても残る。届いたページは、
  転送に付けた置き場所（スコープ・葉・ページ名）がこの控えと合うときだけ `OfflineStore` に
  置き、記録の枚数とバイト数に加える。別のプロセスが受け取っても同じ。サインアウト・サーバーの
  切り替え・セッション切れでは控えを消すので、後から届いたものは捨てる。
- 前面に戻ると転送を取り消し、届いた分を取り込んでから自分で続ける。手動のダウンロードは、
  戻ってから出した要求に 1 回答えが返るまで控えに残す（端末に届いていたページは数えない）。
  離れる前から待っていた要求や、切れた接続での最初の要求が失敗しても、「DL失敗」とは言わずに
  再開する。背面にいる間に失敗したときも、OS がアプリを終わらせていたときも、次に
  前面でオンラインになったら再開する。
- 再開した分も、答えが返るまでは控えに残す（戻った直後のオンラインの表示は離れる前のもので、
  実は圏外のことがある）。再開した要求がまた失敗したら、サーバーが答えて断ったときだけ
  「DL失敗」と言って終える。答えが無かったとき（回線の失敗と 502・503・504。サインインが
  残っている 401 は、トークンの更新に答えが無かったもの。`BookqAPI.saysUnreachable`）は、
  つながるのを待ってまた再開する。オンラインの表示では見分けない。失敗より後に変わることが
  ある。サーバーは元気なのにこれにだけ答えないときに繰り返し続けないよう、いったんオフラインと
  決まらない間の再開は 3 回まで。
- 圏外で離れたときは、待っている手動の分を控えのページ名でもう一度渡す。自動の巻は、取りかけの
  もの（端末にページがあるか、前の控えにあるもの）だけを渡す。まだ対象で、消されても隠されても
  いないことも見る。取り始めていない巻は渡さない。
- 再開するのは、隠れていないと分かっている作品だけ。隠れているか、まだ分からない作品は控えに
  残し、見えるようになったら続ける。利用者が作品を消すと、控えからも外す。隠した作品の
  ダウンロードが通常モードで終わっても失敗しても、トーストは出さない（`OfflineStore.mayTell`）。
- 背面のセッションを作るのは `AppModel.shared`（`BookqApp` と `AppDelegate` だけが使う）で、
  ほかの `AppModel` は渡されなければ転送も自動保存もしない。

## dual-reader 同期（Phase 6, server-ws plane）

- `Sync/PairSocket.swift` — `URLSessionWebSocketTask` で `/ws/reader-sync`、
  `Authorization: Bearer` 認証、テキスト JSON フレーム（v:1, 64KiB）。
- `Sync/PairStore.swift` — pairClient.js + pairController.js の状態機械移植。
  CREATE/JOIN/MATCH/RESUME エントリ、ACK/REJECT 相関、STATE dedup
  (epoch,rev strictly-greater)、MANIFEST chunk 再構成＋sha256 検証、
  READY/APPLIED、PING→PONG + 20s liveness、reconnect RESUME
  (300s window)。TURN/GOTO/SET_OFFSET/SWAP_SIDES/OPEN_WORK は
  phase==reading ゲート + manifestVersion 付き（web と同一ルール）。
  JOIN_REQUEST は auto-approve（web #114 相当）。
- `Sync/CanonicalJSON.swift` — `json.dumps(sort_keys,separators,
  ensure_ascii)` バイト互換。manifest digest 検証に使用。
- `Sync/PairSheet.swift` — ペアリング UI（作成=コード+QR / 6桁参加 /
  QR 読み取りで参加 / MATCH 自動接続 / セッション情報 / 切断）。
- `Sync/PairedReaderView.swift` — pairedView.js 相当。自分の side の
  単ページ描画、タップゾーン/スワイプ/キー TURN(cross — ソロリーダーと
  同じく全ページ送り操作が章跨ぎ可)、章ローカルスライダー GOTO
  （`PairModel.chapterRange` で現在 chapterFolder の spread 範囲に
  スコープ）、offset/入替トグル。leader が閉じると
  SET_ACTIVITY selecting。何を出すかは `Sync/PairPresentation.swift`
  （`AppModel` の拡張）が決め、棚のペア行・ペアリングのボタン・シートの項目も
  同じ所から出す。画面側は値を描くだけにする。ペア行は棚の最上段だけでなく、
  フォルダに入った先の階層にも出す。
- `AppModel.openWork` — leader+paired の作品タップは OPEN_WORK intent に
  ルーティング（solo リーダーは開かない）。phase→reading で
  PairedReaderView が `MainTabView` の同じ cover に全画面表示（solo リーダー
  表示中は閉じた後）、手動 dismiss は `PairStore.closedMark` が記憶し
  棚のペア行から再入室。1 ページずらしは `workEpoch` を 1 進めて offset を変えるだけ
  なので同じ本とみなし（`PairBookMark.isSameBook`）、閉じたままにする。
  ペアリーダーは従来の `ZoomableScrollView` を使い、
  新エンジンへの統合は後続。`ZoomableScrollView` は transform で拡大するため、
  拡大が止まった倍率を `onZoomSettled` で受け取り、ソロリーダーと同じ規則
  （`DecodeMath.zoomResolutionFactor`: 1.5 倍以上で box × min(倍率, 3)）で
  `RemoteImageView(resolutionScale:)` に再デコードさせる。拡大状態はページごとに
  持ち、そのページの拡大コンテナが消えたら捨てる（`PairedPageZoom`）。

### 切断とつなぎ直し

- 接続とペアは別に扱う。接続を失っても（`hangUp`）席・最後の STATE・ページは残し、
  消す（`clearPair`）のはペアが終わったときと、別のペアに入るときだけ。
- 参加者は、自分の接続が無いか開始者の presence が `active` でない間、画面全体が
  黒くなり何も操作できない（`PairStore.isBlackedOut`、`PairBlackout`）。黒くするのは、
  つながっていた最後の時点でペアの画面が見えていたとき（`readerWasUp`）だけ。棚か単独の
  リーダーにいた参加者は、本を閉じると棚に戻り、開始者が戻ったときにペアの画面が出る。
  起動し直した直後も同じ。棚のペア行も、押すと黒い画面に入る間は効かない。
  黒い間は、別のウインドウに出る確認も出さない（`VisibilityPrompt.isSilenced`）。
- 開始者は最後のページを出したまま「つなぎ直しています…」と重ね、0.5〜5 秒おきに
  RESUME を試す。その間のめくり・移動・ずらし・入れ替えは送らず、後でも送らない。
- 切断に気づいてからちょうど 300 秒で終える。アプリが背面に回ると（全ウィンドウを合わせた
  `scenePhase` の `.background`。`AppModel.appPhaseChanged`）`suspended` を送り、背面では
  つなぎ直さない。iPad でウィンドウを 1 枚しまっただけでは何も送らず、つなぎ直しも続ける。
  前面に戻ったとき最後の受信から 20 秒以上たっていれば、その受信の時刻から 300 秒を数える。
  `.inactive` だけなら何も送らない。
  端末が眠っている間は待ちが進まないので、前面に戻るたびに残り時間で張り直す（`armWindow`）。
- 開始者が Web か Android だと、画面を離れただけでは接続が残り、サーバーは席を切らない。
  参加者は開始者の presence が `active` でなくなってから 300 秒を自分で数え、戻らなければ
  LEAVE を送って「再接続の期限が切れました」と終える（`watchLeader`）。開始者が戻れば
  数え直す。棚や単独のリーダーにいる間も同じに数える。開始者は参加者を待ち続ける。
  参加者の接続が無い間のことは、つないだ後の STATE の `revision` で見分ける。サーバーは
  出入りのたびに 1 つ進める。参加者自身の切断と復帰で 2 つ、開始者が戻ってまた離れると
  さらに 2 つなので、4 以上飛んでいれば、つないだ時点から数え直す。3 以下なら開始者は
  戻っていないので、続きから数える。
- 席には、切断した時刻か背面に回った時刻を添えて保存する（`Member.lostAt`）。次の起動では
  そこから 300 秒を数え、過ぎていれば何も送らずに消す。復帰（`bootResume`）は起動時の
  到達確認が通ったとき、サインインしたとき、回線が戻ったとき（`onlineRecovered`）に試し、
  何度呼んでも 1 回だけ効く。背面では始めず、前面に戻ってから始める。
- ペアが終わった知らせは棚の下に出る。単独のリーダーを開いている間は、章の名前を出す帯にも
  同じ文を出す（`AppModel.notices`）。
- `sessionExpired` では LEAVE を送らず、席の保存を残す。サインアウトとサーバーの切り替えは
  LEAVE を送って保存を消す。保存の鍵は `bookq.pairSync.v2.<ホスト名>|<メールアドレス>`。
- 接続が無いときの解除は、この端末ではすぐ終わり、`PairFarewell` が別の接続で
  RESUME → LEAVE を送る。どちらかを送れなければ次の接続で試し、切断から 300 秒でやめる。
- 開始者が作品を選んでいる間に離れると、サーバーは作品選びが終わったとみなすので、戻ったら
  `selecting` を送り直す（`sayBrowsing`）。別の作品が確定した後に送ると 2 台とも棚に戻るので、
  離れていた間のことが分かってから決める。つなぎ直したときは RESUME の後の最初の STATE、
  背面から戻ったときは `active` への返事を待つ。自分の OPEN_WORK の結果が出ていなければ
  （`pick`）、ERROR か REJECT が届くか、STATE が `reading` か `selecting` になるまで送らない。
  サーバーは読み込みの間、この 2 つを名乗らない。作品が確定したかどうかは `workEpoch` と
  `offset` で見る（`closedMark`）。相手が離席中だと、確定の STATE は `paused` で届く。
  1 ページずらしの確定でもサーバーは作品選びを終わらせるので、そのときも送り直す。
  作品選びの間にアプリが落ちたときは、起動し直した後も続ける。背面へ回してから
  終わったときは、サーバーの作品選びも終わっているので、前の本に戻る。
- 開始者がつなぎ直している間に選んだ作品は、最後の 1 件だけを 5 秒待つ（`PairPicks`）。
  間に合えば OPEN_WORK を 1 回送り、間に合わなければ知らせて捨てる。サーバーに
  届かない（`isOnline` が false）ときは、ダウンロード済みの作品を単独で開く。
  自分でペアを抜けたときは、待っている作品も知らせずに捨てる。
- アクセストークンの期限切れで WebSocket の接続が 403 で断られたら、トークンを
  取り直してから次を試す。

### 隠した作品

- OPEN_WORK を送る前に `VisibilityStore.guardPath` を見る。まだ分からないときは 1 回取り直し、
  分からないままなら送らない。ペア成立直後の自動共有も同じ。
- 相手が共有した本がこの端末で隠れているとき、またはページの画像が 404 のときは
  「この端末では開けない作品です」と閉じるボタンだけを出す。名前もページ数も出さず、
  隠れた本の画像は取りに行かない。まだ分からない間は「読込中…」とし、3 秒おきに
  取り直す。どちらの間も READY は送る（送らないと相手が「読み込み中」で止まる）。
- 404 だったページは、ペアの画面が出るときと黒い画面が明けるときに、もう一度取りに行く
  （`pairedReaderCameUp`）。直っていればそのまま出る。

壊れた巻は `openWork` が相手へ送る前に断る。この端末に全ページの写しがあっても、相手は
読めないので同じ（`LibraryStore.isDamaged`）。別の端末の続きの札と自動の移動は
`ReaderSession`（単独のリーダー）だけのもので、ペアの画面には出ない。

時刻と待ちは `PairClock` を通す。テストは `ManualClock` を渡し、300 秒を待たずに試す。

## 外部ディスプレイ投影（USB-C → モニタ）

- iOS 27+ の `ExternalNonInteractiveAccessory`（SwiftUI `.sceneAccessory`）
  を `ReaderScreen` に宣言。システムが接続ディスプレイに accessory シーンを
  作成して投影（ミラーリング解除）。非対話のため操作は端末側のみ。
- 発動: リーダー表示中にディスプレイ接続すると自動投影（accessory の
  `isEnabled` = `userEnabled` 既定 ON）。リーダー内クロームの tv ボタンで
  ON/OFF（OFF は `isEnabled=false` → ミラーリングに復帰）。リーダーを
  閉じると accessory 宣言ごと除去 → ミラーリングに復帰。抜き差しは
  `onAvailabilityChange` が追跡し tv ボタンの表示を駆動。
- 解像度: accessory シーンには delegate が無いため、view 内の
  `ScreenProbe`（0 サイズ UIViewRepresentable）が
  `window.windowScene.screen` から UIScreen を取得し、
  `screen.availableModes` 中の最大画素モードを `screen.currentMode` に
  設定（native 4K を強制）。`overscanCompensation = .none` でフルパネル
  使用 — `.insetBounds` はオーバースキャン報告ディスプレイで外周に黒枠が
  残るため（TV では端クリップの可能性あり）。
- `ExternalDisplayRootView`/`ExternalReaderView` は端末リーダーと同じ
  規則で描画（外部 geometry から pageMode を決めて spread を組み直す
  `Presentation.work(in:)`。組みは端末と同じ手がかりと直しによる。`ReaderWork.spreadFit` 共有、読む方向は `Presentation.direction`、
  chrome/gesture なし）。見開きの 2 ページの間と横向き単ページの左右の
  隣ページとの間は、外部ディスプレイの 1 デバイスピクセル
  （`ExternalReaderView.gap(scale:)`、SwiftUI の `displayScale` から。端末の
  リーダーの `ReaderSession.pageGap(scale:)` と同じ規則）。横向き単ページの
  隣ページは、読書設定「単ページで前後のページを見せる」（`Presentation.landscapePeek`）が
  オンの間だけ出す（`ExternalReaderView.showsNeighbors`）。
  画像は `ImagePipeline.shared` のキャッシュを共用する。ただし紙の色は投影に付けず、
  余白も詰めず、縦長のページの片は外部の画面の大きさで切るので、リーダーが自分用に先読みした絵は
  使えないことが多い。
  接続されている間だけ、現在の spread と、めくった向きに 2 つ・逆向きに 1 つの spread を、
  元の色で余白ごと（縦長のページは外部の画面が最初に見せる片を）先読みする
  （`ReaderSession.projectedRequests`。バイト列の取得は 1 回のまま）。めくった直後に空の枠を
  挟まないため。
  縦長のページは、外部の画面の大きさで決めた幅と高さで、端末と同じ深さに出す
  （`Presentation.stripDepth`。段送りは動き始めに、指の動きはそのまま追う）。端末の段の窓は、
  2 つの画面のうち絵の見える範囲が狭い方に合わせる（外部の大きさは
  `ExternalDisplayStore.contentSize`）。
  accessory シーンには environment object が届かないため状態は
  `ExternalDisplayStore.shared`（シングルトン）経由。
- `ReaderSession` が `Presentation`（work/currentIdx/pageAR/lastAR/
  landscapeSpread/landscapePeek/direction/stripDepth/slidesToDepth/urlFor）を `ExternalDisplayStore.shared` に公開。
  リーダー本体（`ReaderSessionView`）は `ExternalDisplayStore` を observe しない。observe するのは
  tv ボタンを出すパネル（`ReaderPanel`。操作の表示中だけある）と、accessory シーンを
  宣言する `ExternalAccessoryModifier`（`userEnabled` を読み、接続の可否は
  `onAvailabilityChange` でストアに報告する）で、modifier が公開のたびに描き直しても、
  渡された中身のリーダーは描き直さない。
  paired（dual-reader）中は投影しない（solo リーダーのみ）。
- iOS <27 では accessory API が無いため外部投影は無効（tv ボタン非表示）。

## 既知の制約

- webrtc-dc データプレーン・UI_SYNC ブラウズ同期は非対応（server-ws plane で代替）
- QR の読み取り（`Sync/QRScannerSheet.swift`、VisionKit）は、`DataScannerViewController` が
  対応しない端末とカメラを許可していない端末では使えない。6 桁のコードか MATCH で参加する
- ページ画像は既定 `/view/`（web 既定は `/image/`。原本モードは設定で切替可）
- idb の HID 注入では swipe/pinch が成立しないため実機 QA が必要
- 外部ディスプレイはシミュレータで生成できないため投影経路は実機 QA のみ
  （単体テストは state machine/レイアウト helper のみカバー）
- ページ寸法の `sizes` は、サーバー側の変更 #735 が入ったサーバーだけが返す（このツリーの
  サーバーは返さない）。返さないサーバー、書庫・PDF、寸法が取れなかったページは、直前の
  実測値（既定 0.7）で仮配置してデコード時に直す
- 横向き単ページの隣ページ表示では、全スロットの幅が今のページの幅なので、形の違う
  ページ（縦長の本に混ざった見開きのスキャンなど）が隣にあると、隣ページは縮んで低く
  見え、逆の組み合わせでは隙間が 1px より広く空く。着地すると幅を測り直して組み直す。
  spread ごとにスロット幅を変えるとページングを自前で組むことになるので、見開きのスキャンが
  混ざる本に限った見た目の制約として受け入れている（依頼者の判断）
- ペアリーダーの新エンジン統合は未対応
- 背面の転送を OS がいつ走らせるかはシミュレータと CI で再現できないので、実機で確かめる
  （大きな巻のダウンロード中にホームへ戻り、10 分置いてから機内モードで最後まで読む）。
  アプリスイッチャーで終了させると、OS が転送も取り消す
- 1 つのフォルダの中に、正規化だけが違う 2 つのページ名（NFC と NFD）があるとき、
  この扱いを入れる前にダウンロードした分は 1 つのファイルを共有したまま（記録に
  `hashedNames` が無いので一覧のままの場所を見る）。消してダウンロードし直すと
  別々のファイルになる
- NFC と NFD のフォルダを並べた UI テストの fixture は作れない。macOS の APFS が
  2 つ目の作成を「File exists」で断るため（CI も macOS）。区別は単体テスト
  （`ServerPathTests` / `ServerPathIdentityTests`）で確かめる

## テスト

- `BookqTests`（単体 + `SpecConformanceTests` 契約スイート）と
  `BookqUITests`（XCUITest UX スイート）の 2 ターゲット。`Bookq.xcscheme`
  の Testables に両方登録済みで `xcodebuild test` が両方走る。
- UI テストは `BookqUITests/UITestSupport.swift` が `-serverURL` /
  `-testToken` 起動引数で TEST_MODE サーバーへ直接接続する（fixture は
  android.yml と同じ合成木: Series/vol1+vol2, Other）。`-uitestReset`
  （または `BOOKQ_UI_TEST_RESET`）で起動毎に永続状態を初期化する —
  ローカルの読書位置・しおり・pair-sync・レイアウト設定・読書設定（`bookq.reader.*`）を
  init で wipe し、Documents/ 配下のオフラインダウンロード、画像キャッシュ
  （`Caches/BookqImages`・アスペクト比ストア）、ライブラリの木のスナップショット
  （Application Support の `tree-<host>.json`。前のテストの木が最初の描画に出ないよう、
  `LibraryStore` を作る前に消す。`ai/ios-reading-ux-rewrite` 9e322b88 の 935600a8）
  とサーバー側の reading-positions（boot 内の初回 sync 前に DELETE）も初期化する。
  テスト間の状態持ち越しによるフレーク防止（#551）。サーバーに残るしおりは初期化しないので、
  しおりを使うテストは `Server.forgetNotes()` で消してから起動し直す。`launch(app, reset: false)` で起動し
  直すと、読みかけの本があれば棚ではなくリーダーから始まる。タップ対象は
  `tile:<path>` / `selfTile:<path>` / `resume:<path>` / `seriesPrimaryBtn` /
  `readerClose` / `readerCounter` / `readerSlider` / `readerSettingsBtn` /
  `readerOverviewBtn` / `readerBookmarkBtn` / `readerPanel` / `readerTitle` /
  `readerLightBtn` / `readerPaper` / `readerShade` /
  `overviewCell:<idx>` / `overviewMarksOnly` / `layoutMenuBtn` /
  `offlineBtn:<path>` 等の accessibilityIdentifier（Android の testTag 相当）。
  リーダーのクロームは最初のページ送りで隠れるため、テストはカウンタを読む前に
  中央をタップして表示させる。
- 性能の計測は `PerfMonitorTests`（スイッチが自分の引数だけを読むこと、実際の
  セッションとページャーで開く・cold と warm のめくり・ジャンプでの superseded・
  閉じたときの closed が数えられること、開くページがメモリにある作品を開くと次の
  フレームで終わること）、`BrowseGridHostTests` の表紙の区間、
  `PerfUITests`（上の「性能の計測」）で確かめる。
- ブラウズのグリッドは `BrowseGridHostTests`（実際のウィンドウに載せ、更新で
  セルが差し替わらないこと・作り直したグリッドで ID から位置が戻ること・先読みの
  中身・覆われて戻ったときとリーダーが閉じたときに同じ範囲を送り直すこと・
  接続が切れたら表示中のタイルがその場で灰色になり戻れば元に戻ること）と
  UI テスト（項目を絞って戻したあとのタップが正しいタイルに届くこと＝
  #390 の回帰防止、長押しメニュー、引き下ろして更新）で確かめる。
- 画像は `ImagePipelineTests`（取得とデコードのまとめ、エポック、ETag の再検証、
  壊れたバイトからの回復、ヘッダだけの JPEG（最初の SOS の手前で切って EOI を
  付けたもの。`looksLikeImage` は通るがデコードできない）をサーバーが返すときに
  読み込みを繰り返しても取り直さないこと、EXIF の向き（Orientation=6 の JPEG が表示用のデコードでも
  原寸でも縦長になる）、用途ごとの縮小の上限（表紙・ページ・3 倍の拡大・原寸を
  1 枚の大きい画像で）、ディスクキャッシュの LRU（更新時刻を明示的に決めて古い順に
  消えること、読み込みが使用として数えられること））、`ImageMemoryCacheTests`、
  `PageImageViewTests`。裏で走るディスクへの書き込みと再検証は、時間で待たず
  `ImagePipeline.drainBackgroundWorkForTesting` で待ちきってから確かめる
  （200ms 待つだけのテストは、書き込みが遅ければ保存されていても通ってしまう）。
  `waitUntil` のポーリングは、取得が始まった・取り消しが届いたなど、待ちきる口の
  無い出来事にだけ使う。EXIF・LRU・保存しない判定のテストは、それぞれ対応する
  処理を壊した版で落ちることを確かめた。`ai/ios-reading-experience-rewrite`
  b1d5b0fb の `RemoteImageLoaderTests`（向き・LRU・`flushPendingWorkForTesting`）と
  `ai/ios-reading-ux-rewrite` ffc548a3 の用途ごとの縮小のテストの考え方を取り入れた。
- 小さな絵は `PreviewPackTests`（切り分け）、`PreviewStoreTests`（どの巻をいつ何回頼むか、
  控え、容量、削除）、`ReaderPreviewTests`（実際のセッションとページャーで、めくった
  その描画で出ること、同じ枠でフェードなしに置き換わること、ほかのページを待たせること、
  ページ一覧と吹き出しの画素）で確かめる。サーバーの応答は `PreviewHarness` が止めたり
  進めたりし、待ち時間は `ManualClock` で進める。CI のサーバーでは応答を止められないので
  UI テストは無い。
- 自動保存は、規則を BookqCore の `AutoKeepPlanTests`・`AutoKeepPolicyTests`・
  `AutoKeepRoomTests`、取得と削除を `AutoKeeperTests`、背面への引き継ぎを `CourierTests`、
  `AppModel` からのつなぎ（起動・画面の無い起動でサーバーに何も聞かないこと・前面・
  オンライン・設定・サーバーの切り替え・ペア、圏外で
  縦長の片と紙の色が端末のページから出ること、放置で暗くなった後の取得と引き継ぎ）を
  `KeepingAppTests` で確かめる。`DownloadWalkTests` は、離れる・時間が切れる・戻る・回線が切れる・
  戻る・答えが返る・失敗する・背面で届く・OS が終わらせて起動し直す・止める・消す、を並べられる
  だけ並べ、どの順でもダウンロードが失われず、止めたものが始まらず、同じページを二重に取らない
  ことを見る。「DL失敗」で終わってよいのは、前面で、戻ってからサーバーが 1 回でも答えた後の
  失敗だけ。App の 4 つは `KeepingHarness` の部品が回線・空き・残り時間・
  OS の転送を差し替えるので、実回線・実時間・本物の背面セッションを使わない。
  `AutoKeepUITests` は棚から一覧までを通す。
  オフラインの一覧が空であることや件数を見る UI テストは、起動の前に `Server.forget()` を呼ぶ
  （サーバーに残った読書位置で自動保存が始まるため）。
- 単体テストのホストはシミュレータの `UserDefaults.standard` を共有する。
  アプリを `-serverURL` 付きで起動したことのあるシミュレータでは値が残るため、
  `AppModelTests` は setUp で `serverURL` を消す（CI はスクリプトが専用シミュレータを
  毎回掃除する）。
- CI: `.github/workflows/ios.yml`（`xcode-27` イメージ = Xcode 27 /
  iOS 27 SDK 搭載の arm64 runner。2026-10-15 に GA、ベース OS は
  macOS 27。GitHub は Xcode メジャーバージョン軸のイメージ体系に
  移行しており `macos-27` は計画されていない — `macos-latest`
  (= macos-26) は Xcode 26.x / iOS 26.x SDK 止まりで SDK 27+ 要件を
  満たせないため、移行先は存在しない。pull_request +
  workflow_dispatch）。paths-filter で `ios/**` `api/**`
  `rust/viewer-rs/**` とワークフロー/スクリプト自身に限定し、
  非対象 PR では skipped になる（required check 互換）。
  `web/**` は対象外 — アプリは WKWebView を持たず `/api/v1/*` と
  `/image/` のみを消費するため、シェルアセット変更は iOS に影響しない。
  PR 単位の `concurrency` で superseded push は cancel される。
  GitHub は macOS の runner を 15 分以内に割り当てられないと、テストを
  始めないままジョブを cancel する。`.github/workflows/requeue-macos.yml`
  がこの場合だけを見分けて、runner が付くまで流し直す（上限は 40 回・7 日）。
  テストが失敗したジョブは流し直さない。GitHub の API が失敗して流し直せ
  なかったときは、`requeue-macos` の実行が赤くなる。
  `.github/scripts/ios-ui-test.sh`
  がシミュレータ選択（iPhone 13 優先・最新 runtime へフォールバック）→
  DerivedData キャッシュ → `build-for-testing` → テスト、の順に実行し、
  xcresult + サーバーログを artifact（`ios-test-results-<leg>`）にする。
  CI ではテストを 3 台の runner に分ける（`ios-test-leg`。1 台では 80〜90 分かかる）。

  | `IOS_TEST_LEG` | 走らせるもの |
  | --- | --- |
  | `unit` | BookqCore の `swift test`、`BookqTests`、Release ビルドの確認。サーバーは使わない |
  | `ui-reader` | `ReaderUITests`（UI テストの時間の半分以上を占める） |
  | `ui-rest` | 上の 2 つ以外のすべて。新しいテストクラスは何もしなくてもここに入る |
  | `all`（既定） | 全部。手元で走らせるとき |

  必須チェックの `ios-test` は 3 つの結果をまとめるだけのジョブで、1 つでも成功以外なら
  落ちる。1 つだけ落ちたときは "Re-run failed jobs" でその leg だけをやり直せる。
  3 つより増やさない: macOS の runner はアカウント全体で同時に 5 台までで、`safari-gate` の
  2 台と合わせて 1 つの PR で使い切る。
  CI ではテストの前に、シミュレータの `dasd`（iOS の予定実行）を止める。iOS は初回起動後の
  作業（壁紙の生成・メディア解析・検索の索引）を起動の 9〜24 分後にまとめて始め、その数分間は
  アプリが応答しなくなる。1 台で走らせていたときは単体テストの時間に重なっていたが、分けると
  UI テストに当たって落ちた。
  失敗したときに 1 回だけ再試行するのは infra の失敗（端末の複製・起動・転送）
  のときだけ。xcresult の失敗の文言で判定する側はタイムアウトの文言を含めない
  （製品のタイムアウトを再試行すると、遅い・壊れた画面が 2 回目に通って回帰を
  隠すため）。コンソールの文言で判定する側は、xcodebuild がセッション全体について
  言うことを見るためのもの。個々のテストの失敗・手順の行と、アプリのログや
  `[bookq]` の付いた出力の行は除く。`CoreSimulator` という語だけでは当てない
  （ランタイムのパスとして毎回出るので、どの失敗も全件やり直しになり、ジョブの
  時間切れを招いた）。1 回目の xcresult は
  `tests.attempt1.xcresult` として残す。判定は `test_ios_ui_test.sh` が
  （`workflow-smoke.yml` で）確かめる。
  実行時間はジョブサマリに記録される（macOS 分は ubuntu の約10倍のため、
  required 化の判断材料とする）。
  テストのあと、同じ DerivedData に Release のシミュレータ向けビルドを作り、
  `scripts/ios-release-hooks-check.sh` でテスト用の入口（`-testToken`・
  `-uitestReset`・`testSeed`）が Release に無く、Debug に有ることを確かめる
  （「認証」の節）。ローカルでも同じ Release ビルドを lease 経由の `xcodebuild` とスクリプトで再現できる。
  **SDK ゲート**: アプリは iOS 27 SDK のシンボル
  （`ExternalNonInteractiveAccessory` / `sceneAccessory`、
  `ios/Bookq/External/`）を使うため、runner の iPhoneOS SDK が 27 未満
  ならテストはスキップされる（`#available` は実行時ガードのみで
  コンパイルには SDK 自体が必要）。イメージが再指向・退行した場合の
  安全網としてゲートは残してある。
  ローカル再現は `.github/scripts/ios-ui-test.sh`（BookqCore は別に `swift test`）。
