# iOS クライアント 読書体験リライト 設計 (2026-12-15)

## 1. 目的

iOS クライアントを「漫画を読む道具」として作り直す。判断基準は次の 4 つ。

1. **めくりが指に吸い付く**: ページ送りは UIKit のネイティブスクロール物理 (120Hz、慣性、バウンス) で動かす。タップは指を離した瞬間に反応する。
2. **待たせない**: 画像は main スレッドで一切デコードしない。表示サイズに縮小デコードし、ディスクにキャッシュし、次のページを先読みする。2 回目以降の閲覧はネットワークを使わない。
3. **読むこと以外は消える**: 開いた直後だけクロームを出し、最初のページ送りで隠す。画面は消灯しない。ステータスバーとホームインジケータも隠す。
4. **再開が速い**: ライブラリの先頭に「続きを読む」棚を置き、シリーズ画面に「続きから読む」ボタンを置く。

既存の契約 (サーバー API・cross-runtime vectors・UI テストの識別子・起動引数) は守る。挙動を変えるものは本書に明記し、テストも同じ PR で更新する。

## 2. スコープ

| 区分 | 対象 |
|---|---|
| 書き直す | 画像パイプライン (`RemoteImageLoader` → `ImagePipeline`)、リーダー全体 (`ReaderView` → UIKit エンジン + `ReaderSession` + SwiftUI クローム)、ページ一覧 (Overview)、ブラウズ UI (ライブラリ・タイル・続きを読む棚・シリーズヘッダ・検索結果)、ダウンロード画面、ルート (TabView)、設定画面 |
| 中身を保ったまま手を入れる | `AppModel` (画像パイプラインの構成、リーダー表示の一本化、uitestReset の対象追加)、`OfflineStore` (`%` を含むファイル名の二重デコード修正)、`ProgressSync` (401/403 の無限リトライ修正)、`ReadingProgressStore` (フォアグラウンド復帰時の同期の single-flight)、`LibraryStore` (リーダー表示中はポーリング停止)、外部ディスプレイ (クロームの診断表示を撤去) |
| そのまま残す | `BookqCore` の既存型 (ReaderWork・BrowseModel・PairModels・CanonicalJSON・ImageURL・TreeModels)、`BookqAPI` の通信規約、`AuthManager`、`OnlineStatusStore`、`VisibilityStore`、`SearchModel` のサーバー検索部、`PairStore`/`PairSocket`、`PairedReaderView` (画像は新パイプライン経由になる)、`ZoomableScrollView` (ペアリーダー専用として残す) |
| 今回やらない (後続) | サーバー側のページ寸法 API、ペアリーダーの新エンジン統合、バックグラウンドダウンロード、縦スクロール (webtoon) モード、Universal Links |

デプロイターゲットは iOS 17.0 のまま。iOS 18 の API（`Tab` と `.sidebarAdaptable`、`.navigationTransition(.zoom)` と `matchedTransitionSource`）は `#available` で分け、iOS 17 では従来のタブバーと通常の遷移にする。`onGeometryChange`（値 1 つの形）と `OSAllocatedUnfairLock` は iOS 17 でも使える。（初版は 18.0 に上げていたが、Discussion #736 のレビューを受けて戻した。）

## 3. 全体構成

```
SwiftUI シェル  RootView → MainTabView (ライブラリ / ダウンロード)
                  └ fullScreenCover (1 か所だけ): ReaderScreen | PairedReaderView
ReaderScreen    ZStack { ReaderEngineView(UIKit) ; ReaderChrome(SwiftUI) ; 一時表示 }
ReaderSession   @Observable。読書状態の唯一の持ち主。エンジンへは ReaderEngine プロトコルで命令
ImagePipeline   actor。取得 → ディスクキャッシュ → ImageIO 縮小デコード → メモリ LRU
BookqCore       純粋ロジック (配置計算・タップ判定・デコード寸法・先読み順・章移動)
```

## 4. BookqCore 追加 (純粋ロジック、`swift test` で検証)

新規ファイル `ios/Packages/BookqCore/Sources/BookqCore/ReaderLayout.swift`。UIKit・CryptoKit を使わない (Linux でビルドできること。`CGFloat`/`CGSize` は既存の Portability シムで足りる)。

```swift
public enum ReadingDirection: String, Codable, Sendable, CaseIterable {
    case rightToLeft = "rtl"   // 漫画。spread 0 が右端
    case leftToRight = "ltr"
}

/// 横一列に並んだ spread スロットの座標計算。pitch はスロット 1 つの幅 (pt)。
public struct PagerStrip: Equatable, Sendable {
    public var count: Int
    public var pitch: CGFloat
    public var direction: ReadingDirection
    public init(count: Int, pitch: CGFloat, direction: ReadingDirection)
    public var contentWidth: CGFloat                     // count * pitch (count<=0 なら 0)
    public func slot(of spread: Int) -> Int              // rtl: count-1-spread, ltr: spread
    public func offsetX(of spread: Int) -> CGFloat       // slot * pitch
    /// contentOffset.x → 連続 spread 位置 (例 2.4)。rtl では x が増えると spread は減る。範囲外もそのまま外挿する
    public func spreadPosition(atOffsetX x: CGFloat) -> CGFloat
    /// 最も近い spread (0...count-1 にクランプ)
    public func nearestSpread(atOffsetX x: CGFloat) -> Int
}

public enum TapIntent: Equatable, Sendable { case next, previous, toggleChrome, none }

/// 既存 zoneAction (30/40/30、tapForwardLeft) をそのまま使う。
/// zoomed のとき端ゾーンは .none、中央は .toggleChrome。
public func tapIntent(frac: Double, tapForwardLeft: Bool, zoomed: Bool) -> TapIntent

public enum DecodeMath {
    /// source(px) を box(px) に収める寸法。拡大しない。どちらかが 0 以下なら source を返す
    public static func fitPixelSize(source: CGSize, box: CGSize) -> CGSize
    /// ImageIO の kCGImageSourceThumbnailMaxPixelSize に渡す値 (fit した長辺、切り上げ、最小 1)
    public static func maxPixelSize(source: CGSize, box: CGSize) -> Int
}

public enum PrefetchPlan {
    /// spread s の周囲で温めるページ (global index、spacer 除外、重複なし) を近い順に返す。
    /// 順序: k = 1, 2, … について s+k (k ≤ ahead)、s-k (k ≤ behind) の順。既定値では s, s+1, s-1, s+2, s-2, s+3, s+4。範囲は [s-behind, s+ahead]
    public static func pages(around spread: Int, in work: ReaderWork,
                             ahead: Int = 4, behind: Int = 2) -> [Int]
}

extension ReaderWork {
    /// 次の章の先頭ページ (global)。最後の章なら nil
    public func nextChapterFirstPage(after globalIdx: Int) -> Int?
    /// 前の章の先頭ページ。最初の章なら nil
    public func previousChapterFirstPage(before globalIdx: Int) -> Int?
    public func isLastSpread(_ s: Int) -> Bool
}
```

既存の `PageTurnMath` と `neighborFrames` のうち、新しいリーダーと外部ディスプレイが使う規則（`commitDirection`・`projectedDistance`・`neighborFrames`）だけを残す。旧ページャのドラッグ計算（`dragDirection`・`dragDelta`・`rangeClamp`・`neighborSpreads`）は、使っているのがテストだけになったので、統合後にテストごと削除した。

## 5. 画像パイプライン (`ios/Bookq/Images/`)

### 5.1 方針

- main スレッドではデコードもファイル I/O もしない。
- ページは 1 枚につき 1 回だけ取得する。`?w=1600` の「速い層」は廃止する (`/view` は jpg/png では原本をそのまま返すため、速い層は二重取得と劣化表示を生むだけだった)。
- ページ URL は従来どおり `config.originalImages` で `/image/` と `/view/` を切り替える。
- 取得した生バイトは `Caches` にスコープ (host|email) 別に保存する。次回以降はディスクから読む。
- ImageIO で表示サイズに縮小デコードする (`CGImageSourceCreateThumbnailAtIndex`、`ShouldCacheImmediately`、`CreateThumbnailWithTransform`)。
- デコード前にヘッダから画素寸法を読み、アスペクト比ストアに記録する。リーダーはこれで先読み済みページの寸法を表示前に知れる。

### 5.2 API

```swift
struct ImageRequest: Hashable, Sendable {
    enum Target: Hashable, Sendable {
        case fit(width: Int, height: Int)   // 画素の箱。DecodeMath.maxPixelSize で長辺を決める
        case original                        // 原寸デコード (ズーム用)
    }
    var url: URL
    var target: Target
}
enum ImagePriority: Int, Comparable, Sendable { case low, normal, high }
struct DecodedImage: @unchecked Sendable {
    let image: UIImage            // 準備済み (デコード済み) bitmap、scale 1
    let sourcePixelSize: CGSize   // 元画像の画素寸法
    var aspectRatio: CGFloat { sourcePixelSize.width / max(sourcePixelSize.height, 1) }
}
enum ImagePipelineError: Error, Equatable {
    case notConfigured, cancelled, decodeFailed, unavailable(status: Int?)
}

actor ImagePipeline {
    static let shared: ImagePipeline
    struct Configuration: Sendable {
        var scope: String                                   // "host|email"
        var fetch: @Sendable (URL) async throws -> Data     // BookqAPI.imageData (401 refresh 込み)
        var offlineFile: @Sendable (URL) async -> URL?      // OfflineStore.localFileURL(remoteURL:)
    }
    // configure / reset / clearMemory は nonisolated の同期関数 (lock で保護)。await を付けずに呼ぶ。
    // 戻った時点で効いているので、起動直後に image() が .notConfigured になる競合がない。
    nonisolated func configure(_ c: Configuration)      // epoch++、メモリ破棄、実行中ジョブ取消、ディスクはスコープ別ディレクトリへ
    nonisolated func reset()                            // ログアウト: epoch++、メモリ破棄、ジョブ取消
    nonisolated func cached(_ r: ImageRequest) -> DecodedImage?        // メモリのみ。同期。同じ URL のより大きいデコードがあればそれを返す
    nonisolated func cachedAnySize(for url: URL) -> DecodedImage?      // 寸法未確定の初回描画用
    func image(_ r: ImageRequest, priority: ImagePriority = .high) async throws -> DecodedImage
    func prefetch(_ rs: [ImageRequest])     // low。前回の prefetch 集合にあって今回無いものは、誰も await していなければ取消
    nonisolated func aspectRatio(for url: URL) -> CGFloat?             // AspectRatioStore
    func diskUsageBytes() async -> Int64
    func clearDiskCache() async
    nonisolated func clearMemory()
}
```

- 読み順: メモリ → オフライン保存ファイル → ディスクキャッシュ → ネットワーク。
- 重複排除: 同じ URL のバイト取得は 1 本にまとめる。同じ `ImageRequest` のデコードも 1 本にまとめる。待っている呼び出し元が全員キャンセルし、prefetch でもない場合だけ、下のジョブを取り消す。
- 並列上限: ネットワーク 6、デコード 3。待ち行列は priority の高い順に処理する。
- epoch: `configure`/`reset` より前に始まったジョブの結果はキャッシュに書かず、`cancelled` で返す (旧 `RemoteImageLoaderTests.testClearDropsInFlightFetch` の意味を引き継ぐ)。
- メモリキャッシュ: `NSCache`。コストは `width*height*4`、上限は `min(物理メモリ/8, 384MB)`。メモリ警告で全破棄する。
- ディスクキャッシュ: `Caches/BookqImages/<sha256(scope) 先頭16>/<sha256(url)>`。上限 1.5GB を超えたら更新日時の古い順に 80% まで削る。読み出し時に更新日時を触る。失敗レスポンスは保存しない。
- `AspectRatioStore`: キーは `url.path` (`/view` と `/image` を同じ扱いにする)。`OSAllocatedUnfairLock` で保護し、同期で読める。`Application Support/bookq-aspect-ratios.json` に 2 秒遅延でまとめて保存する。2 万件を超えたら古いものから捨てる。
- 接続状態の判定には、従来どおり `BookqAPI.imageData` の報告を使う (挙動は変えない)。

### 5.3 SwiftUI ビュー

`RemoteImageView(url:contentMode:retryable:onImageLoaded:)` の API を保つ (カバー・ペアリーダー・外部ディスプレイが使う)。中身は `ImagePipeline` に置き換える。

- 自身の表示サイズ × displayScale を箱にしてデコードする。
- 同期キャッシュヒットなら最初の描画から画像を出す。
- URL が変わったら古い画像を残さない (ページ取り違えの修正)。
- 読み込み完了時にフェードインする。
- 失敗表示 (⚠ + 再読み込み) の振る舞いは従来どおり。

`RemoteImageLoader` は削除する。`RemoteImageLoaderTests` は `ImagePipelineTests` に置き換える。

## 6. リーダー (`ios/Bookq/Reader/`)

### 6.1 構成

```
ReaderScreen.swift            SwiftUI 入口 ReaderScreen(path:)。Session を作り、Engine とクロームを重ねる
ReaderSession.swift           @MainActor @Observable。状態・意図・保存・外部ディスプレイ公開
ReaderPreferences.swift       @MainActor @Observable。UserDefaults "bookq.reader.*"
Engine/ReaderEngineView.swift UIViewControllerRepresentable
Engine/ReaderPagerController.swift   UIViewController (ページング + ズーム + ジェスチャ + キー)
Engine/SpreadView.swift       1 spread (1〜2 ページ) の配置
Engine/PageImageView.swift    1 ページ (UIImageView + 読み込み表示 + 失敗/再試行)
Chrome/ReaderChrome.swift     縦: 上バー + 下スクラバー / 横: 左右レール
Chrome/ReaderScrubber.swift   章内スライダー (RTL)。ドラッグ中はページ番号 + サムネイルの吹き出し
Chrome/ReaderSettingsSheet.swift     読書設定 (ReaderPreferencesSections を内包)
Chrome/ReaderTransientViews.swift    章名バナー、読了カード、読み込み/エラー
OverviewView.swift            全画面のページ一覧 (書き直し)
ProgressSync.swift            残す (401/403 を drop 扱いに修正)
ZoomableScrollView.swift      残す (PairedReaderView 専用)
ReaderView.swift / VerticalSlider.swift   削除
```

### 6.2 ReaderSession

```swift
@MainActor @Observable final class ReaderSession {
    enum LoadState: Equatable { case loading, ready, empty, failed(String) }
    struct Dependencies {
        var api: BookqAPI?
        var tree: [TreeNode]
        var progress: ReadingProgressStore
        var offline: OfflineStore
        var originalImages: Bool
        var external: ExternalDisplayStore?   // nil = 投影しない (テスト)
        var pipeline: ImagePipeline = .shared
    }
    init(path: String, deps: Dependencies, prefs: ReaderPreferences)

    let path: String
    let prefs: ReaderPreferences
    private(set) var loadState: LoadState
    private(set) var work: ReaderWork?
    private(set) var currentIdx: Int          // global。現在 spread の先頭ページ
    private(set) var currentSpread: Int
    private(set) var spreadOffset: Int        // 0 / 1 (表紙単独)
    private(set) var viewport: CGSize
    private(set) var isZoomed: Bool
    private(set) var chapterBanner: String?   // 章をまたいだ直後 1.5 秒
    private(set) var endReached: Bool         // 最後の spread で「次へ」を押した
    var chromeVisible: Bool                   // 開いた直後 true。最初のページ送りで false
    var overviewPresented: Bool
    var settingsPresented: Bool
    weak var engine: ReaderEngine?

    var pageMode: ReaderPageMode
    var counterText: String                   // "N / M" 章ローカル (従来と同一の算出)
    var workTitle: String                     // 作品 (クリックしたパスの親を含む表示名)
    var chapterTitle: String?                 // 章が複数あるときの現在の章名
    var sliderMax: Int; var sliderValue: Int  // ReaderWork.chapterSliderMax / idxToChapterSlider
    var hasNextChapter: Bool; var hasPreviousChapter: Bool
    func aspectRatio(ofPage idx: Int) -> CGFloat   // 実測 → AspectRatioStore → lastAR(既定 0.7)
    func pageURL(_ idx: Int) -> URL?

    func load(viewport: CGSize) async
    func viewportChanged(_ size: CGSize)
    func turn(_ intent: TapIntent)            // .next/.previous。spread 単位。端では endReached/ハプティクス
    func goTo(page idx: Int, animated: Bool)
    func scrub(to sliderValue: Int)           // スクラバー確定時。アニメーションなしで着地
    func goToNextChapter(); func goToPreviousChapter()
    func toggleChrome(); func setLandscapeSpread(_ on: Bool); func toggleSpreadOffset()
    func setDirection(_ d: ReadingDirection)
    func dismissEndCard(); func restartFromBeginning()
    // エンジンから
    func engineDidChangeSpread(_ s: Int, userInitiated: Bool)   // ドラッグ中も中点を越えたら呼ぶ
    func engineDidSettle(on s: Int)
    func engineZoomChanged(_ zoomed: Bool)
    func pageDidLoad(_ idx: Int, aspectRatio: CGFloat)
    // 終了
    func flush()                              // 保存 + ProgressSync.flush
    func close()                              // flush + 外部ディスプレイ終了
}

@MainActor protocol ReaderEngine: AnyObject {
    func reloadLayout(scrollTo spread: Int)   // spreads 再構成後
    func scroll(to spread: Int, animated: Bool)
    func resetZoom(animated: Bool)
    func pageGeometryChanged()                // アスペクト比が判明した。現在 spread を保ったまま再配置
}
```

- **読み込み**: 従来の `ReaderView.load` と同じ手順。`ReaderWork.chapters(for:in:)` → 空章は `/api/v1/images` (失敗時はダウンロード済みの名前) → `assemble` → 保存位置から `resumeGlobalIndex`。**オフラインでダウンロード済みの作品は、ネットワークを待たずにダウンロード済みの名前で開く** (`api.images` を 4 秒で打ち切る。章の全ページを保存してあるときか、端末がオフラインのときだけ。オンラインで一部だけ保存した章は listing を待つ)。
- **保存**: 従来と同じ意味。複数章なら `chapter.fullPath` と章ローカルのページ、単章なら `path` と `currentIdx`。着地から 500ms 後に `progress.record`。`flush()` は scenePhase が非 active になったときと閉じるときに呼ぶ。
- **ページ送り**: `turn(.next)` は次の spread へ進める。読み進める方向はタップ時点で `currentSpread` に反映し、エンジンには `scroll(to:animated:)` を命じる (連打は 1 回ごとに 1 spread)。最後の spread での `.next` は `endReached = true` と軽いハプティクス。最初の spread での `.previous` はハプティクスだけ。
- **章**: `currentIdx` の章が変わったら `chapterBanner` に章名を 1.5 秒出し、selection ハプティクスを鳴らす。
- **クローム**: 開いた直後は表示する (UI テストの前提)。ページ送り (タップ・スワイプ・キー) が起きたら隠す。中央タップで切り替える。
- **向きとモード**: `pageMode = ReaderWork.pageMode(for: viewport, landscapeSpread: prefs.landscapeSpread)`。変わったら `withMode` で spreads を作り直し、`spreadOf(currentIdx)` を保って `engine.reloadLayout`。spread を出るときに `spreadOffset = 0`、spread に入るときは `currentIdx` を偶数に丸める (従来どおり)。
- **先読み**: アニメーションするめくりの開始 (1 フレーム後) と着地で、`PrefetchPlan.pages(around:)` の URL を `.fit(画面画素)` で `pipeline.prefetch` する。
- **外部ディスプレイ**: アニメーションするめくりの開始（カウンタの 1 フレーム後。ディスプレイが接続しているときだけ）・着地・アスペクト比判明・再構成のたびに `ExternalDisplayStore.Presentation` を公開する (従来と同じ構造)。リーダー本体 (`ReaderSessionView`) は `ExternalDisplayStore` を observe しない。observe するのは tv ボタンと、accessory シーンを宣言する `ExternalAccessoryModifier` (`userEnabled` を読むため。接続の可否は `onAvailabilityChange` でストアに報告する) で、modifier が描き直しても中身のリーダーは描き直さない。
- **画面消灯**: `prefs.keepScreenOn` のとき、表示中は `UIApplication.shared.isIdleTimerDisabled = true`。閉じたら元に戻す。

### 6.3 エンジン (UIKit)

```
ReaderPagerController.view
 └ zoomScrollView      UIScrollView。min 1 / max 4。1 倍のときはパン無効
    └ stripContainer   viewForZooming。大きさ = viewport
       └ pagerScrollView   ページング用。frame = stripContainer 全体 (peek 時は中央の pitch 幅、clipsToBounds=false)
          └ SpreadView × (現在 ±2 だけ保持し、プールで使い回す)
             └ PageImageView × 1〜2
```

- **配置**: `PagerStrip(count: spreads.count, pitch:, direction: prefs.direction)`。spread s の frame は `x = strip.offsetX(of: s)`、幅 pitch、高さ viewport。SpreadView の中で `ReaderWork.spreadFit(ars:gap:5,in:)` の大きさに各ページを並べ、中央に置く。rtl では spread の 1 ページ目を右側に置く (ltr は左)。
- **ページング**: `isPagingEnabled = true`、`contentInsetAdjustmentBehavior = .never`、スクロールインジケータなし、`decelerationRate = .fast`。`scrollViewDidScroll` で `strip.nearestSpread` が変わったら `session.engineDidChangeSpread(s, userInitiated: true)` を呼ぶ。ただし、プログラムによるアニメーション中は呼ばない。`DidEndDecelerating` と `DidEndScrollingAnimation` で `engineDidSettle`。
- **横向き単ページの隣ページ表示 (#496 を引き継ぐ)**: 横向き・`.single`・`prefs.landscapePeek` のとき、pitch は「現在ページの fit 幅 + 10pt」にする。`pagerScrollView` を中央に pitch 幅で置き、`clipsToBounds = false` にする。親ビューの `hitTest` で画面全体のタッチを pagerScrollView に回す。これで前後のページが左右の余白に見え、スワイプで帯ごと 1 ページ動く。
- **タップ**: 1 本指タップ (`UITapGestureRecognizer`、`cancelsTouchesInView = false`) を `tapIntent(frac:tapForwardLeft:zoomed:)` で判定する。端は指を離した瞬間にめくる (待たない)。中央もすぐにクロームを切り替える。ズーム中は端のタップは何もせず、中央のタップで 1 倍へ戻す (web の zoom.js と同じ)。
- **ダブルタップでズームは入れない**: main の製品判断 (PR #173 で依頼者が「ダブルタップで拡大は不要」とした。ズームはピンチとパンのみ) に合わせる。入れると、中央の 1 回タップをダブルタップと区別するために 0.25 秒待つことになる。端のダブルタップは 2 回めくりになる (連打を数える方針と一致)。
- **ピンチ**: `zoomScrollView` で spread 全体を拡大する (見開きの両ページをまたいで拡大・パンできる)。ズーム中は `pagerScrollView.isScrollEnabled = false`、`zoomScrollView` のパンを有効にする。ピンチイン一覧: ピンチ開始時の倍率 × 指の比率 ≤ 0.6、かつ開始時の倍率 ≤ 1.01 なら Overview を開く (絶対値で判定し、ズーム解除で誤って開くバグを直す)。
- **ズーム中の端引っ張り**: ズーム中に内容の端を 60pt 以上越えて離したら、その方向へめくる (rtl では左端を越える = 次へ)。ハプティクスを鳴らしてズームをリセットする。
- **めくり時のズームリセット**: spread が変わったら必ず 1 倍に戻す。
- **高解像度化**: ズームが終わって倍率 ≥ 1.5 になったら、表示中のページを箱 × min(倍率, 3) でデコードし直して差し替える。1 倍に戻ったら通常サイズに戻す。
- **PageImageView**: 同期キャッシュがあれば即表示する。無ければ `Task` で `pipeline.image(_, priority: .high)` を呼ぶ。再利用・解放のときは Task を cancel する。読み込み中はページ枠 (背景よりわずかに明るい矩形) と小さなスピナーを出す (0.3 秒遅れて表示)。失敗時は ⚠ + 「再読み込み」ボタン。届いた画像は 0.15 秒でフェードインする。アスペクト比が分かったら `session.pageDidLoad`。
- **キーボード** (`UIKeyCommand`、`wantsPriorityOverSystemBehavior`): ← / → は向きに応じて次・前 (rtl: ← = 次)、スペース = 次、Shift+スペース = 前、Home / End = 章の先頭・末尾、G = 一覧、Esc = 閉じる、Enter = クローム切り替え。
- **アクセシビリティ**: pager は 1 つの要素として振る舞う (label「ページ N / M」、`accessibilityScroll` で左右めくり、`.adjustable` で増減)。
- **ステータスバー/ホームインジケータ**: SwiftUI 側で `.statusBarHidden(!chromeVisible)`、`.persistentSystemOverlays(chromeVisible ? .automatic : .hidden)`。

### 6.4 クローム (SwiftUI、Liquid Glass / material)

- **縦向き**: 上部に閉じる ✕ (`readerClose`)、中央に作品名と章名を 2 行、右に一覧ボタンと設定ボタン。下部にカウンタ「N / M」(`readerCounter`)、章内スクラバー (`readerSlider`)、前の章 / 次の章ボタン (章が複数あるとき)。
- **横向き**: 左レールに ✕・見開き切替・表紙単独切替。右レールにカウンタ・一覧・設定・縦スクラバー。spread の左右余白に収まるよう、背後に薄いスクリムを敷く (#479 の配置を引き継ぐ)。
- **スクラバー**: RTL (右端 = 章の先頭)。つまみを掴んだときだけ動く (どこを触っても飛ぶ挙動はやめる)。ドラッグ中は吹き出しにサムネイル (`/thumb ?w=200`) と「p.N」を出す。指を離したときに `session.scrub(to:)` で 1 回だけ着地する (途中のページをめくり続けない)。VoiceOver では「N ページ目 / M」。
- **外部ディスプレイボタン**: 接続可能なときだけ出す。診断テキストは撤去する。
- **背景色**: `prefs.background` (黒 / ダークグレー / 白)。
- **一時表示**: 章名バナー (上部カプセル)、読了カード (「読了」、「最初から読む」、「閉じる」)、読み込み中、エラー (「閉じる」「再試行」)。

### 6.5 読書設定 (`ReaderPreferences`、UserDefaults `bookq.reader.*`)

| キー | 既定 | 意味 |
|---|---|---|
| direction | rtl | 読む方向。ltr に切り替えたら tapForwardLeft も false にする (ユーザーは再度切替できる) |
| landscapeSpread | true | 横向きで見開き |
| tapForwardLeft | true | 左タップで次へ |
| pageTurnAnimation | true | false ならタップ・キーのめくりはアニメーションなし |
| keepScreenOn | true | 読書中は消灯しない |
| landscapePeek | true | 横向き単ページで前後ページを余白に見せる |
| background | black | black / gray / white |
| haptics | true | 章移動・本の端のハプティクス |

`ReaderPreferencesSections()` は Form に埋め込める `View` で、リーダー内の設定シートとアプリの設定画面の両方が使う。

### 6.6 ページ一覧 (OverviewView)

- リーダーの上に全画面で重ねる (sheet にしない)。
- 章が複数あれば章ごとに見出しを付ける。番号は章ローカル。スペーサーは出さない。
- セルは実際のアスペクト比 (分かっていなければ 0.7) で並べる。サムネイルは `/thumb ?w=400`。
- 現在ページを枠で強調し、開いたときに画面の 1/3 の位置へスクロールする。
- タップするとアニメーションなしでそのページに着地して閉じる。
- 閉じるボタンと Esc / G で閉じる。

## 7. ライブラリ・シェル

### 7.1 ルートと表示の一本化

- `RootView` は phase で分岐する。`.ready` のとき `MainTabView` (`TabView`、`.sidebarAdaptable`) を出す。タブは「ライブラリ」(`books.vertical`) と「ダウンロード」(`arrow.down.circle`)。
- リーダーの表示は `MainTabView` の 1 つの `fullScreenCover(item:)` に統一する。`enum ReaderPresentation: Identifiable { case solo(String), paired }`。ソロは `model.openReader` から作る。ペアは従来の `PairReaderGate` の規則から作る。手動で閉じたら workEpoch ごとに記憶し、バナーから再入室できる。
- 可能ならタイルからリーダーへ `.navigationTransition(.zoom(sourceID:in:))` で拡大遷移する (失敗したら通常の fullScreenCover)。
- リーダー表示中は `LibraryStore` のポーリングを止め、閉じたら再開する。
- scenePhase が `.active` になったら `progress.syncWithServer()` を呼ぶ (多重実行しない)。

### 7.2 ライブラリ (ルート)

- `.searchable("作品を検索")` は常に付ける (接続状態で NavigationStack を作り直さない)。
- 上から順に次を並べる。
  1. 「続きを読む」棚 (`continueShelf`)。`progress.entries` を ts の新しい順に最大 12 件、visibility で見えないものとツリーに無いものは除く。カードは大きめのカバー、作品名 (親/子)、章名、`p.N / M`、進捗バー (`resume:<path>`)。
  2. 「すべての作品」見出しと `N 件`。
  3. 作品グリッド。
- **タイル**: 2:3 のカバー (角丸 10、細い枠線)。カバー下端に進捗バー、題名は 2 行 `.subheadline.weight(.semibold)`、親名は `.caption` の淡色。右上にダウンロードボタン (`offlineBtn:<path>`、当たり判定 44pt)。長押しメニューは「読む」「最初から読む」「ダウンロード / 削除」「非表示 / 表示」(全表示モードのときだけ)。
- 識別子と文字列は全て保つ (`tile:` `selfTile:` `offlineBtn:` `layoutMenuBtn` `settingsBtn` `pairBtn` `facetBtn` `visToggle:` `visBadge:`、`N 件`、`リスト`、`一致する結果がありません`)。
- サムネイル幅はタイル幅 × displayScale から 200 / 400 / 800 を選ぶ。

### 7.3 シリーズ画面 (掘り下げた階層)

階層の直下に作品 (画像だけのフォルダ) があるときは、先頭にシリーズヘッダを置く (`seriesHeader`)。

- ヘッダの内容: 大きなカバー、題名、「N 冊」または「全 N 話」、進捗 (読んだ冊数 / 全体)。
- 主ボタン: 読みかけがあれば「続きから読む (第2巻 p.12)」、なければ「最初から読む」(`seriesPrimaryBtn`)。

### 7.4 検索

- サーバーのメタデータ検索の結果に、ツリーのフォルダ名一致を加える (NFC + 大文字小文字を無視、最大 100 件)。後者は「フォルダ名で一致」節に出す。
- フォルダ名一致はオフラインでも使える。
- 両方とも空なら「一致する結果がありません」を出す。
- UI テストは「一致しない語」で空表示を確認するように変える。

### 7.5 ダウンロード画面

- `OfflineStore.records` を作品単位でまとめて並べる。
- 行の内容: カバー、題名、ページ数、サイズ、状態 (完了 / 一部 N% / ダウンロード中の進捗)。
- タップで開き、スワイプで削除 (確認付き)。
- 上部に合計容量を出す。
- 空のときは「ダウンロード済みの作品はありません」。

### 7.6 設定画面

- 項目: サーバー、アカウント、原本画像、読書設定 (`ReaderPreferencesSections`)、画像キャッシュの容量と消去 (`ImagePipeline`)、オフライン保存の合計、バージョン。
- 従来の `URLCache` 表示は撤去する (画像はそこを通らないため)。

## 8. 守る契約

- 起動引数 `-serverURL` / `-testToken` / `-testRefreshToken` / `-uitestReset`。`-uitestReset` は従来の対象に加えて、`bookq.reader.` で始まる UserDefaults キー、`Caches/BookqImages`、`Application Support/bookq-aspect-ratios.json` も消す。
- `ReaderUITests`:
  - Series/vol1 を開くと `readerCounter` が `1 / 3`。
  - x=0.15 のタップで次、x=0.85 のタップで前。
  - `readerClose` で閉じると `tile:Series/vol1` に戻る。
  - クロームは最初のページ送りで隠れる。テストではカウンタを読む前に、カウンタが無ければ中央をタップして表示させる。
- 進捗の意味 (葉パス + 章ローカルページ)、ProgressSync のワイヤ。保存キーは実装で `bookq_progress_v2:<host>|<email>` に変えた (パスのバイト列をキーにする。v1 では NFC と NFD の綴りのフォルダが 1 件に潰れていた)。v2 の無いスコープは最初の読み込みで v1 を写し、v1 は書き換えない。
- `api/vectors/*` と `ConformanceVectorsTests.swift` (ファイル名を含む)。`SpecConformanceTests` / `SpecExamples`。
- バンドル ID、スキーム、ターゲット名、`ios-test` ジョブ。

## 9. テスト

- BookqCore: `ReaderLayoutTests` (PagerStrip の rtl/ltr 往復、tapIntent、DecodeMath、PrefetchPlan、章移動)。
- BookqTests:
  - `ImagePipelineTests` (重複排除、キャッシュヒットで再取得しない、epoch で破棄、ディスクキャッシュ往復、縮小デコード寸法、オフラインファイル優先)。
  - `ReaderSessionTests` (読み込みと再開位置、turn と端、章またぎのバナー、保存の意味、モード切替時の位置保持、クロームの自動非表示)。
  - `ReaderPreferencesTests`。
  - `OfflineStore` の `%` ファイル名。
  - ProgressSync の 401 drop。
- BookqUITests: 既存の 8 本を更新する。追加: 設定シートを開く、一覧を開いてページへ飛ぶ、続きを読む棚が出る、ダウンロードタブ、ローカル名検索。

## 9.5 実装担当間のインターフェース (段階 2)

リーダーは B1 (セッション・エンジン・入口) と B3 (クローム・設定・一覧・一時表示) に分けて並列に書く。互いが依存する型と関数は次のとおり。

B1 が提供する:

```swift
struct ReaderScreen: View { init(path: String, startFromBeginning: Bool = false) }   // EnvironmentObject: AppModel, ReadingProgressStore, OfflineStore, ExternalDisplayStore
// startFromBeginning: 保存位置を無視し、path に当たる章 (fullPath == path か path + "/" で始まる最初の章) のページ 0 から開く。「最初から読む」用
// ReaderSession (6.2) に加えて:
extension ReaderSession {
    var isLandscape: Bool                              // viewport.width >= viewport.height
    func thumbnailURL(ofPage idx: Int, width: Int) -> URL?   // /thumb (w は 200/400/800)
    func retry() async                                // failed から読み込み直す
    func setLandscapePeek(_ on: Bool)                 // 再配置が要る設定はセッション経由で変える
    func setBackground(_ bg: ReaderBackground)
    func setKeepScreenOn(_ on: Bool)
    func pageIndex(forSliderValue v: Int) -> Int?     // work.chapterSliderToIdx(v, at: currentIdx)。スクラバーの吹き出し用
    func chapterLocalPageNumber(ofPage idx: Int) -> Int   // 1 始まり。一覧の番号と吹き出しの「p.N」
}
```

`ReaderPreferences` の向きの変更は `prefs.applyDirection(_:)` (B3) に集約する。direction を変え、`tapForwardLeft = (d == .rightToLeft)` にする。`session.setDirection(_:)` はこれを呼んでから `engine.reloadLayout` する。設定画面 (session なし) は `prefs.applyDirection` を直接呼ぶ。

アクセシビリティ識別子 (UI テストが使う。既存の `readerClose` `readerCounter` `readerSlider` は保つ):

| 識別子 | 持ち主 | 対象 |
|---|---|---|
| `readerPager` | B1 | ページャ (1 要素、label「ページ N / M」) |
| `readerOverviewBtn` / `readerSettingsBtn` | B3 | クロームの一覧・設定ボタン |
| `readerPrevChapterBtn` / `readerNextChapterBtn` | B3 | 前の章 / 次の章 |
| `readerSpreadToggle` / `readerOffsetToggle` / `readerExternalBtn` | B3 | 見開き切替 / 表紙単独 / 外部ディスプレイ |
| `readerOverview` / `overviewClose` / `overviewCell:<global idx>` | B3 | 一覧の根・閉じる・各セル |
| `readerSettings` / `readerSettingsDone` | B3 | 設定シートの根・完了 |
| `readerChapterBanner` / `readerEndCard` / `readerRestartBtn` / `readerEndCloseBtn` | B3 | 章バナー・読了カード |
| `readerLoading` / `readerError` / `readerRetryBtn` | B3 | 読み込み中・エラー |

クロームを隠すときは描画しない (`if session.chromeVisible { ... }`)。不透明度 0 で残すと UI テストの `exists` が真のままになる。

B3 が提供する (ReaderScreen が組み立てる):

```swift
@MainActor @Observable final class ReaderPreferences { static let shared; static let keyPrefix = "bookq.reader."; init(defaults:) ... }  // 6.5
enum ReaderBackground: String, CaseIterable, Sendable { case black, gray, white }   // var color: Color, var uiColor: UIColor
struct ReaderChrome: View { init(session: ReaderSession, onClose: @escaping () -> Void) }
struct ReaderTransientLayer: View { init(session: ReaderSession, onClose: @escaping () -> Void) }  // 章バナー、読了カード、読み込み、エラー
struct OverviewView: View { init(session: ReaderSession) }          // session.overviewPresented を false にして閉じる
struct ReaderSettingsSheet: View { init(session: ReaderSession) }
struct ReaderPreferencesSections: View { init(session: ReaderSession? = nil) }  // session があれば 6.2 の setter 経由で変更する
```

B2 は `ReaderScreen(path:startFromBeginning:)`、`ReaderPreferences.keyPrefix`、`ReaderPreferencesSections()` だけを使う。`ReaderPresentation` は `case solo(path: String, fromStart: Bool)` と `case paired` にする。

ページ画像の `ImageRequest` は `ReaderSession.pageRequest(_ idx: Int) -> ImageRequest?` (B1) の 1 か所で作る。先読みと PageImageView が同じキーを使わないとキャッシュに当たらないため。箱は viewport × displayScale を 128px 単位に切り上げた大きさ。

## 10. 実装順と担当

1. 段階 1 (並列): A0 = BookqCore 追加 + テスト / A = 画像パイプライン + RemoteImageView 置換 + 呼び出し側の付け替え + OfflineStore 修正 + テスト。
2. 統合ビルド・単体テスト (メインセッション)。
3. 段階 2 (並列): B1 = リーダー一式 + ReaderUITests / B2 = シェル・ライブラリ・ダウンロード・設定 + LibraryUITests。ファイルの持ち分は重ならないようにする (AppModel・RootView・Browse・Downloads・Settings・Library は B2、Reader・External・ProgressSync は B1)。
4. 統合ビルド・全テスト・Simulator 検証 (メインセッション)。
5. 多観点レビュー → 修正 → 再検証。
