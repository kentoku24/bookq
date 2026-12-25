import CoreGraphics
import Metal

/// Decoded pages as textures.
enum CurlTexture {
    /// What the overlay's drawables and every texture are in: wide enough
    /// for any page, and Core Animation shows sRGB pages in it unchanged.
    static let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    /// The bitmap with its mip levels, ready for any command committed to
    /// `queue` after this returns. Copies every pixel: call it off the main
    /// thread unless a frame is waiting for it.
    ///
    /// `verified` waits for the GPU and returns nil if it did not do the
    /// copy: it refuses work while the app is in the background, and the
    /// texture would hold whatever was in that memory.
    static func make(from image: CGImage, queue: any MTLCommandQueue,
                     verified: Bool = false) -> (any MTLTexture)? {
        let device = queue.device
        let width = image.width, height = image.height
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
        let bytesPerRow = width * 4
        guard let staging = device.makeBuffer(length: bytesPerRow * height, options: .storageModeShared),
              let context = CGContext(
                data: staging.contents(), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: bytesPerRow, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: CurlPipelines.pixelFormat, width: width, height: height, mipmapped: true)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor),
              let commands = queue.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: bytesPerRow,
                  sourceBytesPerImage: bytesPerRow * height,
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: texture, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        if texture.mipmapLevelCount > 1 { blit.generateMipmaps(for: texture) }
        blit.endEncoding()
        commands.commit()
        if verified {
            commands.waitUntilCompleted()
            guard commands.status == .completed else { return nil }
        }
        return texture
    }
}
