import BookqCore
import SwiftUI
import UIKit

/// Paired-reader surface — the dual-reader equivalent of ReaderView.
/// Each device renders ONLY its own side of the committed spread
/// (pairedView.apply): page turns are wire intents, not local moves.
struct PairedReaderView: View {
    @EnvironmentObject private var pair: PairStore
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var showChrome = true
    /// Zoom of the page on screen, tagged with that page so a new page
    /// never inherits it.
    @State private var zoom = PairedPageZoom()

    var body: some View {
        Group {
            if pair.isBlackedOut {
                // C1/C2: a single black, input-absorbing surface; no page,
                // text, chrome or close button remains.
                PairBlackoutSurface()
                    .ignoresSafeArea()
            } else {
                ZStack {
                    GeometryReader { geo in
                        ZStack {
                            Color.black
                            content(in: geo.size)
                        }
                    }
                    // Full-screen geometry (ReaderView parity): pages use every
                    // point of the display; the chrome above is a sibling that
                    // keeps its own safe-area insets (ReaderScreen layout).
                    .ignoresSafeArea()
                    if showChrome && !model.pairedReaderShowsOnlyMessage {
                        chrome
                            .frame(maxWidth: .infinity, maxHeight: .infinity,
                                   alignment: .top)
                    }
                }
                .statusBarHidden(!showChrome)
            }
        }
        .interactiveDismissDisabled(pair.isBlackedOut)
        .onAppear { model.setPairedReaderPresented(true) }
        .onDisappear { model.setPairedReaderPresented(false) }
    }

    @ViewBuilder
    private func content(in size: CGSize) -> some View {
        switch model.pairedReaderDisplay {
        case .blackout:
            EmptyView()
        case .unreadable:
            messageOnly("この端末では開けない作品です")
        case .loading:
            messageOnly("読込中…")
        case .reconnecting:
            reconnecting(in: size)
        case .page:
            pagePhase(in: size)
        }
    }

    @ViewBuilder
    private func pagePhase(in size: CGSize) -> some View {
        switch pair.phase {
        case .reading, .paused, .loading:
            if let p = pair.projection {
                page(p, in: size)
            } else {
                ProgressView("同期中…").tint(.white)
            }
            if pair.phase == .paused {
                pauseOverlay
            }
        case .selecting:
            selectingOverlay
        case .waiting:
            ProgressView("相手の参加を待っています…").tint(.white)
        default:
            ProgressView("同期中…").tint(.white)
        }
    }

    @ViewBuilder
    private func reconnecting(in size: CGSize) -> some View {
        let text = model.pairedReaderMessage ?? "つなぎ直しています…"
        if let p = pair.projection,
           pair.phase == .reading || pair.phase == .paused ||
           pair.phase == .loading || pair.phase == .selecting {
            // The leader keeps the last page while the line comes back
            // (C5) and says so on it (C9).
            page(p, in: size)
                .overlay(alignment: .bottom) {
                    Text(text)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 80)
                }
        } else {
            VStack(spacing: 12) {
                ProgressView().tint(.white)
                Text(text).foregroundStyle(.white).font(.subheadline)
            }
        }
    }

    private func messageOnly(_ text: String) -> some View {
        PairNoticeView(text: text, onClose: closeTapped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Page

    /// One side of the committed spread. `ref == nil` renders the blank
    /// partner side — web shows an empty half, never back-fills.
    private func page(_ p: PairProjection, in size: CGSize) -> some View {
        let reportEpoch = pair.lastState?.workEpoch
        let reportMV = pair.lastState?.manifestVersion
        let generation = "\(reportEpoch ?? -1):\(reportMV ?? -1)"
        // A re-commit of the same work is a new image attempt even when its
        // first page key is identical; including the generation remounts
        // the loader instead of inheriting the old request's terminal 404.
        let key = p.ref.map { "\(Self.pageKey($0))@\(generation)" }
        return ZStack {
            if let ref = p.ref, let key {
                let url = model.api?.pageURL(folder: ref.folder, name: ref.name,
                                             original: model.config.originalImages)
                ZoomableScrollView(
                    onZoomChange: { z in zoom.zoomChanged(z, on: key) },
                    onZoomSettled: { scale in zoom.settled(at: scale, on: key) }) {
                    RemoteImageView(
                        url: url, contentMode: .fit, retryable: true,
                        resolutionScale: zoom.resolutionScale(for: key),
                        onLoadFailed: { failedURL, status in
                            model.reportPairedPageLoadFailed(
                                url: failedURL, status: status,
                                workEpoch: reportEpoch,
                                manifestVersion: reportMV)
                        })
                        .background(Color.black)
                }
                .id(key)   // fresh zoom state per page
                // A container torn down while zoomed never reports its way
                // back to 1×, so its page's state is dropped here — else the
                // same page coming back (A→B→A, swap sides twice, a phase
                // change) would open at 1× with swipes blocked and a
                // zoomed-size decode.
                .onDisappear { zoom.containerRemoved(on: key) }
            } else {
                Color(white: 0.12)
                    .overlay { Text("空白").foregroundStyle(.secondary) }
            }
            // The numbered identity of the spread as an accessibility
            // value ("n / N") — the chrome text is not the only reader.
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("pairPage")
                .accessibilityLabel("ペアのページ")
                .accessibilityValue("\(p.spreadIndex + 1) / \(p.spreadTotal)")
                .allowsHitTesting(false)
        }
        .gesture(SpatialTapGesture().onEnded { ev in
            let frac = ev.location.x / max(size.width, 1)
            if frac < 0.30 { turn(1) }
            else if frac > 0.70 { turn(-1) }
            else { withAnimation { showChrome.toggle() } }
        })
        // Web parity: edge taps cross chapters; keys/swipes clamp in-chapter.
        // iOS divergence (solo reader parity): keys/swipes cross chapters
        // too — every page-turn op may cross, jumps never do.
        .gesture(DragGesture(minimumDistance: 40).onEnded { ev in
            guard !zoom.isZoomed(on: key) else { return }
            if ev.translation.width > 0 { turn(-1) }
            else { turn(1) }
        })
        .focusable().focusEffectDisabled()
        .onKeyPress(.rightArrow) { turn(1); return .handled }
        .onKeyPress(.leftArrow) { turn(-1); return .handled }
    }

    /// Identity of one page side — keys the zoom container and its state.
    /// By bytes: a page of the NFD sibling folder is another page.
    private static func pageKey(_ ref: PairPageRef) -> String {
        "\(ServerPath.key(ref.folder))|\(ServerPath.key(ref.name))"
    }

    private func turn(_ delta: Int, cross: Bool = true) {
        pair.turn(delta: delta, crossChapter: cross,
                  fromChapter: pair.projection?.chapterFolder)
    }

    private func closeTapped() {
        model.closePairedReader()
        dismiss()
    }

    // MARK: - Overlays

    private var pauseOverlay: some View {
        VStack {
            Spacer()
            Text("相手が離席中・再接続待ち")
                .font(.subheadline)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 80)
        }
    }

    private var selectingOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "books.vertical")
                .font(.largeTitle).foregroundStyle(.white.opacity(0.7))
            Text(pair.role == .leader
                 ? "ブラウズから共有する作品を選んでください"
                 : "開始者が作品を選ぶのを待っています")
                .foregroundStyle(.white).font(.subheadline)
            Button("閉じる") { closeTapped() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("pairClose")
        }
        .padding()
    }

    // MARK: - Chrome

    private var chrome: some View {
        VStack {
            HStack {
                Button { closeTapped() } label: {
                    Image(systemName: "xmark")
                        .padding(10)
                        .background(.black.opacity(0.5), in: Circle())
                }
                .accessibilityIdentifier("pairClose")
                Spacer()
                if let p = pair.projection {
                    VStack(spacing: 2) {
                        Text("\(p.spreadIndex + 1) / \(p.spreadTotal)")
                            .font(.subheadline).monospacedDigit()
                        Text(pair.role == .leader ? "開始者" : "参加者")
                            .font(.caption2).foregroundStyle(.white.opacity(0.8))
                    }
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(.black.opacity(0.5), in: Capsule())
                }
                Spacer()
                modeButtons
            }
            .padding(10)
            Spacer()
            if let m = pair.manifest, let p = pair.projection {
                sliderRow(m, p)
            }
        }
        .transition(.opacity)
    }

    private var modeButtons: some View {
        HStack(spacing: 8) {
            Button { pair.swapSides() } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .padding(10)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .accessibilityLabel("左右入れ替え")
            Button {
                pair.setOffset((pair.lastState?.offset ?? 0) == 0 ? 1 : 0)
            } label: {
                Image(systemName: (pair.lastState?.offset ?? 0) == 1 ? "book" : "book.pages")
                    .padding(10)
                    .background((pair.lastState?.offset ?? 0) == 1
                                ? Color.accentColor : .black.opacity(0.5), in: Circle())
            }
            .accessibilityLabel("spread offset")
        }
        .foregroundStyle(.white)
        .disabled(pair.phase != .reading)
    }

    /// Chapter-local slider → GOTO the target spread's anchor (right)
    /// PageRef. The range spans only the CURRENT chapter's contiguous
    /// `chapterFolder` run (web `syncChapterSlider` parity) — episode
    /// changes come from page turns at the edges, never the slider.
    private func sliderRow(_ m: PairManifest, _ p: PairProjection) -> some View {
        let r = PairModel.chapterRange(in: m.spreadTable,
                                       index: p.spreadIndex)
        let lo = r?.lo ?? 0
        let hi = r?.hi ?? max(m.spreadTable.count - 1, 0)
        let span = max(hi - lo, 0)
        return Slider(
            value: Binding(
                get: {
                    Double(min(max(p.spreadIndex - lo, 0), span))
                },
                set: { v in
                    let s = min(max(lo + Int(v.rounded()), lo), hi)
                    guard m.spreadTable.indices.contains(s) else { return }
                    pair.goto(page: m.spreadTable[s].right)
                }),
            in: 0...Double(max(span, 1)),
            step: 1
        )
        .disabled(span <= 0)
        .environment(\.layoutDirection, .rightToLeft)
        .padding(.horizontal, 20)
        .padding(.bottom, 30)
        .tint(.white)
    }
}

/// The text-and-close-only surface for an unreadable or still-loading
/// shared book (C23, C26). A UIKit label/button keeps the screen text
/// hittable and readable by VoiceOver (and testable).
private struct PairNoticeView: UIViewRepresentable {
    let text: String
    let onClose: () -> Void

    final class Container: UIView {
        let label = UILabel()
        let button = UIButton(type: .system)

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            label.translatesAutoresizingMaskIntoConstraints = false
            label.textColor = .white
            label.numberOfLines = 0
            label.textAlignment = .center
            label.font = .preferredFont(forTextStyle: .body)
            label.adjustsFontForContentSizeCategory = true
            label.accessibilityIdentifier = "pairNotice"
            button.translatesAutoresizingMaskIntoConstraints = false
            var config = UIButton.Configuration.borderedProminent()
            config.title = "閉じる"
            button.configuration = config
            button.accessibilityIdentifier = "pairClose"
            button.accessibilityLabel = "閉じる"
            addSubview(label)
            addSubview(button)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: centerXAnchor),
                label.centerYAnchor.constraint(equalTo: centerYAnchor,
                                               constant: -24),
                label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor,
                                               constant: 24),
                label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor,
                                                constant: -24),
                button.centerXAnchor.constraint(equalTo: centerXAnchor),
                button.topAnchor.constraint(equalTo: label.bottomAnchor,
                                            constant: 16),
            ])
        }

        required init?(coder: NSCoder) { fatalError() }
    }

    final class Coordinator: NSObject {
        var onClose: () -> Void
        init(onClose: @escaping () -> Void) { self.onClose = onClose }
        @objc func close() { onClose() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onClose: onClose) }

    func makeUIView(context: Context) -> Container {
        let view = Container()
        view.label.text = text
        view.label.accessibilityLabel = text
        view.button.addTarget(context.coordinator, action: #selector(Coordinator.close),
                              for: .touchUpInside)
        return view
    }

    func updateUIView(_ uiView: Container, context: Context) {
        context.coordinator.onClose = onClose
        uiView.label.text = text
        uiView.label.accessibilityLabel = text
    }
}

/// C1/C2 blackout surface: a plain UIKit view so hit testing anywhere in
/// the window lands on this one element and VoiceOver reads only it.
struct PairBlackoutSurface: UIViewRepresentable {
    final class SurfaceView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            isUserInteractionEnabled = true
            isAccessibilityElement = true
            accessibilityIdentifier = "pairBlackout"
            accessibilityLabel = "ペアの接続が切れています"
            accessibilityTraits = .staticText
        }

        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
                  bounds.contains(point) else { return nil }
            return self
        }
    }

    func makeUIView(context: Context) -> SurfaceView { SurfaceView() }

    func updateUIView(_ uiView: SurfaceView, context: Context) {
        uiView.backgroundColor = .black
    }
}

/// Zoom of the paired reader's page, tied to the page it was made on.
/// The zoom container is recreated per page (`.id`) and a fresh 1× one
/// never reports a change, so state that was not tagged would outlive its
/// page: swipes would stay blocked after an edge tap turned a zoomed page,
/// and the next page would be decoded at the zoomed size. The tag covers
/// the new page's first frame; `containerRemoved` clears the old page so
/// it does not come back zoomed.
struct PairedPageZoom {
    /// Page key while that page is zoomed past 1×.
    private(set) var zoomedPage: String?
    /// Page key and decode-box multiplier from its last settled zoom.
    private(set) var resolution: (page: String, factor: CGFloat)?

    func isZoomed(on page: String?) -> Bool {
        page != nil && zoomedPage == page
    }

    func resolutionScale(for page: String) -> CGFloat {
        resolution?.page == page ? resolution?.factor ?? 1 : 1
    }

    /// The container crossed 1× (zoom in) or came back to it.
    mutating func zoomChanged(_ zoomed: Bool, on page: String) {
        if zoomed {
            zoomedPage = page
        } else {
            // A late report from a page already replaced must not unzoom
            // the one on screen.
            if zoomedPage == page { zoomedPage = nil }
            if resolution?.page == page { resolution = nil }
        }
    }

    /// The page's zoom container left the screen (page turned, side
    /// swapped, phase changed). It comes back at 1×, so forget its zoom.
    mutating func containerRemoved(on page: String) {
        zoomChanged(false, on: page)
    }

    /// A pinch or zoom animation came to rest at `scale`.
    mutating func settled(at scale: CGFloat, on page: String) {
        let factor = DecodeMath.zoomResolutionFactor(forZoomScale: scale)
        resolution = factor > 1 ? (page, factor) : nil
    }
}
