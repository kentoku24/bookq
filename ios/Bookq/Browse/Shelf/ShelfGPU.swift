import Combine
import CoreText
import Metal
import QuartzCore
import simd
import UIKit

/// One box, title or badge. Mirrors `Instance` in ShelfShaders.
struct ShelfInstance {
    /// Rotation, translation and the space's scale; `size` is the box in
    /// the space's own units.
    var model: simd_float4x4
    var color: SIMD4<Float>
    var row: SIMD4<Float>
    /// w: the material; + 100 = stays bright while the rest is dimmed,
    /// + 1000 × the columns of the bookcase.
    var size: SIMD4<Float>
    var extra: SIMD4<Float>
    /// The room it stands in (`ShelfSpace`): origin and scale.
    var space = SIMD4<Float>(0, 0, 0, 1)
}

enum ShelfMaterial: Float {
    case wood = 0, wall, floor, cover, pages, cloth, light, spine, ribbon, post
}

/// Mirrors `Uniforms`.
struct ShelfUniforms {
    var viewProj: simd_float4x4
    var lightProj: simd_float4x4
    var eye: SIMD4<Float>
    var light: SIMD4<Float>
    var room: SIMD4<Float>
    var look: SIMD4<Float>
}

/// Mirrors `Post`.
struct ShelfPost {
    var fade: SIMD4<Float>
    var look: SIMD4<Float>
}

/// Everything on the GPU that does not depend on which level is shown:
/// device, compiled shaders, the wood and number textures, render targets.
/// One per process; the shaders compile in the background at first use.
@MainActor
final class ShelfGPU: ObservableObject {
    enum State { case idle, compiling, ready, unavailable }

    static let shared = ShelfGPU()

    @Published private(set) var state: State = .idle
    /// Why the shelf cannot be drawn (`.unavailable`), for the log.
    private(set) var failure: String?

    private(set) var pipelines: Pipelines?

    /// Compiled once, read from the main actor only. Metal's objects are
    /// safe to hand between threads.
    struct Pipelines: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let box, text, badge, bar, dust, shadow: MTLRenderPipelineState
        let bright, down, up, final: MTLRenderPipelineState
        let write, test: MTLDepthStencilState
        let wood, numbers, white: MTLTexture
    }

    nonisolated static let hdrFormat = MTLPixelFormat.rg11b10Float
    nonisolated static let screenFormat = MTLPixelFormat.bgra8Unorm_srgb
    nonisolated static let depthFormat = MTLPixelFormat.depth32Float
    nonisolated static let samples = 4
    nonisolated static let shadowSize = 2048

    /// Starts compiling (once). `state` says when it is done.
    func prepare() {
        guard state == .idle else { return }
        state = .compiling
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Pipelines, any Error> in
                Result { try Self.build() }
            }.value
            switch result {
            case .success(let built):
                pipelines = built
                state = .ready
            case .failure(let error):
                failure = "\(error)"
                print("[bookq] shelf: Metal unavailable — \(error)")
                state = .unavailable
            }
        }
    }

    struct Unavailable: Error, CustomStringConvertible {
        let description: String
    }

    nonisolated static func build() throws -> Pipelines {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw Unavailable(description: "no Metal device")
        }
        guard let queue = device.makeCommandQueue() else {
            throw Unavailable(description: "no command queue")
        }
        queue.label = "shelf"
        let library = try device.makeLibrary(source: ShelfShaders.source, options: nil)
        func function(_ name: String) throws -> MTLFunction {
            guard let f = library.makeFunction(name: name) else {
                throw Unavailable(description: "missing shader \(name)")
            }
            return f
        }
        enum Blend { case off, over, add }
        func pipeline(_ label: String, _ vertex: String, _ fragment: String?,
                      format: MTLPixelFormat, depth: Bool, samples: Int,
                      blend: Blend) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.label = label
            d.vertexFunction = try function(vertex)
            d.fragmentFunction = try fragment.map(function)
            d.rasterSampleCount = samples
            if depth { d.depthAttachmentPixelFormat = depthFormat }
            if fragment != nil {
                let c = d.colorAttachments[0]!
                c.pixelFormat = format
                if blend != .off {
                    c.isBlendingEnabled = true
                    c.sourceRGBBlendFactor = .one
                    c.sourceAlphaBlendFactor = .one
                    let to: MTLBlendFactor = blend == .add ? .one : .oneMinusSourceAlpha
                    c.destinationRGBBlendFactor = to
                    c.destinationAlphaBlendFactor = to
                }
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }
        func scene(_ label: String, _ vertex: String, _ fragment: String,
                   _ blend: Blend) throws -> MTLRenderPipelineState {
            try pipeline(label, vertex, fragment, format: hdrFormat, depth: true,
                         samples: samples, blend: blend)
        }
        func full(_ fragment: String, _ format: MTLPixelFormat,
                  _ blend: Blend = .off) throws -> MTLRenderPipelineState {
            try pipeline(fragment, "fullVertex", fragment, format: format, depth: false,
                         samples: 1, blend: blend)
        }
        func depthState(write: Bool) throws -> MTLDepthStencilState {
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = .lessEqual
            d.isDepthWriteEnabled = write
            guard let s = device.makeDepthStencilState(descriptor: d) else {
                throw Unavailable(description: "no depth state")
            }
            return s
        }
        return Pipelines(
            device: device, queue: queue,
            box: try scene("box", "boxVertex", "boxFragment", .off),
            text: try scene("text", "quadVertex", "textFragment", .over),
            badge: try scene("badge", "quadVertex", "badgeFragment", .over),
            bar: try scene("bar", "quadVertex", "barFragment", .off),
            dust: try scene("dust", "dustVertex", "dustFragment", .add),
            shadow: try pipeline("shadow", "shadowVertex", nil, format: .invalid, depth: true,
                                 samples: 1, blend: .off),
            bright: try full("brightFragment", hdrFormat),
            down: try full("downFragment", hdrFormat),
            up: try full("upFragment", hdrFormat, .add),
            final: try full("finalFragment", screenFormat),
            write: try depthState(write: true), test: try depthState(write: false),
            wood: try makeWood(device, queue,
                               device.makeComputePipelineState(function: function("woodKernel"))),
            numbers: try makeNumbers(device, queue),
            white: try makeWhite(device))
    }

    private nonisolated static func makeWood(_ device: MTLDevice, _ queue: MTLCommandQueue,
                                             _ kernel: MTLComputePipelineState) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 1024, height: 1024, mipmapped: true)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let texture = device.makeTexture(descriptor: d),
              let commands = queue.makeCommandBuffer(),
              let compute = commands.makeComputeCommandEncoder() else {
            throw Unavailable(description: "no wood texture")
        }
        texture.label = "wood"
        compute.setComputePipelineState(kernel)
        compute.setTexture(texture, index: 0)
        let w = kernel.threadExecutionWidth
        let h = kernel.maxTotalThreadsPerThreadgroup / w
        // Whole groups: the simulator has no non-uniform threadgroups.
        compute.dispatchThreadgroups(
            MTLSize(width: (1024 + w - 1) / w, height: (1024 + h - 1) / h, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        compute.endEncoding()
        let blit = commands.makeBlitCommandEncoder()
        blit?.generateMipmaps(for: texture)
        blit?.endEncoding()
        commands.commit()
        return texture
    }

    /// 0…99 in a 10 × 10 sheet — the volume numbers on the spines.
    private nonisolated static func makeNumbers(_ device: MTLDevice,
                                                _ queue: MTLCommandQueue) throws -> MTLTexture {
        let cell = 64, side = cell * 10
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            throw Unavailable(description: "no number sheet")
        }
        for n in 0..<100 {
            let size: CGFloat = n < 10 ? 46 : 38
            let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
                ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: "\(n)", attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                        CGColor(gray: 1, alpha: 1),
                ]))
            let box = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            context.textPosition = CGPoint(
                x: CGFloat(n % 10 * cell) + (CGFloat(cell) - box.width) / 2 - box.minX,
                y: CGFloat(side - (n / 10 + 1) * cell) + (CGFloat(cell) - box.height) / 2 - box.minY)
            CTLineDraw(line, context)
        }
        guard let texture = upload(context, format: .r8Unorm, device: device, queue: queue) else {
            throw Unavailable(description: "no number sheet")
        }
        texture.label = "numbers"
        return texture
    }

    private nonisolated static func makeWhite(_ device: MTLDevice) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                         width: 1, height: 1, mipmapped: false)
        guard let texture = device.makeTexture(descriptor: d) else {
            throw Unavailable(description: "no placeholder texture")
        }
        var pixel: UInt32 = 0xffff_ffff
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                        withBytes: &pixel, bytesPerRow: 4)
        return texture
    }

    /// A bitmap context's pixels as a mipmapped texture. Any thread.
    nonisolated static func upload(_ context: CGContext, format: MTLPixelFormat,
                                   device: MTLDevice, queue: MTLCommandQueue) -> MTLTexture? {
        guard let bytes = context.data else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: context.width, height: context.height, mipmapped: true)
        d.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: d) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, context.width, context.height),
                        mipmapLevel: 0, withBytes: bytes, bytesPerRow: context.bytesPerRow)
        guard texture.mipmapLevelCount > 1, let commands = queue.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder() else { return texture }
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        commands.commit()
        return texture
    }

    // MARK: - Render targets

    /// Shared by every shelf on the navigation stack: only the one in the
    /// window draws.
    struct Targets {
        let width, height: Int
        let color, depth, hdr, shadow: MTLTexture
        /// Half size, then halved again and again.
        let bloom: [MTLTexture]
    }

    private var targets: Targets?

    func targets(width: Int, height: Int) -> Targets? {
        if let targets, targets.width == width, targets.height == height { return targets }
        guard let device = pipelines?.device else { return nil }
        func make(_ format: MTLPixelFormat, _ w: Int, _ h: Int, samples: Int = 1,
                  usage: MTLTextureUsage, onTileOnly: Bool = false) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(w, 1),
                                                             height: max(h, 1), mipmapped: false)
            if samples > 1 {
                d.textureType = .type2DMultisample
                d.sampleCount = samples
            }
            d.usage = usage
            #if targetEnvironment(simulator)
            d.storageMode = .private   // no memoryless textures there
            #else
            d.storageMode = onTileOnly ? .memoryless : .private
            #endif
            return device.makeTexture(descriptor: d)
        }
        let keptShadow = targets?.shadow
        targets = nil   // free the old set before the new one is made
        guard let color = make(Self.hdrFormat, width, height, samples: Self.samples,
                               usage: .renderTarget, onTileOnly: true),
              let depth = make(Self.depthFormat, width, height, samples: Self.samples,
                               usage: .renderTarget, onTileOnly: true),
              let hdr = make(Self.hdrFormat, width, height, usage: [.renderTarget, .shaderRead]),
              let shadow = keptShadow ?? make(Self.depthFormat, Self.shadowSize, Self.shadowSize,
                                              usage: [.renderTarget, .shaderRead])
        else { return nil }
        var bloom: [MTLTexture] = []
        var w = width / 2, h = height / 2
        for _ in 0..<5 {
            guard let t = make(Self.hdrFormat, w, h, usage: [.renderTarget, .shaderRead])
            else { return nil }
            bloom.append(t)
            w /= 2
            h /= 2
        }
        let made = Targets(width: width, height: height, color: color, depth: depth, hdr: hdr,
                           shadow: shadow, bloom: bloom)
        targets = made
        return made
    }

    /// In the background nothing is drawn; the large textures go.
    func releaseTargets() { targets = nil }
}
