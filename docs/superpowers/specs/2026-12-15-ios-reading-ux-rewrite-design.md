# iOS reading UX rewrite design

- **Status:** owner-delegated implementation design (user said「任せる」on 2026-12-15)
- **Scope:** native iOS client (`ios/`), especially browse scroll and solo reader page-turn UX
- **Baseline:** `origin/main` `65b0a521` plus the existing SwiftUI/UIKit hybrid app

## Intent

Make the iOS client feel high-performance, responsive, and snappy in everyday reading: browsing a large library, opening a work, turning pages, returning to browse, and reading for a long session. The current app already has the right product features, but image decode/cache/prefetch and browse data/view construction are tightly coupled to SwiftUI view lifecycles. That makes scrolling and page turns pay network/decode/layout costs at the worst possible moment.

The rewrite optimizes the reading path rather than redesigning the product. Visuals may become cleaner and more iOS-native, but existing semantic behavior must remain: tree flattening, mixed folders/self tiles, hidden roots, offline downloads, reading positions, spread/chapter rules, zoom/overview, pair reading, external display, and test accessibility identifiers.

## Goals

1. **No user-visible scroll or page-turn work performs image decode, disk reads, or synchronous network on the main thread.**
2. **Browse scrolling is cell-reused and prefetch-aware.** Cover bytes are warmed ahead of visibility; visible cells decode off-main and render from memory synchronously when warm.
3. **Reader page turns are cache-hit driven.** The current/next spread is decoded ahead; farther pages warm compressed bytes without consuming decoded-image memory.
4. **Persistent media reuse.** Compressed image bytes survive app restarts in a bounded disk cache; decoded images are memory-only and budgeted separately for covers/pages.
5. **Derived browse data is indexed once per tree/offline-state change.** Rendering must not repeatedly walk whole subtrees per tile.
6. **Performance is measurable in-app.** Runtime-gated signposts, frame intervals, scenario events, and JSONL export exist without affecting normal launches.
7. **Existing behavior remains compatible.** Accessibility IDs used by XCUITest (`tile:<path>`, `selfTile:<path>`, `offlineBtn:<path>`, `readerClose`, `readerCounter`, `browseScroll`) remain valid.

## Non-goals

- Flutter/CMP/React Native/KMP migration. ADR 0005's direction is SwiftUI/native UI; this design follows it.
- Server-resolved Work migration (`#518-#529`) or protocol redesign.
- Rewriting pair-sync state machines, auth, offline download planning, or external display projection.
- Pixel-identical reproduction of every SwiftUI tile composition. Semantic behavior stays; exact incidental visual spacing may improve.
- Server-side thumbnail generation optimization. The client may use existing `/thumb`, `/view`, and sprite endpoints better, but does not change Rust rendering in this project.

## Constraints

- iOS 17+ / Xcode 27+, no third-party dependencies.
- `ios/Bookq` is file-system synchronized; adding files under it is enough for the app target.
- `BookqCore` must remain platform-independent; UIKit/AppKit-dependent code stays in the app target.
- Do not break offline downloads or account/server scoping. Media cache state must not leak across server/account scopes.
- Runtime perf recording must be inert unless explicitly enabled by `-perfSession`, `BOOKQ_PERF_SESSION`, `-perfHUD`, or `BOOKQ_PERF_HUD`.
- Live library paths must never appear in committed logs/reports; perf redaction support is required before live measurements.

## Current bottlenecks found in the baseline

1. `RemoteImageLoader` is `@MainActor`; `UIImage` creation and offline file loading are structured around the main actor, and unprepared images push expensive decode into render commit. It has no persistent byte cache.
2. `BookqAPI.imageData` uses `.reloadIgnoringLocalCacheData`; every memory-cache miss is a network fetch even when the same bytes were fetched in a previous launch.
3. Browse rows are manually chunked in SwiftUI and each tile recursively calls `LibraryStore.leafPaths(under:)`, so rendering a level can repeat whole-subtree walks per tile. `displayTree` is also recomputed in offline mode.
4. `LazyVStack` rows destroy/recreate cell view state rather than reusing cells. The loader mitigates this with synchronous memory-cache reads, but large reader pages share the same NSCache and can evict covers.
5. Reader prefetch starts full-quality requests for a fixed ahead=8/behind=3 window on every landing, regardless of direction, velocity, visibility, or memory cost. Fast and full tiers are separate network/decode identities.
6. Every zoomable reader page embeds a SwiftUI `UIHostingController` inside `ZoomableScrollView`. Pager animation re-evaluates parent views every tick and `updateUIView` assigns a fresh `rootView`, so animation frames can trigger nested SwiftUI layout work unrelated to the slide.

## Approaches considered

### A. Keep SwiftUI everywhere and tune images only

Lowest risk, but it leaves row/cell lifecycle, repeated per-tile computation, and nested hosting costs intact. It cannot credibly deliver the requested step-change in scrolling UX.

### B. Replace the whole app with Flutter/CMP/React Native

Rejected. ADR 0005 already keeps native UI; migration would throw away auth/offline/pair/external-display work and does not address server/client image architecture by itself.

### C. Performance-first native rewrite of hot surfaces (chosen)

Keep SwiftUI for navigation, chrome, sheets, settings, pair UI, and low-frequency surfaces. Rewrite the hot data/media path:

- indexed browse model;
- UIKit `UICollectionView` browse/search grids with cell reuse and prefetching;
- actor-backed media pipeline with memory/disk separation, background decode, priority, and bounded prefetch;
- specialized UIKit zoomable page view inside the existing parity-critical pager;
- measurement hooks built in from the start.

This is a bounded rewrite: the product surface stays the same, but hot-path architecture is replaced rather than patched.

## Architecture

### 1. Media pipeline

New app-layer `Media/` components:

- `ImageRequest`: URL + purpose (`cover`, `pageFast`, `pageFull`) + optional pixel-width variant. Its cache key distinguishes rendition/usage.
- `ImagePipeline`: facade used by UI code. Provides synchronous memory-cache lookup, async load, byte warming, scoped prefetch generation, and epoch clear.
- `ImagePipelineCore` (actor): deduplicates network/data tasks and image decode tasks, enforces cache epochs, and coordinates revalidation.
- `ImageMemoryCache`: thread-safe NSCache-backed decoded-image store with separate cover/page budgets. Prepared images only; cost is pixel bytes.
- `ImageDiskCache` (actor): bounded compressed-byte cache under a server/account-scoped Application Support directory. Entries carry data, ETag, fetch time, and access time. LRU trimming caps disk usage.
- `MediaFetcher`: testable seam. Production uses `BookqAPI` with Bearer auth and conditional `If-None-Match`; tests stub it without URLProtocol.

Loading rules:

1. Memory hit returns synchronously and is rendered on the first layout pass.
2. Offline-downloaded page files win before network, matching the existing cache-first behavior.
3. Disk hits decode in the background and may trigger stale-while-revalidate after a freshness interval.
4. Network misses store compressed bytes before decoding. Decoded pages/covers enter the appropriate memory budget.
5. Byte-only warmup fetches/stores compressed data but does not decode or allocate decoded page memory.
6. Account/server switches bump an epoch; in-flight writes from the old epoch cannot poison the new scope.

Priority model:

- visible/user-requested loads outrank prefetch;
- prefetch is generation-scoped (`browse`, `reader`) so stale corridors stop starting work;
- network concurrency is bounded;
- decode uses UIKit's background preparation API and only near-visible pages are decode-prefetched.

### 2. Indexed browse model

New pure `BrowseIndex` in `BookqCore` built once per structural input:

- path → node lookup;
- path → direct children;
- path → descendant leaf paths;
- root loose-image handling matching existing semantics.

`LibraryStore` keeps the index and a cached offline-merged display tree. It invalidates only when:

- a new tree arrives;
- offline download records relevant to tree synthesis change;
- online/offline mode changes the structural input.

Queries remain semantics-compatible wrappers, but tile rendering no longer pays recursive subtree scans per cell.

### 3. UICollectionView browse/search surface

The browse and search result grids move to a UIKit-backed `BrowseCollectionView` embedded in SwiftUI:

- `UICollectionViewDiffableDataSource` applies item-level changes;
- cell reuse prevents offscreen view-state destruction/recreation;
- `UICollectionViewDataSourcePrefetching` warms cover bytes ahead of visibility;
- tile/list/card layouts use deterministic sizing derived from the existing `BrowseModel.gridColumns` rule;
- custom UIKit cells use a plain `UIImageView`, labels, progress bar, badges, offline button, and visibility button;
- main-tile taps use real `UIButton`s with existing accessibility identifiers so XCUITest remains stable;
- partial-download confirmation stays in the SwiftUI parent via a callback and confirmation dialog.

`FolderTileView` may remain temporarily for non-grid uses, but browse/search hot surfaces no longer depend on nested SwiftUI tile trees.

### 4. Reader hot path

Keep the existing `ReaderWork` math, spread/chapter semantics, tap zones, keyboard behavior, chrome, progress sync, external display, and continuous `pos` pager initially; these are parity-critical and already well-tested.

Replace the image-bearing leaf view:

- `ZoomableImageView` is a specialized UIKit `UIScrollView` + `UIImageView` wrapped for SwiftUI;
- it loads through `ImagePipeline`, decodes off-main, and no-ops `updateUIView` when the request has not changed;
- it preserves pinch zoom, pan only while zoomed, pinch-out overview, retry-on-failure, and page aspect-ratio reporting;
- paired reader uses the same specialized page view instead of nested hosting.

Prefetch becomes adaptive:

- first open preheats the first visible spread as soon as the work tap is accepted;
- while turning, the forward corridor warms fast-tier bytes and near spreads decode;
- on settle, current ±1 full-quality pages decode first, farther pages warm bytes only;
- direction changes replace the prefetch generation instead of accumulating unlimited work;
- fast-tier images stay visible while full-quality replacements load, so quality upgrades do not blank or re-enter the page.

A later follow-up may replace the continuous `pos` pager itself with a UIKit collection/pager if measurement shows remaining composition cost. This design does not require that risky migration up front.

### 5. Measurement

Port the measurement-only performance monitor concept already prototyped in the repo:

- `PerfMonitor` + `PerfHUD` are runtime-gated;
- signposts: initial grid, drilldown, cover load, reader open, page load;
- CADisplayLink frame intervals with scroll attribution;
- JSONL/session flush for simulator/device extraction;
- redaction mode for live-library paths;
- hidden XCUITest controls for flush/cache-clear/summary.

Instrumentation is a measurement tool, not a product feature. Normal launches install no display link, perform no file I/O, and allocate no recorder state beyond trivial gate checks.

## Performance targets

Initial targets are directional and must be validated on the synthetic fixture plus a real device before merging:

- scroll hitch ratio: improve versus the existing warning baseline (~7.6–9.4% in PR #717 CI measurements), aiming for <2% on-device during synthetic grid scrolling;
- drilldown first paint: p50 <80 ms on the synthetic fixture when visibility/tree data is warm;
- cover load: p50 <70 ms for client-cache-cold/server-thumb-warm synthetic covers, with no main-thread decode spike;
- reader open: p50 <200 ms for a tree-resident synthetic work when first-page bytes are warm;
- settled page turn: visible spread already memory-decoded in the common case; no network wait in the tap/drag path;
- memory: decoded page cache bounded and sized for current ± next spreads, not the fixed 12-page historical window.

## Error and edge behavior

- Failed visible page/cover loads retain retry affordances for reader pages and failure badges for covers.
- Offline mode keeps the existing semantics: downloaded works readable, unavailable tiles dimmed/badged, no automatic network retry while offline.
- Server/account switches clear memory and isolate disk namespaces. In-flight stale writes are discarded.
- If disk cache creation or trimming fails, loading falls back to network/memory without breaking reading.
- Rapid tapping while prefetch generations change must not duplicate visible-page fetches; in-flight dedupe is keyed independently of generation.
- Memory pressure may evict prepared images. Bytes remain on disk, so recovery costs decode but not network.

## Migration / compatibility

The rewrite is additive internally and does not change server API requirements. Existing `BookqTests`/`BookqUITests` should keep passing with identifiers preserved. New unit tests are required before implementation for `BrowseIndex`, pipeline cache/dedupe/epoch/disk behavior, prefetch generation semantics, cell model diffing inputs, and zoomable-image request reuse.

The work lands in small commits:

1. indexed browse model;
2. media pipeline core;
3. existing image-view migration;
4. measurement foundation;
5. browse/search collection rewrite;
6. reader zoom/prefetch rewrite;
7. verification and polish.

Each commit must leave the app buildable.
