# iOS Reading UX Rewrite Implementation Plan

> **REQUIRED SUB-SKILL:** Use superpowers:executing-plans (native execution in this session; no subagent execution because the session instructions prohibit subagents unless explicitly requested) to implement this plan task-by-task.

**Goal:** Rebuild the iOS client's hot reading path — browse scrolling, image loading, reader opening, and page turning — so the app is measurably responsive and cache-hit driven while preserving auth, offline, hidden-root, pair-reader, external-display, spread/chapter, and accessibility behavior.

**Architecture:** Keep SwiftUI for navigation/chrome and BookqCore for pure domain semantics. Add an indexed browse model, a scoped actor-backed media pipeline (compressed-byte disk cache + prepared-image memory cache + prefetch generations), UIKit collection-view browse/search surfaces, and a specialized UIKit zoomable reader image view. Add runtime-gated performance instrumentation before final optimization claims.

**Spec:** `docs/superpowers/specs/2026-12-15-ios-reading-ux-rewrite-design.md`

**Worktree/branch:** `/Users/kentokumatsunami/Documents/GitHub/bookq/.worktrees/ios-reading-ux-rewrite` on `ai/ios-reading-ux-rewrite` (merge-base `65b0a521`).

**Tech Stack:** Swift 6/Xcode 27.2, SwiftUI, UIKit (`UICollectionView`, diffable data source, prefetching), Swift Concurrency, ImageIO/UIKit image preparation, XCTest/XCUITest, SwiftPM `BookqCore`.

---

## Global verification commands

Use the smallest relevant command while iterating; run all before the final commit unless stated otherwise.

```bash
swift test --package-path ios/Packages/BookqCore
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' build \
  CODE_SIGNING_ALLOWED=YES
.github/scripts/ios-ui-test.sh
```

Notes:

- Do **not** use `CODE_SIGNING_ALLOWED=NO`; Keychain-dependent tests require signing.
- If `bookq-ci-tests` is unavailable, use the existing iPhone simulator chosen by `scripts/ui-test-preflight.sh` / `.github/scripts/ios-ui-test.sh`.
- Always finish simulator work with `./scripts/sim-teardown.sh` or the equivalent script-managed cleanup.
- `swift test` must be run before app-target tests because BookqCore changes are independent.

---

## Task 1 — Index the browse tree once instead of walking it per tile

**Files:**
- Create: `ios/Packages/BookqCore/Sources/BookqCore/BrowseIndex.swift`
- Test: `ios/Packages/BookqCore/Tests/BookqCoreTests/BrowseIndexTests.swift`
- Modify: `ios/Bookq/Library/LibraryStore.swift`
- Test: `ios/BookqTests/LibraryStoreTests.swift`

### Step 1: Write failing BookqCore tests

Create `BrowseIndexTests` with these exact behavioral assertions:

1. `node(at:)` returns the node whose composed path includes flattened names containing `/` without splitting those names. Fixture:
   - root folder `Series/Volume 1` with image children
   - lookup `"Series/Volume 1"` succeeds
   - lookup `"Series"` does **not** accidentally match a synthetic parent
2. `folders(at:)` preserves child order and returns composed full paths.
3. `leafPaths(under:)` matches existing `LibraryStore` traversal semantics:
   - root loose images produce `""` exactly once
   - mixed folder paths include their own path before descendant leaf paths
   - image-only folders are leaf paths
   - shelf-only branches contribute descendant leaves but not the shelf itself
4. Empty tree returns no node/children/leaves.
5. Lookup of a missing deep path returns nil/empty rather than partial matches.

Example shape for the leaf test:

```swift
// "" loose root image + mixed series + nested leaves
// expected under "": ["", "Series", "Series/ep1", "Series/ep2", "Standalone"]
```

Adjust ordering only after deriving it from the existing `LibraryStore.leafPaths` implementation; the order must remain deterministic.

### Step 2: Run tests to verify failure

Run:

```bash
swift test --package-path ios/Packages/BookqCore --filter BrowseIndexTests
```

Expected: compile failure because `BrowseIndex` does not exist.

### Step 3: Implement `BrowseIndex`

Implement approximately this public interface:

```swift
public struct BrowseIndex: Equatable {
    public let roots: [TreeNode]
    public let nodesByPath: [String: TreeNode]
    public let childrenByPath: [String: [TreeNode]]
    public let leafPathsByPath: [String: [String]]

    public init(roots: [TreeNode])
    public func node(at path: String) -> TreeNode?
    public func children(at path: String) -> [TreeNode]
    public func folders(at path: String) -> [(path: String, node: TreeNode)]
    public func leafPaths(under path: String) -> [String]
}
```

Implementation requirements:

- Build dictionaries in one traversal.
- Root key is `""`.
- Never split a node name to infer hierarchy; hierarchy comes only from `children`.
- Preserve tree order in arrays.
- No UIKit/AppKit/SwiftUI import.

### Step 4: Add failing LibraryStore caching tests

Add tests to `LibraryStoreTests`:

1. Repeated `node(at:)`/`leafPaths(under:)` calls build the derived index only once (expose an internal test counter such as `derivedBuildCount`).
2. Updating `tree` through a load invalidates and rebuilds once on the next query.
3. In offline mode, changing `OfflineStore.records` via `testPut` invalidates the index and the synthesized offline record appears without manual reload.
4. Query results remain byte-for-byte equivalent to the pre-index semantic fixtures already covered in `LibraryStoreTests`.

### Step 5: Run tests to verify failure

```bash
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' test \
  -only-testing:BookqTests/LibraryStoreTests
```

Expected: compile failure or failing assertions for `derivedBuildCount`/invalidation.

### Step 6: Integrate the index in `LibraryStore`

Implementation requirements:

- Convert the current computed `displayTree` body into a private uncached builder.
- Cache `(displayTree, BrowseIndex)` lazily behind a dirty flag.
- Invalidate on:
  - tree assignment/restoration;
  - `offline`/`online` store attachment;
  - offline `records` publisher changes;
  - online `state` publisher changes.
- Use Combine subscriptions owned by `LibraryStore`; avoid duplicate subscriptions when stores are reattached.
- Route `node(at:)`, `leafPaths(under:)`, `levelFolders(path:)`, and `selfTiles(path:)` through the cached tree/index.
- Keep visibility filtering and offline filtering behavior unchanged.

### Step 7: Verify and commit

Run:

```bash
swift test --package-path ios/Packages/BookqCore
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' test \
  -only-testing:BookqTests/LibraryStoreTests
```

Expected: PASS.

Commit with a message like:

```text
perf(ios): index browse tree lookups
```

---

## Task 2 — Build the media pipeline core

**Files:**
- Create: `ios/Bookq/Media/ImageRequest.swift`
- Create: `ios/Bookq/Media/ImageMemoryCache.swift`
- Create: `ios/Bookq/Media/ImageDiskCache.swift`
- Create: `ios/Bookq/Media/ImagePipeline.swift`
- Test: `ios/BookqTests/ImagePipelineTests.swift`
- Test: `ios/BookqTests/ImageDiskCacheTests.swift`

### Step 1: Write failing pipeline tests

Create `ImagePipelineTests` using the existing 1x1 PNG fixture pattern from `RemoteImageLoaderTests`. Use unique temporary disk roots per test.

Required assertions:

1. **Memory reuse:** first load fetches once; second load returns an image without another fetch.
2. **Concurrent dedupe:** two concurrent `load` calls for the same `ImageRequest` produce one fetch invocation.
3. **Byte warmup:** `warm` stores/fetches bytes but `cachedImage(for:)` remains nil until `load` decodes.
4. **Disk reuse:** after one pipeline instance loads a URL, a second pipeline instance with the same disk root/scope loads without invoking the fetcher.
5. **Epoch invalidation:** clear/reconfigure while a fetch is delayed; the stale result returns nil/does not populate memory.
6. **Offline precedence:** when the offline resolver returns a valid local PNG file, network fetch count is zero.
7. **Prefetch replacement:** starting prefetch generation B for namespace `reader` cancels generation A before it starts later queued requests (use a controlled suspending fetcher).
8. **Revalidation:** with `revalidateAfter = 0`, a cached entry with an ETag causes an `If-None-Match` revalidation; `304/notModified` keeps bytes, while changed data stores the new bytes and invalidates memory entries for that URL.

Not every test needs real decoding size assertions; use nonisolated fetch counters protected by an actor or lock to avoid concurrency warnings.

### Step 2: Write failing disk-cache tests

Create `ImageDiskCacheTests`:

1. Store → read returns identical data and ETag.
2. Access updates recency ordering.
3. Exceeding a tiny capacity trims least-recently-used data files.
4. Corrupt/missing metadata falls back safely or treats the entry as absent.
5. `removeAll` deletes only files inside the scoped cache root.

### Step 3: Run tests to verify failure

```bash
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' test \
  -only-testing:BookqTests/ImagePipelineTests \
  -only-testing:BookqTests/ImageDiskCacheTests
```

Expected: compile failure because the types do not exist.

### Step 4: Implement request/cache primitives

`ImageRequest.swift`:

```swift
struct ImageRequest: Hashable {
    enum Purpose: String, Hashable {
        case cover
        case pageFast
        case pageFull
    }
    var url: URL
    var purpose: Purpose
    var variantWidth: Int?
    var cacheKey: String { ... }
}
```

`ImageMemoryCache.swift`:

- `@unchecked Sendable` final class wrapping separate `NSCache<NSString, UIImage>` instances for covers/pages.
- Cost is decoded pixel bytes (`cgImage.width * cgImage.height * 4`, falling back to point size × scale²).
- Maintain URL → cache-key index so revalidation can invalidate all renditions for a URL.
- Thread-safe for synchronous reads; NSCache itself is thread-safe.

`ImageDiskCache.swift`:

- actor;
- scoped root directory;
- data file `<sha256>.img` + metadata file `<sha256>.json`;
- metadata: etag, fetchedAt, accessedAt, byte count, schema version;
- bounded LRU trimming;
- synchronous-looking API is actor-async and therefore never runs file I/O on main.

### Step 5: Implement `ImagePipeline`

Public surface:

```swift
final class ImagePipeline: @unchecked Sendable {
    static let shared: ImagePipeline

    func configure(
        scope: String,
        fetcher: @escaping @Sendable (URL, String?) async throws -> ImageFetchResult,
        offlineResolver: (@Sendable (URL) -> URL?)?
    )

    func cachedImage(for request: ImageRequest) -> UIImage?
    func load(_ request: ImageRequest) async -> UIImage?
    func warm(_ request: ImageRequest) async
    func prefetch(_ requests: [ImageRequest], namespace: String, decode: Bool)
    func clearMemoryAndInFlight()
}
```

`ImageFetchResult` cases:

```swift
enum ImageFetchResult {
    case data(Data, etag: String?)
    case notModified
}
```

Implementation requirements:

- In-flight dedupe at two levels:
  - data fetch/disk lookup keyed by URL;
  - decoded image keyed by `ImageRequest.cacheKey`.
- Scope-aware disk root. If the scope changes, use a new scoped disk namespace and bump epoch; do not copy data across scopes.
- Memory clear + in-flight cancellation on scope changes and explicit clear.
- Offline resolver wins before disk/network.
- Disk hit returns bytes immediately and schedules conditional revalidation only after `revalidateAfter` has elapsed.
- Network fetch stores compressed bytes before decode.
- Decode uses `UIImage.byPreparingForDisplay()` (or `preparingForDisplay()` inside an explicitly non-main task if needed for API availability), never main-thread render-time lazy decode.
- Prefetch generation per namespace cancels prior prefetch tasks. Generation cancellation must not remove an identical visible in-flight request; dedupe remains independent.
- Network concurrency gate is priority-aware: visible loads before byte/decode prefetch; same-priority FIFO. Bounded at 4 by default.

### Step 6: Verify and commit

Run the two test classes plus the app build:

```bash
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' test \
  -only-testing:BookqTests/ImagePipelineTests \
  -only-testing:BookqTests/ImageDiskCacheTests
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' build \
  CODE_SIGNING_ALLOWED=YES
```

Expected: PASS/BUILD SUCCEEDED.

Commit:

```text
feat(ios): add scoped media pipeline
```

---

## Task 3 — Wire the pipeline into the existing app without changing UI structure yet

**Files:**
- Modify: `ios/Bookq/API/BookqAPI.swift`
- Modify: `ios/Bookq/Browse/RemoteImageView.swift`
- Modify: `ios/Bookq/AppModel.swift`
- Test: `ios/BookqTests/RemoteImageLoaderTests.swift`
- Test: `ios/BookqTests/BookqAPIImageFetchTests.swift` (new or fold into existing API tests)

### Step 1: Write failing API tests

Add tests using `StubURLProtocol`:

1. `imageFetch(url:validator:)` sends `If-None-Match` when a validator is provided.
2. `304` returns `.notModified`.
3. `200` returns `.data` plus the response ETag.
4. Existing `imageData(url:)` behavior remains compatible for call sites (offline downloads still receive bytes).

### Step 2: Implement API conditional fetch

In `BookqAPI` add a media-specific fetch method. Keep `.reloadIgnoringLocalCacheData` so `URLCache` cannot bypass the custom cache. Do not expose or log bearer tokens.

### Step 3: Update loader tests before migration

Extend `RemoteImageLoaderTests`:

1. Synchronous `image(for:)` is populated after load (prepared memory hit).
2. `/thumb/` URLs classify as cover and `/view/` URLs classify as page for memory-budget separation (assert through a test hook or observable cache statistics, not private implementation details).
3. Existing epoch/caching tests still pass.
4. Offline resolver beats network.

### Step 4: Migrate `RemoteImageLoader` as a compatibility facade

Keep the type and call sites initially, but make it delegate to `ImagePipeline`:

- `RemoteImageLoader.shared` uses `ImagePipeline.shared`.
- Individually instantiated loaders in tests can use isolated pipeline instances without a shared disk root.
- Infer purpose from URL path (`/thumb`, thumb sprite → cover; otherwise page) until call sites pass richer context.
- Preserve `clear()` semantics: memory + in-flight epoch invalidation. Disk cache is scoped, not globally deleted.
- Preserve `prefetch(_ urls:)` API temporarily; internally use decode prefetch for parity in this intermediate commit.

### Step 5: Configure scope in `AppModel`

In `configureAPI()`:

- Build a stable scope from server host/port plus authenticated user email/subject when available.
- Configure the shared pipeline with:
  - production fetcher using `api.imageFetch`;
  - offline resolver using `OfflineStore.localFileURL(remoteURL:)`;
  - the scope.
- Reconfigure on server/account switch, but do not clear/rebuild unnecessarily when the same scope is configured again.

### Step 6: Verify and commit

Run:

```bash
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' test \
  -only-testing:BookqTests/RemoteImageLoaderTests \
  -only-testing:BookqTests/LibraryStoreTests
```

Then run the full app unit test target if quick enough. Expected: PASS.

Commit:

```text
refactor(ios): route remote images through media pipeline
```

---

## Task 4 — Add runtime-gated UX performance instrumentation

**Files:**
- Create: `ios/Bookq/Perf/PerfMonitor.swift`
- Create: `ios/Bookq/Perf/PerfHUD.swift`
- Modify: `ios/Bookq/Onboarding/RootView.swift`
- Modify: `ios/Bookq/AppModel.swift`
- Modify: `ios/Bookq/Browse/LibraryView.swift`
- Modify: `ios/Bookq/Reader/ReaderView.swift` (first-image endpoint only in this task)
- Test: `ios/BookqTests/PerfMonitorTests.swift`
- Modify: `ios/BookqUITests/UITestSupport.swift`

Use the existing open PR implementation as a reference, but adapt it to the new pipeline rather than blindly cherry-picking.

### Step 1: Write failing monitor tests

Port/adapt assertions:

1. Percentile nearest-rank behavior.
2. Span close records duration/outcome.
3. Cancellation marks outcome/reason.
4. Path redaction hashes sensitive metadata.
5. Event ring is bounded.
6. Flush writes `events.jsonl`, `frames.jsonl`, `session.json`.
7. Compact summary contains no raw path metadata.

### Step 2: Implement monitor and HUD

Requirements:

- Completely inert unless `-perfSession`/`BOOKQ_PERF_SESSION`/`-perfHUD`/`BOOKQ_PERF_HUD` is present.
- No display link, no file I/O, and minimal branching cost when disabled.
- Main-actor UI-facing monitor; signposts use subsystem `dev.bookq.reader.perf`, category `ux`.
- Hidden/low-profile flush, clear-image-cache, and summary controls exist in perf sessions for XCUITest/manual capture.
- `PerfHUDHost` inserted at root does not alter normal UI.

### Step 3: Instrument high-level user flows

Add spans/marks:

- `bookq.ux.initialGrid`: app boot/initial tree first non-empty grid.
- `bookq.ux.browseDrilldown`: folder tap → destination first appear.
- `bookq.ux.readerOpen`: accepted work tap → first page image rendered.
- `bookq.ux.imageCoverLoad` / `bookq.ux.imagePageLoad`: load begin/end at view/image interface level.
- scroll movement attribution for browse collection once Task 5 exists; in this task instrument existing scroll surface only if low-risk.

Do not instrument inside tight pure-domain loops unless behind `PerfRuntime.enabled`.

### Step 4: Add perf launch support

Extend `UITestSupport` with `launchPerfApp` equivalent to the reference implementation. Do not enable perf scenarios in normal CI yet.

### Step 5: Verify and commit

Run:

```bash
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' test \
  -only-testing:BookqTests/PerfMonitorTests
```

Expected: PASS.

Commit:

```text
test(ios): add runtime-gated UX performance monitor
```

---

## Task 5 — Replace browse/search grids with reusable collection cells

**Files:**
- Create: `ios/Bookq/Browse/Grid/BrowseCellModel.swift`
- Create: `ios/Bookq/Browse/Grid/BrowseItemCell.swift`
- Create: `ios/Bookq/Browse/Grid/BrowseCollectionView.swift`
- Modify: `ios/Bookq/Browse/FolderLevelView.swift`
- Modify: `ios/Bookq/Browse/SearchResultsView.swift`
- Test: `ios/BookqTests/BrowseCellModelTests.swift`
- Optional UI test additions: `ios/BookqUITests/LibraryUITests.swift`

### Step 1: Write failing model/data tests

Create `BrowseCellModelTests` covering pure model construction helpers:

1. `tile:Series`/`selfTile:Series` identifiers remain distinct and stable.
2. Server-resolved `coverUrl` is preferred when present; `?w=` is added/merged without discarding existing query.
3. Legacy `thumb` fallback constructs the same URL as before.
4. Multi-thumb sprites still use sprite endpoint/legacy rules when appropriate (if collection cell cannot yet render multi-image grid, preserve the existing sprite behavior).
5. Offline button state/progress is represented in a hashable model field so diffing updates only changed cells.
6. Visibility hidden/dimmed/toggle state survives in the model.

### Step 2: Implement `BrowseCellModel`

Suggested fields:

```swift
struct BrowseCellModel: Hashable {
    enum Kind: String, Hashable { case folder, selfTile, searchResult }
    var id: String
    var path: String
    var kind: Kind
    var title: String
    var subtitle: String?
    var coverURL: URL?
    var layoutRaw: String
    var progress: Double
    var metadataText: String?
    var visibilityBadge: String?
    var visibilityHidden: Bool
    var showsVisibilityToggle: Bool
    var unavailable: Bool
    var showsOfflineButton: Bool
    var offlineStateRaw: String
    var offlineProgress: Double
    var accessibilityLabel: String
}
```

The exact fields may evolve, but the model must be small/value-typed and must not embed `TreeNode` subtrees.

### Step 3: Implement `BrowseItemCell`

UIKit cell requirements:

- plain `UIImageView` cover, no SwiftUI hosting;
- title/subtitle/metadata labels;
- thin progress indicator;
- top-right offline control and visibility control as actual `UIButton`s;
- full-cell main button or cell-level button with accessibility IDs:
  - `tile:<path>` for folder/search/open tiles;
  - `selfTile:<path>` for mixed self tiles;
  - `offlineBtn:<path>` for offline control;
- `prepareForReuse` cancels the view-local await, clears image, resets state;
- configure checks synchronous memory cache before starting async load;
- failed load preserves a simple retry affordance or existing cover-failure badge behavior;
- Dynamic Type does not explode tile layout; list/card rows may use larger type than tile.

### Step 4: Implement `BrowseCollectionView`

`UIViewRepresentable` requirements:

- `UICollectionView` + diffable data source;
- layout modes tile/list/card with deterministic sizing based on width and existing `BrowseModel.gridColumns` math;
- supplementary header or parent-provided count area preserving the `"N 件"` label;
- `UICollectionViewDataSourcePrefetching` warms cover bytes (`decode: false`);
- visible-cell configuration performs decoded load;
- no manual `.id(items)` full-grid regeneration;
- collection `accessibilityIdentifier("browseScroll")`;
- scroll delegate calls `PerfMonitor.noteScrollOffsetChanged()` only in perf mode.

### Step 5: Migrate `FolderLevelView`

Preserve existing behavioral flows:

- `blockedGridHtml` equivalent loading/error/visibility gates;
- offline unavailable badge/dimming;
- visibility pending refresh and hidden blocking;
- mixed self tile opens reader while folder tile drills down;
- offline download/partial/complete/confirm state machine;
- visibility toggle save errors;
- `OnlineStatusBadge` overlay;
- drilldown perf span end.

Move offline partial confirmation into parent SwiftUI `.confirmationDialog`, driven by callbacks from cells.

### Step 6: Migrate `SearchResultsView`

Use the same collection surface for results. Preserve:

- visibility filtering;
- placeholder for result folders missing from tree;
- clearing search on open;
- empty-state text `一致する結果がありません`;
- count text;
- offline/visibility controls.

### Step 7: Verify behavior

Run focused unit/UI tests:

```bash
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' test \
  -only-testing:BookqTests/BrowseCellModelTests \
  -only-testing:BookqUITests/LibraryUITests
```

Required UI assertions remain passing:

- top-level tiles;
- drilldown volume tiles;
- search mode toggle/empty result state;
- layout mode switch;
- trailing toolbar;
- offline buttons present.

Commit:

```text
perf(ios): reuse browse cells and prefetch covers
```

---

## Task 6 — Replace nested-hosted reader pages and make prefetch adaptive

**Files:**
- Create: `ios/Bookq/Reader/ZoomableImageView.swift`
- Create: `ios/Bookq/Reader/ReaderPreheater.swift`
- Modify: `ios/Bookq/Reader/ReaderView.swift`
- Modify: `ios/Bookq/Sync/PairedReaderView.swift`
- Modify: `ios/Bookq/Browse/LibraryView.swift` (open-time preheat)
- Possibly retain but stop using: `ios/Bookq/Reader/ZoomableScrollView.swift`
- Test: `ios/BookqTests/ReaderPreheaterTests.swift`
- Test: `ios/BookqTests/ZoomableImageViewTests.swift` where practical

### Step 1: Write failing preheater tests

Create pure-ish scheduling tests with a fake pipeline/recorder:

1. On open, first visible spread pages are decode-prefetched before farther pages.
2. Forward motion prioritizes forward corridor over backward pages.
3. Reverse direction replaces the generation/corridor.
4. Near settled spread uses full-quality decode; farther corridor uses byte warmup.
5. `originalImages` mode still uses normalized fast tier for motion but original/full for settled pages, matching existing semantics.
6. Spacer pages produce no image requests.
7. Cross-chapter spreads use each page's own folder/name correctly.

Implement scheduling logic in a small testable type rather than burying it in `ReaderView` closures.

### Step 2: Implement `ReaderPreheater`

Suggested interface:

```swift
struct ReaderPreheatPlan: Equatable {
    var decode: [ImageRequest]
    var warm: [ImageRequest]
}

enum ReaderPreheater {
    static func plan(
        work: ReaderWork,
        centerSpread: Int,
        direction: Int,
        mode: ReaderPageMode,
        settled: Bool,
        originalImages: Bool,
        viewportScale: CGFloat
    ) -> ReaderPreheatPlan
}
```

Exact signature may evolve. The planner must use existing `ReaderWork`/`PageTurnMath` semantics and must not change spread ordering.

### Step 3: Implement `ZoomableImageView`

Requirements:

- UIKit `UIScrollView` + `UIImageView` wrapped as `UIViewRepresentable`;
- no `UIHostingController` for page image content;
- request identity includes URL + fast/full purpose;
- `updateUIView` is a no-op when the request/callback-relevant inputs are unchanged;
- direct `ImagePipeline` load with synchronous cache check first;
- retry button on failure;
- pinch zoom up to existing max scale, pan enabled only while zoomed, zoom-state callback;
- pinch-out overview callback and pinch active callback;
- loaded-image callback for aspect ratio measurement;
- black background and no safe-area shrink;
- accessibility does not expose inner image as a button that interferes with tap zones.

### Step 4: Migrate solo reader cells

In `ReaderView`:

- replace `ZoomableScrollView { RemoteImageView(...) }` with `ZoomableImageView`;
- preserve `.id(idx)`/cell identity decisions that reset zoom per page as today;
- preserve tap zones, drag behavior, chase animation, neighbor previews, chrome, slider, overview, external display, progress sync;
- keep showing the fast image while a full replacement loads;
- end `bookq.ux.readerOpen` when the first image is rendered.

### Step 5: Migrate paired reader

Use `ZoomableImageView` in `PairedReaderView`; preserve zoom reset per page and tap/swipe/key behavior.

### Step 6: Adaptive prefetch integration

Replace fixed `prefetch` usage in `ReaderView`:

- compute direction from target/pos movement;
- call the preheater when a landing target is applied and when motion settles;
- use `ImagePipeline.prefetch(..., namespace: "reader", decode:)` with separate decode/warm groups;
- visible current spread full-quality load remains user-priority, never dependent on prefetch order;
- do not prefetch all 12 historical full-quality pages on every rapid tap.

Add open-time preheat in `LibraryView.openWork` once visibility/open acceptance is known, using tree-resident first pages when available. Do not block navigation on preheat completion.

### Step 7: Verify behavior

Run:

```bash
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' test \
  -only-testing:BookqTests/ReaderPreheaterTests \
  -only-testing:BookqUITests/ReaderUITests
```

Required UI assertions remain passing:

- reader opens at `1 / 3`;
- left/right taps turn expected directions;
- close restores browse.

Commit:

```text
perf(ios): predecode reader pages off the turn path
```

---

## Task 7 — Measure, tune, and polish the reading UX

**Files:**
- Modify only as needed across prior files
- Optional: port/adapt `ios/BookqUITests/PerfUITests.swift`
- Optional: port/adapt `tests/fixtures/perf_tree.py` and `scripts/perf/ios_report.py` if needed for repeatable reports
- Documentation evidence in final PR body; do not create a separate report file unless useful

### Step 1: Establish current-branch baseline

Before tuning constants, run the instrumented scenarios on the rewritten implementation:

1. initial grid;
2. drilldown;
3. scrolling;
4. cold-ish cover load after memory clear;
5. reader open;
6. repeated page turns (add a scenario if missing).

Record device/model/configuration. Do not compare simulator numbers directly to physical-device numbers.

### Step 2: Tune only measured bottlenecks

Allowed constants/behavior to tune based on evidence:

- cover/page decoded-memory budgets;
- network concurrency limit;
- near-decode versus far-byte distances;
- prefetch corridor lengths;
- collection cell heights/layout spacing;
- chase tick behavior only if measurement proves nested composition is still costly.

Do not relax correctness, offline behavior, or test identifiers to hit numbers.

### Step 3: UX polish pass

Check at minimum:

- covers do not shift layout when images arrive;
- back-scroll does not flash placeholders when memory/disk is warm;
- fast-to-full reader upgrade does not blank or re-enter;
- chrome/tap responsiveness remains immediate;
- overview thumbnails benefit from the same pipeline;
- no pair/external regression from image pipeline scope changes.

### Step 4: Full verification

Run:

```bash
swift test --package-path ios/Packages/BookqCore
xcodebuild -project ios/Bookq.xcodeproj -scheme Bookq \
  -destination 'platform=iOS Simulator,name=bookq-ci-tests' test
.github/scripts/ios-ui-test.sh
```

If time/device availability permits, deploy the dev app to the paired iPhone using `./scripts/ios-device-deploy.sh` (branch rules: this branch is not main, so only dev app is allowed) and manually inspect browsing/reading smoothness. Always run simulator/device cleanup scripts afterward.

### Step 5: Final commit / PR evidence

Final PR body must include:

- summary of architecture changes;
- tests actually run;
- performance scenario results with device/configuration;
- whether live regression was run (likely no, because scope is iOS-only; state explicitly);
- plan reference `Plan: .omo/plans/ios-reading-ux-rewrite.md`;
- merge-base SHA `65b0a521`;
- screenshots or video evidence if visual changes are user-visible.

---

## Task 8 — Final self-review against the spec

Before opening the PR, re-read the design doc and check each invariant:

1. No main-thread network/disk/decode in scroll/page-turn hot path.
2. Memory and disk budgets are explicit and scoped.
3. Browse query complexity is indexed, not per-cell recursive.
4. Reader semantics vectors still pass unchanged.
5. Offline/download behavior still passes existing tests.
6. Hidden roots/visibility behavior unchanged.
7. Pair/external surfaces still compile and behave.
8. Perf instrumentation is inert in normal launches.
9. No secrets, live library paths, or unredacted personal data in reports.
10. Worktree contains only intentional changes; unrelated dirty files from the main checkout are not included.

Fix any mismatch before PR creation.
