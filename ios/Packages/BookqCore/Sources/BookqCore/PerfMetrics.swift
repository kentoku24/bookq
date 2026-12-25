import Foundation

// Rules of the opt-in performance monitor (`PerfMonitor`, app target): how
// a measured span opens, becomes ready and closes, which spans are thrown
// away instead of counted, when a display frame is a hitch, and how the
// samples are summarised. Nothing here reads a clock — the app passes
// seconds on one monotonic clock (`CACurrentMediaTime` and the display
// link's timestamps share it), so the tests drive time by hand.
//
// A span that never reaches the screen is not silently left out: it is
// dropped with a reason and the drops are counted next to the samples, so
// a slow path cannot look fast because its slowest inputs vanished.

/// What a span or a sample measures. `@frozen` (like the other enums the
/// app switches over): the module is built with library evolution.
@frozen public enum PerfMetric: String, CaseIterable, Sendable {
    /// A page-turn input (tap, key, VoiceOver, swipe release) → the first
    /// frame that shows the destination spread's page images on screen.
    case pageTurn
    /// The tap that opens a work → the first frame that shows the opening
    /// spread's page images.
    case readerOpen
    /// A browse cell appearing → the first frame that shows its cover.
    case coverShown
    /// A main-thread frame that ran at least `FrameHitchDetector.hitchFactor`
    /// times its expected length. The sample is the frame's length.
    case hitch

    /// Short name for the HUD and the logs.
    public var label: String {
        switch self {
        case .pageTurn: return "turn"
        case .readerOpen: return "open"
        case .coverShown: return "cover"
        case .hitch: return "hitch"
        }
    }

    /// One measurement at a time: a new input replaces the open one (a
    /// second tap before the first destination showed), which is dropped
    /// as superseded. Covers are measured for every visible cell at once.
    public var isExclusive: Bool {
        self == .pageTurn || self == .readerOpen
    }
}

/// Whether the image a span waited for was already at hand when it began.
@frozen public enum PerfVariant: String, CaseIterable, Sendable {
    /// Already decoded and in the view or the memory cache (a prefetched
    /// page, a cover the grid warmed): only layout and the frame remain.
    case warm
    /// It had to be fetched or decoded first.
    case cold
}

/// Why a span ended without a sample.
@frozen public enum PerfDropReason: String, CaseIterable, Sendable {
    /// A newer input replaced it before its target showed.
    case superseded
    /// Its target left the screen first (a cell scrolled away).
    case hidden
    /// The screen it measured went away (the reader closed).
    case closed
    /// The app left the foreground while it was open.
    case interrupted
    /// No frame showed its target within `PerfRecorder.Limits.timeout`.
    case timedOut
    /// Too many spans were open at once; the oldest made room.
    case overflow
    /// Its times made no sense (non-finite, or shown before it began).
    case invalid
}

/// How a span ended.
public struct PerfSpanEnd: Sendable, Equatable {
    @frozen public enum Outcome: Sendable, Equatable {
        case completed(milliseconds: Double)
        case dropped(PerfDropReason)
    }

    public var metric: PerfMetric
    public var key: String
    public var variant: PerfVariant?
    public var outcome: Outcome

    public init(metric: PerfMetric, key: String, variant: PerfVariant?, outcome: Outcome) {
        self.metric = metric
        self.key = key
        self.variant = variant
        self.outcome = outcome
    }
}

/// Count and nearest-rank percentiles of a set of samples.
public struct PerfSummary: Sendable, Equatable {
    /// Samples summarised (the retained window).
    public var count: Int
    public var p50: Double?
    public var p95: Double?
    public var max: Double?

    public init(count: Int, p50: Double?, p95: Double?, max: Double?) {
        self.count = count
        self.p50 = p50
        self.p95 = p95
        self.max = max
    }

    public static func of(_ values: [Double]) -> PerfSummary {
        let sorted = values.filter(\.isFinite).sorted()
        return PerfSummary(count: sorted.count, p50: percentile(sorted, 50),
                           p95: percentile(sorted, 95), max: sorted.last)
    }

    /// Nearest-rank percentile of ascending `sorted`: the smallest sample
    /// with at least `q` % of the samples at or below it. Always one of the
    /// samples (no interpolation between two page turns that both
    /// happened); nil for no samples.
    public static func percentile(_ sorted: [Double], _ q: Double) -> Double? {
        guard !sorted.isEmpty, q.isFinite else { return nil }
        let clamped = Swift.min(Swift.max(q, 0), 100)
        let rank = Int((clamped / 100 * Double(sorted.count)).rounded(.up))
        return sorted[Swift.min(Swift.max(rank, 1), sorted.count) - 1]
    }
}

/// When a change made in a display-link callback reaches the screen.
public enum FramePresentation {
    /// The callback's `targetTimestamp` — unless the callback runs late
    /// (a busy main thread, a loaded simulator), when that time has
    /// already passed: the frame it prepares can then be shown no earlier
    /// than the first refresh at or after `now` on the same cadence. Using
    /// the stale target would date the frame before the input that caused
    /// it.
    public static func time(timestamp: Double, targetTimestamp: Double, now: Double) -> Double {
        guard targetTimestamp.isFinite, now.isFinite else { return now }
        guard now > targetTimestamp else { return targetTimestamp }
        let interval = targetTimestamp - timestamp
        guard interval.isFinite, interval > 0 else { return now }
        // Refreshes since the target, at least one; a hair of tolerance so
        // `now` exactly on a refresh is that refresh despite rounding.
        let late = Swift.max(((now - targetTimestamp) / interval - 1e-6).rounded(.up), 1)
        return targetTimestamp + late * interval
    }
}

/// Judges each display-link frame against the interval the display
/// promised for it. A frame whose start comes `hitchFactor` × the expected
/// interval (or more) after the previous one means the main thread missed
/// at least one display refresh — a hitch.
public struct FrameHitchDetector: Sendable {
    public struct Frame: Sendable, Equatable {
        /// Seconds from the previous frame's start to this one's.
        public var duration: Double
        /// The interval the previous frame was given
        /// (`targetTimestamp - timestamp`), i.e. the display's frame length.
        public var expected: Double
        public var isHitch: Bool
        /// How far past its due time this frame started.
        public var late: Double { max(duration - expected, 0) }
    }

    /// 1.5 × the expected interval: halfway between a frame on time and one
    /// that skipped a refresh, so timestamp jitter never counts.
    public static let hitchFactor = 1.5
    /// A gap this long is a pause (the app was suspended, the link held),
    /// not a frame: it is not judged and the next frame starts afresh.
    public static let pauseLimit = 5.0

    private var previous: (timestamp: Double, target: Double)?

    public init() {}

    /// Feeds one display-link callback. Nil for the first frame, after a
    /// pause, and for unusable timestamps.
    public mutating func observe(timestamp: Double, targetTimestamp: Double) -> Frame? {
        guard timestamp.isFinite, targetTimestamp.isFinite, targetTimestamp > timestamp else {
            previous = nil
            return nil
        }
        defer { previous = (timestamp, targetTimestamp) }
        guard let previous else { return nil }
        let duration = timestamp - previous.timestamp
        let expected = previous.target - previous.timestamp
        guard duration > 0, duration < Self.pauseLimit, expected > 0 else { return nil }
        return Frame(duration: duration, expected: expected,
                     isHitch: duration >= expected * Self.hitchFactor)
    }

    /// Forget the previous frame (the app left the foreground).
    public mutating func reset() {
        previous = nil
    }
}

/// Open spans, retained samples and drop counts for every `PerfMetric`.
/// A value type the app keeps on the main actor; every mutation returns
/// the spans it ended so the caller can close its signposts.
public struct PerfRecorder: Sendable {
    public struct Limits: Sendable, Equatable {
        /// Open spans at most; beyond this the oldest is dropped.
        public var maxOpenSpans: Int
        /// Seconds a span may stay open before it is dropped as timed out.
        public var timeout: Double
        /// Samples kept per metric for the percentiles (the newest win).
        public var sampleCapacity: Int

        public init(maxOpenSpans: Int = 256, timeout: Double = 15, sampleCapacity: Int = 2048) {
            self.maxOpenSpans = max(maxOpenSpans, 1)
            self.timeout = timeout
            self.sampleCapacity = max(sampleCapacity, 1)
        }
    }

    private struct SpanID: Hashable {
        var metric: PerfMetric
        var key: String
    }

    private struct OpenSpan {
        var variant: PerfVariant?
        var start: Double
        var ready: Bool
        var serial: Int
    }

    private struct Sample {
        var variant: PerfVariant?
        var milliseconds: Double
    }

    /// Fixed-capacity ring of the newest samples.
    private struct Ring {
        var values: [Sample] = []
        var next = 0

        mutating func append(_ sample: Sample, capacity: Int) {
            if values.count < capacity {
                values.append(sample)
            } else {
                values[next] = sample
            }
            next = (next + 1) % capacity
        }
    }

    public let limits: Limits
    private var open: [SpanID: OpenSpan] = [:]
    private var serial = 0
    private var rings: [PerfMetric: Ring] = [:]
    private var totals: [PerfMetric: Int] = [:]
    private var drops: [PerfMetric: [PerfDropReason: Int]] = [:]
    /// Bumped by every recorded sample or drop (the HUD redraws on change).
    public private(set) var revision = 0
    /// Seconds of judged frames, and how much of it was hitch lateness.
    public private(set) var frameSeconds: Double = 0
    public private(set) var hitchSeconds: Double = 0
    /// Hitches judged inside a page-turn interval (input or drag → landing).
    public private(set) var turningHitches: Int = 0
    /// Judged frames inside page-turn intervals (the wiring's liveness proof:
    /// a turn that records none was not measured).
    public private(set) var turnFrames: Int = 0

    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    // MARK: - Spans

    /// Opens a span at `time`. An exclusive metric drops the span it
    /// replaces (`superseded`); for the others a span already open under
    /// the same key stands (its earlier start is the one the user saw).
    @discardableResult
    public mutating func begin(_ metric: PerfMetric, key: String, at time: Double,
                               variant: PerfVariant?) -> [PerfSpanEnd] {
        guard time.isFinite else { return [] }
        let id = SpanID(metric: metric, key: key)
        var ended: [PerfSpanEnd] = []
        if metric.isExclusive {
            for other in open.keys.filter({ $0.metric == metric }) {
                if let end = drop(other, .superseded) { ended.append(end) }
            }
        } else if open[id] != nil {
            return []
        }
        if open.count >= limits.maxOpenSpans,
           let oldest = open.min(by: { $0.value.serial < $1.value.serial })?.key,
           let end = drop(oldest, .overflow) {
            ended.append(end)
        }
        serial += 1
        open[id] = OpenSpan(variant: variant, start: time, ready: false, serial: serial)
        return ended
    }

    /// The span is open and still waiting for its target.
    public func isAwaiting(_ metric: PerfMetric, key: String) -> Bool {
        open[SpanID(metric: metric, key: key)].map { !$0.ready } ?? false
    }

    /// The span's target is on screen now. It closes at the next `frame`
    /// — the frame that carries the change — or at once at `presentedAt`
    /// when the caller runs inside a display-link callback and knows when
    /// its change is shown. A span that is not open (closed, dropped,
    /// never begun) ignores this, and so does a second ready.
    @discardableResult
    public mutating func markReady(_ metric: PerfMetric, key: String,
                                   presentedAt: Double? = nil) -> PerfSpanEnd? {
        let id = SpanID(metric: metric, key: key)
        guard var span = open[id], !span.ready else { return nil }
        if let presentedAt { return close(id, span, presentedAt: presentedAt) }
        span.ready = true
        open[id] = span
        return nil
    }

    /// Ends a span without a sample.
    @discardableResult
    public mutating func abandon(_ metric: PerfMetric, key: String,
                                 reason: PerfDropReason) -> PerfSpanEnd? {
        drop(SpanID(metric: metric, key: key), reason)
    }

    /// Ends every open span of `metric` without a sample.
    @discardableResult
    public mutating func abandonAll(_ metric: PerfMetric, reason: PerfDropReason) -> [PerfSpanEnd] {
        open.keys.filter { $0.metric == metric }.compactMap { drop($0, reason) }
    }

    /// A display frame started at `start` and is shown at `presentedAt`.
    /// Every ready span closes at `presentedAt` (or is dropped as timed out
    /// when that is past the limit); waiting spans open longer than the
    /// limit are dropped.
    @discardableResult
    public mutating func frame(start: Double, presentedAt: Double) -> [PerfSpanEnd] {
        var ended: [PerfSpanEnd] = []
        for (id, span) in open.sorted(by: { $0.value.serial < $1.value.serial }) {
            if span.ready {
                ended.append(close(id, span, presentedAt: presentedAt))
            } else if start - span.start > limits.timeout, let end = drop(id, .timedOut) {
                ended.append(end)
            }
        }
        return ended
    }

    // MARK: - Frames

    /// Adds one judged frame; a hitch becomes a `.hitch` sample. `turning`
    /// marks a frame inside a page-turn interval: it counts towards
    /// `turnFrames` and a hitch there also towards `turningHitches`.
    public mutating func record(_ frame: FrameHitchDetector.Frame, turning: Bool = false) {
        frameSeconds += frame.duration
        if turning {
            turnFrames += 1
            revision += 1
            if frame.isHitch { turningHitches += 1 }
        }
        guard frame.isHitch else { return }
        hitchSeconds += frame.late
        append(.hitch, Sample(variant: nil, milliseconds: frame.duration * 1000))
    }

    /// Hitch lateness per second of judged frames, in milliseconds
    /// (Apple's "hitch time ratio"). Nil before any frame.
    public var hitchMillisecondsPerSecond: Double? {
        frameSeconds > 0 ? hitchSeconds * 1000 / frameSeconds : nil
    }

    // MARK: - Reading

    /// Retained samples of `metric`, restricted to `variant` when given.
    public func summary(_ metric: PerfMetric, variant: PerfVariant? = nil) -> PerfSummary {
        let samples = rings[metric]?.values ?? []
        let values = samples.filter { variant == nil || $0.variant == variant }
            .map(\.milliseconds)
        return PerfSummary.of(values)
    }

    /// Samples ever recorded for `metric` (more than `summary` holds once
    /// the ring wrapped).
    public func total(_ metric: PerfMetric) -> Int {
        totals[metric, default: 0]
    }

    public func dropped(_ metric: PerfMetric) -> [PerfDropReason: Int] {
        drops[metric] ?? [:]
    }

    public func droppedTotal(_ metric: PerfMetric) -> Int {
        dropped(metric).values.reduce(0, +)
    }

    // MARK: - Internals

    private mutating func close(_ id: SpanID, _ span: OpenSpan,
                                presentedAt: Double) -> PerfSpanEnd {
        open[id] = nil
        let milliseconds = (presentedAt - span.start) * 1000
        let reason: PerfDropReason?
        if !milliseconds.isFinite || milliseconds < 0 {
            reason = .invalid
        } else if milliseconds > limits.timeout * 1000 {
            // Ready, but the frame that shows it came after the limit (the
            // app was suspended in between): not a latency anyone saw.
            reason = .timedOut
        } else {
            reason = nil
        }
        if let reason {
            count(reason, for: id.metric)
            return PerfSpanEnd(metric: id.metric, key: id.key, variant: span.variant,
                               outcome: .dropped(reason))
        }
        append(id.metric, Sample(variant: span.variant, milliseconds: milliseconds))
        return PerfSpanEnd(metric: id.metric, key: id.key, variant: span.variant,
                           outcome: .completed(milliseconds: milliseconds))
    }

    private mutating func drop(_ id: SpanID, _ reason: PerfDropReason) -> PerfSpanEnd? {
        guard let span = open.removeValue(forKey: id) else { return nil }
        count(reason, for: id.metric)
        return PerfSpanEnd(metric: id.metric, key: id.key, variant: span.variant,
                           outcome: .dropped(reason))
    }

    private mutating func count(_ reason: PerfDropReason, for metric: PerfMetric) {
        drops[metric, default: [:]][reason, default: 0] += 1
        revision += 1
    }

    private mutating func append(_ metric: PerfMetric, _ sample: Sample) {
        rings[metric, default: Ring()].append(sample, capacity: limits.sampleCapacity)
        totals[metric, default: 0] += 1
        revision += 1
    }
}

/// Text forms of a recorder's summaries: short lines for the HUD and a
/// machine-readable line for the log and UI tests. Times in milliseconds.
public enum PerfReport {
    /// "turn n42 p50 9.1 p95 16.8 | warm 40 cold 2 p95 180 | drop 1"
    public static func line(_ metric: PerfMetric, in recorder: PerfRecorder) -> String {
        let all = recorder.summary(metric)
        var parts = ["\(metric.label) n\(recorder.total(metric)) p50 \(ms(all.p50)) p95 \(ms(all.p95))"]
        if metric == .pageTurn || metric == .coverShown {
            let warm = recorder.summary(metric, variant: .warm)
            let cold = recorder.summary(metric, variant: .cold)
            parts.append("warm \(warm.count) cold \(cold.count) p95 \(ms(cold.p95))")
        }
        if metric == .hitch, let ratio = recorder.hitchMillisecondsPerSecond {
            parts.append(String(format: "%.1fms/s", ratio))
        }
        let dropped = recorder.droppedTotal(metric)
        if dropped > 0 { parts.append("drop \(dropped)") }
        return parts.joined(separator: " | ")
    }

    /// `turn:n=42,p50=9.1,p95=16.8,max=20.3,warm=40,warmP50=…,cold=2,…,drop=1;open:…`
    /// One `metric:key=value,…` group per metric, `;`-separated; a missing
    /// value is `-`. `n` counts every sample ever recorded; the
    /// percentiles cover the retained window.
    public static func compact(_ recorder: PerfRecorder) -> String {
        PerfMetric.allCases.map { metric in
            let all = recorder.summary(metric)
            var fields = ["n=\(recorder.total(metric))", "p50=\(ms(all.p50))",
                          "p95=\(ms(all.p95))", "max=\(ms(all.max))"]
            if metric == .pageTurn || metric == .coverShown {
                for variant in PerfVariant.allCases {
                    let s = recorder.summary(metric, variant: variant)
                    let name = variant.rawValue
                    fields += ["\(name)=\(s.count)", "\(name)P50=\(ms(s.p50))",
                               "\(name)P95=\(ms(s.p95))"]
                }
            }
            if metric == .hitch {
                fields.append("msPerS=\(ms(recorder.hitchMillisecondsPerSecond))")
                fields.append("turning=\(recorder.turningHitches)")
                fields.append("turnFrames=\(recorder.turnFrames)")
            }
            fields.append("drop=\(recorder.droppedTotal(metric))")
            for reason in PerfDropReason.allCases {
                if let n = recorder.dropped(metric)[reason], n > 0 {
                    fields.append("drop.\(reason.rawValue)=\(n)")
                }
            }
            return "\(metric.label):" + fields.joined(separator: ",")
        }.joined(separator: ";")
    }

    /// One decimal, or `-` when there is nothing to show.
    static func ms(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "-" }
        return String(format: "%.1f", value)
    }
}
