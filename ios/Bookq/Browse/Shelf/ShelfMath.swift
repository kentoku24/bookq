import BookqCore
import Foundation
import simd

/// Matrices, springs and easing for the shelf. Right-handed, y up, looking
/// down −z, clip depth 0…1 (Metal).
enum ShelfMath {
    static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(t, 1)
        return m
    }

    static func scaling(_ s: Float) -> simd_float4x4 {
        simd_float4x4(diagonal: SIMD4(s, s, s, 1))
    }

    static func rotationX(_ a: Float) -> simd_float4x4 {
        let c = cos(a), s = sin(a)
        return simd_float4x4(SIMD4(1, 0, 0, 0), SIMD4(0, c, s, 0),
                             SIMD4(0, -s, c, 0), SIMD4(0, 0, 0, 1))
    }

    static func rotationY(_ a: Float) -> simd_float4x4 {
        let c = cos(a), s = sin(a)
        return simd_float4x4(SIMD4(c, 0, -s, 0), SIMD4(0, 1, 0, 0),
                             SIMD4(s, 0, c, 0), SIMD4(0, 0, 0, 1))
    }

    static func rotationZ(_ a: Float) -> simd_float4x4 {
        let c = cos(a), s = sin(a)
        return simd_float4x4(SIMD4(c, s, 0, 0), SIMD4(-s, c, 0, 0),
                             SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1))
    }

    /// The screen as a window: `rect` on the plane z = 0 fills the view
    /// exactly, wherever `eye` stands. Moving the eye moves only what is
    /// in front of or behind that plane, so what a finger points at (the
    /// covers, z ≈ 0) never leaves its place in the scroll view.
    static func window(rect: ShelfWindow, eye: SIMD3<Float>,
                       near: Float = 0.2, far: Float = 80) -> simd_float4x4 {
        let k = near / eye.z
        let l = (rect.minX - eye.x) * k, r = (rect.maxX - eye.x) * k
        let b = (rect.minY - eye.y) * k, t = (rect.maxY - eye.y) * k
        let projection = simd_float4x4(
            SIMD4(2 * near / (r - l), 0, 0, 0),
            SIMD4(0, 2 * near / (t - b), 0, 0),
            SIMD4((r + l) / (r - l), (t + b) / (t - b), far / (near - far), -1),
            SIMD4(0, 0, near * far / (near - far), 0))
        return projection * translation(-eye)
    }

    /// The shadow map's projection: parallel light from `direction` (to
    /// the light) over `rect`, for everything between z = −1 and z = 2.
    static func sun(rect: ShelfWindow, direction: SIMD3<Float>) -> simd_float4x4 {
        let f = simd_normalize(direction)
        let r = simd_normalize(simd_cross(SIMD3(0, 1, 0), f))
        let u = simd_cross(f, r)
        let centre = SIMD3((rect.minX + rect.maxX) / 2, (rect.minY + rect.maxY) / 2, 0)
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
                for z in [Float(-1), 0.6] {
                    let p = SIMD3(x, y, z) - centre
                    let q = SIMD3(simd_dot(p, r), simd_dot(p, u), simd_dot(p, f))
                    lo = simd_min(lo, q)
                    hi = simd_max(hi, q)
                }
            }
        }
        hi.z += 2.5
        let view = simd_float4x4(SIMD4(r.x, u.x, f.x, 0), SIMD4(r.y, u.y, f.y, 0),
                                 SIMD4(r.z, u.z, f.z, 0), SIMD4(0, 0, 0, 1))
            * translation(-centre)
        let s = SIMD3(2 / (hi.x - lo.x), 2 / (hi.y - lo.y), -1 / (hi.z - lo.z))
        let ortho = simd_float4x4(
            SIMD4(s.x, 0, 0, 0), SIMD4(0, s.y, 0, 0), SIMD4(0, 0, s.z, 0),
            SIMD4(-(hi.x + lo.x) / 2 * s.x, -(hi.y + lo.y) / 2 * s.y, -hi.z * s.z, 1))
        return ortho * view
    }

    static func smooth(_ t: Float) -> Float {
        let x = min(max(t, 0), 1)
        return x * x * (3 - 2 * x)
    }

    /// `smooth` over the part of a timeline between `a` and `b`.
    static func phase(_ t: Float, _ a: Float, _ b: Float) -> Float { smooth((t - a) / (b - a)) }

    static func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }

    static func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
        a + (b - a) * t
    }

    /// Frame-rate independent approach of `value` to `target`.
    static func ease(_ value: Float, to target: Float, rate: Float, dt: Float) -> Float {
        target + (value - target) * exp(-rate * dt)
    }
}

/// A room of its own size inside the room: a small bookcase is built in
/// the same units as a real one and stands in the world through this.
struct ShelfSpace: Equatable {
    var origin: SIMD3<Float>
    var scale: Float

    static let room = ShelfSpace()

    var vector: SIMD4<Float> { SIMD4(origin, scale) }

    func model(_ m: simd_float4x4) -> simd_float4x4 {
        guard scale != 1 || origin != .zero else { return m }
        let at = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        return simd_float4x4(m.columns.0 * scale, m.columns.1 * scale, m.columns.2 * scale,
                             SIMD4(origin + at * scale, 1))
    }

    /// The space in which `inner` (its own units) fills `outer` (world).
    init(showing inner: ShelfWindow, in outer: ShelfWindow) {
        scale = outer.width / max(inner.width, 0.001)
        origin = SIMD3(outer.minX - inner.minX * scale, outer.maxY - inner.maxY * scale, 0)
    }

    init(origin: SIMD3<Float> = .zero, scale: Float = 1) {
        self.origin = origin
        self.scale = scale
    }

    func mixed(with o: ShelfSpace, _ t: Float) -> ShelfSpace {
        ShelfSpace(origin: ShelfMath.mix(origin, o.origin, t), scale: ShelfMath.mix(scale, o.scale, t))
    }

    /// The space of a bookcase standing in this one, `shift` off its slot.
    func space(of mini: ShelfMiniature, shift: SIMD3<Float>) -> ShelfSpace {
        ShelfSpace(origin: origin + (SIMD3(Float(mini.x), -Float(mini.y), 0) + shift) * scale,
                   scale: scale * Float(mini.scale))
    }
}

/// The part of the plane z = 0 the view shows (world: y up).
struct ShelfWindow: Equatable {
    var minX, maxX, minY, maxY: Float

    var width: Float { maxX - minX }
    var height: Float { maxY - minY }
    var midX: Float { (minX + maxX) / 2 }
    var midY: Float { (minY + maxY) / 2 }

    init(minX: Float, maxX: Float, minY: Float, maxY: Float) {
        self.minX = minX
        self.maxX = maxX
        self.minY = minY
        self.maxY = maxY
    }

    /// Layout units run down, the world's y up.
    init(_ r: ShelfRect) {
        self.init(minX: Float(r.x), maxX: Float(r.maxX), minY: -Float(r.maxY), maxY: -Float(r.y))
    }

    /// Walks up to `o` at an even pace: by the same factor every moment.
    func approaching(_ o: ShelfWindow, _ t: Float) -> ShelfWindow {
        guard t > 0, t < 1, width > 0, o.width > 0, abs(width - o.width) > 0.001 else {
            return mixed(with: o, min(max(t, 0), 1))
        }
        let now = width * pow(o.width / width, t)
        return mixed(with: o, (width - now) / (width - o.width))
    }

    func mixed(with o: ShelfWindow, _ t: Float) -> ShelfWindow {
        ShelfWindow(minX: ShelfMath.mix(minX, o.minX, t), maxX: ShelfMath.mix(maxX, o.maxX, t),
                    minY: ShelfMath.mix(minY, o.minY, t), maxY: ShelfMath.mix(maxY, o.maxY, t))
    }

    /// Scaled about (x, y).
    func scaled(_ s: Float, x: Float, y: Float) -> ShelfWindow {
        ShelfWindow(minX: x + (minX - x) * s, maxX: x + (maxX - x) * s,
                    minY: y + (minY - y) * s, maxY: y + (maxY - y) * s)
    }

    func inset(by d: Float) -> ShelfWindow {
        ShelfWindow(minX: minX + d, maxX: maxX - d, minY: minY + d, maxY: maxY - d)
    }
}

/// A damped spring stepped at a fixed inner rate, so it behaves the same
/// at 30 and 120 frames a second.
struct ShelfSpring: Equatable {
    var value: Float
    var velocity: Float = 0

    init(_ value: Float) { self.value = value }

    func isResting(at target: Float) -> Bool {
        abs(value - target) < 0.0005 && abs(velocity) < 0.005
    }

    /// `response` ≈ seconds to get there; `damping` 1 = no overshoot.
    mutating func step(to target: Float, dt: Float, response: Float, damping: Float) {
        guard !isResting(at: target) else {
            value = target
            velocity = 0
            return
        }
        let omega = 2 * Float.pi / max(response, 0.01)
        var left = min(dt, 0.1)
        while left > 0 {
            let h = min(left, 1 / 240)
            velocity += (omega * omega * (target - value) - 2 * damping * omega * velocity) * h
            value += velocity * h
            left -= h
        }
    }
}
