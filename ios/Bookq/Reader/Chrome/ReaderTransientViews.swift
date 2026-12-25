import BookqCore
import SwiftUI

/// Everything the reader shows briefly or conditionally on top of the
/// pager (spec 2026-12-15 §6.4): the chapter banner, the end-of-book card,
/// the loading spinner and the failure / empty states.
///
/// Like the chrome, only interactive content takes touches. The banner and
/// the spinner never do, so reading continues underneath them; the end
/// card's dimmed backdrop does, because tapping outside it dismisses it.
struct ReaderTransientLayer: View {
    let session: ReaderSession
    let onClose: () -> Void

    init(session: ReaderSession, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The spinner appears only after 0.3 s: a warm open (cache hit) must
    /// not flash a spinner for one frame.
    @State private var showSpinner = false

    private static let spinnerDelay: Duration = .milliseconds(300)

    var body: some View {
        let isLoading = session.loadState == .loading
        ZStack {
            if let banner = session.chapterBanner {
                ReaderChapterBanner(title: banner)
                    .padding(.top, bannerTopInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .offset(y: -10)))
            }
            if let offer = session.offer {
                ReaderElsewhereButton(title: offer.text, identifier: "readerElsewhere") {
                    session.acceptOffer()
                }
                .padding(.top, offerTopInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .transition(reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .offset(y: -10)))
            } else if let back = session.returnOffer {
                ReaderElsewhereButton(title: back.text, identifier: "readerReturn") {
                    session.acceptReturn()
                }
                .padding(.top, offerTopInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .transition(reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .offset(y: -10)))
            }
            stateContent
            if session.endReached {
                ReaderEndCard(workTitle: session.workTitle,
                              onRestart: { session.restartFromBeginning() },
                              onClose: onClose,
                              onDismiss: { session.dismissEndCard() })
                    .transition(reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.28),
                   value: session.chapterBanner)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.28),
                   value: session.offer)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.28),
                   value: session.returnOffer)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.3),
                   value: session.endReached)
        .animation(.easeInOut(duration: 0.2), value: showSpinner)
        .task(id: isLoading) {
            guard isLoading else {
                showSpinner = false
                return
            }
            showSpinner = false
            try? await Task.sleep(for: Self.spinnerDelay)
            if !Task.isCancelled { showSpinner = true }
        }
        .onChange(of: session.chapterBanner) { _, title in
            // The banner is visual only; VoiceOver users hear the change.
            if let title { AccessibilityNotification.Announcement(title).post() }
        }
        .environment(\.colorScheme, session.prefs.background.chromeColorScheme)
        .tint(Theme.accent)
    }

    /// Clears the portrait top bar when the chrome is up (a chapter jump
    /// from the chrome's own buttons keeps it visible).
    private var bannerTopInset: CGFloat {
        session.chromeVisible && !session.isLandscape ? 60 : 10
    }

    /// The offer/return chip sits below the top bar and below the chapter
    /// banner while that is showing.
    private var offerTopInset: CGFloat {
        bannerTopInset + (session.chapterBanner != nil ? 48 : 0)
    }

    @ViewBuilder
    private var stateContent: some View {
        switch session.loadState {
        case .loading:
            if showSpinner {
                ProgressView()
                    .controlSize(.large)
                    .tint(Color.primary)
                    .accessibilityLabel("読み込み中")
                    .accessibilityIdentifier("readerLoading")
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        case .failed(let message):
            ReaderMessageCard(
                systemImage: "exclamationmark.triangle.fill",
                symbolColor: .orange,
                title: "読み込めませんでした",
                message: message,
                closeIdentifier: "readerErrorCloseBtn",
                onClose: onClose,
                retry: { Task { await session.retry() } }
            )
            .accessibilityIdentifier("readerError")
            .transition(.opacity)
        case .empty:
            ReaderMessageCard(
                systemImage: "photo.on.rectangle.angled",
                symbolColor: .secondary,
                title: "このフォルダには画像がありません",
                message: nil,
                closeIdentifier: "readerEmptyCloseBtn",
                onClose: onClose,
                retry: nil
            )
            .accessibilityIdentifier("readerEmpty")
            .transition(.opacity)
        case .ready:
            EmptyView()
        }
    }
}

/// Capsule with the chapter name, shown for a moment after crossing into a
/// new chapter. Kept a single `Text` so it surfaces to UI tests as one
/// static text carrying the identifier.
struct ReaderChapterBanner: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .readerChromeSurface(Capsule())
            .padding(.horizontal, 24)
            .allowsHitTesting(false)
            .accessibilityIdentifier("readerChapterBanner")
    }
}

/// Tappable capsule for "別の端末の続き" (readerElsewhere) and "戻る"
/// (readerReturn). A Button so it takes touches and surfaces as one
/// labelled control to XCUITest.
struct ReaderElsewhereButton: View {
    let title: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .readerChromeSurface(Capsule(), interactive: true)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 24)
        .accessibilityIdentifier(identifier)
    }
}

/// End of the book: 読了, then close or restart. Tapping the dimmed
/// surroundings (or the VoiceOver escape gesture) dismisses the card and
/// leaves the reader on the last page.
///
/// The card appears under the thumb that is turning pages, so the rest of
/// that burst of taps does nothing (`TapBurstGuard`): 最初から読む took one
/// and threw the reading position away.
struct ReaderEndCard: View {
    let workTitle: String
    let onRestart: () -> Void
    let onClose: () -> Void
    let onDismiss: () -> Void

    @State private var taps = TapBurstGuard()

    private func tapped(_ action: () -> Void) {
        if taps.accepts(at: .now) { action() }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { tapped(onDismiss) }
                .accessibilityHidden(true)
            card
        }
        .onAppear { taps.began(at: .now) }
    }

    private var card: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                Text("読了")
                    .font(.title2.weight(.bold))
                if !workTitle.isEmpty {
                    Text(workTitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
            }
            VStack(spacing: 8) {
                Button { tapped(onClose) } label: {
                    Text("閉じる")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("readerEndCloseBtn")
                Button { tapped(onRestart) } label: {
                    Label("最初から読む", systemImage: "arrow.counterclockwise")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(Color.primary)
                .accessibilityIdentifier("readerRestartBtn")
            }
        }
        .padding(24)
        .frame(maxWidth: 320)
        .readerChromeSurface(RoundedRectangle(cornerRadius: 28, style: .continuous))
        // The card claims its own area, so a tap on it is not a tap on
        // the dismissing backdrop beneath.
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .padding(24)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("readerEndCard")
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, onDismiss)
    }
}

/// Centered card for a load that cannot show pages: a failure (with 再試行)
/// or an empty folder. Only the card takes touches; the chrome's ✕ and the
/// rest of the screen stay usable.
struct ReaderMessageCard: View {
    let systemImage: String
    let symbolColor: Color
    let title: String
    let message: String?
    let closeIdentifier: String
    let onClose: () -> Void
    let retry: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(symbolColor)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if let message, !message.isEmpty {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                }
            }
            HStack(spacing: 10) {
                Button(action: onClose) {
                    Text("閉じる")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(Color.primary)
                .accessibilityIdentifier(closeIdentifier)
                if let retry {
                    Button(action: retry) {
                        Label("再試行", systemImage: "arrow.clockwise")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.black)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("readerRetryBtn")
                }
            }
        }
        .padding(22)
        .frame(maxWidth: 340)
        .readerChromeSurface(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(24)
        .accessibilityElement(children: .contain)
    }
}
