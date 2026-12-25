import XCTest
@testable import BookqCore

final class PerfMetricsTests: XCTestCase {
    /// The completed duration of `end`, nil when it was dropped.
    private func ms(_ end: PerfSpanEnd?) -> Double? {
        guard case .completed(let ms)? = end?.outcome else { return nil }
        return ms
    }

    // MARK: - Percentiles

    func testNearestRankPercentile() {
        XCTAssertNil(PerfSummary.percentile([], 50))
        XCTAssertEqual(PerfSummary.percentile([7], 50), 7)
        XCTAssertEqual(PerfSummary.percentile([7], 95), 7)
        let four: [Double] = [10, 20, 30, 40]
        XCTAssertEqual(PerfSummary.percentile(four, 50), 20)
        XCTAssertEqual(PerfSummary.percentile(four, 95), 40)
        XCTAssertEqual(PerfSummary.percentile(four, 0), 10)
        XCTAssertEqual(PerfSummary.percentile(four, 100), 40)
        // 1…100: p95 is the 95th sample exactly, never an interpolation.
        let hundred = (1...100).map(Double.init)
        XCTAssertEqual(PerfSummary.percentile(hundred, 50), 50)
        XCTAssertEqual(PerfSummary.percentile(hundred, 95), 95)
    }

    func testSummaryIgnoresNonFiniteAndSorts() {
        let s = PerfSummary.of([30, .nan, 10, 20, .infinity])
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(s.p50, 20)
        XCTAssertEqual(s.p95, 30)
        XCTAssertEqual(s.max, 30)
        XCTAssertEqual(PerfSummary.of([]), PerfSummary(count: 0, p50: nil, p95: nil, max: nil))
    }

    // MARK: - Spans

    /// Begin → ready → the next frame closes the span at that frame's
    /// presentation time, not at the moment it became ready.
    func testReadySpanClosesAtNextFramesPresentation() {
        var r = PerfRecorder()
        r.begin(.pageTurn, key: "t", at: 1.000, variant: .warm)
        XCTAssertTrue(r.isAwaiting(.pageTurn, key: "t"))
        XCTAssertNil(r.markReady(.pageTurn, key: "t"))
        XCTAssertFalse(r.isAwaiting(.pageTurn, key: "t"))
        let ended = r.frame(start: 1.010, presentedAt: 1.0183)
        XCTAssertEqual(ended.count, 1)
        guard case .completed(let ms)? = ended.first?.outcome else {
            return XCTFail("not completed: \(ended)")
        }
        XCTAssertEqual(ms, 18.3, accuracy: 0.0001)
        XCTAssertEqual(ended.first?.variant, .warm)
        XCTAssertEqual(r.total(.pageTurn), 1)
        XCTAssertEqual(r.summary(.pageTurn).p50 ?? 0, 18.3, accuracy: 0.0001)
        // Closed: a later frame or ready does nothing.
        XCTAssertTrue(r.frame(start: 1.02, presentedAt: 1.03).isEmpty)
        XCTAssertNil(r.markReady(.pageTurn, key: "t", presentedAt: 2))
        XCTAssertEqual(r.total(.pageTurn), 1)
    }

    /// A span still waiting is not closed by frames.
    func testWaitingSpanSurvivesFrames() {
        var r = PerfRecorder()
        r.begin(.coverShown, key: "c", at: 0, variant: .cold)
        XCTAssertTrue(r.frame(start: 0.1, presentedAt: 0.11).isEmpty)
        XCTAssertTrue(r.isAwaiting(.coverShown, key: "c"))
        r.markReady(.coverShown, key: "c")
        let ended = r.frame(start: 0.5, presentedAt: 0.51)
        XCTAssertEqual(ms(ended.first) ?? 0, 510, accuracy: 1e-6)
    }

    /// Inside a display-link callback the caller knows its presentation
    /// time: the span closes right there.
    func testReadyWithPresentationClosesImmediately() {
        var r = PerfRecorder()
        r.begin(.pageTurn, key: "t", at: 5, variant: .warm)
        let end = r.markReady(.pageTurn, key: "t", presentedAt: 5.025)
        guard case .completed(let ms)? = end?.outcome else { return XCTFail("\(String(describing: end))") }
        XCTAssertEqual(ms, 25, accuracy: 0.0001)
        XCTAssertFalse(r.isAwaiting(.pageTurn, key: "t"))
    }

    /// A second input before the first destination showed supersedes it:
    /// the first is dropped (counted), only the second can complete.
    func testExclusiveMetricSupersedes() {
        var r = PerfRecorder()
        r.begin(.pageTurn, key: "turn", at: 0, variant: .cold)
        let ended = r.begin(.pageTurn, key: "turn", at: 0.1, variant: .warm)
        XCTAssertEqual(ended, [PerfSpanEnd(metric: .pageTurn, key: "turn", variant: .cold,
                                          outcome: .dropped(.superseded))])
        r.markReady(.pageTurn, key: "turn")
        let closed = r.frame(start: 0.2, presentedAt: 0.2)
        XCTAssertEqual(closed.first?.variant, .warm)
        XCTAssertEqual(ms(closed.first) ?? 0, 100, accuracy: 1e-6)
        XCTAssertEqual(r.dropped(.pageTurn), [.superseded: 1])
        XCTAssertEqual(r.total(.pageTurn), 1)
        // Other metrics are untouched by a turn.
        r.begin(.readerOpen, key: "open", at: 1, variant: nil)
        r.begin(.pageTurn, key: "turn", at: 1.1, variant: .warm)
        XCTAssertTrue(r.isAwaiting(.readerOpen, key: "open"))
    }

    /// Covers: one span per cell; a repeated appearance keeps the earlier
    /// start, and a cell that leaves first is dropped as hidden.
    func testNonExclusiveSpansCoexistAndKeepTheEarliestStart() {
        var r = PerfRecorder()
        r.begin(.coverShown, key: "a", at: 0, variant: .cold)
        r.begin(.coverShown, key: "b", at: 0, variant: .cold)
        XCTAssertTrue(r.begin(.coverShown, key: "a", at: 0.3, variant: .warm).isEmpty)
        r.markReady(.coverShown, key: "a")
        let ended = r.frame(start: 0.4, presentedAt: 0.4)
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(ended.first?.variant, .cold)
        XCTAssertEqual(ms(ended.first) ?? 0, 400, accuracy: 1e-6)
        XCTAssertEqual(r.abandon(.coverShown, key: "b", reason: .hidden)?.outcome,
                       .dropped(.hidden))
        XCTAssertNil(r.abandon(.coverShown, key: "b", reason: .hidden))
        XCTAssertEqual(r.dropped(.coverShown), [.hidden: 1])
    }

    func testAbandonAllOnlyTouchesItsMetric() {
        var r = PerfRecorder()
        r.begin(.pageTurn, key: "turn", at: 0, variant: .cold)
        r.begin(.readerOpen, key: "open", at: 0, variant: nil)
        r.begin(.coverShown, key: "c", at: 0, variant: .cold)
        XCTAssertEqual(r.abandonAll(.pageTurn, reason: .closed).count, 1)
        XCTAssertEqual(r.abandonAll(.readerOpen, reason: .closed).count, 1)
        XCTAssertTrue(r.isAwaiting(.coverShown, key: "c"))
        XCTAssertEqual(r.droppedTotal(.pageTurn), 1)
        XCTAssertEqual(r.droppedTotal(.readerOpen), 1)
    }

    /// Spans that never show are dropped once the limit passes — and a
    /// ready span whose frame only came after the limit (the app was
    /// suspended between) is dropped too, not recorded as a huge sample.
    func testTimeouts() {
        var r = PerfRecorder(limits: .init(timeout: 2))
        r.begin(.coverShown, key: "never", at: 0, variant: .cold)
        XCTAssertTrue(r.frame(start: 1.9, presentedAt: 1.91).isEmpty)
        XCTAssertEqual(r.frame(start: 2.1, presentedAt: 2.11).first?.outcome,
                       .dropped(.timedOut))
        r.begin(.pageTurn, key: "turn", at: 10, variant: .cold)
        r.markReady(.pageTurn, key: "turn")
        XCTAssertEqual(r.frame(start: 30, presentedAt: 30.01).first?.outcome,
                       .dropped(.timedOut))
        XCTAssertEqual(r.total(.pageTurn), 0)
        XCTAssertEqual(r.dropped(.pageTurn), [.timedOut: 1])
    }

    /// Shown before it began (clock confusion) or non-finite: dropped as
    /// invalid, never a negative sample.
    func testInvalidTimesAreDropped() {
        var r = PerfRecorder()
        r.begin(.pageTurn, key: "turn", at: 5, variant: .warm)
        XCTAssertEqual(r.markReady(.pageTurn, key: "turn", presentedAt: 4.9)?.outcome,
                       .dropped(.invalid))
        XCTAssertTrue(r.begin(.pageTurn, key: "turn", at: .nan, variant: .warm).isEmpty)
        XCTAssertFalse(r.isAwaiting(.pageTurn, key: "turn"))
        XCTAssertEqual(r.total(.pageTurn), 0)
        XCTAssertEqual(r.dropped(.pageTurn), [.invalid: 1])
    }

    func testOverflowDropsTheOldestOpenSpan() {
        var r = PerfRecorder(limits: .init(maxOpenSpans: 2))
        r.begin(.coverShown, key: "a", at: 0, variant: .cold)
        r.begin(.coverShown, key: "b", at: 1, variant: .cold)
        let ended = r.begin(.coverShown, key: "c", at: 2, variant: .cold)
        XCTAssertEqual(ended.map(\.key), ["a"])
        XCTAssertEqual(ended.first?.outcome, .dropped(.overflow))
        XCTAssertTrue(r.isAwaiting(.coverShown, key: "b"))
        XCTAssertTrue(r.isAwaiting(.coverShown, key: "c"))
    }

    /// The ring keeps the newest samples for the percentiles; the total
    /// counts all of them.
    func testSampleRingKeepsTheNewest() {
        var r = PerfRecorder(limits: .init(sampleCapacity: 3))
        for (i, ms) in [100.0, 1, 2, 3].enumerated() {
            let t = Double(i)
            r.begin(.pageTurn, key: "turn", at: t, variant: .warm)
            r.markReady(.pageTurn, key: "turn", presentedAt: t + ms / 1000)
        }
        XCTAssertEqual(r.total(.pageTurn), 4)
        let s = r.summary(.pageTurn)
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(s.max ?? 0, 3, accuracy: 0.0001)
    }

    func testSummaryByVariant() {
        var r = PerfRecorder()
        for (t, variant, ms) in [(0.0, PerfVariant.warm, 8.0), (1, .warm, 9), (2, .cold, 120)] {
            r.begin(.pageTurn, key: "turn", at: t, variant: variant)
            r.markReady(.pageTurn, key: "turn", presentedAt: t + ms / 1000)
        }
        XCTAssertEqual(r.summary(.pageTurn).count, 3)
        XCTAssertEqual(r.summary(.pageTurn, variant: .warm).count, 2)
        XCTAssertEqual(r.summary(.pageTurn, variant: .cold).p50 ?? 0, 120, accuracy: 0.0001)
    }

    func testRevisionMovesOnSamplesAndDrops() {
        var r = PerfRecorder()
        XCTAssertEqual(r.revision, 0)
        r.begin(.pageTurn, key: "turn", at: 0, variant: .warm)
        XCTAssertEqual(r.revision, 0)
        r.markReady(.pageTurn, key: "turn", presentedAt: 0.01)
        XCTAssertEqual(r.revision, 1)
        r.begin(.coverShown, key: "c", at: 0, variant: .cold)
        r.abandon(.coverShown, key: "c", reason: .hidden)
        XCTAssertEqual(r.revision, 2)
    }

    // MARK: - Presentation time

    /// On time, a frame is shown at its target.
    func testPresentationOnTimeIsTheTarget() {
        XCTAssertEqual(FramePresentation.time(timestamp: 1.0, targetTimestamp: 1.0 + 1.0 / 60,
                                              now: 1.002), 1.0 + 1.0 / 60)
    }

    /// A late callback cannot show its frame in the past: the next refresh
    /// after `now` on the same cadence. (Measured: on a loaded simulator
    /// every warm page turn closed before its own input.)
    func testLateCallbackPresentsAtTheNextRefreshAfterNow() {
        let f = 1.0 / 60
        let t = FramePresentation.time(timestamp: 1.0, targetTimestamp: 1.0 + f, now: 1.0 + 2.5 * f)
        XCTAssertEqual(t, 1.0 + 3 * f, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(t, 1.0 + 2.5 * f)
        // Exactly on a refresh: that refresh.
        XCTAssertEqual(FramePresentation.time(timestamp: 1.0, targetTimestamp: 1.0 + f,
                                              now: 1.0 + 2 * f), 1.0 + 2 * f, accuracy: 1e-9)
        // No usable cadence: now.
        XCTAssertEqual(FramePresentation.time(timestamp: 2, targetTimestamp: 1, now: 3), 3)
        XCTAssertEqual(FramePresentation.time(timestamp: 0, targetTimestamp: .nan, now: 3), 3)
    }

    /// With the corrected time a warm turn made inside a late callback is a
    /// sample, not an invalid drop.
    func testLateCallbackStillYieldsASample() {
        var r = PerfRecorder()
        let input = 10.0
        r.begin(.pageTurn, key: "turn", at: input, variant: .warm)
        // The callback runs at 10.020 but reports a vsync from before the tap.
        let presented = FramePresentation.time(timestamp: 9.98, targetTimestamp: 9.9967, now: 10.02)
        let end = r.markReady(.pageTurn, key: "turn", presentedAt: presented)
        XCTAssertNotNil(ms(end))
        XCTAssertGreaterThanOrEqual(ms(end) ?? -1, 20)
    }

    // MARK: - Hitches

    private static let frame120 = 1.0 / 120

    func testSteadyFramesAreNotHitches() {
        var d = FrameHitchDetector()
        XCTAssertNil(d.observe(timestamp: 0, targetTimestamp: Self.frame120))
        for i in 1...10 {
            let t = Double(i) * Self.frame120
            let frame = d.observe(timestamp: t, targetTimestamp: t + Self.frame120)
            XCTAssertEqual(frame?.isHitch, false)
            XCTAssertEqual(frame?.duration ?? 0, Self.frame120, accuracy: 1e-9)
        }
    }

    /// Jitter below 1.5 frames is not a hitch; a skipped refresh is.
    func testLongFrameIsAHitch() throws {
        var d = FrameHitchDetector()
        _ = d.observe(timestamp: 0, targetTimestamp: Self.frame120)
        let jitter = try XCTUnwrap(d.observe(timestamp: Self.frame120 * 1.4,
                                             targetTimestamp: Self.frame120 * 2.4))
        XCTAssertFalse(jitter.isHitch)
        let start = Self.frame120 * 1.4
        let long = try XCTUnwrap(d.observe(timestamp: start + 0.050,
                                           targetTimestamp: start + 0.050 + Self.frame120))
        XCTAssertTrue(long.isHitch)
        XCTAssertEqual(long.duration, 0.050, accuracy: 1e-9)
        XCTAssertEqual(long.late, 0.050 - Self.frame120, accuracy: 1e-9)
    }

    /// The expected length follows the display (60 Hz in Low Power Mode):
    /// a 60 Hz frame is not a hitch just because 120 Hz was possible.
    func testExpectedIntervalFollowsTheDisplay() {
        var d = FrameHitchDetector()
        let f60 = 1.0 / 60
        _ = d.observe(timestamp: 0, targetTimestamp: f60)
        XCTAssertEqual(d.observe(timestamp: f60, targetTimestamp: 2 * f60)?.isHitch, false)
        XCTAssertEqual(d.observe(timestamp: 3 * f60, targetTimestamp: 4 * f60)?.isHitch, true)
    }

    /// A pause (suspended app) and bad timestamps restart the detector
    /// instead of producing a giant hitch.
    func testPausesAndBadTimestampsAreNotJudged() {
        var d = FrameHitchDetector()
        _ = d.observe(timestamp: 0, targetTimestamp: Self.frame120)
        XCTAssertNil(d.observe(timestamp: 60, targetTimestamp: 60 + Self.frame120))
        XCTAssertEqual(d.observe(timestamp: 60 + Self.frame120,
                                 targetTimestamp: 60 + 2 * Self.frame120)?.isHitch, false)
        XCTAssertNil(d.observe(timestamp: 61, targetTimestamp: 60.5))
        XCTAssertNil(d.observe(timestamp: 62, targetTimestamp: 62 + Self.frame120))
        d.reset()
        XCTAssertNil(d.observe(timestamp: 63, targetTimestamp: 63 + Self.frame120))
    }

    func testHitchSamplesAndRatio() {
        var r = PerfRecorder()
        XCTAssertNil(r.hitchMillisecondsPerSecond)
        r.record(.init(duration: 0.5, expected: 0.5, isHitch: false))
        r.record(.init(duration: 0.05, expected: 1.0 / 120, isHitch: true))
        XCTAssertEqual(r.total(.hitch), 1)
        XCTAssertEqual(r.summary(.hitch).p50 ?? 0, 50, accuracy: 1e-9)
        // Lateness 41.7 ms over 0.55 s of frames.
        XCTAssertEqual(r.hitchMillisecondsPerSecond ?? 0,
                       (0.05 - 1.0 / 120) * 1000 / 0.55, accuracy: 1e-9)
    }

    // MARK: - Report

    /// Page-turn intervals judge their own hitches: the overall `hitch`
    /// count still has all of them, and the `hitch` group also reports how
    /// many happened while turning and how many frames those intervals
    /// actually judged.
    func testHitchesWhileTurningAreCountedApart() {
        var r = PerfRecorder()
        let hitch = FrameHitchDetector.Frame(duration: 0.050, expected: Self.frame120, isHitch: true)
        let frame = FrameHitchDetector.Frame(duration: Self.frame120, expected: Self.frame120, isHitch: false)
        r.record(hitch)
        r.record(hitch)
        r.record(hitch, turning: true)
        for _ in 0..<3 { r.record(frame, turning: true) }
        XCTAssertEqual(r.total(.hitch), 3)
        XCTAssertEqual(r.turningHitches, 1)
        XCTAssertEqual(r.turnFrames, 4)

        let groups = Dictionary(uniqueKeysWithValues: PerfReport.compact(r)
            .split(separator: ";").map { group -> (String, [String: String]) in
                let parts = group.split(separator: ":", maxSplits: 1)
                let fields = Dictionary(uniqueKeysWithValues: parts[1].split(separator: ",").map {
                    let kv = $0.split(separator: "=", maxSplits: 1)
                    return (String(kv[0]), String(kv[1]))
                })
                return (String(parts[0]), fields)
            })
        XCTAssertEqual(groups["hitch"]?["n"], "3")
        XCTAssertEqual(groups["hitch"]?["turning"], "1")
        XCTAssertEqual(groups["hitch"]?["turnFrames"], "4")
    }

    func testCompactReportIsParseable() {
        var r = PerfRecorder()
        r.begin(.pageTurn, key: "turn", at: 0, variant: .warm)
        r.markReady(.pageTurn, key: "turn", presentedAt: 0.0125)
        r.begin(.pageTurn, key: "turn", at: 1, variant: .cold)
        r.abandon(.pageTurn, key: "turn", reason: .closed)
        let compact = PerfReport.compact(r)
        let groups = Dictionary(uniqueKeysWithValues: compact.split(separator: ";").map { group in
            let parts = group.split(separator: ":", maxSplits: 1)
            let fields = Dictionary(uniqueKeysWithValues: parts[1].split(separator: ",").map {
                let kv = $0.split(separator: "=", maxSplits: 1)
                return (String(kv[0]), String(kv[1]))
            })
            return (String(parts[0]), fields)
        })
        XCTAssertEqual(Set(groups.keys), ["turn", "open", "cover", "hitch"])
        XCTAssertEqual(groups["turn"]?["n"], "1")
        XCTAssertEqual(groups["turn"]?["p50"], "12.5")
        XCTAssertEqual(groups["turn"]?["warm"], "1")
        XCTAssertEqual(groups["turn"]?["cold"], "0")
        XCTAssertEqual(groups["turn"]?["coldP95"], "-")
        XCTAssertEqual(groups["turn"]?["drop"], "1")
        XCTAssertEqual(groups["turn"]?["drop.closed"], "1")
        XCTAssertEqual(groups["open"]?["n"], "0")
        XCTAssertEqual(groups["hitch"]?["msPerS"], "-")
    }

    func testLines() {
        var r = PerfRecorder()
        r.begin(.pageTurn, key: "turn", at: 0, variant: .cold)
        r.markReady(.pageTurn, key: "turn", presentedAt: 0.180)
        r.begin(.pageTurn, key: "turn", at: 1, variant: .cold)
        r.begin(.pageTurn, key: "turn", at: 2, variant: .cold)
        XCTAssertEqual(PerfReport.line(.pageTurn, in: r),
                       "turn n1 p50 180.0 p95 180.0 | warm 0 cold 1 p95 180.0 | drop 1")
        XCTAssertEqual(PerfReport.line(.readerOpen, in: r), "open n0 p50 - p95 -")
    }
}
