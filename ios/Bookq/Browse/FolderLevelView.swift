import BookqCore
import QuartzCore
import SwiftUI

/// Bare harness tile used to make the controlled browse workload visually
/// equivalent to the Unity quad grid: fixed 2:3 cover, no production badges,
/// progress, download controls, typography, or placeholder iconography.
private struct PerfBrowseTileView: View {
    let node: TreeNode
    let path: String
    let perfIndex: Int
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                RemoteImageView(url: coverURL, contentMode: .fill) { _ in
                    PerfHarness.shared.imageBound(index: perfIndex)
                }
                .clipped()
            }
            .clipped()
            .onAppear {
                // A hot recycled row can already be renderable. If SwiftUI
                // preserves the row's image state there is no new image-bound
                // callback after tile-needed, so pair that input-independent
                // need with the next display callback explicitly.
                if let url = coverURL, RemoteImageLoader.shared.image(for: url) != nil {
                    PerfHarness.shared.pageRenderable(index: perfIndex)
                }
            }
    }

    private var coverURL: URL? {
        guard let api = model.api else { return nil }
        if let raw = node.coverUrl, !raw.isEmpty,
           let direct = URL(string: raw),
           let resolved = direct.scheme == nil
               ? URL(string: raw, relativeTo: api.baseURL)
               : direct,
           var comps = URLComponents(url: resolved, resolvingAgainstBaseURL: true) {
            // Unity's comparison helper appends the controlled width to the
            // server-resolved cover URL. The synthetic fixture normally takes
            // the thumb branch below; this branch exists to keep the URL
            // precedence identical if the server starts emitting coverUrl.
            comps.query = (comps.query.map { $0 + "&" } ?? "") + "w=400"
            return comps.url
        }
        if let thumb = node.thumb, !thumb.isEmpty {
            return api.thumbURL(folder: path, name: thumb, w: 400)
        }
        if let first = node.children?.first(where: { $0.isImage }) {
            return api.thumbURL(folder: path, name: first.name, w: 400)
        }
        return nil
    }
}

/// One browse level: grid/list/card of folder tiles + "read self" tiles for
/// mixed children. Mirrors `render.js` tile ordering (folders, then images).
struct FolderLevelView: View {
    let path: String
    @ObservedObject var library: LibraryStore
    var onOpen: (String) -> Void
    /// Root level passes true — the global metadata search field lives in
    /// LibraryView (`.searchable` applied there); deeper levels keep their
    /// own current-level filter field.
    var searchExternal: Bool = false

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var progress: ReadingProgressStore
    @EnvironmentObject private var offline: OfflineStore
    @EnvironmentObject private var online: OnlineStatusStore
    @EnvironmentObject private var visibility: VisibilityStore
    @Environment(\.horizontalSizeClass) private var hSize
    @State private var query = ""
    @State private var saveError: String?
    /// DEBUG perf-harness deterministic browse scroll driver.
    @State private var perfScrollTask: Task<Void, Never>?

    var body: some View {
        if searchExternal {
            content(library: library)
        } else {
            content(library: library)
                .searchable(text: $query, prompt: "この階層を検索")
        }
    }

    @ViewBuilder
    private func content(library: LibraryStore) -> some View {
        let folders = BrowseModel.filter(library.levelFolders(path: path), query: query)
        let selfTiles = query.isEmpty ? library.selfTiles(path: path) : []

        // `blockedGridHtml` — never paint an unfiltered list while the
        // visibility judgment is unknown (loading/error without snapshot).
        // spec §9 fail-open: while offline/connecting the visibility
        // service may be unreachable — the download filter (levelFolders)
        // is already the stricter gate, so open the grid instead of
        // hanging on a judgment that cannot complete.
        Group {
            switch PerfHarness.shared.enabled ? .none : (online.isOnline ? visibility.blockedState : .none) {
            case .loading:
                VStack { Spacer(); ProgressView("読込中…"); Spacer() }
            case .error:
                VStack(spacing: 10) {
                    Spacer()
                    Text("取得失敗").foregroundStyle(.red).font(.caption)
                    Button("再試行") { visibility.retry() }
                    Spacer()
                }
            case .none:
                grid(folders: folders, selfTiles: selfTiles)
                    .overlay(alignment: .bottom) { statusRow }
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !PerfHarness.shared.enabled {
                // #offline-status — persistent connectivity pill on every
                // browse level including loading/error (web sidebar-header
                // parity — it never leaves the header).
                OnlineStatusBadge()
                    .padding(.leading, 12).padding(.bottom, 14)
            }
        }
    }


    /// DEBUG-only deterministic browse scroll scenario. It is a programmatic
    /// scroll rather than a physical fling; the event name preserves that
    /// distinction in the measurement artifact.
    private func startPerfScrollDriverIfNeeded(proxy: ScrollViewProxy) {
        guard PerfHarness.shared.enabled,
              PerfHarness.shared.scenario == "browse-scroll",
              path.isEmpty,
              perfScrollTask == nil,
              PerfHarness.shared.claimDriver("browse-scroll") else { return }
        perfScrollTask = Task { @MainActor in
            // The Unity driver only exists after its tree load and fixture
            // validation. Do not begin the nominal 1s lead-in while SwiftUI
            // is still showing an empty/visibility-blocked grid, or browse
            // scroll would measure a race against startup rather than images.
            var waitMs = 0
            while library.tree.isEmpty {
                guard waitMs < 10_000 else {
                    PerfHarness.shared.mark("browse-content-missing")
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
                waitMs += 100
                if Task.isCancelled { return }
            }
            // Never turn a swapped real library or stale fixture into image
            // traffic. LibraryView records fixture-validation-failed; this
            // driver simply refuses to run and the artifact stays invalid.
            guard PerfFixtureValidator.shapeIsValid(library.tree) else { return }
            PerfHarness.shared.mark("browse-content-ready")
            // Initial viewport/overdraw covers are startup traffic. If their
            // completions race the programmatic-scroll baseline, measured cold
            // network bytes become timing-dependent rather than attributable
            // to the scroll workload. Fail closed when the controlled local
            // fixture cannot quiesce; a slow/dead server is harness failure,
            // not renderer evidence.
            var imageWaitMs = 0
            var sawImageTraffic = false
            var quiescentMs = 0
            while true {
                let pending = RemoteImageLoader.shared.pendingImageRequests + RemoteImageLoader.shared.pendingDiskWrites
                if pending > 0 {
                    sawImageTraffic = true
                    quiescentMs = 0
                } else if sawImageTraffic {
                    // LazyVStack may materialize the first few rows across more
                    // than one layout pass. Require a short stable-zero window so
                    // the lead-in cannot slip between the first row completing
                    // and the framework's next initial preload batch starting.
                    quiescentMs += 100
                    if quiescentMs >= 300 { break }
                }
                guard imageWaitMs < 10_000 else {
                    PerfHarness.shared.mark("browse-image-quiescence-timeout")
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
                imageWaitMs += 100
                if Task.isCancelled { return }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }

            // Program the sweeps against absolute wall-clock deadlines. If the
            // main actor resumes late, shorten the next animation instead of
            // stretching the whole workload; Unity's driver uses the same
            // compress-after-hitch rule.
            let sleepUntil: (CFTimeInterval) async -> Bool = { deadline in
                let remaining = deadline - CACurrentMediaTime()
                if remaining > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
                return !Task.isCancelled
            }
            let runSweeps: (CFTimeInterval, Int) async -> Bool = { sequenceStart, cycles in
                for cycle in 0..<cycles {
                    let cycleStart = sequenceStart + Double(cycle) * 6.6
                    let downEnd = cycleStart + 3.0
                    withAnimation(.linear(duration: max(0.001, downEnd - CACurrentMediaTime()))) {
                        proxy.scrollTo("bookqPerfBottom", anchor: .bottom)
                    }
                    guard await sleepUntil(cycleStart + 3.3) else { return false }
                    let upEnd = cycleStart + 6.3
                    withAnimation(.linear(duration: max(0.001, upEnd - CACurrentMediaTime()))) {
                        proxy.scrollTo("bookqPerfTop", anchor: .top)
                    }
                    guard await sleepUntil(cycleStart + 6.6) else { return false }
                }
                return true
            }

            let hot = PerfHarness.argValue("perfCacheState") == "hot"
            if hot {
                // Same-process revisit seed: one silent down/up pass populates
                // the memory tier before the measured sweeps. No input event is
                // emitted here, so the report's input window starts afterwards.
                guard await runSweeps(CACurrentMediaTime(), 1) else { return }
                PerfHarness.shared.mark("browse-hot-priming-complete")
                // Close the priming phase causally as well as visually. Cover
                // fetches still in flight here must not complete after the
                // measured baseline and be attributed to the measured sweeps.
                var postPrimeWaitMs = 0
                var postPrimeQuiescentMs = 0
                while true {
                    if RemoteImageLoader.shared.pendingImageRequests + RemoteImageLoader.shared.pendingDiskWrites > 0 {
                        postPrimeQuiescentMs = 0
                    } else {
                        postPrimeQuiescentMs += 100
                        if postPrimeQuiescentMs >= 300 { break }
                    }
                    guard postPrimeWaitMs < 10_000 else {
                        PerfHarness.shared.mark("browse-image-quiescence-timeout")
                        return
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    postPrimeWaitMs += 100
                    if Task.isCancelled { return }
                }
            }
            PerfHarness.shared.input("programmatic-scroll-sweeps")
            guard await runSweeps(CACurrentMediaTime(), 3) else { return }
            PerfHarness.shared.mark("browse-scroll-sweeps-complete")
        }
    }

    /// `visibility-status` row — showAll mode's save/readonly/error line.
    @ViewBuilder
    private var statusRow: some View {
        if let t = visibility.statusText {
            HStack(spacing: 8) {
                Text(t).font(.caption)
                if visibility.status == .error {
                    Button("再試行") { visibility.retry() }
                        .font(.caption)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, 14)
        } else if let saveError {
            Text(saveError).font(.caption)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 14)
                .onAppear {
                    Task {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        self.saveError = nil
                    }
                }
        }
    }

    @ViewBuilder
    private func grid(folders: [(path: String, node: TreeNode)],
                      selfTiles: [(path: String, node: TreeNode)]) -> some View {
        // Row-chunked manual grid — same workaround as SearchResultsView:
        // LazyVGrid children under `.searchable` receive shifting proposals
        // and keep stale/unequal frames, so taps land on neighboring cells.
        // Explicit cell widths keep every frame deterministic.
        let items = folders.map { BrowseTile.folder(path: $0.path, node: $0.node) }
            + selfTiles.map { BrowseTile.selfTile(path: $0.path, node: $0.node) }
        GeometryReader { geo in
            ScrollViewReader { scrollProxy in
            ScrollView {
                if PerfHarness.shared.enabled {
                    // The controlled workload must know its content height
                    // exactly. A single VStack(spacing: 0) avoids the implicit
                    // inter-child spacing a multi-view ScrollView builder may
                    // insert around zero-height sentinels.
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 0).id("bookqPerfTop")
                        gridRows(items: items, width: geo.size.width)
                        Color.clear.frame(height: 1).id("bookqPerfBottom")
                    }
                } else {
                    // Scroll-driver sentinels exist only when the harness is
                    // active: in a multi-child ScrollView builder every extra
                    // child adds implicit inter-child spacing, so unconditional
                    // sentinels would perturb the normal-mode layout they are
                    // meant to leave untouched.
                    if PerfHarness.shared.enabled {
                        Color.clear.frame(height: 0).id("bookqPerfTop")
                    }
                    // #folder-count equivalent
                    Text("\(items.count) 件")
                        .font(.caption2).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal, 12).padding(.top, 4)
                    gridRows(items: items, width: geo.size.width)
                    if PerfHarness.shared.enabled {
                        Color.clear.frame(height: 1).id("bookqPerfBottom")
                    }
                }
            }
            .task { startPerfScrollDriverIfNeeded(proxy: scrollProxy) }
            .onAppear {
                recordBrowseGeometry(width: geo.size.width, height: geo.size.height)
            }
            .onChange(of: geo.size) { _, size in
                recordBrowseGeometry(width: size.width, height: size.height)
            }
            }
        }
    }

    private func recordBrowseGeometry(width: CGFloat, height: CGFloat) {
        PerfHarness.shared.setCounter("viewportWidthPoints", amount: Double(width))
        PerfHarness.shared.setCounter("viewportHeightPoints", amount: Double(height))
        let columns: CGFloat = 3
        let cellWidth = (width - 16 - 8 * (columns - 1)) / columns
        PerfHarness.shared.setCounter("browseColumns", amount: Double(columns))
        PerfHarness.shared.setCounter("browseCellWidthPoints", amount: Double(cellWidth))
        PerfHarness.shared.setCounter("browseRowPitchPoints", amount: Double(cellWidth * 1.5 + 8))
        // LazyVStack's exact preload distance is framework-internal. -1 means
        // unknown rather than falsely claiming the same one-row overdraw as Unity.
        PerfHarness.shared.setCounter("browseOverdrawRows", amount: -1)
    }

    @ViewBuilder
    private func gridRows(items: [BrowseTile], width: CGFloat) -> some View {
        // -16 = the LazyVStack's horizontal .padding(8) on both sides.
        // The Unity PoC fixture uses a fixed three-column grid. Pin the
        // perf workload to the same logical column count instead of letting
        // the comparison depend on the test handset's exact point width.
        let cols = PerfHarness.shared.enabled ? 3 : BrowseModel.gridColumns(
            isTileLayout: model.config.layoutMode == .tile,
            minimum: hSize == .regular ? 150 : 110,
            availableWidth: width - 16)
        let w = (width - 16 - 8 * CGFloat(cols - 1)) / CGFloat(cols)
        LazyVStack(spacing: 8) {
            ForEach(Array(stride(from: 0, to: items.count, by: cols)),
                    id: \.self) { start in
                HStack(alignment: .top, spacing: 8) {
                    let end = min(start + cols, items.count)
                    ForEach(Array(items[start..<end].enumerated()), id: \.element.id) { pair in
                        let perfIndex = start + pair.offset
                        tileCell(pair.element, perfIndex: perfIndex)
                            .frame(width: w, alignment: .top)
                            .onAppear {
                                if PerfHarness.shared.enabled {
                                    PerfHarness.shared.mark("tile-needed", index: perfIndex)
                                }
                            }
                    }
                    ForEach(0..<max(0, start + cols - items.count),
                            id: \.self) { _ in
                        Color.clear.frame(width: w, height: 0)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .scrollTargetLayout()
        // Recreate on membership/order changes — the same guard
        // the LazyVGrid version carried.
        .id(items.map(\.id))
        .padding(8)
    }

    @ViewBuilder
    private func tileCell(_ entry: BrowseTile, perfIndex: Int) -> some View {
        switch entry {
        case .folder(let path, let node):
            if PerfHarness.shared.enabled {
                // Bare measurement surface: the Unity quad has no button
                // view/control wrapper, and the deterministic scroll driver
                // never taps tiles.
                PerfBrowseTileView(node: node, path: path, perfIndex: perfIndex)
                    .id(path)
            } else {
                folderCell(path: path, node: node, perfIndex: perfIndex)
            }
        case .selfTile(let path, let node):
            if PerfHarness.shared.enabled {
                PerfBrowseTileView(node: node, path: path, perfIndex: perfIndex)
                    .id("self-\(path)")
            } else {
                selfCell(path: path, node: node, perfIndex: perfIndex)
            }
        }
    }

    private func folderCell(path: String, node: TreeNode, perfIndex: Int) -> some View {
        let entry = (path: path, node: node)
        let leaves = library.leafPaths(under: entry.path)
        let pres = visibility.presentation(
            entry.path, editable: visibility.isTopLevel(entry.path))
        let rowMode = model.config.layoutMode != .tile
        let name = BrowseModel.splitDisplayName(node.name).leaf
        // spec §6 greying — leaf tiles without a download record render
        // dimmed + badged (the tap is rejected in `openWork` upstream).
        let unavail = library.tileUnavailable(
            path: entry.path, episodeLike: BrowseModel.hasOnlyImages(node))
        return ZStack(alignment: .topTrailing) {
            // Row layouts are too short to stack the eye below
            // the download button — park it to the button's left.
            ZStack(alignment: rowMode ? .topTrailing : .bottomTrailing) {
                // The Button wraps the visual so its hit region is exactly
                // the tile's bounds. Safe now that RemoteImageView keeps a
                // single stable Image (only the UIImage value changes on
                // load) — the earlier if/else placeholder↔image swap is
                // what left this Button's hit-test frame stale.
                Button { onFolderTap(entry) } label: {
                    FolderTileView(
                        path: entry.path,
                        node: entry.node,
                        layout: model.config.layoutMode,
                        progress: progress.progress(for: entry.path, leaves: leaves),
                        leaves: leaves,
                        meta: entry.node.metadata,
                        vis: pres,
                        unavailable: unavail,
                        perfIndex: perfIndex
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(name)
                .accessibilityIdentifier("tile:\(entry.path)")
                .accessibilityAddTraits(.isButton)
                if pres?.toggle == true {
                    VisibilityEyeButton(
                        path: entry.path,
                        hidden: pres?.hidden == true,
                        onError: { saveError = $0 })
                        .padding(EdgeInsets(top: 5, leading: 5,
                                            bottom: 5,
                                            trailing: rowMode ? 44 : 5))
                }
            }
            if !leaves.isEmpty {
                OfflineButton(path: entry.path, leaves: leaves, store: offline)
                    .padding(5)
            }
        }
        .id(entry.path)
    }

    private func selfCell(path: String, node: TreeNode, perfIndex: Int) -> some View {
        let entry = (path: path, node: node)
        // spec §6: a self tile is always episode-like — grey unless its
        // own record is downloaded.
        let unavail = library.tileUnavailable(path: entry.path, episodeLike: true)
        return ZStack(alignment: .topTrailing) {
            // Self tiles always open the reader at their own path (web
            // `data-read-self` → loadImages) — never drillsDown, or a
            // mixed folder would drill instead of reading its own images.
            Button { onOpen(entry.path) } label: {
                SelfTileView(node: entry.node, path: entry.path,
                             layout: model.config.layoutMode,
                             unavailable: unavail,
                             perfIndex: perfIndex)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("このフォルダを読む")
            .accessibilityIdentifier("selfTile:\(entry.path)")
            .accessibilityAddTraits(.isButton)
            // the self-tile is itself the download target
            OfflineButton(path: entry.path, leaves: [entry.path],
                          store: offline)
                .padding(5)
        }
        .id("self-\(entry.path)")
    }

    /// `guardPath` gate — pending judgments queue behind a refresh rather
    /// than opening a path whose visibility is unknown; positive-hidden
    /// paths never open in normal mode. spec §9 fail-open: offline with
    /// no snapshot the refresh can't complete — open and let the
    /// download filter (levelFolders) be the gate.
    private func onFolderTap(_ entry: (path: String, node: TreeNode)) {
        let verdict: VisibilityStore.GuardResult =
            visibility.failOpen(isOnline: online.isOnline)
                ? .allow : visibility.guardPath(entry.path)
        switch verdict {
        case .pending:
            Task {
                await visibility.refresh()
                guard visibility.guardPath(entry.path) != .hidden else { return }
                open(entry)
            }
        case .hidden:
            return
        case .allow:
            open(entry)
        }
    }

    private func open(_ entry: (path: String, node: TreeNode)) {
        if BrowseModel.drillsDown(entry.node) {
            model.pushLevel(entry.path)
        } else {
            onOpen(entry.path)
        }
    }
}

/// Grid cell identity — a mixed folder shows BOTH a folder tile and a
/// "read self" tile at the same path, so the two kinds are namespaced.
private enum BrowseTile: Identifiable {
    case folder(path: String, node: TreeNode)
    case selfTile(path: String, node: TreeNode)

    var id: String {
        switch self {
        case .folder(let p, _): return "folder|\(p)"
        case .selfTile(let p, _): return "self|\(p)"
        }
    }
}

/// Shared eye toggle (browse + search results) — visibility.js
/// `.visibility-toggle`: self match unhides by the stored key.
struct VisibilityEyeButton: View {
    let path: String
    let hidden: Bool
    var onError: (String) -> Void = { _ in }
    @EnvironmentObject private var visibility: VisibilityStore

    var body: some View {
        Button {
            Task {
                do {
                    let m = visibility.hiddenMatch(path)
                    let target = (m?.kind == .self_) ? m!.key : path
                    try await visibility.setHidden(target, hidden: !hidden)
                } catch {
                    onError("保存失敗")
                }
            }
        } label: {
            Image(systemName: hidden ? "eye.slash.fill" : "eye.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.55), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hidden ? "再表示する" : "非表示にする")
        .accessibilityIdentifier("visToggle:\(path)")
    }
}

/// "このフォルダを読む" tile for mixed folders / root loose images.
struct SelfTileView: View {
    let node: TreeNode
    let path: String
    var layout: AppConfig.LayoutMode = .tile
    /// spec §6 `.off-unavail` — same offline badge treatment as
    /// FolderTileView.
    var unavailable: Bool = false
    /// DEBUG perf-harness tile ordinal (-1 in ordinary use).
    var perfIndex: Int = -1
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if layout == .tile {
                VStack(alignment: .leading, spacing: 4) {
                    cover
                    Text("このフォルダを読む")
                        .font(.caption).lineLimit(2)
                }
            } else {
                HStack(spacing: 10) {
                    cover.frame(width: (layout == .card ? 72 : 44) * 2 / 3,
                                height: layout == .card ? 72 : 44)
                    Text("このフォルダを読む").font(.subheadline)
                    Spacer()
                    Image(systemName: "book").foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
        }
        .saturation(unavailable ? 0 : 1)
        .opacity(unavailable ? 0.55 : 1)
        .overlay(alignment: .top) {
            if unavailable {
                Text("オフライン")
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.black.opacity(0.7), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(4)
            }
        }
    }

    private var cover: some View {
        RemoteImageView(url: coverURL, contentMode: .fill) { _ in
            if perfIndex >= 0 { PerfHarness.shared.imageBound(index: perfIndex) }
        }
            .frame(maxWidth: .infinity)
            .aspectRatio(layout == .tile ? 2.0 / 3.0 : 1, contentMode: .fill)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topTrailing) {
                Image(systemName: "book.fill")
                    .font(.caption2)
                    .padding(4)
                    .background(.black.opacity(0.5), in: Circle())
                    .padding(4)
            }
    }

    private var coverURL: URL? {
        guard let api = model.api,
              let thumb = node.thumb, !thumb.isEmpty else { return nil }
        return api.thumbURL(folder: path, name: thumb, w: 400)
    }
}
