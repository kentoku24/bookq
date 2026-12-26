import BookqCore
import SwiftUI
import UIKit

/// Watches whether anyone is still reading in its window. Every window has
/// one of its own (`WindowVigil`): two can show books side by side.
///
/// While pages turn, the screen stays on, however long a page takes. When
/// nothing has happened for `patience`, the reader has probably fallen
/// asleep: the app darkens and the device may switch its screen off. The
/// touch or the key that ends the dark does nothing else.
///
/// It also says how dark the app is otherwise (「さらに暗く」), so that one
/// place decides what the shade shows.
@MainActor
@Observable
final class Vigil {
    nonisolated static let fallingAsleep: TimeInterval = 4
    nonisolated static let waking: TimeInterval = 0.25
    /// Follows the slider without a visible step.
    nonisolated static let adjusting: TimeInterval = 0.1

    /// Seconds without a touch, a key or a page turn.
    static var defaultPatience: TimeInterval {
        #if DEBUG
        if let injected = injectedIdleSeconds() { return injected }
        #endif
        return 300
    }

    #if DEBUG
    /// `-idleSeconds <秒>` argv pair, or nil: a UI test cannot wait for
    /// five minutes.
    static func injectedIdleSeconds() -> TimeInterval? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-idleSeconds"), i + 1 < args.count,
              let seconds = TimeInterval(args[i + 1]), seconds > 0 else { return nil }
        return seconds
    }
    #endif

    /// The open reader. Nothing goes dark by itself without one.
    private(set) weak var reader: ReaderSession?
    private(set) var isAsleep = false
    /// What a full screen without a `ReaderSession` (a pair's) wants of the
    /// system's bars; the shade answers for it (`statusBarHiddenUnderShade`).
    var hidesStatusBar = false
    var hidesHomeIndicator = false

    @ObservationIgnored private let prefs: ReaderPreferences
    @ObservationIgnored private let patience: TimeInterval
    /// Must throw when its task is cancelled.
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private let idleTimer: IdleTimer
    /// Shows `darkness`; the window's shade sets it.
    @ObservationIgnored var darken: (_ darkness: Double, _ seconds: TimeInterval) -> Void
    @ObservationIgnored private var isReading = false
    /// The window is on the screen: nobody reads in one that is not.
    @ObservationIgnored private var isInFront = true
    @ObservationIgnored private var waiting: Task<Void, Never>?

    init(prefs: ReaderPreferences = .shared, patience: TimeInterval = Vigil.defaultPatience,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0))
         },
         idleTimer: IdleTimer = .device,
         darken: @escaping (_ darkness: Double, _ seconds: TimeInterval) -> Void = { _, _ in }) {
        self.prefs = prefs
        self.patience = patience
        self.sleep = sleep
        self.idleTimer = idleTimer
        self.darken = darken
    }

    var darkness: Double { Shade.darkness(prefs.shade, isAsleep: isAsleep) }

    /// 「さらに暗く」 was moved, in this window or in another.
    func shadeChanged() {
        darken(darkness, Self.adjusting)
    }

    // MARK: - Reading

    func begin(_ session: ReaderSession) {
        isReading = true
        reader = session
        touched()
    }

    /// A reader that closes after the next one opened ends nothing.
    func end(_ session: ReaderSession) {
        guard isReading, reader === session else { return }
        waiting?.cancel()
        reader = nil
        isReading = false
        idleTimer.forget(self)
        wake()
    }

    /// Somebody is there: a touch, a key or a page turn. The wait starts
    /// over. True when this only woke the screen.
    @discardableResult
    func touched() -> Bool {
        guard isReading, isInFront else { return false }
        idleTimer.watch(self, isAwake: true)
        waiting?.cancel()
        waiting = Task { [weak self, patience, sleep] in
            try? await sleep(patience)
            guard !Task.isCancelled else { return }
            self?.fallAsleep()
        }
        return wake()
    }

    /// Time spent away is not time spent looking at a page: the wait stops
    /// in the background and starts over in front.
    func sceneChanged(to phase: ScenePhase) {
        switch phase {
        case .active:
            isInFront = true
            touched()
        case .background:
            isInFront = false
            waiting?.cancel()
            idleTimer.forget(self)
        default: break
        }
    }

    private func fallAsleep() {
        isAsleep = true
        darken(darkness, Self.fallingAsleep)
        idleTimer.watch(self, isAwake: false)
    }

    @discardableResult
    private func wake() -> Bool {
        guard isAsleep else { return false }
        isAsleep = false
        darken(darkness, Self.waking)
        return true
    }
}
