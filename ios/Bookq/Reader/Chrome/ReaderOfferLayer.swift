import BookqCore
import Combine
import SwiftUI

/// The 札 for where another device went on and the way back from there, at
/// the top center where the chapter banner shows — below it while it is up.
/// One at a time: the way back waits while there is something new.
///
/// The way back comes up under the finger that has just tapped the 札, so
/// the rest of that burst of taps does nothing (`TapBurstGuard`): it would
/// save the old page over the other device's.
struct ReaderOfferLayer: View {
    let session: ReaderSession

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var taps = TapBurstGuard()

    var body: some View {
        let shown = session.elsewhere ?? session.wayBack
        VStack(spacing: 8) {
            if let banner = session.chapterBanner {
                // Keeps the banner's place free at any text size.
                ReaderChapterBanner(title: banner).hidden()
            }
            if let offer = session.elsewhere {
                button(offer, identifier: "readerElsewhere") { session.followElsewhere() }
            } else if let offer = session.wayBack {
                button(offer, identifier: "readerReturn") { session.goBack() }
            }
        }
        .padding(.top, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.28), value: shown)
        .animation(.easeInOut(duration: 0.2), value: session.chapterBanner)
        // Also the way back that is there from the start, in the book the
        // 札 has opened.
        .onAppear { taps.began(at: .now) }
        .onChange(of: shown) { _, offer in
            taps.began(at: .now)
            if let offer { AccessibilityNotification.Announcement(offer.text).post() }
        }
        .environment(\.colorScheme, session.chromeColorScheme)
    }

    private func button(_ offer: ReaderOffers.Offer, identifier: String,
                        action: @escaping () -> Void) -> some View {
        Button { if taps.accepts(at: .now) { action() } } label: {
            Text(offer.text)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.primary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .readerChromeSurface(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        // As the panel: larger text would cover the page, and two lines of
        // it no longer hold where the button leads.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .frame(maxWidth: 480)
        .padding(.horizontal, 24)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -10)))
    }
}

/// Has the reader ask again whether its offers may stay (`canOffer`)
/// whenever something that decides it changes.
struct ReaderOfferChecks: ViewModifier {
    let session: ReaderSession
    let library: LibraryStore?

    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var online: OnlineStatusStore
    @Environment(OfflineStore.self) private var offline

    func body(content: Content) -> some View {
        content
            .onChange(of: visibility.hiddenRoots) { session.recheckOffers() }
            .onChange(of: visibility.showAll) { session.recheckOffers() }
            .onChange(of: visibility.status) { session.recheckOffers() }
            .onChange(of: online.state) { session.recheckOffers() }
            .onChange(of: offline.recordsRevision) { session.recheckOffers() }
            .onReceive(libraryChanges) { session.recheckOffers() }
    }

    /// Another tree, or volumes found to be damaged. A turn later: the store
    /// speaks before it holds what is new.
    private var libraryChanges: AnyPublisher<Void, Never> {
        guard let library else { return Empty().eraseToAnyPublisher() }
        return library.$tree.map { _ in }.merge(with: library.objectWillChange)
            .receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }
}
