import BookqCore
import Foundation
import QuartzCore
import UIKit

/// Shape check for the synthetic measurement fixture. This is intentionally
/// weaker than the matrix pre-flight byte/hash validation, but strong enough
/// to prevent a swapped real library or stale fixture tree from being browsed
/// by a measurement run.
enum PerfFixtureValidator {
    static func shapeIsValid(_ roots: [TreeNode]) -> Bool {
        func imageCount(_ node: TreeNode) -> Int {
            (node.isImage ? 1 : 0) + (node.children ?? []).reduce(0) { $0 + imageCount($1) }
        }
        let allowed = roots.allSatisfy {
            $0.name.hasPrefix("grid_work_") || $0.name == "format_work"
                || $0.name == "archive_work.zip" || $0.name == "reader_stress"
        }
        let readerCount = roots.first(where: { $0.name == "reader_stress" }).map(imageCount) ?? 0
        return allowed && roots.count == 123 && readerCount == 108
    }

    @discardableResult
    static func validateAndMark(_ roots: [TreeNode]) -> Bool {
        let ok = shapeIsValid(roots)
        PerfHarness.shared.mark(ok ? "fixture-validation-ok" : "fixture-validation-failed")
        return ok
    }
}

/// DEBUG/launch-arg opt-in performance recorder for the Unity comparison
/// harness. It is intentionally inert in normal launches; measurement state
/// is lock-protected because display-link callbacks and loader completions
/// can arrive on different lanes.
final class PerfHarness: NSObject, @unchecked Sendable {
    static let shared = PerfHarness()

    struct Event: Codable {
        var t: CFTimeInterval
        var type: String
        var name: String
        var index: Int
        /// Resolved landing page for directional turn inputs when known.
        /// `index` remains the pre-turn page used for causality/direction
        /// diagnostics; target preserves exact pairing across spacer pages.
        var target: Int? = nil
    }

    struct FrameSample: Codable {
        /// Receipt-clock end of this callback (useful for batching/backlog
        /// diagnostics). `frameT` is CADisplayLink's display-clock endpoint;
        /// `startT` is derived from that monotonic clock so a delayed callback
        /// cannot make adjacent long intervals overlap backwards in time.
        var t: CFTimeInterval
        var startT: CFTimeInterval
        var frameT: CFTimeInterval
        var dtMs: Double
    }

    struct DeviceInfo: Codable {
        var model: String
        var os: String
        var refreshHz: Int
        var nativeVsync: Bool
    }

    struct ConfigInfo: Codable {
        var targetFrameRate: Int
        var readerWidth: Int
        var thumbWidth: Int
        var prefetchAhead: Int
        var prefetchBehind: Int
        var textureBudgetMiB: Int
        var diskCache: Bool
        var concurrency: Int
        var nativeVsync: Bool
        var cacheState: String
        var durationSec: Double
    }

    struct Payload: Codable {
        var client: String
        var arm: String
        var scenario: String
        var run: Int
        var cacheState: String
        var device: DeviceInfo
        var config: ConfigInfo
        var events: [Event]
        var frames: [FrameSample]
        var counters: [String: Double]
        var measuredCounters: [String: Double]?
        var final: Bool
    }

    private final class DisplayLinkProxy: NSObject {
        var onTick: (CFTimeInterval) -> Void = { _ in }
        @objc func tick(_ link: CADisplayLink) {
            onTick(link.timestamp)
        }
    }

    let enabled: Bool
    let optimizedPipeline: Bool
    let scenario: String
    let run: Int
    let uploadURL: URL?
    let duration: TimeInterval

    private let lock = NSLock()
    private var events: [Event] = []
    private var frames: [FrameSample] = []
    private var counters: [String: Double] = [:]
    private var counterBaseline: [String: Double]?
    private var pendingVisible: Set<Int> = []
    private var pendingSettled: [Int] = []
    private var claimedDrivers: Set<String> = []
    private var displayLink: CADisplayLink?
    private var displayProxy: DisplayLinkProxy?
    private var lastTimestamp: CFTimeInterval?
    private var started = false
    private var finished = false
    private var finishWorkItem: DispatchWorkItem?
    private var refreshHz = 60
    private var harnessStartedAt: CFTimeInterval = 0
    /// Correctness failures are process-wide integrity signals even when an
    /// in-flight request/decode/write unwinds just after the frozen duration
    /// boundary. Workload counters (bytes, hits, timings, evictions) do not
    /// get that exception; otherwise the post-boundary drain would silently
    /// extend the measured window.
    private let postFreezeIntegrityCounters: Set<String> = [
        "networkFailures", "imageDecodeFailures", "diskFailures",
        "diskWriteFailures", "diskWriteDrainTimeouts", "diskKeyCollisions",
    ]

    static func argValue(_ key: String, in args: [String] = ProcessInfo.processInfo.arguments) -> String? {
        guard let idx = args.firstIndex(of: "-\(key)"), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private override init() {
        #if DEBUG || BOOKQ_PERF
        enabled = ProcessInfo.processInfo.arguments.contains("-perfHarness")
        #else
        enabled = false
        #endif
        let pipeline = Self.argValue("perfPipeline") ?? "stock"
        optimizedPipeline = enabled && pipeline.lowercased() == "optimized"
        scenario = Self.argValue("perfScenario") ?? "manual"
        run = Int(Self.argValue("perfRun") ?? "0") ?? 0
        if let upload = Self.argValue("perfUploadURL") { uploadURL = URL(string: upload) } else { uploadURL = nil }
        duration = TimeInterval(Self.argValue("perfDuration") ?? "14") ?? 14
        super.init()
    }

    func startIfNeeded() {
        guard enabled, !started else { return }
        started = true
        refreshHz = max(UIScreen.main.maximumFramesPerSecond, 1)
        let proxy = DisplayLinkProxy()
        proxy.onTick = { [weak self] timestamp in
            self?.displayTick(timestamp)
        }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        if #available(iOS 15.0, *) {
            let maxFPS = Float(UIScreen.main.maximumFramesPerSecond)
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 30, maximum: maxFPS, preferred: maxFPS)
        }
        link.add(to: .main, forMode: .common)
        displayProxy = proxy
        displayLink = link
        if optimizedPipeline {
            setCounter("diskEntriesAtStart", amount: Double(OptimizedImageStore.persistedEntryCount()))
        }
        harnessStartedAt = now()
        mark("harness-start")
        let work = DispatchWorkItem { [weak self] in
            Task { await self?.finishAndWrite() }
        }
        finishWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func now() -> CFTimeInterval { CACurrentMediaTime() }

    private func appendEvent(_ event: Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    private func isMeasuredWindowStart(_ name: String) -> Bool {
        switch scenario {
        case "reader-open": return name == "open-reader"
        case "browse-scroll": return name == "programmatic-scroll-sweeps"
        case "reader-swipe": return name == "programmatic-swipe-burst"
        case "reader-tap", "memory-soak": return name == "programmatic-tap-burst"
        default: return false
        }
    }

    func input(_ name: String, index: Int = -1, target: Int? = nil, at explicitTime: CFTimeInterval? = nil) {
        guard enabled, !finished else { return }
        if isMeasuredWindowStart(name) {
            lock.lock()
            if counterBaseline == nil { counterBaseline = counters }
            lock.unlock()
        }
        appendEvent(Event(t: explicitTime ?? now(), type: "input", name: name, index: index, target: target))
    }

    func mark(_ name: String, index: Int = -1) {
        guard enabled, !finished else { return }
        if name == "reader-settled" {
            // Definition: first display callback after the reader state reaches
            // idle, not the state-machine mutation itself.
            lock.lock()
            pendingSettled.append(index)
            lock.unlock()
            return
        }
        appendEvent(Event(t: now(), type: "mark", name: name, index: index))
    }

    func imageBound(index: Int = -1) {
        guard enabled, !finished else { return }
        lock.lock()
        events.append(Event(t: now(), type: "mark", name: "image-bound", index: index))
        pendingVisible.insert(index)
        lock.unlock()
    }

    /// Queue the visibility half of the image-bound → next-display-callback
    /// pair when the target was already renderable at input time. Without this,
    /// cache hits would never produce a post-input page-visible event and the
    /// latency pairing would mistake a much later tier upgrade for the first
    /// visible response.
    func pageRenderable(index: Int) {
        guard enabled, !finished else { return }
        lock.lock()
        pendingVisible.insert(index)
        lock.unlock()
    }

    /// Process-wide one-shot guard for deterministic scenario drivers. SwiftUI
    /// can duplicate a view task during the first tree/layout invalidation;
    /// @State is not a reliable cross-instance automation mutex.
    func claimDriver(_ name: String) -> Bool {
        guard enabled else { return false }
        lock.lock()
        defer { lock.unlock() }
        if claimedDrivers.contains(name) { return false }
        claimedDrivers.insert(name)
        return true
    }

    func count(_ name: String, amount: Double = 1) {
        guard enabled else { return }
        if finished && !postFreezeIntegrityCounters.contains(name) { return }
        lock.lock()
        counters[name, default: 0] += amount
        lock.unlock()
    }

    func setCounter(_ name: String, amount: Double) {
        guard enabled, !finished else { return }
        lock.lock()
        counters[name] = amount
        lock.unlock()
    }

    private func displayTick(_ timestamp: CFTimeInterval) {
        guard enabled, !finished else { return }
        // CADisplayLink.timestamp is the frame clock, not the callback receipt
        // clock; it can precede work performed immediately before this callback.
        // Use receipt time for event causality while retaining timestamp deltas
        // as the display-interval measurement.
        let observedAt = CACurrentMediaTime()
        var visible: [Int] = []
        var settled: [Int] = []
        lock.lock()
        if let last = lastTimestamp {
            let dtMs = (timestamp - last) * 1000
            frames.append(FrameSample(t: observedAt,
                                      startT: timestamp - dtMs / 1000,
                                      frameT: timestamp,
                                      dtMs: dtMs))
        }
        lastTimestamp = timestamp
        if !pendingVisible.isEmpty {
            visible = Array(pendingVisible)
            pendingVisible.removeAll()
        }
        if !pendingSettled.isEmpty {
            settled = pendingSettled
            pendingSettled.removeAll()
        }
        for idx in visible {
            events.append(Event(t: observedAt, type: "mark", name: "page-visible", index: idx))
        }
        for idx in settled {
            events.append(Event(t: observedAt, type: "mark", name: "reader-settled", index: idx))
        }
        lock.unlock()
        // Do not serialize periodic snapshots from the display callback. JSON
        // encoding/file IO grows with the frame buffer and would itself become
        // a measured frame-time cost; the final write happens after the input
        // window has ended.
    }

    private func payload(final: Bool) -> Payload {
        lock.lock()
        let eventsCopy = events
        let framesCopy = frames
        var countersCopy = counters
        let baselineCopy = counterBaseline
        lock.unlock()
        if countersCopy["physFootprintBytes"] == nil {
            countersCopy["physFootprintBytes"] = Double(physFootprint())
        }
        var measuredCopy: [String: Double]?
        if let baselineCopy {
            var deltas: [String: Double] = [:]
            for (key, value) in countersCopy {
                deltas[key] = max(0, value - (baselineCopy[key] ?? 0))
            }
            measuredCopy = deltas
        }
        return Payload(
            client: "swiftui",
            arm: optimizedPipeline ? "swiftui-optimized" : "swiftui-stock",
            scenario: scenario,
            run: run,
            cacheState: Self.argValue("perfCacheState") ?? "unspecified",
            device: DeviceInfo(
                model: UIDevice.current.model,
                os: UIDevice.current.systemName + " " + UIDevice.current.systemVersion,
                refreshHz: refreshHz,
                nativeVsync: true),
            config: ConfigInfo(
                // Fixed measurement contract. device.refreshHz separately
                // records what the current display actually exposes.
                targetFrameRate: 120,
                readerWidth: 1600,
                thumbWidth: 400,
                prefetchAhead: 8,
                prefetchBehind: 3,
                textureBudgetMiB: 384,
                diskCache: optimizedPipeline,
                // 0 means the stock control's incumbent URLSession/task scheduling
                // rather than the optimized pipeline's explicit four-slot queue.
                concurrency: optimizedPipeline ? 4 : 0,
                nativeVsync: true,
                cacheState: Self.argValue("perfCacheState") ?? "unspecified",
                durationSec: duration),
            events: eventsCopy,
            frames: framesCopy,
            counters: countersCopy,
            measuredCounters: measuredCopy,
            final: final)
    }

    @discardableResult
    private func writeSnapshot(final: Bool) -> URL? {
        guard enabled else { return nil }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload(final: final))
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let name = final ? "perf-\(scenario)-run\(run)-final.json" : "perf-latest.json"
            let url = docs.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            print("[perf] write failed: \(error)")
            return nil
        }
    }

    func finishAndWrite() async {
        guard enabled, !finished else { return }
        finishWorkItem?.cancel()
        // Freeze workload measurement at the configured wall-clock boundary
        // before draining write-behind persistence. Drain is required for warm
        // cache-state determinism, but it must not extend the counter/frame
        // window by whatever time the detached writes happen to need.
        setCounter("elapsedSinceHarnessStartSec", amount: now() - harnessStartedAt)
        setCounter("physFootprintBytes", amount: Double(physFootprint()))
        finished = true
        displayLink?.invalidate()
        displayLink = nil
        await OptimizedImageStore.drainDiskWrites()
        guard let url = writeSnapshot(final: true), let uploadURL else { return }
        do {
            var request = URLRequest(url: uploadURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try Data(contentsOf: url)
            _ = try await URLSession.shared.data(for: request)
        } catch {
            print("[perf] upload failed: \(error)")
        }
    }

    private func physFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
