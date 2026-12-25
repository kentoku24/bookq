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
        /// page-visible only: true when the page was already renderable at
        /// input time (memory hit) and false when a fresh decode/bind produced
        /// it. Hit and miss latencies measure different mechanisms (wakeup
        /// quantization vs. actual loading) and must be aggregated separately.
        var cacheHit: Bool? = nil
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
        /// Content position (reader strip pos in pages, or browse scroll
        /// offset in points) sampled at this display callback. While an input
        /// demands motion, frames whose position does not advance are hitches
        /// no matter what the callback interval says — a renderer-independent
        /// measurement the display clock alone cannot provide.
        var pos: Double? = nil
    }

    struct DeviceInfo: Codable {
        var model: String
        var os: String
        var refreshHz: Int
        var nativeVsync: Bool
        /// NSProcessInfo thermal state (0 nominal … 3 critical) and low power
        /// mode at both ends of the run. Thermal pressure invalidates cross-arm
        /// comparison but is invisible in frame data alone.
        var thermalStateStart: Int
        var thermalStateEnd: Int
        var lowPowerModeStart: Bool
        var lowPowerModeEnd: Bool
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
        /// Runner-injected build configuration echo plus the compile-time
        /// DEBUG fact (which cannot be self-misreported). Strict validation
        /// requires Release so a Debug/-Onone artifact cannot pass as an
        /// authoritative measurement.
        var buildConfiguration: String
        var debugCompiled: Bool
        var simulatorBuilt: Bool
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
    /// Queued page indices awaiting their next-display-callback visibility
    /// flush. The value records origin: true when the page was already
    /// renderable at input time (memory hit), false when a decode/bind made it
    /// visible. First enqueue wins so a hit is never reclassified by a later
    /// tier upgrade completing inside the same frame.
    private var pendingVisible: [Int: Bool] = [:]
    /// Latest published content position (reader strip pos or browse scroll
    /// offset), sampled by every display tick. Written by view code on the
    /// main thread, read inside the lock so the sample is race-free.
    private var publishedPosition: Double?
    private var thermalStateStart = 0
    private var lowPowerModeStart = false
    private var pendingSettled: [Int] = []
    private var claimedDrivers: Set<String> = []
    private var displayLink: CADisplayLink?
    private var displayProxy: DisplayLinkProxy?
    private var lastTimestamp: CFTimeInterval?
    private var started = false
    private var finished = false
    private var finishWorkItem: DispatchWorkItem?
    private var refreshHz = 60
    /// Device facts are constant for the process but main-isolated in the SDK;
    /// capture them on the main actor at start so payload assembly (which runs
    /// off-main at finish) never touches UIDevice.
    private var deviceModel = "unknown"
    private var deviceOS = "unknown"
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

    /// Compile-time build fact. Unlike the runner-injected buildConfiguration
    /// echo this cannot be misreported by launch arguments: a DEBUG compile
    /// is never a valid authoritative measurement regardless of flags.
    static var debugCompiledFact: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Compile-time simulator fact. Unity iOS simulator players are always
    /// development builds by platform constraint, so strict validation scopes
    /// build-hygiene rules by this fact instead of rejecting development
    /// unconditionally; the device matrix then rejects simulator-built
    /// artifacts in the inverse direction.
    static var simulatorBuiltFact: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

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
        if enabled {
            // The physical matrix runs unattended for hours; an auto-lock
            // mid-cell suspends the foreground app and silently invalidates
            // the measurement. Harness-only — the shipping reader never
            // touches the idle timer.
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
        let pipeline = Self.argValue("perfPipeline") ?? "stock"
        optimizedPipeline = enabled && pipeline.lowercased() == "optimized"
        scenario = Self.argValue("perfScenario") ?? "manual"
        run = Int(Self.argValue("perfRun") ?? "0") ?? 0
        if let upload = Self.argValue("perfUploadURL") { uploadURL = URL(string: upload) } else { uploadURL = nil }
        duration = TimeInterval(Self.argValue("perfDuration") ?? "14") ?? 14
        super.init()
    }

    @MainActor
    func startIfNeeded() {
        guard enabled, !started else { return }
        started = true
        refreshHz = max(UIScreen.main.maximumFramesPerSecond, 1)
        deviceModel = UIDevice.current.model
        deviceOS = UIDevice.current.systemName + " " + UIDevice.current.systemVersion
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
        // Every launch starts cold-equivalent except warm measured runs
        // (positive run index), which exist precisely to inherit their seed's
        // disk cache. Clearing here replaces the per-cell fresh install the
        // simulator matrix relied on; iOS resets Local Network permission on
        // uninstall, making per-cell reinstall operationally impossible on
        // physical devices. The count below must observe post-clear state so
        // cold artifacts cannot silently pass as pre-populated.
        if Self.argValue("perfCacheState") != "warm" || run <= 0 {
            OptimizedImageStore.clearPersistedEntries()
        }
        if optimizedPipeline {
            setCounter("diskEntriesAtStart", amount: Double(OptimizedImageStore.persistedEntryCount()))
        }
        thermalStateStart = ProcessInfo.processInfo.thermalState.rawValue
        lowPowerModeStart = ProcessInfo.processInfo.isLowPowerModeEnabled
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
        if pendingVisible[index] == nil { pendingVisible[index] = false }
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
        if pendingVisible[index] == nil { pendingVisible[index] = true }
        lock.unlock()
    }

    /// Publish the current content position for per-frame sampling. Reader
    /// strip pos (pages) or browse scroll offset (points); nil when neither
    /// surface is active. Cheap enough to call on every animation step.
    func publishPosition(_ pos: Double?) {
        guard enabled else { return }
        lock.lock()
        publishedPosition = pos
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
        var visible: [(index: Int, cacheHit: Bool)] = []
        var settled: [Int] = []
        lock.lock()
        if let last = lastTimestamp {
            let dtMs = (timestamp - last) * 1000
            frames.append(FrameSample(t: observedAt,
                                      startT: timestamp - dtMs / 1000,
                                      frameT: timestamp,
                                      dtMs: dtMs,
                                      pos: publishedPosition))
        }
        lastTimestamp = timestamp
        if !pendingVisible.isEmpty {
            visible = pendingVisible.map { ($0.key, $0.value) }
            pendingVisible.removeAll()
        }
        if !pendingSettled.isEmpty {
            settled = pendingSettled
            pendingSettled.removeAll()
        }
        for item in visible {
            events.append(Event(t: observedAt, type: "mark", name: "page-visible", index: item.index, cacheHit: item.cacheHit))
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
                model: deviceModel,
                os: deviceOS,
                refreshHz: refreshHz,
                nativeVsync: true,
                thermalStateStart: thermalStateStart,
                thermalStateEnd: ProcessInfo.processInfo.thermalState.rawValue,
                lowPowerModeStart: lowPowerModeStart,
                lowPowerModeEnd: ProcessInfo.processInfo.isLowPowerModeEnabled),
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
                durationSec: duration,
                buildConfiguration: Self.argValue("buildConfiguration") ?? "unspecified",
                debugCompiled: Self.debugCompiledFact,
                simulatorBuilt: Self.simulatorBuiltFact),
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
