import BookqCore
import SwiftUI

/// What the single reader cover shows (spec 7.1 / 9.5). `.solo` comes
/// from `AppModel.openReader`; `.paired` from the PairReaderGate rules.
enum ReaderPresentation: Identifiable, Hashable {
    case solo(path: String, fromStart: Bool)
    case paired

    /// The path goes in by bytes (`ServerPath.key`): opening the NFD
    /// sibling of an NFC work is another presentation, not the same one.
    var id: String {
        switch self {
        case .solo(let path, let fromStart): "solo|\(fromStart)|\(ServerPath.key(path))"
        case .paired: "paired"
        }
    }

    static func == (lhs: ReaderPresentation, rhs: ReaderPresentation) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

enum MainTab: Hashable {
    case library, downloads
}

extension EnvironmentValues {
    /// Namespace shared by every `matchedTransitionSource` (tiles, shelf
    /// cards, series button, download rows) and the reader cover's zoom
    /// transition. nil under Reduce Motion — sources then register
    /// nothing and the cover uses the plain transition.
    @Entry var readerZoomNamespace: Namespace.ID? = nil
}

/// `.ready` shell: ライブラリ / ダウンロード tabs (a sidebar on iPad) and
/// the ONE reader presentation host. Two covers on one view (the old solo
/// + paired pair) raced each other; a single `fullScreenCover(item:)`
/// cannot. Connectivity reconciliation lives here too, so it runs once
/// per ready session no matter which tab is showing.
struct MainTabView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var pair: PairStore
    @EnvironmentObject private var online: OnlineStatusStore
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var search: SearchModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var zoomNamespace

    var body: some View {
        tabs
        // The zoom hides the tile the reader came from as long as the reader
        // is up. Seen behind it, the tile must be there: without the source
        // it is drawn anew.
        .environment(\.readerZoomNamespace,
                     reduceMotion || model.isShelfUncovered ? nil : zoomNamespace)
        .fullScreenCover(item: presentation) { cover($0) }
        .background(VisibilityAlert(prompt: model.visibilityPrompt))
        .onChange(of: readerOnScreen, initial: true) { _, on in
            model.setReaderPresented(on)
        }
        .task {
            // spec §7: the tree already renders from its snapshot — start
            // ONE connection cycle and let the state machine own every
            // subsequent online transition (onChange below). A dead
            // server never blocks this first paint.
            online.start()
            // Already online (re-login remount): start() keeps the state
            // and onChange only fires on transitions, so prime the same
            // reconciliation directly. Otherwise start() just moved to
            // connecting and onChange runs it on the way to online — one
            // of the two, never both.
            if online.isOnline { model.onlineRecovered() }
        }
        .onChange(of: online.state) { _, st in
            // spec §3/§7: online recovery re-syncs and resumes polling;
            // leaving online suspends the fill poll (no offline
            // auto-retry — the next cycle is explicit/foreground only).
            if st == .online { model.onlineRecovered() }
            else { model.library?.stopPolling() }
        }
        .onChange(of: visibility.showAll) { _, _ in
            // include_hidden affects both search and facet sets server-side
            Task {
                await search.loadFacets()
                if search.active { await search.search() }
            }
        }
    }

    // MARK: - Tabs

    /// iOS 18 gets the `Tab` API, which becomes a sidebar on iPad; iOS 17
    /// keeps the classic tab bar. Same titles either way, so the UI tests'
    /// `tabBars.buttons[title]` lookup works on both.
    @ViewBuilder
    private var tabs: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $model.tab) {
                Tab("ライブラリ", systemImage: "books.vertical", value: MainTab.library) {
                    LibraryView()
                }
                Tab("ダウンロード", systemImage: "arrow.down.circle", value: MainTab.downloads) {
                    DownloadsView()
                }
            }
            .tabViewStyle(.sidebarAdaptable)
        } else {
            TabView(selection: $model.tab) {
                LibraryView()
                    .tabItem { Label("ライブラリ", systemImage: "books.vertical") }
                    .tag(MainTab.library)
                DownloadsView()
                    .tabItem { Label("ダウンロード", systemImage: "arrow.down.circle") }
                    .tag(MainTab.downloads)
            }
        }
    }

    // MARK: - Presentation

    private var readerOnScreen: Bool {
        model.openReader != nil || model.showsPairedReader
    }

    /// A solo request wins while it is up (a pair commit landing mid-read
    /// waits for the close instead of yanking the page away); the paired
    /// reader follows as soon as the solo cover goes. A dismissal writes
    /// nil: the solo request is cleared, or the paired work suppressed.
    private var presentation: Binding<ReaderPresentation?> {
        Binding(
            get: { model.openReader ?? (model.showsPairedReader ? .paired : nil) },
            set: { newValue in
                guard newValue == nil else { return }
                if model.openReader != nil {
                    model.closeSoloReader()
                } else {
                    model.suppressPairedReader()
                }
            })
    }

    @ViewBuilder
    private func cover(_ p: ReaderPresentation) -> some View {
        switch p {
        case .solo(let path, let fromStart):
            ReaderScreen(path: path, startFromBeginning: fromStart)
                .modifier(ReaderZoomTransition(
                    sourceID: model.readerZoomSource,
                    namespace: reduceMotion ? nil : zoomNamespace))
                // Keeps the shelf in place behind the reader, which draws its
                // own background: it shows as a finger takes the reader down.
                .presentationBackground(.clear)
                .background(SilentShelf())
        case .paired:
            PairedReaderView()
        }
    }
}

/// Keeps VoiceOver out of the shelf, which stays in the window behind the
/// reader this lies in. SwiftUI's `accessibilityHidden` does not reach the
/// grid, which is UIKit's.
private struct SilentShelf: UIViewRepresentable {
    func makeUIView(context: Context) -> SilencerView { SilencerView() }

    func updateUIView(_ view: SilencerView, context: Context) {}

    final class SilencerView: UIView {
        private weak var shelf: UIView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            shelf?.accessibilityElementsHidden = false
            shelf = window?.rootViewController?.view
            shelf?.accessibilityElementsHidden = true
        }
    }
}

/// Tile → reader zoom (spec 7.1). Applied only when the opening view
/// registered a source (iOS 18+); the system falls back to the plain
/// cover when that source has scrolled away, and iOS 17 always uses it. The zoom transition's own swipe/pinch
/// dismissal is disabled: it would compete with the pager's pinch-in
/// overview and with panning a zoomed spread — the reader closes via ✕ and
/// its own swipe down (`CloseSwipe`).
private struct ReaderZoomTransition: ViewModifier {
    let sourceID: String?
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), let sourceID, let namespace {
            content
                .navigationTransition(.zoom(sourceID: ReaderZoomID.transitionID(sourceID),
                                            in: namespace))
                .interactiveDismissDisabled()
        } else {
            content
        }
    }
}
