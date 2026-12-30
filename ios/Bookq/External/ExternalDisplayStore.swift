import BookqCore
import SwiftUI
import UIKit

/// External-display projection (iOS 26+ `ExternalNonInteractiveAccessory`):
/// the system presents a scene accessory on an attached display — no manual
/// session management. This store carries the reader snapshot the accessory
/// content renders, plus availability reported by `onAvailabilityChange`.
/// Singleton — the accessory scene cannot receive environment objects, so
/// it reaches the same store via `.shared`.
@MainActor
final class ExternalDisplayStore: ObservableObject {
    static let shared = ExternalDisplayStore()

    /// Snapshot published by the device reader — what the external screen
    /// renders. pageMode is NOT stored: it is derived from the external
    /// viewport with the same rule the device uses.
    struct Presentation {
        var work: ReaderWork
        var currentIdx: Int
        var pageAR: [Int: CGFloat]
        /// Web `lastAR` parity — fallback AR for pages not yet measured.
        var lastAR: CGFloat = 0.7
        var landscapeSpread: Bool
        var urlFor: (PageRef) -> URL?
        /// Page order inside a spread and which margin holds the previous
        /// page — follows the reader's direction setting so the projection
        /// never shows a left-to-right book in manga order.
        var direction: ReadingDirection = .rightToLeft
        /// The reader's 「単ページで前後のページを見せる」: a single-page
        /// landscape projection shows its neighbours only while it is on,
        /// like the device.
        var landscapePeek: Bool = true
        /// How deep the reader is in the page being read when it is a long
        /// strip (`LongStrip.depth`).
        var stripDepth: Double = 0
        /// The depth was reached by a step: slide there. A finger's movement
        /// is followed as it comes.
        var slidesToDepth = false

        /// `work` with its spreads grouped for a display of this size, by the
        /// device reader's rule (landscape && landscapeSpread → spread).
        func work(in size: CGSize) -> ReaderWork {
            work.withMode(ReaderWork.pageMode(for: size, landscapeSpread: landscapeSpread))
        }
    }

    /// A display is attached and the accessory can present — drives
    /// tv-button visibility in the reader chrome.
    @Published private(set) var accessoryAvailable = false
    /// The accessory content is actually on screen.
    @Published private(set) var connected = false
    /// Projection on/off — bound straight into `isEnabled` of the
    /// ExternalNonInteractiveAccessory, so the system mirrors when false.
    @Published var userEnabled = true
    @Published private(set) var presentation: Presentation?

    /// The external UIScreen, captured by the probe inside the accessory
    /// scene — drives the diagnostics readout. Private(set): assigned via
    /// `screenFound` (which also applies the mode).
    private(set) var externalScreen: UIScreen?

    /// How large the reader is drawn there; nil while it is not.
    @Published private(set) var contentSize: CGSize?
    /// Pixels to a point there.
    private(set) var contentScale: CGFloat = 1

    // MARK: - Presentation (ReaderSession)

    /// Publish/replace the rendered snapshot. Called on load, every turn,
    /// and when layout inputs change.
    func updatePresentation(_ p: Presentation) {
        presentation = p
    }

    /// Reader dismissed — the accessory declares on that view unregisters
    /// and the display falls back to mirroring.
    func endPresentation() {
        presentation = nil
    }

    /// A long strip was moved by hand.
    func follow(stripDepth: Double) {
        guard var moved = presentation else { return }
        moved.stripDepth = stripDepth
        moved.slidesToDepth = false
        presentation = moved
    }

    // MARK: - Accessory lifecycle

    /// `onAvailabilityChange` from the scene accessory.
    func accessoryAvailabilityChanged(_ available: Bool) {
        accessoryAvailable = available
    }

    /// The probe inside the accessory scene found its UIScreen — apply the
    /// highest-pixel mode and full-panel rendering here (no scene delegate
    /// exists on an accessory scene).
    func screenFound(_ screen: UIScreen) {
        externalScreen = screen
        markAccessoryPresented()
        if let best = Self.bestMode(for: screen) {
            screen.currentMode = best
        }
        screen.overscanCompensation = .none
    }

    /// State half of `screenFound` — separate so tests can drive it
    /// (UIScreen cannot be constructed).
    func markAccessoryPresented() {
        connected = true
    }

    func contentResized(to size: CGSize, scale: CGFloat) {
        guard size.width > 0, size.height > 0 else { return }
        // First: whoever hears of the size reads it.
        contentScale = scale
        if contentSize != size { contentSize = size }
    }

    /// Accessory content torn down (display detached, disabled, or the
    /// declaring reader view removed) → back to mirroring.
    func screenLost() {
        externalScreen = nil
        contentSize = nil
        connected = false
    }

    // MARK: - Resolution

    /// Testable mirror of UIScreenMode (which cannot be constructed):
    /// size in points × pixelAspectRatio → native pixels.
    struct ModeRef: Equatable {
        var size: CGSize
        var pixelAspectRatio: CGFloat
        var pixelCount: CGFloat {
            size.width * size.height * pixelAspectRatio * pixelAspectRatio
        }
    }

    /// Index of the mode with the most native pixels (max-by: last wins
    /// ties, deterministic).
    nonisolated static func bestModeIndex(_ modes: [ModeRef]) -> Int? {
        modes.indices.max(by: { modes[$0].pixelCount < modes[$1].pixelCount })
    }

    /// Highest-resolution mode the external screen offers — assigned to
    /// `screen.currentMode` so the panel runs at native 4K (3840×2160)
    /// rather than whatever mode the system happened to pick.
    /// @MainActor because `availableModes` is main-isolated.
    static func bestMode(for screen: UIScreen) -> UIScreenMode? {
        let modes = screen.availableModes
        guard let i = bestModeIndex(modes.map {
            ModeRef(size: $0.size, pixelAspectRatio: $0.pixelAspectRatio)
        }) else { return nil }
        return modes[i]
    }

    /// "3840×2160@1.0  bounds 3840×2160  insets 0,0,0,0" — one glance tells
    /// whether the panel got native 4K or fell back to a scaled mode.
    static func describe(_ screen: UIScreen) -> String {
        let m = screen.currentMode
        let mode = m.map { "\(Int($0.size.width))×\(Int($0.size.height))@\($0.pixelAspectRatio)" } ?? "?"
        let b = screen.bounds
        let i = screen.overscanCompensationInsets
        let fmt = { (v: CGFloat) in String(format: "%.0f", v) }
        return "\(mode)  bounds \(fmt(b.width))×\(fmt(b.height))  " +
               "insets \(fmt(i.top)),\(fmt(i.left)),\(fmt(i.bottom)),\(fmt(i.right))"
    }
}
