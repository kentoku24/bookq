import BookqCore
import SwiftUI

/// Paired-reader surface — the dual-reader equivalent of ReaderView.
/// Each device renders ONLY its own side of the committed spread
/// (pairedView.apply): page turns are wire intents, not local moves.
struct PairedReaderView: View {
    @EnvironmentObject private var pair: PairStore
    @EnvironmentObject private var model: AppModel
    /// Observed: the judgment of the shared work changes with them.
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var online: OnlineStatusStore
    @Environment(\.dismiss) private var dismiss

    @State private var showChrome = true
    /// Zoom of the page on screen, tagged with that page so a new page
    /// never inherits it.
    @State private var zoom = PairedPageZoom()

    var body: some View {
        let screen = model.pairScreen
        Group {
            if screen.content == .nothing {
                PairBlackout()
            } else {
                GeometryReader { geo in
                    ZStack {
                        Color.black
                        content(of: screen, in: geo.size)
                        if let note = screen.note { noteOverlay(note) }
                    }
                }
                .onAppear { model.pairedReaderCameUp() }
            }
        }
        // One for all of them: of two, the one that goes would speak last.
        .statusBarHiddenUnderShade(screen.content == .nothing || (isPage(screen) && !showChrome),
                                   homeIndicatorToo: screen.content == .nothing)
        // Full-screen geometry (ReaderView parity): pages use every point
        // of the display.
        .ignoresSafeArea()
        // Outside of it: inside, the buttons lay under the status bar, where
        // no tap reaches them.
        .overlay(alignment: .top) {
            if isPage(screen), showChrome { chrome(screen.controls) }
        }
    }

    private func isPage(_ screen: PairScreen) -> Bool {
        if case .page = screen.content { return true }
        return false
    }

    @ViewBuilder
    private func content(of screen: PairScreen, in size: CGSize) -> some View {
        switch screen.content {
        case .nothing:
            EmptyView()
        case .page(let p):
            page(p, in: size)
        case .selecting:
            messageOverlay(screen) {
                Image(systemName: "books.vertical")
                    .font(.largeTitle).foregroundStyle(.white.opacity(0.7))
            }
        case .message(let isBusy):
            messageOverlay(screen) {
                if isBusy { ProgressView().tint(.white) }
            }
        }
    }

    // MARK: - Page

    /// One side of the committed spread. `ref == nil` renders the blank
    /// partner side — web shows an empty half, never back-fills.
    private func page(_ p: PairProjection, in size: CGSize) -> some View {
        let key = p.ref?.key
        return ZStack {
            if let ref = p.ref, let key {
                let url = model.api?.pageURL(folder: ref.folder, name: ref.name,
                                             original: model.config.originalImages)
                ZoomableScrollView(
                    onZoomChange: { z in zoom.zoomChanged(z, on: key) },
                    onZoomSettled: { scale in zoom.settled(at: scale, on: key) }) {
                    RemoteImageView(url: url, contentMode: .fit, retryable: true,
                                    asksAnew: true,
                                    resolutionScale: zoom.resolutionScale(for: key),
                                    onLoadFailed: { model.pairPageFailed(ref, $0) })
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
        }
        .overlay {
            // Where the pair is, for VoiceOver and the UI tests — also while
            // the chrome with the page count is hidden.
            Color.clear
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityLabel("ページ")
                .accessibilityValue(count(p))
                .accessibilityIdentifier("pairPage")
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

    private func count(_ p: PairProjection) -> String {
        "\(p.spreadIndex + 1) / \(p.spreadTotal)"
    }

    private func turn(_ delta: Int, cross: Bool = true) {
        pair.turn(delta: delta, crossChapter: cross,
                  fromChapter: pair.projection?.chapterFolder)
    }

    // MARK: - Overlays

    private func noteOverlay(_ note: String) -> some View {
        VStack {
            Spacer()
            Text(note)
                .font(.subheadline)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 80)
        }
        .allowsHitTesting(false)
    }

    /// No page: a sentence and the way out.
    private func messageOverlay(_ screen: PairScreen,
                                @ViewBuilder symbol: () -> some View) -> some View {
        VStack(spacing: 14) {
            symbol()
            if let message = screen.message {
                Text(message).foregroundStyle(.white).font(.subheadline)
            }
            if screen.controls.contains(.close) {
                Button("閉じる") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("pairClose")
            }
        }
        .padding()
    }

    // MARK: - Chrome

    private func chrome(_ controls: [PairScreen.Control]) -> some View {
        VStack {
            HStack {
                if controls.contains(.close) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .padding(10)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    .accessibilityLabel("閉じる")
                    .accessibilityIdentifier("pairClose")
                }
                Spacer()
                if let p = pair.projection {
                    VStack(spacing: 2) {
                        Text(count(p))
                            .font(.subheadline).monospacedDigit()
                        Text(pair.role == .leader ? "開始者" : "参加者")
                            .font(.caption2).foregroundStyle(.white.opacity(0.8))
                    }
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(.black.opacity(0.5), in: Capsule())
                }
                Spacer()
                modeButtons(controls)
            }
            .padding(10)
            Spacer()
            if controls.contains(.scrubber), let m = pair.manifest, let p = pair.projection {
                sliderRow(m, p)
            }
        }
        .transition(.opacity)
    }

    private func modeButtons(_ controls: [PairScreen.Control]) -> some View {
        HStack(spacing: 8) {
            if controls.contains(.swapSides) {
                Button { pair.swapSides() } label: {
                    Image(systemName: "arrow.left.arrow.right")
                        .padding(10)
                        .background(.black.opacity(0.5), in: Circle())
                }
                .accessibilityLabel("左右入れ替え")
            }
            if controls.contains(.offset) {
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
        }
        .foregroundStyle(.white)
        .disabled(!pair.canMove)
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
        .disabled(span <= 0 || !pair.canMove)
        .environment(\.layoutDirection, .rightToLeft)
        .padding(.horizontal, 20)
        .padding(.bottom, 30)
        .tint(.white)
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
