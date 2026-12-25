import BookqCore
import Metal
import simd
import UIKit

/// Covers and painted text as textures. Covers come through
/// `ImagePipeline` like every other image (memory → downloaded → disk →
/// network) and are kept here only as GPU copies, least recently drawn
/// out first.
@MainActor
final class ShelfTextures {
    struct Cover {
        let texture: MTLTexture
        /// The cover's own colour (linear) — boards, spines, placeholder.
        let tint: SIMD3<Float>
        let bucket: Int
        fileprivate(set) var usedAt: UInt64
        /// When it first could be drawn; the art fades in from there.
        let arrivedAt: CFTimeInterval
        /// 0 = the whole texture, 1…9 = that cell of a 3 × 3 sheet.
        fileprivate(set) var cell = 0
        /// A sheet's nine colours.
        fileprivate(set) var tints: [SIMD3<Float>] = []
        var bytes: Int { texture.width * texture.height * 16 / 3 / (cell > 0 ? 9 : 1) }

        /// One cover of a sheet (0…8), as good as a cover of its own size.
        func cover(at n: Int) -> Cover {
            Cover(texture: texture, tint: tints.indices.contains(n) ? tints[n] : tint,
                  bucket: bucket / 3, usedAt: usedAt, arrivedAt: arrivedAt, cell: n + 1)
        }
    }

    struct Text {
        let texture: MTLTexture
        fileprivate(set) var usedAt: UInt64
    }

    /// Text on wood: a title with an optional second part.
    struct TextRequest: Hashable, Sendable {
        enum Style: Hashable, Sendable {
            /// Under a book: title, then a quieter line.
            case label
            /// A sign: title at the left, the rest at the right.
            case sign
        }
        var style: Style
        var title: String
        var detail: String?
        /// Box and font size in pixels.
        var width: Int
        var height: Int
        var fontPixels: Int
    }

    private let gpu: ShelfGPU.Pipelines
    private var covers: [String: Cover] = [:]
    private var loads: [String: (bucket: Int, task: Task<Void, Never>)] = [:]
    /// When a cover may be asked for again after it failed.
    private var retryAt: [String: CFTimeInterval] = [:]
    private var texts: [TextRequest: Text] = [:]
    private var drawing: Set<TextRequest> = []
    private var frame: UInt64 = 0
    /// Something new can be drawn.
    var changed: () -> Void = {}

    static let coverBudget = 120 * 1024 * 1024
    static let textLimit = 320
    static let retryDelay: CFTimeInterval = 4

    init(gpu: ShelfGPU.Pipelines) { self.gpu = gpu }

    /// Work still under way — a test (and the idle timer) waits for it.
    var isLoading: Bool { !loads.isEmpty || !drawing.isEmpty }

    func beginFrame() { frame &+= 1 }

    // MARK: - Covers

    /// The `/thumb` bucket whose texture is sharp at `pixels` wide.
    static func bucket(pixels: CGFloat) -> Int { ThumbWidth.bucket(points: pixels, scale: 1) }

    /// The best texture there is now for `key`; a missing or too small one
    /// is asked for.
    /// `sheet`: nine covers in one picture (`/thumb-sprite`).
    func cover(key: String, bucket: Int, priority: ImagePriority = .normal, sheet: Bool = false,
               url: (Int) -> URL?) -> Cover? {
        if var hit = covers[key] {
            hit.usedAt = frame
            covers[key] = hit
            if hit.bucket < bucket {
                load(key, bucket: bucket, priority: priority, sheet: sheet, url: url)
            }
            return hit
        }
        load(key, bucket: bucket, priority: priority, sheet: sheet, url: url)
        return nil
    }

    /// The cover if it is here, without asking for it.
    func present(_ key: String) -> Cover? { covers[key] }

    /// Asked for and refused, not long ago.
    func hasFailed(_ key: String) -> Bool { retryAt[key] != nil }

    /// Covers and texts another room has already drawn.
    func adopt(covers new: [String: Cover], texts newTexts: [TextRequest: Text]) {
        covers.merge(new) { mine, _ in mine }
        texts.merge(newTexts) { mine, _ in mine }
    }

    /// Every text painted here (the next room paints many of the same).
    var paintedTexts: [TextRequest: Text] { texts }

    private func load(_ key: String, bucket: Int, priority: ImagePriority, sheet: Bool,
                      url: (Int) -> URL?) {
        if let running = loads[key], running.bucket >= bucket { return }
        if let at = retryAt[key], CACurrentMediaTime() < at { return }
        guard let url = url(bucket) else { return }
        loads[key]?.task.cancel()
        // 2:3, at most the bucket wide — the server never sends more (a
        // sheet is a fifth wider).
        let width = min(sheet ? bucket * 6 / 5 : bucket, 768), height = width * 3 / 2
        let request = ImageRequest(url: url, target: .fit(width: width, height: height))
        let gpu = gpu
        loads[key] = (bucket, Task { [weak self] in
            do {
                let image = try await ImagePipeline.shared.image(request, priority: priority)
                let made = await Task.detached(priority: .userInitiated) {
                    Self.makeCover(image, width: width, height: height, sheet: sheet, gpu: gpu)
                }.value
                try Task.checkCancellation()
                self?.finish(key, bucket: bucket, made: made)
            } catch {
                self?.fail(key, bucket: bucket, cancelled: Task.isCancelled)
            }
        })
    }

    private func finish(_ key: String, bucket: Int, made: MadeCover?) {
        guard loads[key]?.bucket == bucket else { return }
        loads[key] = nil
        guard let made else {
            retryAt[key] = CACurrentMediaTime() + Self.retryDelay
            return
        }
        retryAt[key] = nil
        covers[key] = Cover(texture: made.texture, tint: made.tint, bucket: bucket, usedAt: frame,
                            arrivedAt: covers[key]?.arrivedAt ?? CACurrentMediaTime(),
                            tints: made.tints)
        trimCovers()
        changed()
    }

    private func fail(_ key: String, bucket: Int, cancelled: Bool) {
        guard loads[key]?.bucket == bucket else { return }
        loads[key] = nil
        if !cancelled { retryAt[key] = CACurrentMediaTime() + Self.retryDelay }
    }

    /// Loads nobody looks at any more are dropped.
    func keepLoads(_ wanted: Set<String>) {
        for (key, load) in loads where !wanted.contains(key) {
            load.task.cancel()
            loads[key] = nil
        }
    }

    /// Connectivity came back or the user pulled to refresh.
    func retryFailed() { retryAt = [:] }

    private func trimCovers() { trim(to: Self.coverBudget, sparing: 2) }

    /// Drops covers, least recently drawn first, down to `budget` bytes —
    /// never those drawn in the last `sparing` frames.
    func trim(to budget: Int, sparing: UInt64 = 1) {
        var total = covers.values.reduce(0) { $0 + $1.bytes }
        guard total > budget else { return }
        for (key, cover) in covers.sorted(by: { $0.value.usedAt < $1.value.usedAt }) {
            guard total > budget, cover.usedAt + sparing < frame else { break }
            total -= cover.bytes
            covers[key] = nil
        }
    }

    func releaseAll() {
        keepLoads([])
        covers = [:]
        dropTexts()
    }

    func dropTexts() { texts = [:] }

    private struct MadeCover: @unchecked Sendable {
        let texture: MTLTexture
        let tint: SIMD3<Float>
        let tints: [SIMD3<Float>]
    }

    /// Draws the image into a 2:3 bitmap (filling it, like the grid's
    /// covers) and uploads that.
    private nonisolated static func makeCover(_ image: DecodedImage, width: Int, height: Int, sheet: Bool,
                                              gpu: ShelfGPU.Pipelines) -> MadeCover? {
        guard let source = image.image.cgImage, source.width > 0, source.height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        func context(_ w: Int, _ h: Int) -> CGContext? {
            CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: space, bitmapInfo: info)
        }
        func fill(_ c: CGContext, _ image: CGImage) {
            c.interpolationQuality = .high
            let w = CGFloat(c.width), h = CGFloat(c.height)
            let s = max(w / CGFloat(image.width), h / CGFloat(image.height))
            let iw = CGFloat(image.width) * s, ih = CGFloat(image.height) * s
            c.draw(image, in: CGRect(x: (w - iw) / 2, y: (h - ih) / 2, width: iw, height: ih))
        }
        guard let c = context(width, height) else { return nil }
        fill(c, source)
        guard let texture = ShelfGPU.upload(c, format: ShelfGPU.screenFormat, device: gpu.device,
                                            queue: gpu.queue) else { return nil }
        // The tint: an average weighted toward the vivid pixels, so a
        // cover with a white border does not get a grey spine.
        guard let small = context(sheet ? 36 : 12, sheet ? 54 : 18) else { return nil }
        fill(small, source)
        let tints = sheet ? (0..<9).map { tint(of: small, x: $0 % 3 * 12, y: $0 / 3 * 18) } : []
        return MadeCover(texture: texture, tint: tints.first ?? tint(of: small), tints: tints)
    }

    /// The colour of the 12 × 18 pixels at (x, y).
    nonisolated static func tint(of context: CGContext, x left: Int = 0, y top: Int = 0) -> SIMD3<Float> {
        guard let data = context.data else { return SIMD3(0.2, 0.18, 0.16) }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var sum = SIMD3<Float>(), weight: Float = 0
        for y in top..<min(top + 18, context.height) {
            for x in left..<min(left + 12, context.width) {
                let o = y * context.bytesPerRow + x * 4
                let c = SIMD3(linear(bytes[o + 2]), linear(bytes[o + 1]), linear(bytes[o]))
                let w = 0.04 + (c.max() - c.min())
                sum += c * w
                weight += w
            }
        }
        // Dark enough to look like dyed cloth next to the art.
        let c = sum / max(weight, 0.001)
        return simd_clamp(c * 0.72, SIMD3(repeating: 0.015), SIMD3(repeating: 0.5))
    }

    private nonisolated static func linear(_ byte: UInt8) -> Float {
        let v = Float(byte) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    // MARK: - Text

    /// The painted text, or nil while it is being drawn.
    func text(_ request: TextRequest) -> MTLTexture? {
        if var hit = texts[request] {
            hit.usedAt = frame
            texts[request] = hit
            return hit.texture
        }
        guard request.width > 0, request.height > 0, drawing.insert(request).inserted else {
            return nil
        }
        let gpu = gpu
        Task { [weak self] in
            let box = await Task.detached(priority: .userInitiated) {
                TextureBox(texture: Self.draw(request, gpu: gpu))
            }.value
            guard let self else { return }
            self.drawing.remove(request)
            guard let texture = box.texture else { return }
            self.texts[request] = Text(texture: texture, usedAt: self.frame)
            self.trimTexts()
            self.changed()
        }
        return nil
    }

    private struct TextureBox: @unchecked Sendable { let texture: MTLTexture? }

    private func trimTexts() {
        guard texts.count > Self.textLimit else { return }
        for (key, text) in texts.sorted(by: { $0.value.usedAt < $1.value.usedAt })
            .prefix(texts.count - Self.textLimit) where text.usedAt + 2 < frame {
            texts[key] = nil
        }
    }

    /// White text on black, one byte a pixel: coverage × strength.
    private nonisolated static func draw(_ r: TextRequest, gpu: ShelfGPU.Pipelines) -> MTLTexture? {
        guard let c = CGContext(data: nil, width: r.width, height: r.height, bitsPerComponent: 8,
                                bytesPerRow: r.width, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        c.translateBy(x: 0, y: CGFloat(r.height))
        c.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(c)
        defer { UIGraphicsPopContext() }
        let width = CGFloat(r.width), height = CGFloat(r.height), size = CGFloat(r.fontPixels)
        func attributed(_ s: String, _ size: CGFloat, _ weight: UIFont.Weight, _ white: CGFloat,
                        lines: Int, align: NSTextAlignment = .left) -> NSAttributedString {
            let p = NSMutableParagraphStyle()
            p.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
            p.lineBreakStrategy = .pushOut
            p.alignment = align
            p.maximumLineHeight = (size * 1.2).rounded()
            p.minimumLineHeight = p.maximumLineHeight
            return NSAttributedString(string: s, attributes: [
                .font: UIFont.systemFont(ofSize: size, weight: weight),
                .foregroundColor: UIColor(white: white, alpha: 1), .paragraphStyle: p])
        }
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        let line = (size * 1.2).rounded()
        switch r.style {
        case .label:
            let titleLines = r.detail == nil ? 2 : 1
            attributed(r.title, size, .semibold, 1, lines: titleLines)
                .draw(with: CGRect(x: 0, y: 0, width: width, height: line * CGFloat(titleLines)),
                      options: options, context: nil)
            if let detail = r.detail {
                attributed(detail, (size * 0.9).rounded(), .regular, 0.66, lines: 1)
                    .draw(with: CGRect(x: 0, y: line, width: width, height: line),
                          options: options, context: nil)
            }
        case .sign:
            let y = (height - line) / 2
            var room = width
            if let detail = r.detail {
                let small = (size * 0.72).rounded()
                let text = attributed(detail, small, .medium, 0.66, lines: 1, align: .right)
                let w = min(ceil(text.size().width), width * 0.6)
                text.draw(with: CGRect(x: width - w, y: y + (line - small * 1.2) * 0.62,
                                       width: w, height: small * 1.3),
                          options: options, context: nil)
                room -= w + size * 0.5
            }
            attributed(r.title, size, .bold, 1, lines: 1)
                .draw(with: CGRect(x: 0, y: y, width: room, height: line * 1.1),
                      options: options, context: nil)
        }
        return ShelfGPU.upload(c, format: .r8Unorm, device: gpu.device, queue: gpu.queue)
    }
}
