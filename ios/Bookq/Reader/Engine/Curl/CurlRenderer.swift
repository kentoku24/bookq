import BookqCore
import CoreGraphics
import Foundation
import Metal

/// What every page curl on the device shares: the compiled shaders and the
/// curve of the bend. Built once, on whichever thread asks first.
///
/// `@unchecked`: Metal does not declare its buffers and textures Sendable;
/// these two are filled before anyone sees them and only read from then on.
final class CurlPipelines: @unchecked Sendable {
    static let pixelFormat = MTLPixelFormat.bgra8Unorm
    static let samples = 4

    /// The app's shaders on the device's GPU; nil when it cannot run them,
    /// and the reader keeps sliding. The first use compiles them for the
    /// GPU: touch it off the main thread before a turn needs it.
    static let shared: CurlPipelines? = {
        guard let device = MTLCreateSystemDefaultDevice(),
              let library = device.makeDefaultLibrary() else { return nil }
        return CurlPipelines(device: device, library: library)
    }()

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    fileprivate let page: any MTLRenderPipelineState
    fileprivate let sheet: any MTLRenderPipelineState
    fileprivate let bend: any MTLBuffer
    fileprivate let bendCount: Int
    /// Bound where a print has no bitmap: a texture argument is never empty.
    fileprivate let blank: any MTLTexture

    init?(device: any MTLDevice, library: any MTLLibrary) {
        guard device.supportsTextureSampleCount(Self.samples),
              let queue = device.makeCommandQueue() else { return nil }
        func pipeline(_ vertex: String, _ fragment: String) -> (any MTLRenderPipelineState)? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
            descriptor.rasterSampleCount = Self.samples
            guard descriptor.vertexFunction != nil, descriptor.fragmentFunction != nil
            else { return nil }
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        let table = PaperBend.standard.samples.map {
            SIMD4<Float>(Float($0.across), Float($0.height), Float($0.angle), 0)
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.pixelFormat, width: 1, height: 1, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let page = pipeline("curlPageVertex", "curlPageFragment"),
              let sheet = pipeline("curlSheetVertex", "curlSheetFragment"),
              let bend = device.makeBuffer(bytes: table,
                                           length: MemoryLayout<SIMD4<Float>>.stride * table.count),
              let blank = device.makeTexture(descriptor: descriptor) else { return nil }
        var white = UInt32.max
        blank.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &white,
                      bytesPerRow: 4)
        queue.label = "page curl"
        self.device = device
        self.queue = queue
        self.page = page
        self.sheet = sheet
        self.bend = bend
        bendCount = table.count - 1
        self.blank = blank
    }
}

/// Draws a `CurlScene`. Knows nothing about the book, and uses no UIKit, so
/// the same code draws in tests and into images.
///
/// One render pass, back to front, no depth buffer: the pages lying open,
/// then the faces still turned to the side the sheets leave (the sheet that
/// left last lies lowest there), then the faces turned to the side they come
/// down on (there it lies on top). Sheets pressed together would flicker in
/// a depth buffer; the order says which is on top exactly.
final class CurlRenderer {
    /// Most sheets one frame can hold (`CurlBook` keeps fewer).
    static let maxLeaves = 8

    let pipelines: CurlPipelines
    private var multisample: (any MTLTexture)?

    init(pipelines: CurlPipelines) {
        self.pipelines = pipelines
    }

    /// Encodes `scene` into `target`, which it fills completely.
    func draw(_ scene: CurlScene, into target: any MTLTexture,
              with commands: any MTLCommandBuffer) {
        guard let samples = multisampleTexture(width: target.width, height: target.height)
        else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = samples
        pass.colorAttachments[0].resolveTexture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(scene.background.red), green: Double(scene.background.green),
            blue: Double(scene.background.blue), alpha: 1)
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        defer { encoder.endEncoding() }

        let leaves = Array(scene.leaves.prefix(Self.maxLeaves))
        var frame = Frame(scene, leafCount: leaves.count, bendCount: pipelines.bendCount)
        let shapes = leaves.map { LeafShape($0, in: scene) }
        let meshes = leaves.map { leaf in
            leaf.pose.fold.strip(of: leaf.pose.sheet).map { SIMD2<Float>($0) }
        }
        encoder.setVertexBytes(&frame, length: MemoryLayout<Frame>.stride, index: 1)
        encoder.setVertexBuffer(pipelines.bend, offset: 0, index: 3)
        encoder.setFragmentBytes(&frame, length: MemoryLayout<Frame>.stride, index: 1)
        encoder.setFragmentBytes(shapes.isEmpty ? [LeafShape()] : shapes,
                                 length: MemoryLayout<LeafShape>.stride * max(shapes.count, 1), index: 2)
        encoder.setFragmentBuffer(pipelines.bend, offset: 0, index: 3)

        encoder.setRenderPipelineState(pipelines.page)
        // Shadows also fall on what is around the pages, unless it is black.
        if scene.background != .black, !leaves.isEmpty {
            let screen = CGRect(origin: .zero, size: scene.size)
            draw(.init(frame: screen, shown: screen, print: .colour(scene.background)),
                 with: encoder)
        }
        for page in scene.pages { draw(page, with: encoder) }

        guard !leaves.isEmpty else { return }
        encoder.setRenderPipelineState(pipelines.sheet)
        // In a right-to-left book the sheet's u axis points left.
        encoder.setFrontFacing(scene.direction == .rightToLeft ? .clockwise : .counterClockwise)
        encoder.setCullMode(.back)
        for i in leaves.indices.reversed() {
            draw(leaves[i], shapes[i], meshes[i], index: i, isBack: false, with: encoder)
        }
        encoder.setCullMode(.front)
        for i in leaves.indices {
            draw(leaves[i], shapes[i], meshes[i], index: i, isBack: true, with: encoder)
        }
    }

    private func draw(_ page: CurlScene.Page, with encoder: any MTLRenderCommandEncoder) {
        var data = PageShape(page)
        encoder.setVertexBytes(&data, length: MemoryLayout<PageShape>.stride, index: 0)
        encoder.setFragmentBytes(&data, length: MemoryLayout<PageShape>.stride, index: 0)
        encoder.setFragmentTexture(page.print.texture ?? pipelines.blank, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func draw(_ leaf: CurlScene.Leaf, _ shape: LeafShape, _ points: [SIMD2<Float>],
                      index: Int, isBack: Bool, with encoder: any MTLRenderCommandEncoder) {
        guard points.count >= 4 else { return }
        var shape = shape
        var face = Face(leaf, index: index, isBack: isBack)
        // At most 2 × 69 points: under the 4 KB a command may carry itself.
        encoder.setVertexBytes(points, length: MemoryLayout<SIMD2<Float>>.stride * points.count,
                               index: 0)
        encoder.setVertexBytes(&shape, length: MemoryLayout<LeafShape>.stride, index: 2)
        encoder.setFragmentBytes(&face, length: MemoryLayout<Face>.stride, index: 0)
        // A blank back shows the front through the paper.
        let print = isBack ? leaf.back ?? leaf.front : leaf.front
        encoder.setFragmentTexture(print.texture ?? pipelines.blank, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: points.count)
    }

    /// Only ever lives in tile memory on a device: resolved, never stored.
    private func multisampleTexture(width: Int, height: Int) -> (any MTLTexture)? {
        if let multisample, multisample.width == width, multisample.height == height {
            return multisample
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: CurlPipelines.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.textureType = .type2DMultisample
        descriptor.sampleCount = CurlPipelines.samples
        descriptor.usage = .renderTarget
        #if targetEnvironment(simulator)
        descriptor.storageMode = .private
        #else
        descriptor.storageMode = .memoryless
        #endif
        multisample = pipelines.device.makeTexture(descriptor: descriptor)
        return multisample
    }
}

private extension CurlScene.Print {
    var texture: (any MTLTexture)? {
        if case .picture(let texture) = self { return texture }
        return nil
    }

    var colour: SIMD4<Float> {
        if case .colour(let colour) = self { return colour.vector }
        return .zero
    }

    /// The bitmap's size inside a page of this shape, as a share of it: a
    /// page laid out before its real shape was known letterboxes the bitmap
    /// (`scaleAspectFit`). Rounded pixel sizes are no such difference.
    func fit(width: Double, height: Double) -> SIMD2<Float> {
        guard let texture, width > 0, height > 0 else { return SIMD2(1, 1) }
        let ratio = Double(texture.width) / Double(texture.height) / (width / height)
        if abs(ratio - 1) <= PageRenderer.shapeTolerance { return SIMD2(1, 1) }
        return ratio > 1 ? SIMD2(1, Float(1 / ratio)) : SIMD2(Float(ratio), 1)
    }
}

// MARK: - What the shaders read (PageCurl.metal)

private struct Frame {
    var paper: SIMD4<Float>
    var background: SIMD4<Float>
    var screen: SIMD2<Float>
    var light: SIMD2<Float>
    var towards: Float
    var eye: Float
    var leafCount: Int32
    var bendCount: Int32

    init(_ scene: CurlScene, leafCount: Int, bendCount: Int) {
        let rightToLeft = scene.direction == .rightToLeft
        paper = scene.paper.vector
        background = scene.background.vector
        screen = SIMD2(Float(scene.size.width), Float(scene.size.height))
        // From above and from the side the pages go to, so the page that
        // comes up is the one in shadow.
        light = SIMD2(rightToLeft ? 0.35 : -0.35, -0.25)
        towards = rightToLeft ? -1 : 1
        eye = 2.6 * Float(max(scene.size.width, scene.size.height))
        self.leafCount = Int32(leafCount)
        self.bendCount = Int32(bendCount)
    }
}

private struct LeafShape {
    var normal = SIMD2<Float>(1, 0)
    var size = SIMD2<Float>(1, 1)
    var origin = SIMD2<Float>(0, 0)
    var offset: Float = 0
    var bend: Float = 0
    var relief: Float = 0
    var height: Float = 0
    var margin: Float = 0
    var pad: Float = 0

    init() {}

    init(_ leaf: CurlScene.Leaf, in scene: CurlScene) {
        let sheet = leaf.pose.sheet, fold = leaf.pose.fold
        normal = SIMD2(fold.normal)
        size = SIMD2(Float(sheet.width), Float(sheet.height))
        origin = SIMD2(Float(scene.screenX(ofSpine: scene.spine)), Float(leaf.pose.top))
        offset = Float(fold.offset)
        bend = Float(fold.bend)
        height = Float(fold.height)
        margin = Float(sheet.margin)
        // Light and shadow come in over the first points of lift: a sheet
        // about to lie down must look as it will at rest.
        let lift = max(fold.place([sheet.width, 0]).z, fold.place([sheet.width, sheet.height]).z)
        relief = Float(min(lift / 12, 1))
    }
}

private struct PageShape {
    var shown: SIMD4<Float>
    var whole: SIMD4<Float>
    var colour: SIMD4<Float>
    var fit: SIMD2<Float>
    var kind: Int32
    var pad: Int32 = 0

    init(_ page: CurlScene.Page) {
        func corners(_ r: CGRect) -> SIMD4<Float> {
            SIMD4(Float(r.minX), Float(r.minY), Float(r.maxX), Float(r.maxY))
        }
        shown = corners(page.shown)
        whole = corners(page.frame)
        colour = page.print.colour
        fit = page.print.fit(width: Double(page.frame.width), height: Double(page.frame.height))
        kind = page.print.texture == nil ? 2 : 1
    }
}

private struct Face {
    var colour: SIMD4<Float>
    var fit: SIMD2<Float>
    var kind: Int32
    var leftAtSpine: Int32
    var index: Int32
    var isBack: Int32

    init(_ leaf: CurlScene.Leaf, index: Int, isBack: Bool) {
        let isBlank = isBack && leaf.back == nil
        let page = isBack ? leaf.layout.back ?? leaf.layout.front : leaf.layout.front
        let print = isBack ? leaf.back ?? leaf.front : leaf.front
        colour = print.colour
        fit = print.fit(width: page.width, height: page.height)
        kind = isBlank ? 0 : print.texture == nil ? 2 : 1
        leftAtSpine = page.leftAtSpine ? 1 : 0
        self.index = Int32(index)
        self.isBack = isBack ? 1 : 0
    }
}
