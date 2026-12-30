import Metal
import UIKit

/// What the strip shows in a page's frame.
struct CurlPicture {
    var image: UIImage
    /// Where the bitmap lies, in fractions of the frame: one of the whole
    /// page reaches beyond a frame that leaves out the margins. nil when it is
    /// made for the frame.
    var place: CGRect?
    /// With `place`: the frame's width by its height, which the texture has
    /// then whatever the bitmap's own shape.
    var shape: CGFloat?

    /// The same picture, to the pixel.
    func isSame(as other: CurlPicture?) -> Bool {
        image === other?.image && place == other?.place && shape == other?.shape
    }
}

/// Decoded pages as textures.
enum CurlTexture {
    /// What the overlay's drawables and every texture are in: wide enough
    /// for any page, and Core Animation shows sRGB pages in it unchanged.
    static let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    /// The bitmap with its mip levels, ready for any command committed to
    /// `queue` after this returns. Copies every pixel: call it off the main
    /// thread unless a frame is waiting for it.
    ///
    /// `place`, `shape`: see `CurlPicture`. The texture is of the frame then, with
    /// nothing where the bitmap does not reach.
    ///
    /// `verified` waits for the GPU and returns nil if it did not do the
    /// copy: it refuses work while the app is in the background, and the
    /// texture would hold whatever was in that memory.
    static func make(from image: CGImage, place: CGRect? = nil, shape: CGFloat? = nil,
                     queue: any MTLCommandQueue, verified: Bool = false) -> (any MTLTexture)? {
        let device = queue.device
        var width = image.width, height = image.height
        if let place {
            guard place.width > 0, place.height > 0 else { return nil }
            // The bitmap keeps its pixels, unless it is but a small part.
            var own = CGSize(width: CGFloat(width) / place.width, height: CGFloat(height) / place.height)
            if let shape, shape > 0 { own.height = own.width / shape }
            let scale = min(1, 4096 / max(own.width, own.height))
            width = max(Int((own.width * scale).rounded()), 1)
            height = max(Int((own.height * scale).rounded()), 1)
        }
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
        let bytesPerRow = width * 4
        guard let staging = device.makeBuffer(length: bytesPerRow * height, options: .storageModeShared),
              let context = CGContext(
                data: staging.contents(), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: bytesPerRow, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.interpolationQuality = place == nil ? .none : .medium
        context.setBlendMode(.copy)
        let all = place ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        // Core Graphics counts from the bottom.
        context.draw(image, in: CGRect(x: all.minX * CGFloat(width),
                                       y: (1 - all.maxY) * CGFloat(height),
                                       width: all.width * CGFloat(width),
                                       height: all.height * CGFloat(height)))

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
