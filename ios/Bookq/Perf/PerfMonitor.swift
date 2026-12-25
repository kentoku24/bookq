import BookqCore
import OSLog
import QuartzCore
import UIKit

/// The opt-in switch: launch with `-perfMonitor` (or set
/// `BOOKQ_PERF_MONITOR=1`). Read once per process.
///
/// It turns on measurement and nothing else. No credential injection,
/// test reset or server override reads it — those stay `#if DEBUG` in
/// `AppModel` — so a Release build launched with it measures exactly the
/// app users run, and never accepts a token it would otherwise refuse.
enum PerfSwitch {
    static let argument = "-perfMonitor"
    static let environmentKey = "BOOKQ_PERF_MONITOR"

    /// `-perfMonitor` turns it on, unless the next argument is an "off"
    /// value (`-perfMonitor NO`, NSArgumentDomain style). The environment
    /// variable needs an explicit "on" value.
    static func isEnabled(arguments: [String], environment: [String: String]) -> Bool {
        if let i = arguments.firstIndex(of: argument) {
            guard arguments.indices.contains(i + 1) else { return true }
            return !isOff(arguments[i + 1])
        }
        guard let value = environment[environmentKey] else { return false }
        return ["1", "yes", "true", "on"].contains(normalized(value))
    }

    static let isEnabled = isEnabled(arguments: ProcessInfo.processInfo.arguments,
                                     environment: ProcessInfo.processInfo.environment)

    private static func isOff(_ value: String) -> Bool {
        ["0", "no", "false", "off"].contains(normalized(value))
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// What the monitor asks the reader engine about a spread
/// (`ReaderPagerController`).
@MainActor
protocol PerfReaderProbe: AnyObject {
    /// The spread the reader is on or heading to.
    var perfCurrentSpread: Int { get }
    /// Every page of spread `s` has its bitmap in its view.
    func perfSpreadLoaded(_ s: Int) -> Bool
    /// …and at least one of those pages is inside the viewport.
    func perfSpreadOnScreen(_ s: Int) -> Bool
}

/// Opt-in measurement of the reading experience (`PerfSwitch`):
///
/// - page turn: the input (tap, key, VoiceOver, swipe release) → the first
///   frame that shows the destination spread's page images on screen;
/// - reader open: the tap that opens a work → the first frame that shows
///   the opening spread's page images;
/// - cover: a browse cell appearing → the first frame that shows its cover;
/// - hitch: a main-thread frame at least 1.5 × the display's frame length.
///
/// Spans go to Instruments as `os_signpost` intervals (subsystem
/// `dev.bookq.reader`, category `perf`) and are summarised in the app —
/// p50 / p95 / count, split warm (image already at hand) / cold, plus the
/// spans dropped (superseded, scrolled away, closed, timed out) — on a
/// small HUD and in the log. Pairing, dropping and percentiles are
/// `BookqCore.PerfRecorder`; this class supplies clocks and hooks.
///
/// Off (the normal launch) `shared` is nil: every hook is
/// `PerfMonitor.shared?.…`, one load and a nil check, and nothing runs —
/// no display link, no HUD, no signposts.
@MainActor
final class PerfMonitor {
    /// The process's monitor; nil unless `PerfSwitch` is on. Settable so
    /// unit tests can install a monitor and remove it again.
    static var shared: PerfMonitor? = PerfSwitch.isEnabled ? PerfMonitor() : nil

    enum TurnInput: String {
        /// Tap, key or VoiceOver (`ReaderSession.turn`).
        case command
        /// A released swipe that lands on another spread.
        case swipe
    }

    private enum Key {
        static let turn = "turn"
        static let open = "open"
    }

    nonisolated static let subsystem = "dev.bookq.reader"
    /// Seconds between HUD refreshes and between log lines (when changed).
    static let hudInterval: CFTimeInterval = 0.5
    static let logInterval: CFTimeInterval = 5

    private let signposter = OSSignposter(subsystem: PerfMonitor.subsystem, category: "perf")
    private let logger = Logger(subsystem: PerfMonitor.subsystem, category: "perf")

    private(set) var recorder: PerfRecorder
    private var detector = FrameHitchDetector()
    private var intervals: [String: OSSignpostIntervalState] = [:]
    /// Destination spread of the open page-turn span.
    private var turnTarget: Int?
    /// A turn (input or drag) is in flight: frames judged until it lands
    /// belong to the turning interval (`turning` / `turnFrames`).
    private var isTurning = false
    weak var readerProbe: (any PerfReaderProbe)?

    private var displayLink: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private var hud: PerfHUD?
    private var lastHUD: CFTimeInterval = 0
    private var lastLog: CFTimeInterval = 0
    private var hudRevision = -1
    private var logRevision = -1
    /// Frame length the display last gave (seconds) — its refresh rate.
    private(set) var frameInterval: Double?

    init(limits: PerfRecorder.Limits = .init()) {
        recorder = PerfRecorder(limits: limits)
    }

    /// Starts the display link (frame judging, span closing), the HUD and
    /// the foreground observers. Idempotent. Unit tests never call it and
    /// drive `tick` by hand.
    func start() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: PerfDisplayLinkProxy(owner: self),
                                 selector: #selector(PerfDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
        hud = PerfHUD()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { PerfMonitor.shared?.interrupted() }
            })
        logger.notice("perf monitor on")
    }

    // MARK: - Reader

    /// The tap that opens a work (`AppModel.openWork`), timed before the
    /// open gates ran.
    func readerOpenBegan(at time: CFTimeInterval) {
        begin(.readerOpen, key: Key.open, at: time, variant: nil, message: "open")
    }

    /// A page-turn input whose destination is spread `s`, timed at the
    /// input. Warm when the destination's bitmaps are already in its views.
    func turnBegan(toSpread s: Int, at time: CFTimeInterval, input: TurnInput) {
        let warm = readerProbe?.perfSpreadLoaded(s) ?? false
        begin(.pageTurn, key: Key.turn, at: time, variant: warm ? .warm : .cold,
              message: input.rawValue)
        turnTarget = s
        checkReader()
    }

    /// A finger took hold of the strip (a swipe that may or may not turn)
    /// or an input started a turn: frames count as turning until
    /// `turningEnded`.
    func turningBegan() {
        isTurning = true
    }

    /// The strip landed (or there is nothing left moving): stop counting
    /// frames as turning.
    func turningEnded() {
        isTurning = false
    }

    /// The engine was sent to spread `s` (a jump, or the next turn): a turn
    /// still waiting for another spread will never show and is superseded.
    func readerMoved(to s: Int) {
        guard recorder.isAwaiting(.pageTurn, key: Key.turn), turnTarget != s else { return }
        finish(recorder.abandon(.pageTurn, key: Key.turn, reason: .superseded))
        turnTarget = nil
    }

    /// The reader's pages or position changed (a bitmap landed, the strip
    /// moved): a waiting turn or open whose spread is now on screen is
    /// ready. Inside a display-link callback pass that frame's
    /// `targetTimestamp` so the span closes at the frame that shows it.
    func checkReader(presentedAt: CFTimeInterval? = nil) {
        guard let probe = readerProbe else { return }
        if recorder.isAwaiting(.pageTurn, key: Key.turn), let s = turnTarget,
           probe.perfSpreadOnScreen(s) {
            finish(recorder.markReady(.pageTurn, key: Key.turn, presentedAt: presentedAt))
        }
        if recorder.isAwaiting(.readerOpen, key: Key.open),
           probe.perfSpreadOnScreen(probe.perfCurrentSpread) {
            finish(recorder.markReady(.readerOpen, key: Key.open, presentedAt: presentedAt))
        }
    }

    /// `checkReader` from inside a display-link callback (the page-turn
    /// spring): a span now on screen closes at the frame this callback
    /// prepares.
    func checkReader(during link: CADisplayLink) {
        checkReader(presentedAt: Self.presentation(timestamp: link.timestamp,
                                                   targetTimestamp: link.targetTimestamp))
    }

    /// When the frame a callback prepares is shown: its target time, or the
    /// next refresh after now when the callback runs late.
    static func presentation(timestamp: CFTimeInterval,
                             targetTimestamp: CFTimeInterval) -> CFTimeInterval {
        FramePresentation.time(timestamp: timestamp, targetTimestamp: targetTimestamp,
                               now: CACurrentMediaTime())
    }

    /// The reader closed: what it was waiting for will never show.
    func readerClosed() {
        finish(recorder.abandonAll(.pageTurn, reason: .closed))
        finish(recorder.abandonAll(.readerOpen, reason: .closed))
        turnTarget = nil
        isTurning = false
    }

    // MARK: - Browse covers

    /// A grid cell with cover `url` is about to appear. A cover already in
    /// the memory cache is drawn by the cell's first render (warm).
    func coverAppeared(_ url: URL, warm: Bool, at time: CFTimeInterval) {
        let key = url.absoluteString
        begin(.coverShown, key: key, at: time, variant: warm ? .warm : .cold,
              message: warm ? "warm" : "cold")
        if warm { finish(recorder.markReady(.coverShown, key: key)) }
    }

    /// A cover image was put on screen (`RemoteImageView`). Covers no grid
    /// cell is waiting for (shelf, overview, scrubber) are ignored.
    func coverShown(_ url: URL) {
        finish(recorder.markReady(.coverShown, key: url.absoluteString))
    }

    /// The cell left the screen before its cover showed.
    func coverHidden(_ url: URL) {
        finish(recorder.abandon(.coverShown, key: url.absoluteString, reason: .hidden))
    }

    // MARK: - Frames

    /// One display-link callback: judge the frame, close the spans that
    /// became ready before it (they are shown with this frame — at
    /// `targetTimestamp`, or the next refresh after now when the callback
    /// is late), and refresh the HUD and the log now and then.
    func tick(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
        let presentedAt = Self.presentation(timestamp: timestamp,
                                            targetTimestamp: targetTimestamp)
        // Turns slide in the render server; this link is the only per-frame
        // callback that can notice the destination's pages arriving.
        checkReader(presentedAt: presentedAt)
        if let frame = detector.observe(timestamp: timestamp, targetTimestamp: targetTimestamp) {
            frameInterval = frame.expected
            recorder.record(frame, turning: isTurning)
            if frame.isHitch {
                signposter.emitEvent("Hitch", "\(frame.duration * 1000, format: .fixed(precision: 1)) ms")
            }
        }
        finish(recorder.frame(start: timestamp, presentedAt: presentedAt))
        // The HUD is a UIKit label with an accessibility value: refreshing
        // it updates the accessibility tree. Keep those updates out of a
        // page-turn interval so the instrument itself cannot cause a hitch
        // in the frames it is judging (catch up right after the landing).
        guard !isTurning else { return }
        if let hud, timestamp - lastHUD >= Self.hudInterval {
            lastHUD = timestamp
            if recorder.revision != hudRevision || !hud.isShowing {
                hudRevision = recorder.revision
                hud.show(lines: hudLines, summary: summary)
            }
        }
        if displayLink != nil, timestamp - lastLog >= Self.logInterval,
           recorder.revision != logRevision {
            lastLog = timestamp
            logRevision = recorder.revision
            log()
        }
    }

    // MARK: - Output

    /// Machine-readable summary (`PerfReport.compact` plus the conditions
    /// it was measured under). The HUD's accessibility value, for UI tests.
    var summary: String {
        PerfReport.compact(recorder) + ";" + environment
    }

    var hudLines: [String] {
        [.pageTurn, .readerOpen, .coverShown, .hitch].map { PerfReport.line($0, in: recorder) }
            + [environment]
    }

    /// Refresh rate, thermal state and Low Power Mode: a number taken hot
    /// or at 60 Hz is not comparable with one taken cool at 120 Hz.
    private var environment: String {
        let hz = frameInterval.map { String(format: "%.0f", 1 / $0) } ?? "-"
        let info = ProcessInfo.processInfo
        let thermal: String
        switch info.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        return "env:hz=\(hz),thermal=\(thermal),lowPower=\(info.isLowPowerModeEnabled ? 1 : 0)"
    }

    private func log() {
        logger.notice("perf \(self.summary, privacy: .public)")
    }

    // MARK: - Internals

    /// The app left the foreground: spans in flight measured the pause,
    /// not the app, and the next frame must not be judged against the last.
    private func interrupted() {
        detector.reset()
        for metric in PerfMetric.allCases {
            finish(recorder.abandonAll(metric, reason: .interrupted))
        }
        turnTarget = nil
        isTurning = false
        if displayLink != nil { log() }
    }

    private func begin(_ metric: PerfMetric, key: String, at time: CFTimeInterval,
                       variant: PerfVariant?, message: String) {
        finish(recorder.begin(metric, key: key, at: time, variant: variant))
        guard recorder.isAwaiting(metric, key: key), signposter.isEnabled,
              intervals[intervalKey(metric, key)] == nil else { return }
        let id = signposter.makeSignpostID()
        let state: OSSignpostIntervalState
        switch metric {
        case .pageTurn:
            state = signposter.beginInterval("PageTurn", id: id, "\(message, privacy: .public)")
        case .readerOpen:
            state = signposter.beginInterval("ReaderOpen", id: id, "\(message, privacy: .public)")
        case .coverShown:
            state = signposter.beginInterval("CoverShown", id: id, "\(message, privacy: .public)")
        case .hitch:
            return
        }
        intervals[intervalKey(metric, key)] = state
    }

    private func finish(_ end: PerfSpanEnd?) {
        guard let end else { return }
        finish([end])
    }

    /// Ends the signpost interval of every span the recorder ended.
    private func finish(_ ends: [PerfSpanEnd]) {
        for end in ends {
            if end.metric == .pageTurn { turnTarget = nil }
            guard let state = intervals.removeValue(forKey: intervalKey(end.metric, end.key))
            else { continue }
            let outcome: String
            switch end.outcome {
            case .completed(let ms):
                outcome = "\(end.variant?.rawValue ?? "-") \(String(format: "%.1f", ms)) ms"
            case .dropped(let reason):
                outcome = "dropped \(reason.rawValue)"
            }
            switch end.metric {
            case .pageTurn: signposter.endInterval("PageTurn", state, "\(outcome, privacy: .public)")
            case .readerOpen: signposter.endInterval("ReaderOpen", state, "\(outcome, privacy: .public)")
            case .coverShown: signposter.endInterval("CoverShown", state, "\(outcome, privacy: .public)")
            case .hitch: break
            }
        }
    }

    private func intervalKey(_ metric: PerfMetric, _ key: String) -> String {
        metric.rawValue + "|" + key
    }
}

/// Breaks the CADisplayLink → target retain cycle.
@MainActor
private final class PerfDisplayLinkProxy: NSObject {
    weak var owner: PerfMonitor?

    init(owner: PerfMonitor) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.tick(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp)
    }
}
