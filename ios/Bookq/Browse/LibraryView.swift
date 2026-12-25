import BookqCore
import SwiftUI

/// ライブラリ tab: NavigationStack of FolderLevelViews. The reader is
/// presented by MainTabView's single cover; this view only asks for it
/// through `AppModel.openWork`.
///
/// `.searchable` is attached unconditionally (spec 7.2): wrapping the
/// stack in an online/offline `if` rebuilt the whole NavigationStack on
/// every connectivity flap — pushed levels, per-level filters and
/// scroll positions all reset. Local folder-name matches work offline,
/// so the field is useful in every state.
struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var online: OnlineStatusStore
    @EnvironmentObject private var search: SearchModel
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var pair: PairStore
    @State private var showSettings = false
    @State private var showFacets = false
    @State private var showPair = false
    /// Rightward travel of the nav-bar "bookq" title while the showAll drag
    /// is armed (web `_bindEntryGesture` translateX parity).
    @State private var bookqDragX: CGFloat = 0
    /// Content width for the drag's right-edge (90%) activation threshold.
    @State private var swipeWidth: CGFloat = 0
    /// Global x of the title's left edge — the drag's `location` is local
    /// to the text, so edge detection needs this offset.
    @State private var bookqMinX: CGFloat = 0

    var body: some View {
        NavigationStack(path: $model.navPath) {
            levelStack
                .navigationTitle("bookq")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
                .navigationDestination(for: BrowseRoute.self) { route in
                    switch route {
                    case .level(let path):
                        if let library = model.library {
                            FolderLevelView(path: path, library: library)
                                .navigationTitle(title(for: path))
                                .navigationBarTitleDisplayMode(.inline)
                                // web parity: the browse chrome (pair /
                                // settings / ⋯menu) stays on every level —
                                // only the root-specific "bookq" title
                                // (showAll gesture) is root-only.
                                .toolbar { trailingItems }
                        }
                    }
                }
        }
        .searchable(text: $search.query, prompt: "作品を検索")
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
        .shellToast()
    }

    private var levelStack: some View {
        VStack(spacing: 0) {
            pairBanner
            filterChipsRow
            if let library = model.library {
                if search.active {
                    SearchResultsView(search: search, library: library)
                } else {
                    FolderLevelView(path: "", library: library, searchExternal: true)
                }
            } else {
                Theme.canvas
            }
        }
        .background(Theme.canvas)
        .overlay {
            // Error overlay only when there is nothing to show — a failed
            // background poll must not blank usable (stale) tree data, the
            // same way the web keeps browsing off its cached /api/v1/tree.
            // Inside the stack, so the toolbar (settings → change server)
            // stays reachable from the error state.
            if let library = model.library {
                LibraryLoadOverlay(library: library)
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
                    HStack(spacing: 3) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                        if !chips.isEmpty {
                            Text("\(chips.count)").font(.caption2)
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("絞り込み")
                .accessibilityIdentifier("facetBtn")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(Array(chips.enumerated()), id: \.offset) { _, c in
                            HStack(spacing: 3) {
                                Text(c.0 + c.1).font(.caption).lineLimit(1)
                                Button {
                                    if c.0 == "🎨" { search.artists.remove(c.1) }
                                    else { search.tags.remove(c.1) }
                                    search.filtersChanged()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel("\(c.1) を外す")
                            }
                            .padding(.leading, 10).padding(.trailing, 4)
                            .background(Theme.surfaceRaised, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, 12)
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
                Picker("並べ替え", selection: Binding(get: { model.config.sort },
                                                  set: { model.chooseSort($0) })) {
                    Text("題名（読み順）").tag(BrowseSort.title)
                    Text("届いた順").tag(BrowseSort.added)
                    Text("読んだ順").tag(BrowseSort.read)
                }
                .pickerStyle(.menu)
                Divider()
                Button { Task { await model.library?.refresh() } } label: {
                    Label("再読み込み", systemImage: "arrow.clockwise")
                }
                if let library = model.library {
                    OfflineStorageMenuRow(library: library)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("表示とその他")
            .accessibilityIdentifier("layoutMenuBtn")
        }
        ToolbarItem(placement: .automatic) {
            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
            }
            .accessibilityLabel("設定")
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
                model.showNotice(visibility.showAll
                                 ? "全表示モード（再読み込みで解除）"
                                 : "通常モードに戻しました")
            }
    }

    private var layoutBinding: Binding<AppConfig.LayoutMode> {
        Binding(
            get: { model.config.layoutMode },
            set: { newValue in
                // AppConfig is not observed by the browse views — publish
                // through AppModel so the grid re-lays out immediately.
                model.objectWillChange.send()
                model.config.layoutMode = newValue
            })
    }

    private func title(for path: String) -> String {
        let name = model.library?.node(at: path)?.name ?? WorkTitle.lastComponent(path)
        return BrowseModel.splitDisplayName(name).leaf
    }

    /// "同期中" banner — re-entry into the shared reader while it is
    /// suppressed or while waiting for the leader's pick.
    @ViewBuilder
    private var pairBanner: some View {
        if pair.paired, let ph = pair.phase {
            Button {
                model.reenterPairedReader()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "person.2.fill")
                    Text(bannerText(ph)).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                }
                .font(.subheadline)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(minHeight: 44)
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
}

/// Full-screen load/error state — shown only while the tree is empty.
/// Observes the store itself: AppModel does not republish its loading
/// or error changes, so reading them through the model went stale.
private struct LibraryLoadOverlay: View {
    @ObservedObject var library: LibraryStore

    var body: some View {
        if library.tree.isEmpty {
            if let err = library.error {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                    Text(err).font(.footnote).multilineTextAlignment(.center)
                    Button("再試行") { Task { await library.load(force: true) } }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.canvas)
            } else if library.loading {
                ProgressView("読み込み中…")
            }
        }
    }
}

/// Navigation routes inside the library stack. Equal by the path's bytes:
/// NFC and NFD spellings of a folder are two levels on the server.
enum BrowseRoute: Hashable {
    case level(String)

    var path: String {
        switch self {
        case .level(let p): return p
        }
    }

    static func == (lhs: BrowseRoute, rhs: BrowseRoute) -> Bool {
        ServerPath.same(lhs.path, rhs.path)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ServerPathKey(path))
    }
}

extension BrowseRoute: Identifiable {
    var id: String { ServerPath.key(path) }
}

/// #storage-text equivalent (static menu row). Its own view so that only
/// it reads the records: the library view itself — and the navigation
/// stack it holds — does not re-render each time a download records a
/// chapter.
private struct OfflineStorageMenuRow: View {
    /// Observed for the tree (works are grouped by it); the offline
    /// records it reads are followed by Observation, per record change.
    @ObservedObject var library: LibraryStore
    /// Observed so a hide/unhide recounts (hidden works are not counted),
    /// and so does a change of connectivity (it decides the gate).
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var online: OnlineStatusStore

    var body: some View {
        let summary = library.downloadSummary()
        if summary.works > 0 {
            Divider()
            Text("オフライン: \(summary.works) 作品・\(ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file))")
        }
    }
}
