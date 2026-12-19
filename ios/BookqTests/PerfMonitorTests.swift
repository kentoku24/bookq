import XCTest
@testable import Bookq

@MainActor
final class PerfMonitorTests: XCTestCase {
    private func makeMonitor(
        redact: Bool = false,
        eventLimit: Int = 20,
        frameLimit: Int = 20,
        base: URL? = nil
    ) -> PerfMonitor {
        PerfMonitor(configuration: .init(
            enabled: true,
            sessionID: "unit-\(UUID().uuidString)",
            hudEnabled: true,
            redactPaths: redact,
            fixture: "ios-perf-v1",
            configuration: "Debug",
            applicationSupportBase: base,
            eventLimit: eventLimit,
            frameLimit: frameLimit))
    }

    func testPercentileUsesNearestRank() {
        XCTAssertEqual(PerfMonitor.percentile([], q: 90), nil)
        XCTAssertEqual(PerfMonitor.percentile([10], q: 90), 10)
        XCTAssertEqual(PerfMonitor.percentile([10, 20, 30, 40], q: 50), 20)
        XCTAssertEqual(PerfMonitor.percentile([10, 20, 30, 40], q: 90), 40)
    }

    func testSpanCloseRecordsDurationAndOutcome() {
        let monitor = makeMonitor()
        let token = monitor.begin("bookq.test.span", meta: ["phase": "unit"])
        XCTAssertNotNil(token)
        monitor.end(token, meta: ["outcome": "loaded"])
        let span = monitor.events.last { $0.type == "span" && $0.name == "bookq.test.span" }
        XCTAssertNotNil(span)
        XCTAssertNotNil(span?.durationMs)
        XCTAssertEqual(span?.meta["outcome"], "loaded")
        XCTAssertEqual(span?.meta["phase"], "unit")
    }

    func testCancellationKeepsMeasurementButMarksOutcome() {
        let monitor = makeMonitor()
        let token = monitor.begin("bookq.test.cancel")
        monitor.cancel(token, reason: "hidden")
        let span = monitor.events.last { $0.type == "span" }
        XCTAssertEqual(span?.meta["outcome"], "cancelled")
        XCTAssertEqual(span?.meta["reason"], "hidden")
    }

    func testRedactionHashesSensitivePathMetadata() {
        let monitor = makeMonitor(redact: true)
        monitor.mark("bookq.test.redaction", meta: [
            "path": "秘密シリーズ/第01巻",
            "outcome": "loaded",
        ])
        let event = monitor.events.last { $0.name == "bookq.test.redaction" }
        let path = event?.meta["path"] ?? ""
        XCTAssertTrue(path.hasPrefix("sha256:"), path)
        XCTAssertFalse(path.contains("秘密シリーズ"))
        XCTAssertFalse(path.contains("第01巻"))
        XCTAssertEqual(event?.meta["outcome"], "loaded")
    }

    func testEventRingBufferIsBounded() {
        let monitor = makeMonitor(eventLimit: 3)
        for i in 0..<8 {
            monitor.mark("bookq.test.ring", meta: ["i": "\(i)"])
        }
        XCTAssertEqual(monitor.events.count, 3)
        XCTAssertEqual(monitor.events.map { $0.meta["i"] }, ["5", "6", "7"])
    }

    func testFlushWritesSessionJSONLAndMeta() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookq-perf-monitor-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let monitor = makeMonitor(base: base)
        monitor.mark("bookq.test.flush", meta: ["outcome": "ok"])
        monitor.flush()
        XCTAssertEqual(monitor.flushCompletedEpoch, 1)

        let sessions = try FileManager.default.contentsOfDirectory(
            at: base.appendingPathComponent("perf", isDirectory: true),
            includingPropertiesForKeys: nil)
        XCTAssertEqual(sessions.count, 1)
        let dir = try XCTUnwrap(sessions.first)
        let eventLines = try String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        XCTAssertFalse(eventLines.isEmpty)
        for line in eventLines {
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            XCTAssertNotNil(object?["t"])
            XCTAssertNotNil(object?["type"])
            XCTAssertNotNil(object?["name"])
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("frames.jsonl").path))
        let meta = try JSONSerialization.jsonObject(
            with: Data(contentsOf: dir.appendingPathComponent("session.json"))) as? [String: Any]
        XCTAssertEqual(meta?["schema"] as? Int, 1)
        XCTAssertEqual(meta?["fixture"] as? String, "ios-perf-v1")
        let maxRefresh = meta?["maxRefreshHz"] as? Int
        XCTAssertNotNil(maxRefresh)
        XCTAssertGreaterThan(maxRefresh ?? 0, 0)
    }


    /// A disabled recorder must not start sampling, retain events, or write a
    /// session directory. This is the normal production path; instrumentation
    /// exists only for explicitly launched measurement sessions.
    func testDisabledMonitorIsInert() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookq-perf-disabled-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let monitor = PerfMonitor(configuration: .init(
            enabled: false,
            sessionID: "disabled-unit",
            hudEnabled: false,
            redactPaths: false,
            fixture: nil,
            configuration: "Debug",
            applicationSupportBase: base))

        let token = monitor.begin("bookq.test.disabled")
        monitor.end(token)
        monitor.mark("bookq.test.disabledMark")
        monitor.flush()

        XCTAssertNil(token)
        XCTAssertTrue(monitor.events.isEmpty)
        XCTAssertTrue(monitor.frames.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: base.appendingPathComponent("perf").path))
    }

    func testCompactSummaryReportsActiveImageLoadSpans() throws {
        let monitor = makeMonitor()
        let cover = monitor.begin("bookq.ux.imageCoverLoad")
        let page = monitor.begin("bookq.ux.imagePageLoad")

        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(monitor.compactSummaryJSON().utf8)) as? [String: Any])
        XCTAssertEqual(object["activeCoverLoads"] as? Int, 1)
        XCTAssertEqual(object["activePageLoads"] as? Int, 1)

        monitor.end(cover)
        object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(monitor.compactSummaryJSON().utf8)) as? [String: Any])
        XCTAssertEqual(object["activeCoverLoads"] as? Int, 0)
        XCTAssertEqual(object["activePageLoads"] as? Int, 1)
        monitor.end(page)
    }

    func testCompactSummaryContainsNoRawPathMetadata() {
        let monitor = makeMonitor(redact: true)
        monitor.mark("bookq.test.summary", meta: ["path": "秘密の場所"])
        let summary = monitor.compactSummaryJSON()
        XCTAssertTrue(summary.contains("\"schema\":1"))
        XCTAssertFalse(summary.contains("秘密の場所"))
    }
}
