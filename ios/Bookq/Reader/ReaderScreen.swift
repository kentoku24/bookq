import BookqCore
import Combine
import SwiftUI

/// Reader entry point. Builds the `ReaderSession` once from the
/// environment and layers the UIKit engine, the chrome, transient views
/// (end face, chapter banner, loading/error) and the overview.
struct ReaderScreen: View {
    let path: String
    let startFromBeginning: Bool

    init(path: String, startFromBeginning: Bool = false) {
        self.path = path
        self.startFromBeginning = startFromBeginning
    }

    @EnvironmentObject private var model: AppModel
    @Environment(Vigil.self) private var vigil: Vigil?
    /// Environment objects are not available in `init`, so the session is
    /// created on the first body pass and kept for the view's lifetime.
    @State private var holder = SessionHolder()

    var body: some View {
        ReaderSessionView(session: holder.session(make: makeSession),
                          onUncover: { [weak model] in model?.uncoverShelf() },
                          onCover: { [weak model] in model?.coverShelf() })
            // External display: the accessory declares on the reader so the
            // attached screen leaves mirroring only while a book is open.
            // The modifier observes the store (it reads `userEnabled`; the
            // attach state it reports) and re-renders on every published
            // presentation; `content` — the reader — is passed in and does
            // not. `model.external`, not an environment subscription, keeps
            // ReaderScreen itself out of it.
            .modifier(ExternalAccessoryModifier(ext: model.external))
            .modifier(ReaderOfferChecks(session: holder.session(make: makeSession),
                                        library: model.library))
    }

    private func makeSession() -> ReaderSession {
        ReaderSession(
            path: path,
            deps: .init(model: model, vigil: vigil),
            prefs: .shared,
            startFromBeginning: startFromBeginning,
            hop: model.takeReaderHop(to: path))
    }
}

extension ReaderSession.Dependencies {
    /// Those of a reader in the app. `vigil` is its window's.
    @MainActor
    init(model: AppModel, vigil: Vigil? = nil) {
        self.init(
            api: model.api,
            tree: model.library?.tree ?? [],
            progress: model.progress,
            offline: model.offline,
            originalImages: model.config.originalImages,
            external: model.external,
            vigil: vigil,
            bookFacts: model.bookFacts,
            previews: model.previews,
            stripDepths: model.stripDepths,
            canOffer: { [weak model] in model?.library?.canOffer($0) == true },
            knowsHidden: { [weak model] in
                guard let visibility = model?.visibility else { return false }
                return visibility.showAll || visibility.isCurrent
            },
            fullTitle: { [weak model] in WorkTitle.full($0, in: model?.library) },
            openBook: { [weak model] in model?.openBook($0) == true },
            notes: model.notes,
            readingOrder: { [weak model] in
                model?.library?.readingOrder(for: $0) ?? ReadingOrder(for: $0, in: [])
            },
            reads: { [weak model] in model?.readerReads($0) },
            notices: model.notices.eraseToAnyPublisher())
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
struct ReaderSessionView: View {
    @Bindable var session: ReaderSession
    /// A finger takes the reader down, off the shelf.
    var onUncover: () -> Void = {}
    /// It is back in its place.
    var onCover: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var panelTop: CGFloat?
    @State private var slide = CloseSlide()

    var body: some View {
        let background = session.prefs.background
        ZStack {
            background.color(on: session.tone)
                .ignoresSafeArea()
            ReaderEngineView(session: session, background: background, tone: session.tone,
                             paperPageTurn: session.prefs.paperPageTurn,
                             isCovered: session.overviewPresented || session.settingsPresented
                                 || session.endReached,
                             slide: slide, onClose: close)
                // Full-screen geometry: pages fit the whole display, the
                // chrome above keeps its own safe-area insets. Read inside of
                // `ignoresSafeArea`: outside of it the size is what the bars
                // leave, and every page would grow and shrink with them.
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { size in
                    session.viewportChanged(size)
                }
                .ignoresSafeArea()
            ReaderEndLayer(session: session, slide: slide)
            ReaderChrome(session: session, onClose: close)
                .onPreferenceChange(ReaderPanelTop.self) { [$panelTop] in $panelTop.wrappedValue = $0 }
            ReaderOfferLayer(session: session)
            ReaderTransientLayer(session: session, panelTop: panelTop, onClose: close)
            if session.overviewPresented {
                OverviewView(session: session)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: session.overviewPresented)
        .modifier(CloseSlideModifier(slide: slide))
        .task(id: session.viewport.width > 0 && session.viewport.height > 0) {
            guard session.viewport.width > 0, session.viewport.height > 0,
                  !session.hasStartedLoading else { return }
            await session.load(viewport: session.viewport)
        }
        .sheet(isPresented: $session.settingsPresented) {
            ReaderSettingsSheet(session: session)
        }
        .statusBarHidden(!session.barsVisible)
        // The app is dark-only, so the status bar draws light glyphs —
        // invisible over the white (白) canvas. Follow the canvas instead;
        // the overview always draws its own dark canvas.
        .preferredColorScheme(session.overviewPresented
                              ? .dark : session.chromeColorScheme)
        .persistentSystemOverlays(session.barsVisible ? .automatic : .hidden)
        .onAppear {
            slide.onUncover = {
                // The place reached shows on the shelf.
                session.flush()
                onUncover()
            }
            slide.onCover = onCover
            slide.onGone = closeAtOnce
            session.setDisplayScale(displayScale)
            session.activate()
        }
        .onChange(of: displayScale) { _, scale in
            session.setDisplayScale(scale)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { session.flush() }
            // The room may have changed while the app was away.
            if phase == .active { session.followPaper() }
        }
        .onChange(of: session.wantsToClose) { close() }
        // One setting for the app: the readers in other windows follow it.
        .onChange(of: session.prefs.paper) { session.followPaper() }
        .onChange(of: session.prefs.trimsMargins) { session.followTrimsMargins() }
        .onChange(of: session.prefs.direction) { session.followDirection() }
        .onDisappear {
            session.close()
        }
    }

    private func close() {
        session.close()
        dismiss()
    }

    /// Out of sight already (`CloseSlide`): nothing is left to animate.
    private func closeAtOnce() {
        // Closed otherwise on its way down: what is up now is another reader.
        guard !session.closed else { return }
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { close() }
    }
}
