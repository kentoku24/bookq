import Accelerate
import BookqCore
import UIKit

extension DecodedImage {
    /// This bitmap as it looks on `tone`'s paper. White is the picture as it
    /// came, pixel for pixel.
    ///
    /// Runs on the decode task: a full page takes a few milliseconds.
    func printed(on tone: Tone) -> DecodedImage {
        guard tone != .white, let picture = image.cgImage else { return self }
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(picture.alphaInfo)
        let alpha: CGImageAlphaInfo = hasAlpha ? .premultipliedFirst : .noneSkipFirst
        // No bitmap to draw into: the white page beats none at all.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8,
                bytesPerRow: 0, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | alpha.rawValue),
              let pixels = context.data else { return self }
        context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))

        let buffer = vImage_Buffer(data: pixels, height: vImagePixelCount(picture.height),
                                   width: vImagePixelCount(picture.width),
                                   rowBytes: context.bytesPerRow)
        let flags = vImage_Flags(kvImageNoFlags)
        let tables = tone.tables
        withUnsafePointer(to: buffer) { all in
            // Bytes lie as blue, green, red, alpha (`RGBA` in a name says no
            // more than that alpha comes last). The tables are for the
            // colours themselves, not for ones darkened by transparency.
            if hasAlpha { vImageUnpremultiplyData_RGBA8888(all, all, flags) }
            vImageTableLookUp_ARGB8888(all, all, tables.blue, tables.green, tables.red, nil, flags)
            if hasAlpha { vImagePremultiplyData_RGBA8888(all, all, flags) }
        }
        guard let toned = context.makeImage() else { return self }
        return DecodedImage(image: UIImage(cgImage: toned, scale: image.scale,
                                           orientation: image.imageOrientation),
                            sourcePixelSize: sourcePixelSize, crop: crop)
    }
}
