import BookqCore
import SwiftUI
import UIKit

/// Watches whether anyone is still reading.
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
    /// The device's own switch for turning the screen off when nobody
    /// touches it.
    struct IdleTimer {
        var isDisabled: @MainActor () -> Bool
        var disable: @MainActor (Bool) -> Void

        @MainActor static let device = IdleTimer(
            isDisabled: { UIApplication.shared.isIdleTimerDisabled },
            disable: { UIApplication.shared.isIdleTimerDisabled = $0 })
    }

    static let shared = Vigil(prefs: .shared, darken: { darkness, seconds in
        for shade in ShadeWindow.all { shade.set(darkness, over: seconds) }
    })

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
    /// status bar; the shade answers for it (`statusBarHiddenUnderShade`).
    var hidesStatusBar = false

    @ObservationIgnored private let prefs: ReaderPreferences
    @ObservationIgnored private let patience: TimeInterval
    /// Must throw when its task is cancelled.
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private let idleTimer: IdleTimer
    @ObservationIgnored private let darken: (_ darkness: Double, _ seconds: TimeInterval) -> Void
    /// What `idleTimer` said before the reader opened; nil while none is.
    @ObservationIgnored private var idleTimerBefore: Bool?
    @ObservationIgnored private var waiting: Task<Void, Never>?

    init(prefs: ReaderPreferences, patience: TimeInterval = Vigil.defaultPatience,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0))
         },
         idleTimer: IdleTimer = .device,
         darken: @escaping (_ darkness: Double, _ seconds: TimeInterval) -> Void) {
        self.prefs = prefs
        self.patience = patience
        self.sleep = sleep
        self.idleTimer = idleTimer
        self.darken = darken
    }

    var darkness: Double { Shade.darkness(prefs.shade, isAsleep: isAsleep) }

    /// 「さらに暗く」 was moved.
    func shadeChanged() {
        darken(darkness, Self.adjusting)
    }

    // MARK: - Reading

    func begin(_ session: ReaderSession) {
        if idleTimerBefore == nil { idleTimerBefore = idleTimer.isDisabled() }
        reader = session
        touched()
    }

    /// A reader that closes after the next one opened ends nothing.
    func end(_ session: ReaderSession) {
        guard reader === session, let before = idleTimerBefore else { return }
        waiting?.cancel()
        reader = nil
        idleTimerBefore = nil
        idleTimer.disable(before)
        wake()
    }

    /// Somebody is there: a touch, a key or a page turn. The wait starts
    /// over. True when this only woke the screen.
    @discardableResult
    func touched() -> Bool {
        guard idleTimerBefore != nil else { return false }
        idleTimer.disable(true)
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
        case .active: touched()
        case .background: waiting?.cancel()
        default: break
        }
    }

    private func fallAsleep() {
        isAsleep = true
        darken(darkness, Self.fallingAsleep)
        idleTimer.disable(false)
    }

    @discardableResult
    private func wake() -> Bool {
        guard isAsleep else { return false }
        isAsleep = false
        darken(darkness, Self.waking)
        return true
    }
}
