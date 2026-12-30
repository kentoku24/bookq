import Combine
import Foundation
import Network

/// What fetching unasked goes by: the line, the battery, the space.
@MainActor
protocol DeviceState: AnyObject {
    /// A line that is paid for by what goes over it.
    var isExpensive: Bool { get }
    /// 省データモード.
    var isConstrained: Bool { get }
    var isLowPower: Bool { get }
    /// Free bytes. Can take a while.
    func freeSpace() async -> Int64
    /// Called when the line or the battery's mode changed.
    var changed: () -> Void { get set }
}

final class SystemDevice: DeviceState {
    /// Until the system has told about the line, it may be any.
    private(set) var isExpensive = true
    private(set) var isConstrained = true
    var isLowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    var changed: () -> Void = {}

    private let monitor = NWPathMonitor()
    private var power: AnyCancellable?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isExpensive = path.isExpensive
                self.isConstrained = path.isConstrained
                self.changed()
            }
        }
        monitor.start(queue: .main)
        power = NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.changed() } }
    }

    deinit { monitor.cancel() }

    func freeSpace() async -> Int64 {
        // Awaited before every page, and in the last seconds in which pages
        // can be handed to the system.
        await Task.detached(priority: .userInitiated) {
            let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
            // The first counts what the system would clear away for it, and
            // is 0 where the system cannot tell.
            if let free = values?.volumeAvailableCapacityForImportantUsage, free > 0 { return free }
            return Int64(values?.volumeAvailableCapacity ?? 0)
        }.value
    }
}

/// A device nothing is known about: its line may cost something.
final class UnknownDevice: DeviceState {
    let isExpensive = true
    let isConstrained = true
    let isLowPower = false
    var changed: () -> Void = {}
    func freeSpace() async -> Int64 { 0 }
}
