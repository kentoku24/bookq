import BookqCore
import SwiftUI

/// Root browse screen: NavigationStack of FolderLevelViews + reader modal.
struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var offline: OfflineStore
    @EnvironmentObject private var online: OnlineStatusStore
    @EnvironmentObject private var search: SearchModel
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var pair: PairStore
    @State private var showSettings = false
    @State private var showFacets = false
    @State private var showPair = false
    /// Epoch the user manually dismissed — the paired reader auto-opens on
    /// each new work commit but never yanks back mid-browse within one.
    @State private var pairSuppressedEpoch: Int?
    /// Rightward travel of the nav-bar "bookq" title while the showAll drag
    /// is armed (web `_bindEntryGesture` translateX parity).
    @State private var bookqDragX: CGFloat = 0
    /// Transient bottom pill — the showAll toggle feedback toast.
    @State private var visNotice: String?
    /// Content width for the drag's right-edge (90%) activation threshold.
    @State private var swipeWidth: CGFloat = 0
    /// DEBUG perf harness automation — a reader scenario auto-opens once,
    /// after the first tree load, so launch timing excludes manual taps.
    @State private var perfAutoOpened = false
    /// Browse image traffic must not start until the synthetic fixture shape
    /// has been validated. SwiftUI otherwise materializes the first grid rows
    /// as soon as LibraryStore publishes the tree, before validation returns.
    @State private var perfFixtureValid = false

    var body: some View {
        // spec §6: global search is an online-only action — the field is
        // not even offered while offline/connecting.
        Group {
            if online.isOnline && !PerfHarness.shared.enabled {
                navStack.searchable(text: $search.query, prompt: "作品を検索")
            } else {
                navStack
            }
        }
        .fullScreenCover(item: $model.openReader) { route in
            ReaderView(path: route.path)
        }
        // Paired reader: auto-presents whenever the shared session enters
        // 'reading' (each workEpoch once — manual dismissal is remembered).
        .fullScreenCover(isPresented: pairReaderBinding) {
            PairedReaderView()
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(isPresented: $showFacets) {
            FacetSheet(search: search)
        }
        .sheet(isPresented: $showPair) {
            PairSheet()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
            swipeWidth = $0
        }
        .onChange(of: visNotice) { _, v in
            guard v != nil else { return }
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                visNotice = nil
            }
        }
        .onChange(of: visibility.showAll) { _, _ in
            // include_hidden affects both search and facet sets server-side
            Task {
                await search.loadFacets()
                if search.active { await search.search() }
            }
        }
        .task {
            // spec §7: the tree already renders from its snapshot — start
            // ONE connection cycle and let the state machine own every
            // subsequent online transition (onChange below). A dead
            // server never blocks this first paint.
            if PerfHarness.shared.enabled {
                // Do not run the health-probe state machine in perf launches;
                // the tree endpoint itself is sufficient proof of reachability
                // and the Unity side has no parallel probe traffic. SwiftUI may
                // recreate this .task when the reader full-screen cover appears;
                // the claim prevents a duplicate tree fetch/boot marker.
                onlineRecovered()
            } else {
                online.start()
                // Already online (view remount): onChange only fires on
                // transitions, so prime the same reconciliation directly.
                if online.isOnline { onlineRecovered() }
            }
        }
        .onChange(of: online.state) { _, st in
            // spec §3/§7: online recovery re-syncs and resumes polling;
            // leaving online suspends the fill poll (no offline
            // auto-retry — the next cycle is explicit/foreground only).
            if st == .online { onlineRecovered() }
            else { model.library?.stopPolling() }
        }
        .overlay {
            // Error overlay only when there is nothing to show — a failed
            // background poll must not blank usable (stale) tree data, the
            // same way the web keeps browsing off its cached /api/v1/tree.
            if let err = model.library?.error,
               model.library?.tree.isEmpty ?? true {
                errorOverlay(err)
            } else if model.library?.loading == true,
                      model.library?.tree.isEmpty ?? true {
                ProgressView("読み込み中…")
            }
        }
        // DL完了/失敗 toast + showAll トグル toast (web #toast equivalent)
        .overlay(alignment: .bottom) {
            if let toast = offline.toast ?? visNotice {
                Text(toast)
                    .font(.subheadline)
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 30)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut, value: offline.toast)
    }

    /// The browse stack proper — `.searchable` attaches conditionally in
    /// `body` so an offline transition can withdraw the field entirely.
    private var navStack: some View {
        NavigationStack(path: $model.navPath) {
            levelStack
                .navigationTitle("bookq")
                .navigationBarTitleDisplayMode(.inline)
                .navigationBarHidden(PerfHarness.shared.enabled)
                .toolbar { toolbar }
                .navigationDestination(for: BrowseRoute.self) { route in
                    switch route {
                    case .level(let path):
                        if let library = model.library {
                            FolderLevelView(path: path, library: library, onOpen: openWork)
                                .navigationTitle(title(for: path))
                                .navigationBarTitleDisplayMode(.inline)
                                // web parity: the browse chrome (pair /
                                // settings / ⋯menu) stays on every level —
                                // only the root-specific "bookq" title
                                // (showAll gesture) is root-only.
                                .toolbar { trailingItems }
                        }
                    case .reader:
                        EmptyView() // readers open as a fullScreenCover
                    }
                }
        }
    }

    private var levelStack: some View {
        VStack(spacing: 0) {
            if !PerfHarness.shared.enabled {
                resumePill
                pairBanner
                filterChipsRow
            }
            if let library = model.library {
                if PerfHarness.shared.enabled
                    && (PerfHarness.shared.scenario.hasPrefix("reader") || PerfHarness.shared.scenario == "memory-soak") {
                    // Reader scenarios are isolated from browse-cover traffic.
                    // The auto-open path only needs the loaded tree; leaving a
                    // live grid behind the full-screen reader would fetch 120+
                    // unrelated covers and contaminate reader network/cache data.
                    Color.black
                } else if PerfHarness.shared.enabled && !perfFixtureValid {
                    // Hold the browse grid black until fixture validation has
                    // explicitly passed; a wrong/real server must never receive
                    // measurement cover traffic merely because a tree decoded.
                    Color.black
                } else if search.active && online.isOnline && !PerfHarness.shared.enabled {
                    SearchResultsView(search: search, library: library,
                                      onOpen: openWork)
                } else if PerfHarness.shared.enabled {
                    FolderLevelView(path: "", library: library,
                                    onOpen: openWork, searchExternal: true)
                        .ignoresSafeArea()
                } else {
                    FolderLevelView(path: "", library: library,
                                    onOpen: openWork, searchExternal: true)
                }
            }
        }
    }

    /// `#filter-chips` + funnel — active facet chips (✕ re-searches) and the
    /// sheet button with an active count badge.
    @ViewBuilder
    private var filterChipsRow: some View {
        let chips = search.artists.sorted().map { ("🎨", $0) }
            + search.tags.sorted().map { ("🏷", $0) }
        if !chips.isEmpty || search.active {
            HStack(spacing: 6) {
                Button { showFacets = true } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                    if !chips.isEmpty {
                        Text("\(chips.count)").font(.caption2)
                    }
                }
                .accessibilityIdentifier("facetBtn")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(Array(chips.enumerated()), id: \.offset) { _, c in
                            HStack(spacing: 3) {
                                Text(c.0 + c.1).font(.caption2).lineLimit(1)
                                Button {
                                    if c.0 == "🎨" { search.artists.remove(c.1) }
                                    else { search.tags.remove(c.1) }
                                    search.filtersChanged()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.secondary.opacity(0.15), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
        }
    }

    /// 続きから pill — most recent local position.
    @ViewBuilder
    private var resumePill: some View {
        if let last = model.progress.lastRead {
            Button { openWork(last.path) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "book.fill")
                    Text("続きから: \(last.entry.title ?? last.path) p.\(last.entry.page + 1)")
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                }
                .font(.subheadline)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        // "bookq" title in the buttons' row — the hidden showAll entry
        // gesture lives here (web `#browse-root-icon` parity): drag it to
        // the right edge (≥90% width) and release to toggle 全表示モード.
        ToolbarItem(placement: .principal) {
            Text("bookq")
                .font(.headline)
                // web parity: body.fv-showall shifts the root icon to a
                // red hue — the only visible trace of the hidden mode.
                .foregroundStyle(visibility.showAll ? Color.red : Color.primary)
                .onGeometryChange(for: CGFloat.self) {
                    $0.frame(in: .global).minX
                } action: {
                    bookqMinX = $0
                }
                .offset(x: max(0, bookqDragX))
                .contentShape(Rectangle())
                .gesture(bookqSwipe)
        }
        trailingItems
    }

    /// Trailing toolbar cluster — shared by the root level and every
    /// pushed FolderLevelView (Android keeps the same actions visible at
    /// all depths). The root-only "bookq" principal stays in `toolbar`.
    @ToolbarContentBuilder
    private var trailingItems: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("表示", selection: layoutBinding) {
                    Label("タイル", systemImage: "square.grid.2x2").tag(AppConfig.LayoutMode.tile)
                    Label("リスト", systemImage: "list.bullet").tag(AppConfig.LayoutMode.list)
                    Label("カード", systemImage: "rectangle.stack").tag(AppConfig.LayoutMode.card)
                }
                Divider()
                Button { Task { await model.library?.refresh() } } label: {
                    Label("再読み込み", systemImage: "arrow.clockwise")
                }
                if offline.workCount > 0 {
                    Divider()
                    // #storage-text equivalent (static menu row)
                    Text(offlineLabel)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityIdentifier("layoutMenuBtn")
        }
        ToolbarItem(placement: .automatic) {
            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
            }
            .accessibilityIdentifier("settingsBtn")
        }
        ToolbarItem(placement: .automatic) {
            Button { showPair = true } label: {
                Image(systemName: pair.bound
                      ? "person.2.fill" : "person.2")
            }
            .accessibilityLabel("ペアリング")
            // spec §6: pairing initiation is disabled offline/connecting.
            .disabled(!online.isOnline)
            .accessibilityIdentifier("pairBtn")
        }
    }

    /// Global x of the title's left edge — the drag's `location` is local
    /// to the text, so edge detection needs this offset.
    @State private var bookqMinX: CGFloat = 0

    /// showAll ギミックのドラッグ — web `_bindEntryGesture` parity:
    /// rightward-only arm (dx>12 かつ dx>1.2|dy|; 縦スクロールや左フリック
    /// は渡す)、アーム中はタイトルが指に追従、右端(幅90%)での解放で発火。
    private var bookqSwipe: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { v in
                let dx = v.translation.width, dy = v.translation.height
                if bookqDragX == 0,
                   !(dx > 12 && dx > abs(dy) * 1.2) { return }
                bookqDragX = max(0, dx)
            }
            .onEnded { v in
                defer { bookqDragX = 0 }
                let globalX = bookqMinX + v.location.x
                guard swipeWidth > 0,
                      globalX >= swipeWidth * 0.9 else { return }
                visibility.showAll.toggle()
                visNotice = visibility.showAll
                    ? "全表示モード（再読み込みで解除）"
                    : "通常モードに戻しました"
            }
    }

    private var offlineLabel: String {
        let mb = Double(offline.totalBytes) / 1_000_000
        let size = mb >= 1000
            ? String(format: "%.1f GB", mb / 1000)
            : String(format: "%.0f MB", mb)
        return "オフライン: \(offline.workCount) 作品・\(size)"
    }

    private var layoutBinding: Binding<AppConfig.LayoutMode> {
        Binding(
            get: { model.config.layoutMode },
            set: { model.config.layoutMode = $0 })
    }

    private func title(for path: String) -> String {
        BrowseModel.splitDisplayName(path).leaf
    }

    /// spec §7 online reconciliation — everything the web's
    /// `connectivity → online` handler re-runs after a recovery: tree
    /// reload + fill poll, visibility/facets re-fetch, a re-search when
    /// a query is live, and reading-position sync.
    private func onlineRecovered() {
        // API connectivity reporters can flip OnlineStatusStore to `.online`
        // as a consequence of the first tree fetch itself. In perf mode that
        // transition must not schedule a second tree load behind the reader
        // cover; the run is fail-fast if the single boot fetch cannot validate.
        if PerfHarness.shared.enabled
            && !PerfHarness.shared.claimDriver("boot-tree-load") { return }
        Task {
            await model.library?.load()
            if PerfHarness.shared.enabled {
                PerfHarness.shared.mark("tree-loaded")
                perfFixtureValid = PerfFixtureValidator.validateAndMark(model.library?.tree ?? [])
            }
            if !PerfHarness.shared.enabled { model.library?.startPolling() }
            if !PerfHarness.shared.enabled { await visibility.refresh() }
            // Facet/search/progress synchronization is production chrome outside
            // the renderer/image-pipeline comparison surface. Keep it out of perf
            // runs so it cannot contend with the first measured reader input.
            if !PerfHarness.shared.enabled {
                await search.loadFacets()
                if search.active { await search.search() }
                await model.progress.syncWithServer()
            }
            maybeAutoOpenPerfReader()
        }
    }

    /// DEBUG harness-only deterministic reader open. It uses the same
    /// visibility/offline guards as a user tap; only the tap itself is
    /// synthesized.
    private func maybeAutoOpenPerfReader() {
        guard PerfHarness.shared.enabled, !perfAutoOpened,
              (PerfHarness.shared.scenario.hasPrefix("reader") || PerfHarness.shared.scenario == "memory-soak"),
              PerfFixtureValidator.shapeIsValid(model.library?.tree ?? []),
              let path = PerfHarness.argValue("perfReaderPath"), !path.isEmpty,
              PerfHarness.shared.claimDriver("auto-open-reader") else { return }
        perfAutoOpened = true
        PerfHarness.shared.input("open-reader")
        openWork(path)
    }

    /// `guardPath` — pending judgments queue behind a refresh; positive-
    /// hidden paths never open the reader in normal mode.
    private func openWork(_ path: String) {
        // Paired + leader: a work pick is a shared OPEN_WORK intent, never
        // a local solo open (pairController navHandler equivalent). The
        // follower's tap stays local — the pair survives its own browse.
        if pair.role == .leader && pair.paired {
            Task { _ = await pair.pickWork(folder: path) }
            return
        }
        if PerfHarness.shared.enabled {
            // The synthetic fixture has no hidden/offline works. Bypassing
            // visibility judgment here keeps that unrelated service traffic
            // out of the controlled renderer/pipeline measurement.
            model.openReader = BrowseRoute.reader(path)
            return
        }
        // spec §6: an unreadable work never opens while offline/connecting
        // — the web openWork-intent guard (greyed tiles' promise kept).
        if !online.isOnline,
           model.library?.workReadable(path) != true {
            visNotice = "オフラインのため読めません"
            return
        }
        // spec §9 fail-open: offline with no snapshot, pending can never
        // resolve — open directly (the download filter already gated).
        let verdict: VisibilityStore.GuardResult =
            visibility.failOpen(isOnline: online.isOnline)
                ? .allow : visibility.guardPath(path)
        switch verdict {
        case .pending:
            Task {
                await visibility.refresh()
                guard visibility.guardPath(path) != .hidden else { return }
                model.openReader = BrowseRoute.reader(path)
            }
        case .hidden:
            return
        case .allow:
            model.openReader = BrowseRoute.reader(path)
        }
    }

    /// Paired-reader cover binding: opens on phase→reading once per
    /// workEpoch; dismissing records the epoch so it stays browsable
    /// until the next shared work commit. `selecting` also presents —
    /// the leader's selecting overlay is where a new pick happens, and
    /// without it the re-entry banner dead-ends. `loading`/`paused` stay
    /// mounted too — they are transient phases with their own overlays;
    /// dismissing on them makes the leader's onDisappear fire a spurious
    /// SET_ACTIVITY selecting (#216).
    private var pairReaderBinding: Binding<Bool> {
        Binding(
            get: {
                PairReaderGate.presents(pair.phase) &&
                pairSuppressedEpoch != pair.lastState?.workEpoch
            },
            set: { presented in
                if !presented { pairSuppressedEpoch = pair.lastState?.workEpoch }
            })
    }

    /// "同期中" banner — re-entry into the shared reader while it is
    /// suppressed or while waiting for the leader's pick.
    @ViewBuilder
    private var pairBanner: some View {
        if pair.paired, let ph = pair.phase {
            Button {
                // -1 never equals a real workEpoch → the cover binding
                // sees a mismatch and presents the paired reader.
                pairSuppressedEpoch = -1
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "person.2.fill")
                    Text(bannerText(ph)).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                }
                .font(.subheadline)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
        }
    }

    private func bannerText(_ ph: PairPhase) -> String {
        switch ph {
        case .reading:
            let p = pair.projection
            return p.map { "同期中: \($0.spreadIndex + 1)/\($0.spreadTotal)" } ?? "同期中"
        case .selecting:
            return pair.role == .leader ? "ペア中: 作品を選んでください" : "ペア中: 開始者が選択中"
        case .loading: return "ペア中: 読み込み中…"
        case .paused: return "ペア中: 相手が離席中"
        case .waiting: return "ペア中: 参加者待ち"
        }
    }

    private func errorOverlay(_ err: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
            Text(err).font(.footnote).multilineTextAlignment(.center)
            Button("再試行") { Task { await model.library?.load(force: true) } }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}

/// Navigation routes inside the library stack.
enum BrowseRoute: Hashable {
    case level(String)
    case reader(String)

    var path: String {
        switch self {
        case .level(let p), .reader(let p): return p
        }
    }
}

extension BrowseRoute: Identifiable {
    var id: String { path }
}
