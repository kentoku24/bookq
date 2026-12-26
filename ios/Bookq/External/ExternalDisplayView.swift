import BookqCore
import SwiftUI
import UIKit

/// iOS 27+ external-display plumbing. Applied to ReaderScreen: declares an
/// `ExternalNonInteractiveAccessory` the system presents on an attached
/// display (kicking out of mirroring); `isEnabled` mirrors `userEnabled`,
/// so toggling it returns the display to mirroring. `onAvailabilityChange`
/// reports a display attach — the only reliable attach signal (UIScreen
/// notifications are deprecated and only cover scene-backed screens).
struct ExternalAccessoryModifier: ViewModifier {
    @ObservedObject var ext: ExternalDisplayStore

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 27.0, *) {
            content.sceneAccessory {
                ExternalNonInteractiveAccessory(
                    isEnabled: Binding(
                        get: { ext.userEnabled },
                        set: { ext.userEnabled = $0 })
                ) {
                    ExternalDisplayRootView()
                }
                .onAvailabilityChange { available in
                    Task { @MainActor in ext.accessoryAvailabilityChanged(available) }
                }
            }
        } else {
            content
        }
    }
}

/// Root view of the accessory content on the external screen. Renders the
/// published reader snapshot fullscreen; black standby while nothing is
/// presented (transient — the system mirrors when disabled/detached).
struct ExternalDisplayRootView: View {
    @ObservedObject private var store = ExternalDisplayStore.shared

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let p = store.presentation {
                    ExternalReaderView(p: p)
                }
                // Zero-size probe: the accessory scene has no delegate, so the
                // screen object is obtained through the view hierarchy itself —
                // it is also what lets us force the native-4K mode.
                ScreenProbe(store: store).frame(width: 0, height: 0)
            }
            .onAppear { store.viewportChanged(geo.size) }
            .onChange(of: geo.size) { _, size in store.viewportChanged(size) }
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onDisappear { store.screenLost() }
    }
}

/// Grabs the accessory scene's UIScreen from the window hierarchy and hands
/// it to the store (mode + overscan are applied there). Zero-size, invisible.
private struct ScreenProbe: UIViewRepresentable {
    let store: ExternalDisplayStore

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.onScreen = { [store] screen in store.screenFound(screen) }
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        var onScreen: ((UIScreen) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let screen = window?.windowScene?.screen else { return }
            onScreen?(screen)
        }
    }
}

/// Fullscreen mirror of the current reader page/spread on the external
/// screen. Same layout math as the device reader's spreadCell: pages share
/// one height, width = ar*h, fit into the viewport, RTL order. Landscape
/// single-page mode also mirrors the device's side previews (#496) —
/// settled neighbours only, since the projection has no pager position.
struct ExternalReaderView: View {
    let p: ExternalDisplayStore.Presentation
    /// The external screen's own scale (the projection window lives on it).
    @Environment(\.displayScale) private var displayScale

    /// One device pixel of the external screen: the seam between the two
    /// pages of a spread and around the side previews — the same hairline
    /// as the device reader (`ReaderSession.pageGap(scale:)`).
    static func gap(scale: CGFloat) -> CGFloat { ReaderSession.pageGap(scale: scale) }

    /// The previous and next pages beside a single landscape page — only
    /// while the reader's neighbour setting is on (it was drawn regardless,
    /// so turning it off on the device left it on the screen).
    static func showsNeighbors(pageMode: ReaderPageMode, landscapePeek: Bool, in size: CGSize) -> Bool {
        landscapePeek && pageMode == .single && size.width >= size.height
    }

    /// A long strip on the external screen: displayed width from `LongStrip`
    /// (C2), the same depth as the device, clamped to the screen (C16).
    static func stripLayout(aspect: CGFloat, depth: Double,
                            in size: CGSize) -> (width: CGFloat, height: CGFloat, offset: CGFloat) {
        let width = LongStrip.displayWidth(in: size)
        let height = aspect > 0 ? width / aspect : 0
        let offset = LongStrip.position(depth: depth, fullHeight: height, window: size.height)
        return (width, height, offset)
    }

    var body: some View {
        GeometryReader { geo in
            if let depth = p.stripDepth, p.work.images.indices.contains(p.currentIdx) {
                longStripCell(depth: depth, in: geo.size)
            } else {
                let ext = externalWork(in: geo.size)
                let s = ext.spreadOf(p.currentIdx)
                ZStack {
                    if Self.showsNeighbors(pageMode: ext.pageMode,
                                           landscapePeek: p.landscapePeek, in: geo.size) {
                        neighborCells(ext: ext, around: s, in: geo.size)
                    }
                    spreadCell(ext: ext, pages: ext.spreads[safe: s] ?? [],
                               in: geo.size)
                }
            }
        }
        .ignoresSafeArea()
    }

    private func longStripCell(depth: Double, in size: CGSize) -> some View {
        let ar = p.pageAR[p.currentIdx] ?? p.lastAR
        let layout = Self.stripLayout(aspect: ar, depth: depth, in: size)
        let url = p.urlFor(p.work.images[p.currentIdx])
        return ZStack(alignment: .topLeading) {
            Color.black
            RemoteImageView(url: url, contentMode: .fit)
                .frame(width: layout.width, height: layout.height)
                .background(Color.black)
                .position(x: size.width / 2, y: layout.height / 2 - layout.offset)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    /// Prev/next page previews in the side margins — same
    /// `ReaderWork.neighborFrames` math as the device reader, at the
    /// settled spread's immediate neighbours (no mid-turn states on a
    /// non-interactive display).
    private func neighborCells(ext: ReaderWork, around s: Int,
                               in size: CGSize) -> some View {
        let n = ext.spreads.count
        guard n > 0 else { return AnyView(EmptyView()) }
        let curAR = ext.spreads[safe: s]?.first
            .map { p.pageAR[$0] ?? p.lastAR } ?? p.lastAR
        if LongStrip.isLong(width: curAR, height: 1) { return AnyView(EmptyView()) }
        func ar(_ spread: Int?) -> CGFloat? {
            guard let spread, let g = ext.spreads[safe: spread]?.first
            else { return nil }
            let ratio = p.pageAR[g] ?? p.lastAR
            // A long strip is never shown as a preview beside a page (C15).
            if LongStrip.isLong(width: ratio, height: 1) { return nil }
            return ratio
        }
        let prevAR = s > 0 ? ar(s - 1) : nil
        let nextAR = s + 1 < n ? ar(s + 1) : nil
        // `neighborFrames` lays out manga order (previous on the right).
        // Left-to-right books mirror it: feed the sides swapped and swap
        // the answer back so `prev`/`next` keep their meaning.
        let gap = Self.gap(scale: displayScale)
        let frames: (prev: CGRect?, next: CGRect?)
        if p.direction == .rightToLeft {
            frames = ReaderWork.neighborFrames(
                curAR: curAR, prevAR: prevAR, nextAR: nextAR, in: size, gap: gap)
        } else {
            let mirrored = ReaderWork.neighborFrames(
                curAR: curAR, prevAR: nextAR, nextAR: prevAR, in: size, gap: gap)
            frames = (mirrored.next, mirrored.prev)
        }
        @ViewBuilder
        func cell(_ spread: Int, _ frame: CGRect?) -> some View {
            if spread >= 0 && spread < n, let frame,
               let g = ext.spreads[safe: spread]?.first {
                RemoteImageView(url: p.urlFor(ext.images[g]),
                                contentMode: .fit)
                    .frame(width: frame.width, height: frame.height)
                    // Before .position — after it the background would
                    // fill the whole proposed (viewport-sized) area.
                    .background(Color.black)
                    .position(x: frame.midX, y: frame.midY)
            }
        }
        return AnyView(ZStack {
            cell(s - 1, frames.prev)
            cell(s + 1, frames.next)
        }
        // Fill the viewport so `.position` coordinates (viewport space)
        // line up — same fix as the device reader's neighborLayer.
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false))
    }

    /// Spreads re-grouped under the external viewport's orientation with the
    /// device reader's rule (landscape && landscapeSpread → spread).
    private func externalWork(in size: CGSize) -> ReaderWork {
        p.work.withMode(ReaderWork.pageMode(for: size, landscapeSpread: p.landscapeSpread),
                        offset: p.spreadOffset)
    }

    private func spreadCell(ext: ReaderWork, pages: [Int], in size: CGSize) -> some View {
        let gap = Self.gap(scale: displayScale)
        let ars = pages.map { p.pageAR[$0] ?? p.lastAR }
        let fit = ReaderWork.spreadFit(ars: ars, gap: gap, in: size)
        return HStack(spacing: gap) {
            ForEach(Array(pages.enumerated()), id: \.offset) { pos, idx in
                RemoteImageView(url: p.urlFor(ext.images[idx]), contentMode: .fit)
                    .frame(width: ars[pos] * fit.height, height: fit.height)
                    .background(Color.black)
            }
        }
        .frame(width: fit.width, height: fit.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The spread's first page sits on the reading side: right for
        // manga, left for left-to-right books (device SpreadView parity).
        .environment(\.layoutDirection,
                     p.direction == .rightToLeft ? .rightToLeft : .leftToRight)
    }
}
