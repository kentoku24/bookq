import CoreMotion
import UIKit

/// Leaning the device looks around the edge of the shelves. Only the
/// viewer moves (`ShelfMath.window`), so the books stay under the finger.
@MainActor
final class ShelfTilt {
    private let manager = CMMotionManager()
    /// How the device is being held; follows slowly, so any posture is
    /// "straight" after a few seconds.
    private var rest: SIMD2<Float>?

    func stop() {
        if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates() }
        rest = nil
    }

    /// −1…1 to the right and up. Zero where there is no motion sensor
    /// (the simulator).
    func offset(in scene: UIWindowScene?, dt: Float) -> SIMD2<Float> {
        guard manager.isDeviceMotionAvailable else { return .zero }
        if !manager.isDeviceMotionActive {
            manager.deviceMotionUpdateInterval = 1 / 60
            manager.startDeviceMotionUpdates()
        }
        guard let g = manager.deviceMotion?.gravity else { return .zero }
        // Gravity in the interface's own right/up directions.
        var now: SIMD2<Float>
        switch scene?.interfaceOrientation ?? .portrait {
        case .landscapeLeft: now = SIMD2(Float(g.y), Float(-g.x))
        case .landscapeRight: now = SIMD2(Float(-g.y), Float(g.x))
        case .portraitUpsideDown: now = SIMD2(Float(-g.x), Float(-g.y))
        default: now = SIMD2(Float(g.x), Float(g.y))
        }
        // Forward/back tilt shows in y only while upright; z carries it
        // when the device lies flatter.
        now.y = Float(g.z) * 0.8 + now.y * 0.2
        let base = rest ?? now
        rest = base + (now - base) * (1 - exp(-0.55 * dt))
        let d = (now - base) * 2.4
        return SIMD2(min(max(d.x, -1), 1), min(max(d.y, -1), 1))
    }
}
