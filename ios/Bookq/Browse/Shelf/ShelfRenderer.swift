import BookqCore
import Metal
import QuartzCore
import simd

/// Where the viewer stands and what the final picture looks like.
struct ShelfCamera {
    var window: ShelfWindow
    var eye: SIMD3<Float>
    /// Dark around the book being opened, 0…1.
    var dim: Float = 0
    var fade = SIMD4<Float>(0, 0, 0, 0)
    /// Motes in the light, 0…1.
    var dust: Float = 0

    /// In front of the middle of `window`, `offset` to the side — and
    /// always above the floor: a low bookcase in a tall view has the
    /// middle under it, and from there the floor hides the books.
    static func eye(over window: ShelfWindow, offset: SIMD2<Float> = .zero, floorY: Float) -> SIMD3<Float> {
        SIMD3(window.midX + offset.x, max(window.midY + offset.y, floorY + 0.75),
              max(window.height * 1.02, 1.6))
    }
}

/// Encodes one frame: shadow map → room (HDR, 4× MSAA) → bloom → screen.
@MainActor
final class ShelfRenderer {
    /// How much of the effects the device is asked for.
    struct Quality: Equatable {
        /// Pixels rendered per screen pixel (each axis).
        var scale: CGFloat = 1
        var softShadows = true
        var bloom = true
        var dust = true
    }

    private let gpu: ShelfGPU
    private let pipelines: ShelfGPU.Pipelines
    var quality = Quality()
    /// GPU milliseconds of finished frames (main actor).
    var finished: (Double) -> Void = { _ in }

    private static let inFlight = 3
    private let slots = DispatchSemaphore(value: ShelfRenderer.inFlight)
    private var buffers: [MTLBuffer?] = Array(repeating: nil, count: ShelfRenderer.inFlight)
    private var turn = 0

    static let sun = simd_normalize(SIMD3<Float>(-0.38, 0.80, 0.95))

    init?(gpu: ShelfGPU) {
        guard let pipelines = gpu.pipelines else { return nil }
        self.gpu = gpu
        self.pipelines = pipelines
    }

    /// Draws into the layer's next drawable. False = not this time (the
    /// GPU is still busy with the previous frames, or no drawable).
    @discardableResult
    func draw(_ frame: ShelfFrame, camera: ShelfCamera, time: CFTimeInterval, floorY: Float,
              crownY: Float, to layer: CAMetalLayer) -> Bool {
        guard slots.wait(timeout: .now()) == .success else { return false }
        guard let drawable = layer.nextDrawable(),
              let commands = encode(frame, camera: camera, time: time, floorY: floorY,
                                    crownY: crownY, into: drawable.texture) else {
            slots.signal()
            return false
        }
        commands.present(drawable)
        commit(commands)
        return true
    }

    /// Draws into a texture and waits (tests).
    func draw(_ frame: ShelfFrame, camera: ShelfCamera, time: CFTimeInterval, floorY: Float,
              crownY: Float, into texture: MTLTexture) -> Bool {
        slots.wait()
        guard let commands = encode(frame, camera: camera, time: time, floorY: floorY,
                                    crownY: crownY, into: texture) else {
            slots.signal()
            return false
        }
        commit(commands)
        commands.waitUntilCompleted()
        return commands.status == .completed
    }

    private func commit(_ commands: MTLCommandBuffer) {
        let slots = slots
        commands.addCompletedHandler { [weak self] done in
            slots.signal()
            let ms = (done.gpuEndTime - done.gpuStartTime) * 1000
            Task { @MainActor in self?.finished(ms) }
        }
        commands.commit()
        turn = (turn + 1) % Self.inFlight
    }

    private func buffer(for count: Int) -> MTLBuffer? {
        let needed = max(count, 64) * MemoryLayout<ShelfInstance>.stride
        if let b = buffers[turn], b.length >= needed { return b }
        buffers[turn] = pipelines.device.makeBuffer(length: needed * 3 / 2, options: .storageModeShared)
        return buffers[turn]
    }

    private func encode(_ frame: ShelfFrame, camera: ShelfCamera, time: CFTimeInterval,
                        floorY: Float, crownY: Float, into output: MTLTexture) -> MTLCommandBuffer? {
        let width = max(Int(CGFloat(output.width) * quality.scale), 16)
        let height = max(Int(CGFloat(output.height) * quality.scale), 16)
        guard let targets = gpu.targets(width: width, height: height),
              let instances = buffer(for: frame.instanceCount),
              let commands = pipelines.queue.makeCommandBuffer() else { return nil }
        commands.label = "shelf"

        // One buffer: casters | covers | backdrop | texts | bars | badges.
        var offset = 0
        func put(_ list: [ShelfInstance]) -> UInt32 {
            let start = offset
            list.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                instances.contents().advanced(by: start * MemoryLayout<ShelfInstance>.stride)
                    .copyMemory(from: base, byteCount: bytes.count)
            }
            offset += list.count
            return UInt32(start)
        }
        let casters = put(frame.casters), covers = put(frame.covers)
        let backdrop = put(frame.backdrop), texts = put(frame.texts)
        let bars = put(frame.bars), badges = put(frame.badges)

        // The light covers what the screen shows and a little around it
        // (what stands outside can still throw a shadow in).
        let lit = camera.window.inset(by: -1.2)
        var uniforms = ShelfUniforms(
            viewProj: ShelfMath.window(rect: camera.window, eye: camera.eye),
            lightProj: ShelfMath.sun(rect: lit, direction: Self.sun),
            eye: SIMD4(camera.eye, Float(time.truncatingRemainder(dividingBy: 3600))),
            light: SIMD4(Self.sun, 1),
            room: SIMD4(floorY, crownY, Float(ShelfMetrics.bayInnerWidth(columns: 1)),
                        Float(ShelfMetrics.postWidth)),
            look: SIMD4(quality.softShadows ? 1 : 0, 1 / Float(ShelfGPU.shadowSize),
                        Float(height) / camera.window.height * camera.eye.z, camera.dim))
        let uniformsSize = MemoryLayout<ShelfUniforms>.stride

        encodeShadow(commands, targets, instances, &uniforms, casters: casters,
                     count: frame.casters.count + frame.covers.count)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targets.color
        pass.colorAttachments[0].resolveTexture = targets.hdr
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.006, green: 0.006, blue: 0.009, alpha: 1)
        pass.depthAttachment.texture = targets.depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard let e = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        e.label = "room"
        e.setFrontFacing(.counterClockwise)
        e.setVertexBuffer(instances, offset: 0, index: 0)
        e.setVertexBytes(&uniforms, length: uniformsSize, index: 1)
        e.setFragmentBuffer(instances, offset: 0, index: 0)
        e.setFragmentBytes(&uniforms, length: uniformsSize, index: 1)

        func draw(_ base: UInt32, _ count: Int, vertices: Int) {
            guard count > 0 else { return }
            var base = base
            e.setVertexBytes(&base, length: 4, index: 2)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices,
                             instanceCount: count)
        }
        // Books in front first, the room behind them last: hidden pixels
        // are then never shaded.
        e.setRenderPipelineState(pipelines.box)
        e.setDepthStencilState(pipelines.write)
        e.setCullMode(.back)
        e.setFragmentTexture(pipelines.wood, index: 0)
        e.setFragmentTexture(pipelines.numbers, index: 1)
        e.setFragmentTexture(targets.shadow, index: 2)
        // The covers of a small bookcase share one sheet: one draw.
        var first = 0
        while first < frame.coverTextures.count {
            let texture = frame.coverTextures[first]
            var end = first + 1
            while end < frame.coverTextures.count, frame.coverTextures[end] === texture { end += 1 }
            e.setFragmentTexture(texture ?? pipelines.white, index: 3)
            draw(covers + UInt32(first), end - first, vertices: 36)
            first = end
        }
        e.setFragmentTexture(pipelines.white, index: 3)
        draw(casters, frame.casters.count, vertices: 36)
        draw(backdrop, frame.backdrop.count, vertices: 36)

        e.setDepthStencilState(pipelines.test)
        e.setCullMode(.none)
        if !frame.bars.isEmpty {
            e.setRenderPipelineState(pipelines.bar)
            draw(bars, frame.bars.count, vertices: 6)
        }
        e.setRenderPipelineState(pipelines.text)
        for (i, texture) in frame.textTextures.enumerated() {
            e.setFragmentTexture(texture, index: 0)
            draw(texts + UInt32(i), 1, vertices: 6)
        }
        if !frame.badges.isEmpty {
            e.setRenderPipelineState(pipelines.badge)
            draw(badges, frame.badges.count, vertices: 6)
        }
        if quality.dust, camera.dust > 0.01 {
            e.setRenderPipelineState(pipelines.dust)
            var dust = SIMD4<Float>(camera.window.width * 1.3, camera.window.height * 1.2, camera.dust, 0)
            e.setVertexBytes(&dust, length: 16, index: 2)
            e.drawPrimitives(type: .point, vertexStart: 0, vertexCount: 220)
        }
        e.endEncoding()

        if quality.bloom { encodeBloom(commands, targets) }

        let last = MTLRenderPassDescriptor()
        last.colorAttachments[0].texture = output
        last.colorAttachments[0].loadAction = .dontCare
        last.colorAttachments[0].storeAction = .store
        guard let f = commands.makeRenderCommandEncoder(descriptor: last) else { return nil }
        f.label = "screen"
        f.setRenderPipelineState(pipelines.final)
        var post = ShelfPost(fade: camera.fade,
                             look: SIMD4(quality.bloom ? 0.55 : 0, 0.34, uniforms.eye.w, 0))
        f.setFragmentBytes(&post, length: MemoryLayout<ShelfPost>.stride, index: 0)
        f.setFragmentTexture(targets.hdr, index: 0)
        f.setFragmentTexture(quality.bloom ? targets.bloom[0] : targets.hdr, index: 1)
        f.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        f.endEncoding()
        return commands
    }

    private func encodeShadow(_ commands: MTLCommandBuffer, _ targets: ShelfGPU.Targets,
                              _ instances: MTLBuffer, _ uniforms: inout ShelfUniforms,
                              casters: UInt32, count: Int) {
        let pass = MTLRenderPassDescriptor()
        pass.depthAttachment.texture = targets.shadow
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 1
        guard let e = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        e.label = "shadow"
        e.setRenderPipelineState(pipelines.shadow)
        e.setDepthStencilState(pipelines.write)
        e.setFrontFacing(.counterClockwise)
        e.setCullMode(.back)
        e.setDepthBias(1.5, slopeScale: 2.2, clamp: 0.01)
        e.setVertexBuffer(instances, offset: 0, index: 0)
        e.setVertexBytes(&uniforms, length: MemoryLayout<ShelfUniforms>.stride, index: 1)
        var base = casters
        e.setVertexBytes(&base, length: 4, index: 2)
        if count > 0 {
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: count)
        }
        e.endEncoding()
    }

    private func encodeBloom(_ commands: MTLCommandBuffer, _ targets: ShelfGPU.Targets) {
        func pass(_ state: MTLRenderPipelineState, from: MTLTexture, to: MTLTexture, add: Bool) {
            let d = MTLRenderPassDescriptor()
            d.colorAttachments[0].texture = to
            d.colorAttachments[0].loadAction = add ? .load : .dontCare
            d.colorAttachments[0].storeAction = .store
            guard let e = commands.makeRenderCommandEncoder(descriptor: d) else { return }
            e.setRenderPipelineState(state)
            e.setFragmentTexture(from, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            e.endEncoding()
        }
        let chain = targets.bloom
        pass(pipelines.bright, from: targets.hdr, to: chain[0], add: false)
        for i in 1..<chain.count { pass(pipelines.down, from: chain[i - 1], to: chain[i], add: false) }
        for i in stride(from: chain.count - 1, to: 0, by: -1) {
            pass(pipelines.up, from: chain[i], to: chain[i - 1], add: true)
        }
    }
}
