import CryptoKit
import Foundation
import OSLog
import QuartzCore
import UIKit

/// Runtime switches for the measurement-only performance instrumentation.
/// Everything in PerfMonitor is inert unless one of these flags is present.
enum PerfRuntime {
    private static func argValue(_ flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        let value = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func envValue(_ key: String) -> String? {
        let value = ProcessInfo.processInfo.environment[key]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    static let sessionID: String? = {
        argValue("-perfSession") ?? envValue("BOOKQ_PERF_SESSION")
    }()
    static let hudEnabled: Bool = {
        ProcessInfo.processInfo.arguments.contains("-perfHUD")
            || envValue("BOOKQ_PERF_HUD") == "1"
    }()
    static let redactPaths: Bool = {
        ProcessInfo.processInfo.arguments.contains("-perfRedactPaths")
            || envValue("BOOKQ_PERF_REDACT_PATHS") == "1"
    }()
    static let fixture: String? = {
        argValue("-perfFixture") ?? envValue("BOOKQ_PERF_FIXTURE")
    }()
    /// Physical-device smoke/manual harnesses cannot always tap the HUD.
    /// This opt-in timer is never enabled by normal or XCUITest launches.
    static let flushAfterSeconds: TimeInterval? = {
        let raw = argValue("-perfFlushAfter") ?? envValue("BOOKQ_PERF_FLUSH_AFTER")
        guard let raw, let value = TimeInterval(raw), value > 0 else { return nil }
        return value
    }()
    static var enabled: Bool { sessionID != nil || hudEnabled }

    #if DEBUG
    static let configuration = "Debug"
    #else
    static let configuration = "Release"
    #endif
}

struct PerfEvent: Codable, Equatable {
    var t: TimeInterval
    var type: String
    var name: String
    var token: String?
    var durationMs: Double?
    var meta: [String: String]
}

struct PerfFrame: Codable, Equatable {
    var t: TimeInterval
    var dtMs: Double
    var scroll: Bool
}

struct PerfSessionMeta: Codable {
    var schema: Int
    var sessionID: String
    var startedUptime: TimeInterval
    var startedAt: String
    var deviceModel: String
    var systemVersion: String
    var configuration: String
    var fixture: String?
    var redactPaths: Bool
    /// UIScreen maximum refresh rate at session start (60/120). Report uses
    /// 1000/maxRefreshHz as expected frame time instead of measured p50.
    var maxRefreshHz: Int
}

/// Measurement-only UX performance recorder. The recorder is runtime-gated:
/// with no -perfSession/-perfHUD flag there is no display link, no file I/O,
/// and every begin/end/measure call exits immediately.
@MainActor
final class PerfMonitor: ObservableObject {
    struct Configuration {
        var enabled: Bool
        var sessionID: String?
        var hudEnabled: Bool
        var redactPaths: Bool
        var fixture: String?
        var configuration: String
        var applicationSupportBase: URL?
        var eventLimit: Int
        var frameLimit: Int

        init(enabled: Bool = PerfRuntime.enabled,
             sessionID: String? = PerfRuntime.sessionID,
             hudEnabled: Bool = PerfRuntime.hudEnabled,
             redactPaths: Bool = PerfRuntime.redactPaths,
             fixture: String? = PerfRuntime.fixture,
             configuration: String = PerfRuntime.configuration,
             applicationSupportBase: URL? = nil,
             eventLimit: Int = 6_000,
             frameLimit: Int = 24_000) {
            self.enabled = enabled
            self.sessionID = sessionID
            self.hudEnabled = hudEnabled
            self.redactPaths = redactPaths
            self.fixture = fixture
            self.configuration = configuration
            self.applicationSupportBase = applicationSupportBase
            self.eventLimit = eventLimit
            self.frameLimit = frameLimit
        }

        static func runtime() -> Configuration { Configuration() }
    }

    static let shared = PerfMonitor()

    private let configuration: Configuration
    private var enabled: Bool { configuration.enabled }
    private var sessionID: String { configuration.sessionID ?? "hud" }
    private let log = OSLog(subsystem: "dev.bookq.reader.perf", category: "ux")
    private let startedUptime = ProcessInfo.processInfo.systemUptime
    private let startedAt = ISO8601DateFormatter().string(from: Date())

    @Published private(set) var hudPrimary = "perf"
    @Published private(set) var hudSecondary = ""
    @Published private(set) var flushCompletedEpoch = 0

    private struct Span {
        var token: String
        var name: StaticString
        var signpost: OSSignpostID
        var start: TimeInterval
        var meta: [String: String]
    }

    private var spans: [String: Span] = [:]
    private var continuations: [String: String] = [:]
    private(set) var events: [PerfEvent] = []
    private(set) var frames: [PerfFrame] = []
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var lastScrollChange: TimeInterval = -1
    private var lastHudUpdate: TimeInterval = 0
    private var flushRequestEpoch = 0
    private var displayLink: CADisplayLink?
    private let ticker = Ticker()

    private var maxEvents: Int { configuration.eventLimit }
    private var maxFrames: Int { configuration.frameLimit }

    init(configuration: Configuration = .runtime()) {
        self.configuration = configuration
        ticker.monitor = self
        guard enabled else { return }
        startSampler()
        mark("bookq.ux.sessionStart", meta: ["fixture": configuration.fixture ?? ""])
        if let seconds = PerfRuntime.flushAfterSeconds {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                self?.flush()
            }
        }
    }

    // CADisplayLink must be an NSObject target. The link is installed on the
    // main run loop, so assumeIsolated is exact and avoids a hop that would
    // delay the sample accounting itself.
    @MainActor
    private final class Ticker: NSObject {
        weak var monitor: PerfMonitor?
        @objc func tick(_ link: CADisplayLink) {
            monitor?.frameTick(link)
        }
    }

    private func startSampler() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: ticker, selector: #selector(Ticker.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    static var isEnabled: Bool { PerfRuntime.enabled }

    private func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func staticName(_ name: StaticString) -> String {
        String(describing: name)
    }

    private func hashPath(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return "sha256:" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private func sanitizeValue(_ key: String, _ value: String) -> String {
        guard configuration.redactPaths else { return value }
        let sensitiveKeys: Set<String> = [
            "path", "folder", "target", "url", "key", "tile", "work", "leaf",
        ]
        return sensitiveKeys.contains(key.lowercased()) ? hashPath(value) : value
    }

    private func sanitizeMeta(_ meta: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in meta { out[k] = sanitizeValue(k, v) }
        return out
    }

    private func append(_ event: PerfEvent) {
        events.append(event)
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }
    }

    private func record(type: String, name: String, token: String? = nil,
                        durationMs: Double? = nil, meta: [String: String] = [:]) {
        append(PerfEvent(t: uptime(), type: type, name: name, token: token,
                         durationMs: durationMs, meta: sanitizeMeta(meta)))
    }

    /// Begin a signposted span. The returned token is nil when instrumentation
    /// is disabled, making call sites nearly cost-free outside measurement runs.
    @discardableResult
    func begin(_ name: StaticString, key: String? = nil, animation: Bool = false,
               meta: [String: String] = [:]) -> String? {
        guard enabled else { return nil }
        let token = UUID().uuidString
        let signpost = OSSignpostID(log: log)
        if animation {
            os_signpost(.animationBegin, log: log, name: name, signpostID: signpost)
        } else {
            os_signpost(.begin, log: log, name: name, signpostID: signpost)
        }
        let safeMeta = sanitizeMeta(meta)
        spans[token] = Span(token: token, name: name, signpost: signpost,
                            start: uptime(), meta: safeMeta)
        append(PerfEvent(t: uptime(), type: "begin", name: Self.staticName(name),
                         token: token, durationMs: nil, meta: safeMeta))
        return token
    }

    func end(_ token: String?, meta: [String: String] = [:]) {
        guard enabled, let token, let span = spans.removeValue(forKey: token) else { return }
        os_signpost(.end, log: log, name: span.name, signpostID: span.signpost)
        let duration = max(0, uptime() - span.start) * 1000
        var merged = span.meta
        for (k, v) in sanitizeMeta(meta) { merged[k] = v }
        append(PerfEvent(t: uptime(), type: "span", name: Self.staticName(span.name),
                         token: token, durationMs: duration, meta: merged))
    }

    func cancel(_ token: String?, reason: String) {
        end(token, meta: ["outcome": "cancelled", "reason": reason])
    }

    /// Store a span whose end occurs in another view (tap → destination first render).
    func deferEnd(_ token: String?, key: String) {
        guard enabled, let token else { return }
        continuations[key] = token
    }

    /// End a span previously registered by deferEnd. Returns false when no
    /// continuation existed (usually a cancelled/hidden navigation).
    @discardableResult
    func endDeferred(key: String, meta: [String: String] = [:]) -> Bool {
        guard enabled, let token = continuations.removeValue(forKey: key) else { return false }
        end(token, meta: meta)
        return true
    }

    /// Drop a deferred span that never reached its end event (superseded or
    /// abandoned navigation) so it is recorded as cancelled instead of
    /// leaking a token in `continuations`.
    func cancelDeferred(key: String, reason: String) {
        guard enabled, let token = continuations.removeValue(forKey: key) else { return }
        cancel(token, reason: reason)
    }

    func mark(_ name: StaticString, meta: [String: String] = [:]) {
        guard enabled else { return }
        os_signpost(.event, log: log, name: name)
        record(type: "mark", name: Self.staticName(name), meta: meta)
    }

    /// Synchronous timing probe for hot browse computations. This deliberately
    /// records only in-app events (not signposts): these intervals can be very
    /// numerous and are diagnostics, not XCTest gate metrics.
    @MainActor
    static func measureSync<T>(_ name: String, meta: [String: String] = [:],
                               _ body: () -> T) -> T {
        guard PerfRuntime.enabled else { return body() }
        let start = ProcessInfo.processInfo.systemUptime
        let result = body()
        let duration = (ProcessInfo.processInfo.systemUptime - start) * 1000
        shared.record(type: "measure", name: name, durationMs: duration, meta: meta)
        return result
    }

    func noteScrollOffsetChanged() {
        guard enabled else { return }
        lastScrollChange = uptime()
    }

    private func frameTick(_ link: CADisplayLink) {
        guard enabled else { return }
        if lastFrameTimestamp > 0 {
            let dt = max(0, link.timestamp - lastFrameTimestamp) * 1000
            let now = uptime()
            let scrolling = lastScrollChange >= 0 && now - lastScrollChange < 0.25
            frames.append(PerfFrame(t: now, dtMs: dt, scroll: scrolling))
            if frames.count > maxFrames {
                frames.removeFirst(frames.count - maxFrames)
            }
            if now - lastHudUpdate > 0.5 {
                lastHudUpdate = now
                updateHud(now: now)
            }
        }
        lastFrameTimestamp = link.timestamp
    }

    static func percentile(_ sorted: [Double], q: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        if sorted.count == 1 { return sorted[0] }
        let rank = Int(ceil(q / 100 * Double(sorted.count)))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }

    private func frameStats(window seconds: TimeInterval, scrollOnly: Bool = false,
                            now: TimeInterval) -> (p50: Double?, p90: Double?, worst: Double?, count: Int) {
        let values = frames
            .filter { now - $0.t <= seconds && (!scrollOnly || $0.scroll) }
            .map(\.dtMs).sorted()
        return (Self.percentile(values, q: 50), Self.percentile(values, q: 90),
                values.max(), values.count)
    }

    private func updateHud(now: TimeInterval) {
        let all = frameStats(window: 5, now: now)
        let scroll = frameStats(window: 5, scrollOnly: true, now: now)
        func f(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "-" }
        hudPrimary = "f5 p50 \(f(all.p50)) p90 \(f(all.p90)) max \(f(all.worst))ms"
        hudSecondary = "scr p90 \(f(scroll.p90)) n\(scroll.count) ev\(events.count)"
    }

    private func sessionDir(fileManager: FileManager = .default) -> URL? {
        guard configuration.sessionID != nil else { return nil }
        let base = configuration.applicationSupportBase ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("perf", isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
    }

    private func sessionMeta() -> PerfSessionMeta {
        PerfSessionMeta(
            schema: 1,
            sessionID: sessionID,
            startedUptime: startedUptime,
            startedAt: startedAt,
            deviceModel: UIDevice.current.model,
            systemVersion: UIDevice.current.systemVersion,
            configuration: configuration.configuration,
            fixture: configuration.fixture,
            redactPaths: configuration.redactPaths,
            maxRefreshHz: max(UIScreen.main.maximumFramesPerSecond, 1))
    }

    /// Write the complete in-memory session. Flush happens only on explicit
    /// demand so measurement frames never pay file I/O while scrolling.
    func flush() {
        guard enabled, let dir = sessionDir() else { return }
        flushRequestEpoch += 1
        let epoch = flushRequestEpoch
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            func jsonLines<T: Encodable>(_ rows: [T]) throws -> String {
                try rows.map { row -> String in
                    let data = try encoder.encode(row)
                    return String(decoding: data, as: UTF8.self)
                }.joined(separator: "\n") + (rows.isEmpty ? "" : "\n")
            }
            try jsonLines(events).write(
                to: dir.appendingPathComponent("events.jsonl"),
                atomically: true, encoding: .utf8)
            try jsonLines(frames).write(
                to: dir.appendingPathComponent("frames.jsonl"),
                atomically: true, encoding: .utf8)
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(sessionMeta()).write(
                to: dir.appendingPathComponent("session.json"), options: .atomic)
            flushCompleted(epoch: epoch)
        } catch {
            flushFailed(epoch: epoch, error: error.localizedDescription)
        }
    }

    private func flushCompleted(epoch: Int) {
        flushCompletedEpoch = epoch
        hudSecondary = "flush \(epoch) ok"
    }

    private func flushFailed(epoch: Int, error: String) {
        hudSecondary = "flush \(epoch) failed"
        mark("bookq.ux.flushFailed", meta: ["error": error])
    }

    private func activeSpanCount(_ name: String) -> Int {
        spans.values.filter { Self.staticName($0.name) == name }.count
    }

    /// Compact machine-readable summary exposed through accessibility for XCUITest.
    /// It carries aggregates only — never raw paths.
    func compactSummaryJSON() -> String {
        struct Summary: Codable {
            var schema: Int
            var frames: Int
            var events: Int
            var frameP50Ms: Double?
            var frameP90Ms: Double?
            var frameWorstMs: Double?
            var scrollFrames: Int
            var scrollP90Ms: Double?
            var activeCoverLoads: Int
            var activePageLoads: Int
            var flushCompletedEpoch: Int
        }
        let now = uptime()
        let all = frameStats(window: 30, now: now)
        let scroll = frameStats(window: 30, scrollOnly: true, now: now)
        let summary = Summary(
            schema: 1, frames: frames.count, events: events.count,
            frameP50Ms: all.p50, frameP90Ms: all.p90, frameWorstMs: all.worst,
            scrollFrames: scroll.count, scrollP90Ms: scroll.p90,
            activeCoverLoads: activeSpanCount("bookq.ux.imageCoverLoad"),
            activePageLoads: activeSpanCount("bookq.ux.imagePageLoad"),
            flushCompletedEpoch: flushCompletedEpoch)
        guard let data = try? JSONEncoder().encode(summary) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
