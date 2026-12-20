# iOS ネイティブクライアント (`ios/`)

SwiftUI 製の iOS/iPadOS クライアント。iOS 17+、依存ゼロ（URLSession/Keychain/
CryptoKit/Vision のみ）。認証 + ブラウズ + 本リーダー（spread/chapter/進捗同期）。

## ビルド

```
open ios/Bookq.xcodeproj        # Xcode 27+
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=iPhone 13' build
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=iPhone 13' test
```

プロジェクトは PBXFileSystemSynchronizedRootGroup（フォルダ自動同期）なので
`Bookq/` 配下にファイルを置くだけでビルド対象になる。

## ドメイン規則パッケージ (`ios/Packages/BookqCore`)

シミュレータ不要の純粋な規則（`BrowseModel` / `ReaderWork` / `PairModels` /
`CanonicalJSON` / `ImageURL` / `TreeNode` / `PairJoinCode`）はローカル
SwiftPM パッケージ `BookqCore` に切り出してある（#282）。Xcode プロジェクト
は `XCLocalSwiftPackageReference` で参照し、`Bookq` / `BookqTests` ターゲット
がリンクする。UI に依存しないためシミュレータなしでテストできる：

```bash
swift test --package-path ios/Packages/BookqCore
```

ドメインのテストは言語共通テストケース（`api/vectors/*.json`、#280）を
`TestRepo` 経由の `#filePath` 相対パスで読む。Linux でも通ること
（CryptoKit/`CGFloat` を使わず純粋 Swift のみ）が条件。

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
xcrun simctl launch <udid> dev.bookq.reader -serverURL http://127.0.0.1:8080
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

refresh token はサーバープロセスのインメモリのため、サーバー再起動/再デプロイで
全消去される。アクセストークン期限切れ後の refresh は 400/401 で拒否される —
これは確定的なセッション死亡として `AuthManager.onSessionExpired` が発火し、
`AppModel.sessionDidExpire()` が `.ready` → `.login` に遷移する
（Android `sessionExpired` parity。ネットワーク断・5xx では発火しない）。
foreground 復帰時は `AppModel.foregrounded()` が refresh を事前行使し、
再起動で死んだセッションをページをめくる前に検知する。
リーダー/ペアリーダーのページ画像は失敗時に目立つ ⚠️ +「再読み込み」ボタンを
表示し、タップでそのページだけ再取得する（グリッドのカバー類はバッジのみ）。
DEBUG 起動では `-testToken` と併用する `-testRefreshToken <rt>` で refresh
経路を再現できる — TEST_MODE サーバーが発行していない値を渡すと refresh が
401 で拒否され、上記の sessionExpired → Login 遷移をそのまま検証できる。

native フローは TEST_MODE でも Google OAuth を通る（`?client=native` は
`_TEST_MODE` をバイパスしない）。dev 環境でのアプリ側フロー検証には
`AuthManager.testSeed(_:)` フックか実 OAuth が必要。

Android は #701 で HTTPS App Links callback に移行したが、iOS は引き続き
`bookq://auth` custom scheme を使う。サーバーは `redirect_mode=https` を付けない
legacy native flow を iOS 向けに残している。legacy flow は custom scheme の ownership
を証明できないため、長期的には iOS Universal Links / AASA への移行と legacy 停止が必要。

## 構成

| パス | 役割 |
|------|------|
| `Bookq/BookqApp.swift`, `AppModel.swift` | ルーティング（onboarding→login→library） |
| `Config/AppConfig.swift` | serverURL・原本/正規化切替（UserDefaults） |
| `Auth/` | ASWebAuthenticationSession + Keychain |
| `API/` | REST クライアント・encodeURIComponent 相当のパスエンコード・モデル |
| `Library/` | ツリー保持・ブラウズルール（flatten/self-tile/multiThumb）・進捗 |
| `Browse/` | タイル/リスト/カードグリッド・認証付き画像ローダ |
| `Reader/` | リーダー（`ReaderModel`=spread/chapter 組立、`ReaderView`=UI、`ZoomableScrollView`=ズーム、`ProgressSync`=進捗同期、`OverviewView`=複数ページグリッド） |
| `External/` | 外部ディスプレイ投影（USB-C→モニタ）|`ExternalDisplayStore`=投影状態+モード選択、`ExternalDisplayView`=accessory 宣言+フルスクリーン描画 |

## ネイティブ描画 / パフォーマンス設計

スクロールやページ送りの引っかかりを無くすため、ブラウズとリーダーの描画ホットパスを
UIKit ネイティブ実装へ移した（SwiftUI は chrome / sheet / navigation のみ）。

- **画像パイプライン (`Browse/RemoteImageView.swift`,
  `Browse/RemoteImageDiskCache.swift`)**: `RemoteImageLoader` は URL + rendition
  (`maxPixelSize`) 単位で in-flight dedupe、`NSCache`（cost = 実ピクセル × 4）で
  キャッシュ。カバー 128MB とページ 384MB の別予算に分け、ページの連続表示で
  カバーが追い出されないようにした。デコード・ダウンサンプルは `CGImageSource` を
  detached task 上で実行し、main actor では一切デコードしない。フル解像度も
  transform 付き thumbnail 経路（原本の長辺上限）を通し EXIF orientation を
  反映する。ネットワーク取得バイトは `Caches/BookqImageCache` に
  server+account スコープ別・512MB 全体 LRU で永続化し、再起動後の再取得を省く
  （書き込み・トリムはメイン外、書き込み完了は表示を待たせない）。可視リクエストが
  低優先度 prefetch と同じ URL に合流した場合は取得を中断せず既存タスクを共有する
  （転送済みバイトを捨てない）。prefetch は単一の直列・低優先度ランナーに 50ms の
  合流遅延を付けて実行する。ディスク書き込みは取得開始時に読んだクリア世代を伴い、
  `removeAll()` は実行中の trim を止めて完了を待ってから削除する（clear 後の遅延
  書き込み・trim による再削除を防ぐ）。trim は削除の前に取り消しとクリア世代を確認
  して中断する。テストでは trim の列挙後・削除前に止める `RemoteImageTrimGate` で
  この競合を再現し、clear が trim を待つことを確かめる。メモリ警告で両キャッシュを
  破棄。設定画面の「画像キャッシュをクリア」はメモリとディスクを実削除し、使用量は
  合計を実値で表示する。
- **ブラウズ (`Browse/BrowseCollectionView.swift`, `BrowseCell.swift`,
  `BrowseItem.swift`, `BookqCore/BrowsePathKey.swift`)**: SwiftUI `LazyVStack` +
  `.id(items)` の再構築を廃止し、`UICollectionView` + diffable data source の再利用
  セルへ。セルは純 UIKit（AutoLayout なし）で、オフラインボタン・不可視トグル・
  進捗バーもネイティブ描画。diffable ID とパス索引は UTF-8 バイト完全一致
  （`BrowsePathKey`）で、Unicode 正規化等価な別フォルダを潰さない。アイテム ID が
  安定している限り進捗/オフライン/可視性/ポーリング更新は可視セルの in-place
  再設定だけで済み、スクロール位置やデコード済みカバーを破棄しない。再設定時は
  バッジ配置のため必ず再レイアウトし、セル全体のタイルボタン上からドラッグしても
  スクロールへ移行できる（`touchesShouldCancel`）。`UICollectionViewDataSourcePrefetching`
  で画面外カバーを先読みし、レベルごとのスクロール位置を `BrowseScrollMemory` に
  ID 基準で保存して戻り時復元する。`LibraryStore` はオンライン/オフライン両方で
  パスインデックスと `leafPaths` をメモ化し、オフラインのレコード変更
  （`recordsRevision`）で無効化する。引っ張って更新は進行中のポーリング完了後に
  再取得が終わるまでくるくるを待たせる。オフラインの合成ツリーも
  `(treeRevision, recordsRevision, offlineMode)` でメモ化する。アイテム幅は
  ピクセルグリッドへ切り下げて列落ちを防ぐ。
- **リーダー (`Reader/ReaderPagerView.swift`)**: SwiftUI の `Animatable` pager を
  廃止し、UIKit の `ReaderPagerUIView` + `CADisplayLink`（最大 120Hz、
  `CADisableMinimumFrameDurationOnPhone` を Info.plist に設定）で連続値 `pos` を
  駆動。`pos` の毎フレーム更新で SwiftUI body を再評価しない。ページは
  `UIScrollView` + `UIImageView` の `ZoomablePageView`（`UIHostingController`
  なし）で、自作ピンチレコグナイザでタッチ点アンカー保持ズームを実装（
  `PageTurnMath.zoomContentOffset`）。ページをめくったら離れたスプレッドのズームを
  等倍へ戻し、めくりアニメーション中にドラッグを始めたら現在位置から引き継ぐ。
  長距離ジャンプ（一覧/End）は目標の 2 スプレッド手前まで瞬間移動して
  から最後だけアニメーションし、途中スプレッドの画像を総取得しない。ページスライダーは
  ドラッグ中はつまみ/プレビュー値だけを更新し、カウンタはプレビューの行き先を表示、
  離したときに 1 回だけジャンプする（途中スプレッドのセル/画像を読み込まない）。
  回転やビュー破棄、アプリが非アクティブになったときは編集フラグ/プレビューを
  リセットする。縦スライダーは `@GestureState` でドラッグの取り消し（`onEnded` が
  来ない場合）も検出して編集を終える。同じ向きのサイズ変更（分割表示）では
  ドラッグ中の編集状態を落とさない。高速フリップ中は
  `/view/?w=1600` の fast rendition、静止後はフル解像度へ昇格し、既にフル解像度
  を表示済みなら降格再取得しない。現在±1 スプレッドをフル、先読みは fast を
  直列 prefetch。ランドスケープ 1 ページの左右余白プレビューとタップジャンプ、
  RTL、章跨ぎ、見開き、スライダー、キーボード、外部ディスプレイ投影は維持。
- **テスト**: `RemoteImageLoaderTests`（ダウンサンプル上限・rendition キー分離・
  in-flight 合流・prefetch ヒット・EXIF 回転・ディスクキャッシュ永続化/スコープ分離/
  破損フォールバック/LRU・優先度合流時の単一取得・clear 後の書き戻し防止・
  取得中の clear・trim 待機）、`BrowseExperienceTests`（同一 ID 再設定のバッジ配置・
  タイルボタンのスクロールキャンセル・列幅のピクセル丸め・self-tile 表紙・
  正規化等価 ID・実 FlowLayout の列数）、`LibraryStoreTests`（バイト完全一致の索引・
  オフライン leaf メモ無効化・pull-to-refresh の待機）、`ReaderModelTests`（bounds 座標を
  含むズームアンカー変換）、`ReaderCounterTests`（スライダードラッグ中のプレビュー
  ページ番号。章のずれ・見開きの着地・レール優先の配線）を追加。`BookqCore` 100 件、
  `BookqTests` 204 件が成功。

## リーダー仕様（web parity）

- 縦=1ページ / 横=spread（spreadOffset 0=通常ペア、1=表紙単独、spread 離脱で 0 に
  リセット）を `spread.js` 通りに再現。
  RTL: 右端=最初のページ。タップゾーンは端30%=送り / 反対端30%=戻し /
  中央=UI トグルで、`tapForward` 相当の方向切替ボタンあり
  （セッション限定・デフォルト左=次）。
- ページ送りは TabView ではなく自前の ZStack ページャ。視覚状態は連続値
  `pos`（spread 単位、小数=めくり途中）で、**全スプレッドが
  `(pos - index) * 幅` で一様に並進するスライド式**（web strip の
  translate と同じモデル）— pos 上昇で現在 spread が右へ出て次が
  左から入ってきて中央へ、pos 下降で前 spread が右から入って現在が
  左へ出る。旧スタック式（floor のみ移動・ceil 静止+scrim の
  ページめくり風）は「めくったページがどこへ行ったか分かりにくい」
  とのユーザ報告で置き換え。1 つの式で両方向を表現するため、ドラッグ中
  の指の反転は向きの再判定なしに `pos` が原点を通って戻るだけで
  処理できる。`PageTurnMath` 純粋関数がドラッグデルタ・端ラバーバンド・
  コミット方向判定を担当。
  ドラッグと ←/→ キーは**章をまたぐ**（本全体 `[0, spreads.count-1]`
  にクランプ、両端のみラバーバンド→バウンスバック）。タップゾーン・
  スワイプ・矢印キーの全ページ送り操作が章跨ぎ可 — エピソード間の
  移動は「最後のページでの送り」「最初のページでの戻し」でのみ起きる
  （**web/Android はスワイプ・キーを章内 clamp するが、iOS はユーザ
  要望で意図的に全操作を章跨ぎにしている差異**）。コミット閾値は
  web touchend と同じ `min(10%幅, 70pt)` + flick 予測 50%。
  `currentIdx` はコミット開始時点で着地し、カウンタ/スライダー/外部
  ディスプレイはアニメーションと同時に動く（web の strip 追従と同じ）。
- **landscape 1ページモードの隣ページプレビュー (#496)**: 横画面で
  見開きOFF のとき、現在ページを中央に維持したまま左右の余白に
  前ページ（右）・次ページ（左）を表示する。隣は自身が current の
  時と同じ contain-fit サイズを保ち、現在ページとの間に固定 gap
  （10pt）を空けて画面端方向へ置く — はみ出す分は画面端でクリップ
  （web strip の overflow と同じ振る舞い）。選択は `pos` 駆動の
  「アクティブペアの外側」ルール（`ReaderWork.neighborSpreads`）で、
  めくり中にスライド面とマージンへ同じページが二重に出ない。
  フレーム計算は `ReaderWork.neighborFrames`（`spreadFit` 再利用）。
  プレビューは pager 最背面・hit-test/VoiceOver 無効の装飾レイヤで、
  タップは `SpatialTapGesture` がプレビューフレームとの交差を先に
  判定して `snapTo` で直接ジャンプ（「見えているページをタップ」）。
  本の端では存在しない側は黒のまま。外部ディスプレイ投影も同じ
  レイアウトを settled ±1 で適用（非対話なので視覚のみ）。
  **web parity との差異**: web は `gapBefore()` が隣を覗かせない
  仕様のまま — `app/` frozen (#410) のため Web 側は #473 の
  frontend 移設後にフォローアップ予定。
- ページスライダーは**現在エピソード (章) のみにスコープ**
  （web `syncChapterSlider`/`idxToChapterSlider`/`chapterSliderToIdx`
  相当の `chapterSliderMax`/`idxToChapterSlider`/`chapterSliderToIdx`
  を `ReaderWork` に実装）。RTL: 右端=章の最初のページ、左端=最後の
  ページ。章をまたいだ時点で範囲が新しい章に追従する。スライダーから
  他エピソードへは飛べない（ジャンプはページ送りのみ）。
- 連打は合流しない: タップ毎に `posTarget` が 1 spread 進み、`pos` が
  定速チェイスで追従する。10 taps/s 程度でも各タップが 1 ページ送りとして
  計上され、ページは連続値を通って高速にめくれる（アニメーションの
  キューイングは発生しない）。
- 章結合: 兄弟 leaf を一続きで読み、各章境の前にスペーサーを挿入して
  spread ペア境界に揃える（app.js と同一式 `(startIdx-spreadOff+2)%2`）。
- 進捗は常に「leaf パス + 章ローカル page」で保存・同期（`sync.js`
  と同じワイヤ {folder,page,total,ts}、2s デバウンス+バックオフ）。
- ズームは UIScrollView ベース（pinch/pan のみ、double-tap 拡大なし）。
  1x 時は pan ジェスチャを無効化して外側ページングにスワイプを渡す。
  ピンチ中は `onPinchState` でページドラッグを停止する。
- 複数ページ（`overview.js` 相当）: 右上グリッドボタン or ピンチインで
  `OverviewView` を開く。章見出し・章ローカルページ番号・現ページ
  ハイライト・現ページへ 1/3 位置スクロール・タップジャンプ
  （ページャと同じアニメーションで遷移）。
- キーボード（iPad/外付け）: ←=次 / →=前（章跨ぎ可、両端で no-op）/
  Home=即時で章頭・End=章末 spread 先頭ページへアニメーション遷移
  （web `spreads[r.hi].pages[0]` と同じ着地）/ G=複数ページ
  （web・Android と同じ RTL 規約）。
- chrome 配置は向きで分岐: **縦=従来の上部バー+下部スライダー**、
  **横=左右分割レール+下部コーナーのタップ方向ボタン**。見開きは
  高さ制約 fit で上下に余裕がなく左右に大きな余白ができるため、
  iPhone Duo HIG の "vertical controls" 指針（側面レールで
  コンテンツ縦幅を確保）に倣いつつ、Web クライアントの
  `#tapmode-controls`（画面下部左右のタップ方向ボタン）にも準拠する。
  - **左レール**（leading・上→下・上寄せ）: 閉じる / 見開き on/off /
    見開きずらし（spread 時のみ）
  - **右レール**（trailing）: カウンタ / 複数ページ / ⋯メニュー /
    縦章スライダー（`VerticalSlider`、上=章先頭・下=章末・下ドラッグ
    で進む）
  - **下部コーナー**: ◀=左タップで次へ（`tapForwardLeft`）を
    bottom-left、▶=右タップで次へを bottom-right に分割配置
    （web `#tapmode-controls` と同じ左右分割。アクティブ方向は
    accent 強調）
  - ⋯メニューには外部ディスプレイ切替+診断のみ残る（表示条件を
    満たさない時はボタン自体を非表示）
  画像は `spreadFit`/`spreadCell` 無変更で最大サイズのまま中央配置
  — 広い AR の見開きでレールが画像端に重なり得るが、レール背後の
  スクリムで可読性を担保する。`PairedReaderView` は対象外。
  Android は上部バー+overflow の構成で、iOS の横置きレールとは意図的に
  異なる。

## ブラウズ仕様（web parity）

- タイル/リスト/カード切替（永続化）、マルチサムネスプライト、
  単一子 flatten、self-tile（直下画像・混合フォルダの「このフォルダを読む」）、
  `N 件` カウンタ、`続きから: <name> p.<page>` ピル。
- ツリー自動更新: web の fill-poll 相当（3s 間隔・active 時のみ、
  `?since=<gen>` 差分）。手動「再読み込み」は /api/v1/index/refresh + 強制再取得。
- 隠しルート: GET で読み取り、トップレベルでフィルタ +
  「隠しルートを表示」トグル（web の 全表示 相当）。hide/unhide 操作 UI は Phase 5。

## オフラインDL（web parity: `offline-core.js` + `storeAdapter.js`）

- 作品タイル/行の右上円ボタン（`OfflineButton` = web `offlineControlsHtml` 相当）。
  状態機械: idle ↓ / listing 回転弧 / downloading 進捗リング+■ / stopping /
  partial ↓◯(黄) / complete ✓(緑) / confirm-delete 🗑(赤) / deleting。
- タップ: idle→即DL / downloading→中断(部分保持→partial) / partial→
  「続きをDL or 削除」シート / complete→確認armed(3s)→再タップで削除。
- 列挙: leaf フォルダをツリーから展開（親が直接画像を持つ場合は自身も leaf）。
  各 leaf を `/api/v1/images?folder=` で listing → `/view/`（原本設定時 `/image/`）で
  `Documents/BookqOffline/<enc(folder)>/<name>` へ逐次保存。
  records は leaf 毎に works.json へ永続化 {pageCount,cachedCount,bytes,names,…}。
- 読み出し: `RemoteImageLoader` が remote URL (`/view/`,`/image/`,`/thumb/`) を
  folder+name に戻してローカル優先（SW cache-first 相当）。Reader の leaf
  listing も `/api/v1/images` 失敗時は record の names ∩ 実在ファイルで代替。
- オフライン起動: ツリーは最終成功取得を Application Support に snapshot
  (`tree-<host>.json`)。boot probe（`/api/v1/version`）失敗でも snapshot があれば `.ready` で
  ライブラリを開き、ダウンロード済み作品を読める（web の SW cache parity）。
  バックグラウンド refresh 失敗はツリーが空の時だけエラー画面にする
  （stale ツリーがある限り閲覧継続 = web の SW NetworkFirst 相当）。
- ストレージ: 設定画面に「オフライン保存 N 作品・X MB」。上限超過
  （ディスク溢れ）は中断して toast 表示（web の quota modal 相当の扱いは flag）。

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
  MATCH 自動接続 / セッション情報 / 切断）。
- `Sync/PairedReaderView.swift` — pairedView.js 相当。自分の side の
  単ページ描画、タップゾーン/スワイプ/キー TURN(cross — ソロリーダーと
  同じく全ページ送り操作が章跨ぎ可)、章ローカルスライダー GOTO
  （`PairModel.chapterRange` で現在 chapterFolder の spread 範囲に
  スコープ）、offset/入替トグル。leader が閉じると
  SET_ACTIVITY selecting。
- `LibraryView` — leader+paired の作品タップは OPEN_WORK intent に
  ルーティング（solo リーダーは開かない）。phase→reading で
  PairedReaderView が全画面自動表示、手動 dismiss は workEpoch 毎に
  記憶され「同期中」バナーから再入室。

## 外部ディスプレイ投影（USB-C → モニタ）

- iOS 27+ の `ExternalNonInteractiveAccessory`（SwiftUI `.sceneAccessory`）
  を `ReaderView` に宣言。システムが接続ディスプレイに accessory シーンを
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
  規則で描画（外部 geometry から pageMode 決定、`work.withMode` で
  spread 再構成、`ReaderWork.spreadFit` 共有、RTL、chrome/gesture なし）。
  画像は `RemoteImageLoader.shared` のキャッシュをそのまま共用。
  accessory シーンには environment object が届かないため状態は
  `ExternalDisplayStore.shared`（シングルトン）経由。
- `ReaderView` が `Presentation`（work/currentIdx/pageAR/spreadOffset/
  landscapeSpread/urlFor）を `ExternalDisplayStore.shared` に公開。
  paired（dual-reader）中は投影しない（solo リーダーのみ）。
- iOS <27 では accessory API が無いため外部投影は無効（tv ボタン非表示）。

## 既知の制約

- webrtc-dc データプレーン・UI_SYNC ブラウズ同期・QR スキャンは非対応
  （server-ws plane とコード/MATCH 入力で代替）
- ページ画像は既定 `/view/`（web 既定は `/image/`。原本モードは設定で切替可）
- idb の HID 注入では swipe/pinch が成立しないため実機 QA が必要
- 外部ディスプレイはシミュレータで生成できないため投影経路は実機 QA のみ
  （単体テストは state machine/レイアウト helper のみカバー）

## テスト

- `BookqTests`（単体 + `SpecConformanceTests` 契約スイート）と
  `BookqUITests`（XCUITest UX スイート）の 2 ターゲット。`Bookq.xcscheme`
  の Testables に両方登録済みで `xcodebuild test` が両方走る。
- UI テストは `BookqUITests/UITestSupport.swift` が `-serverURL` /
  `-testToken` 起動引数で TEST_MODE サーバーへ直接接続する（fixture は
  android.yml と同じ合成木: Series/vol1+vol2, Other）。`-uitestReset`
  （または `BOOKQ_UI_TEST_RESET`）で起動毎に永続状態を初期化する —
  ローカルの読書位置・pair-sync・レイアウト設定を init で wipe し、
  Documents/ 配下のオフラインダウンロードとサーバー側の
  reading-positions（boot 内の初回 sync 前に DELETE）も初期化する。
  テスト間の状態持ち越しによるフレーク防止（#551）。タップ対象は
  `tile:<path>` / `selfTile:<path>` / `readerClose` / `readerCounter` /
  `layoutMenuBtn` / `offlineBtn:<path>` 等の accessibilityIdentifier
  （Android の testTag 相当。Browse/Search/Reader/Offline の主要操作をカバー）。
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
  `.github/scripts/ios-ui-test.sh`
  がシミュレータ選択（iPhone 13 優先・最新 runtime へフォールバック）→
  DerivedData キャッシュ → `build-for-testing` → `BookqTests` →
  `BookqUITests` を一括実行し、xcresult + サーバーログを artifact 化する。
  実行時間はジョブサマリに記録される（macOS 分は ubuntu の約10倍のため、
  required 化の判断材料とする）。
  **SDK ゲート**: アプリは iOS 27 SDK のシンボル
  （`ExternalNonInteractiveAccessory` / `sceneAccessory`、
  `ios/Bookq/External/`）を使うため、runner の iPhoneOS SDK が 27 未満
  ならテストはスキップされる（`#available` は実行時ガードのみで
  コンパイルには SDK 自体が必要）。イメージが再指向・退行した場合の
  安全網としてゲートは残してある。
  ローカル再現は `.github/scripts/ios-ui-test.sh`。
