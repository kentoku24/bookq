import BookqCore
import SwiftUI

/// Everything the reader shows briefly or conditionally on top of the
/// pager (spec 2026-12-15 §6.4): the chapter banner, the loading spinner and
/// the failure / empty states.
///
/// Like the chrome, only interactive content takes touches. The banner and
/// the spinner never do, so reading continues underneath them.
struct ReaderTransientLayer: View {
    let session: ReaderSession
    /// Where the panel below begins (`ReaderPanelTop`).
    let panelTop: CGFloat?
    let onClose: () -> Void

    init(session: ReaderSession, panelTop: CGFloat? = nil, onClose: @escaping () -> Void) {
        self.session = session
        self.panelTop = panelTop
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
                    .padding(.top, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .offset(y: -10)))
            }
            ClearOfPanel(panelTop: panelTop) { stateContent }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.28),
                   value: session.chapterBanner)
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
        .environment(\.colorScheme, session.chromeColorScheme)
        .tint(Theme.accent)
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
/// new chapter. Two lines, for when it also names what was passed over. Kept
/// a single `Text` so it surfaces to UI tests as one static text carrying
/// the identifier.
struct ReaderChapterBanner: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(2)
            .truncationMode(.middle)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .readerChromeSurface(Capsule())
            .padding(.horizontal, 24)
            .allowsHitTesting(false)
            .accessibilityIdentifier("readerChapterBanner")
    }
}

/// Puts what is shown instead of the pages where the panel leaves it in sight
/// (`ReaderPanelLayout.cardMiddle`).
private struct ClearOfPanel: Layout {
    let panelTop: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                       cache: inout ()) {
        let room = ProposedViewSize(width: bounds.width,
                                    height: bounds.height - 2 * ReaderPanelLayout.cardMargin)
        for view in subviews {
            let middle = ReaderPanelLayout.cardMiddle(height: view.sizeThatFits(room).height,
                                                      screen: bounds.height, panelTop: panelTop)
            view.place(at: CGPoint(x: bounds.midX, y: bounds.minY + middle), anchor: .center,
                       proposal: room)
        }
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

    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        // Text that is too large for the screen scrolls above the buttons.
        ViewThatFits(in: .vertical) {
            VStack(spacing: 14) {
                words
                buttons
            }
            VStack(spacing: 14) {
                ScrollView { words }
                buttons
            }
        }
        .padding(22)
        .frame(maxWidth: textSize.isAccessibilitySize ? 560 : 340)
        .readerChromeSurface(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .contain)
        .padding(.horizontal, 24)
    }

    private var words: some View {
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
                        .lineLimit(textSize.isAccessibilitySize ? nil : 4)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Beside each other while their names fit on a line each, else one above
    /// the other.
    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                closeButton
                retryButton
            }
            VStack(spacing: 10) {
                closeButton
                retryButton
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }

    private var closeButton: some View {
        WakingButton(action: onClose) {
            Text("閉じる")
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .tint(Color.primary)
        .accessibilityIdentifier(closeIdentifier)
    }

    @ViewBuilder private var retryButton: some View {
        if let retry {
            WakingButton(action: retry) {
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
