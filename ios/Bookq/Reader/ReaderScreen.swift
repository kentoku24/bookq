import BookqCore
import SwiftUI

/// Reader entry point. Builds the `ReaderSession` once from the
/// environment and layers the UIKit engine, the chrome, transient views
/// (chapter banner, end card, loading/error) and the overview.
struct ReaderScreen: View {
    let path: String
    let startFromBeginning: Bool
    /// Chapter-local page to open instead of the stored resume position.
    let initialPage: Int?

    init(path: String, startFromBeginning: Bool = false, initialPage: Int? = nil) {
        self.path = path
        self.startFromBeginning = startFromBeginning
        self.initialPage = initialPage
    }

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var progress: ReadingProgressStore
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var online: OnlineStatusStore
    @Environment(OfflineStore.self) private var offline
    /// Environment objects are not available in `init`, so the session is
    /// created on the first body pass and kept for the view's lifetime.
    @State private var holder = SessionHolder()

    var body: some View {
        let session = holder.session(make: makeSession)
        ReaderSessionView(session: session)
            // External display: the accessory declares on the reader so the
            // attached screen leaves mirroring only while a book is open.
            // The modifier observes the store (it reads `userEnabled`; the
            // attach state it reports) and re-renders on every published
            // presentation; `content` — the reader — is passed in and does
            // not. `model.external`, not an environment subscription, keeps
            // ReaderScreen itself out of it.
            .modifier(ExternalAccessoryModifier(ext: model.external))
            // C21: offers/returns depend on the tree, visibility, downloads
            // and connectivity — re-judge them whenever any of those move.
            .onChange(of: visibility.hiddenRoots, initial: true) { _, _ in
                session.recheckOffers()
            }
            .onChange(of: visibility.showAll, initial: true) { _, _ in
                session.recheckOffers()
            }
            .onChange(of: online.state, initial: true) { _, _ in
                session.recheckOffers()
            }
            .onChange(of: offline.recordsRevision, initial: true) { _, _ in
                session.recheckOffers()
            }
            .background {
                if let library = model.library {
                    LibraryTreeObserver(library: library) {
                        session.recheckOffers()
                    }
                }
            }
    }

    private func makeSession() -> ReaderSession {
        let model = model
        return ReaderSession(
            path: path,
            deps: .init(api: model.api,
                        tree: model.library?.tree ?? [],
                        progress: progress,
                        offline: offline,
                        originalImages: model.config.originalImages,
                        external: model.external,
                        canOffer: { [weak model] path in
                            model?.library?.canOffer(path) ?? false
                        },
                        workTitle: { [weak model] path in
                            WorkTitle.full(path, in: model?.library)
                        },
                        openOther: { [weak model] offer, back in
                            model?.openFromElsewhere(offer.path, back: back)
                        },
                        returnTo: { [weak model] back in
                            model?.returnToEarlierWork(back)
                        },
                        back: model.readerBack),
            prefs: .shared,
            startFromBeginning: startFromBeginning,
            initialPage: initialPage)
    }
}

/// Observes the LibraryStore's tree without making ReaderScreen itself
/// depend on every library change (C21 recheck).
private struct LibraryTreeObserver: View {
    @ObservedObject var library: LibraryStore
    let onTreeChanged: () -> Void

    var body: some View {
        Color.clear
            .onChange(of: library.tree, initial: true) { _, _ in
                onTreeChanged()
            }
    }
}

/// Owns the session across body re-evaluations without making it a
/// SwiftUI dependency of `ReaderScreen` itself.
@MainActor
private final class SessionHolder {
    private var session: ReaderSession?

    func session(make: () -> ReaderSession) -> ReaderSession {
        if let session { return session }
        let made = make()
        session = made
        return made
    }
}

/// The composed reader. Takes only the session, so `ReaderScreen`
/// re-rendering (environment object updates) never re-evaluates this body
/// unless the session's own observed state changed.
private struct ReaderSessionView: View {
    @Bindable var session: ReaderSession

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let background = session.prefs.background
        ZStack {
            background.color
                .ignoresSafeArea()
            ReaderEngineView(session: session, background: background,
                             isCovered: session.overviewPresented || session.settingsPresented,
                             onClose: close)
                .ignoresSafeArea()
                // Full-screen geometry: pages fit the whole display, the
                // chrome above keeps its own safe-area insets.
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { size in
                    session.viewportChanged(size)
                }
            ReaderChrome(session: session, onClose: close)
            ReaderTransientLayer(session: session, onClose: close)
            if session.overviewPresented {
                OverviewView(session: session)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: session.overviewPresented)
        .task(id: session.viewport.width > 0 && session.viewport.height > 0) {
            guard session.viewport.width > 0, session.viewport.height > 0,
                  !session.hasStartedLoading else { return }
            await session.load(viewport: session.viewport)
        }
        .sheet(isPresented: $session.settingsPresented) {
            ReaderSettingsSheet(session: session)
        }
        .statusBarHidden(!session.chromeVisible)
        // The app is dark-only, so the status bar draws light glyphs —
        // invisible over the white (白) canvas. Follow the canvas instead;
        // the overview always draws its own dark canvas.
        .preferredColorScheme(session.overviewPresented
                              ? .dark : background.chromeColorScheme)
        .persistentSystemOverlays(session.chromeVisible ? .automatic : .hidden)
        .onAppear {
            session.setDisplayScale(displayScale)
            session.activate()
        }
        .onChange(of: displayScale) { _, scale in
            session.setDisplayScale(scale)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { session.flush() }
        }
        .onDisappear {
            session.close()
        }
    }

    private func close() {
        session.close()
        dismiss()
    }
}
