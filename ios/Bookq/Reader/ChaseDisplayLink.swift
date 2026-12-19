import QuartzCore
import UIKit

/// Vsync-driven driver for the reader page-turn chase. `pos` advances on
/// CADisplayLink ticks instead of a fixed `Task.sleep(8ms)` loop so the slide
/// follows the display's actual refresh cadence (60Hz/120Hz).
@MainActor
final class ChaseDisplayLink: NSObject {
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var onTick: ((CFTimeInterval) -> Void)?

    var isRunning: Bool { link != nil }

    /// Starts ticking if not already running. Calling again updates the
    /// callback while keeping the same display link and timing baseline.
    func start(_ onTick: @escaping (CFTimeInterval) -> Void) {
        self.onTick = onTick
        guard link == nil else { return }
        lastTimestamp = 0
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        lastTimestamp = 0
        onTick = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let timestamp = link.timestamp
        guard lastTimestamp > 0 else {
            // First callback establishes the baseline without advancing pos.
            lastTimestamp = timestamp
            return
        }
        let dt = timestamp - lastTimestamp
        lastTimestamp = timestamp
        guard dt > 0 else { return }
        onTick?(dt)
    }
}
