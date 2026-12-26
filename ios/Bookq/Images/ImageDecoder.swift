import BookqCore
import Foundation
import ImageIO
import UIKit

/// Off-main ImageIO decode for `ImagePipeline`. Every function here is
/// synchronous and must only be called from a detached task — a full
/// page decode is tens of milliseconds, which is exactly the hitch the
/// old main-actor `UIImage(data:)` path produced at Core Animation commit.
enum ImageDecoder {
    /// A full strip page scaled to its display width. Kept only while a
    /// batch of slice decodes is cropping from it; the slices that enter
    /// the cache own independent bitmaps.
    struct StripSourceImage: @unchecked Sendable {
        let cgImage: CGImage
        let sourcePixelSize: CGSize
    }

    /// Decodes `data` for `target`.
    ///
    /// `onSourceSize` fires with the oriented source pixel size read from
    /// the header *before* the bitmap is decoded, so the aspect-ratio
    /// store learns a page's shape even if the decode itself later fails.
    static func decode(_ data: Data,
                       target: ImageRequest.Target,
                       onSourceSize: (CGSize) -> Void) throws -> DecodedImage {
        if let (full, size) = imageIOImage(data, onSourceSize: onSourceSize,
                                           maxPixel: { size in
            switch target {
            case .fit(let width, let height):
                return DecodeMath.maxPixelSize(
                    source: size, box: CGSize(width: width, height: height))
            case .original:
                return Int(max(size.width, size.height).rounded(.up))
            case .strip(let width, _, _, _):
                // Build the full page scaled to the display width, then crop
                // the band; the longest side is the full scaled height.
                let outWidth = min(size.width, CGFloat(max(width, 1)))
                let scale = outWidth / size.width
                return Int(max(size.height * scale, outWidth).rounded(.up))
            }
        }) {
            let cg: CGImage
            if case .strip(_, let maxHeight, let y, let h) = target {
                guard let cropped = cropStrip(full, y: y, h: h,
                                              maxHeight: maxHeight) else {
                    throw ImagePipelineError.decodeFailed
                }
                cg = cropped
            } else {
                cg = full
            }
            let image = UIImage(cgImage: cg, scale: 1, orientation: .up)
            return DecodedImage(image: image, sourcePixelSize: size)
        }
        // ImageIO could not read it (e.g. SVG passed through by /view) —
        // let UIKit try, still forcing the decode off the main thread.
        return try fallbackDecode(data, target: target, onSourceSize: onSourceSize)
    }

    /// Decode the full strip page at display width. The pipeline shares
    /// one of these between the adjacent slices being decoded together,
    /// then drops it; it is never the object stored in the image cache.
    static func decodeStripSource(_ data: Data, width: Int,
                                  onSourceSize: (CGSize) -> Void) throws -> StripSourceImage {
        if let (full, size) = imageIOImage(data, onSourceSize: onSourceSize,
                                           maxPixel: { size in
            let outWidth = min(size.width, CGFloat(max(width, 1)))
            let scale = outWidth / size.width
            return Int(max(size.height * scale, outWidth).rounded(.up))
        }) {
            return StripSourceImage(cgImage: full, sourcePixelSize: size)
        }
        // ImageIO could not read it — use UIKit's fallback, as a normal
        // decode does. The crop below still copies the slice out, so even
        // this full-size fallback bitmap is released after the batch.
        guard let image = UIImage(data: data, scale: 1) else {
            throw ImagePipelineError.decodeFailed
        }
        let size = CGSize(width: image.size.width * image.scale,
                          height: image.size.height * image.scale)
        guard size.width > 0, size.height > 0,
              let prepared = image.preparingForDisplay(),
              let cg = prepared.cgImage else {
            throw ImagePipelineError.decodeFailed
        }
        onSourceSize(size)
        return StripSourceImage(cgImage: cg, sourcePixelSize: size)
    }

    /// The ImageIO thumbnail decode shared by ordinary targets and strip
    /// sources. `maxPixel` is computed from the oriented header size.
    private static func imageIOImage(
        _ data: Data,
        onSourceSize: (CGSize) -> Void,
        maxPixel: (CGSize) -> Int
    ) -> (CGImage, CGSize)? {
        // ShouldCache=false: the source is only a header reader here; the
        // thumbnail call below produces the one bitmap we keep.
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              CGImageSourceGetCount(source) > 0,
              let size = orientedPixelSize(of: source) else { return nil }
        onSourceSize(size)
        let options: [CFString: Any] = [
            // Always build from the full image — an embedded EXIF
            // thumbnail is far smaller than any box we ask for.
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // Bake EXIF orientation into the pixels so the result is
            // always `.up` and `sourcePixelSize` matches its shape.
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Decode now, on this background thread — not lazily at
            // the first draw on the main thread.
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel(size), 1),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else { return nil }
        return (image, size)
    }

    /// Pixel size of a strip band decoded from `source`.
    static func stripPixelSize(source: CGSize, width: Int, maxHeight: Int,
                               y: Double, h: Double) -> CGSize {
        guard source.width > 0, source.height > 0 else { return .zero }
        let outWidth = min(source.width, CGFloat(max(width, 1)))
        let scale = outWidth / source.width
        let fullHeight = source.height * scale
        let clampedY = min(max(y, 0), 1)
        let clampedH = min(max(h, 0), 1 - clampedY)
        let rawHeight = max(1, (fullHeight * clampedH).rounded())
        let outHeight = min(rawHeight, CGFloat(max(maxHeight, 1)))
        return CGSize(width: max(outWidth.rounded(), 1), height: outHeight)
    }

    /// Crop one horizontal band and copy it into its own bitmap. A plain
    /// `CGImage.cropping(to:)` may keep the whole tall source alive behind
    /// every slice, multiplying the reader's working set by the number of
    /// bands instead of bounding it by the rows on screen.
    static func cropStrip(_ image: CGImage, y: Double, h: Double,
                          maxHeight: Int) -> CGImage? {
        let total = CGFloat(image.height)
        let clampedY = min(max(y, 0), 1)
        let clampedH = min(max(h, 0), 1 - clampedY)
        let start = min(max((total * clampedY).rounded(.down), 0), max(total - 1, 0))
        var rows = max(1, (total * clampedH).rounded())
        rows = min(rows, CGFloat(max(maxHeight, 1)))
        rows = min(rows, total - start)
        guard rows >= 1, image.width > 0,
              let cropped = image.cropping(to: CGRect(x: 0, y: start,
                                                      width: CGFloat(image.width),
                                                      height: rows)) else { return nil }
        return independentBitmap(of: cropped)
    }

    /// Draw `image` into a new bitmap context of exactly its size. First
    /// keep the source's own pixel layout; formats a bitmap context cannot
    /// use (indexed/CMYK variants) fall back to ordinary 8-bit RGBA.
    private static func independentBitmap(of image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        let sourceSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let attempts: [(bits: Int, space: CGColorSpace, bitmapInfo: UInt32)] = [
            (image.bitsPerComponent, sourceSpace, image.bitmapInfo.rawValue),
            (8, CGColorSpaceCreateDeviceRGB(), CGImageAlphaInfo.premultipliedLast.rawValue),
        ]
        for attempt in attempts {
            guard let context = CGContext(data: nil, width: width, height: height,
                                          bitsPerComponent: attempt.bits,
                                          bytesPerRow: 0,
                                          space: attempt.space,
                                          bitmapInfo: attempt.bitmapInfo) else { continue }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            if let copy = context.makeImage() { return copy }
        }
        return nil
    }

    /// Cheap header sniff used before persisting fetched bytes: a 200
    /// whose body is not an image (proxy error page, truncated body) must
    /// never land in the disk cache, or it would fail every later load.
    static func looksLikeImage(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options)
        else { return false }
        return CGImageSourceGetType(source) != nil && CGImageSourceGetCount(source) > 0
    }

    /// Pixel size from the header, with width/height swapped for the EXIF
    /// orientations that rotate by 90° (5–8). Nil when the header lacks
    /// usable dimensions.
    private static func orientedPixelSize(of source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0
        else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation)
            ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
    }

    private static func fallbackDecode(_ data: Data,
                                       target: ImageRequest.Target,
                                       onSourceSize: (CGSize) -> Void) throws -> DecodedImage {
        guard let image = UIImage(data: data, scale: 1) else {
            throw ImagePipelineError.decodeFailed
        }
        let size = CGSize(width: image.size.width * image.scale,
                          height: image.size.height * image.scale)
        guard size.width > 0, size.height > 0 else {
            throw ImagePipelineError.decodeFailed
        }
        onSourceSize(size)
        let prepared: UIImage?
        switch target {
        case .fit(let width, let height):
            let fit = DecodeMath.fitPixelSize(
                source: size, box: CGSize(width: width, height: height))
            if fit.width < size.width || fit.height < size.height {
                // scale is 1, so points == pixels for the thumbnail size.
                prepared = image.preparingThumbnail(of: fit)
            } else {
                prepared = image.preparingForDisplay()
            }
        case .original:
            prepared = image.preparingForDisplay()
        case .strip(let width, let maxHeight, let y, let h):
            if let cg = image.cgImage,
               let cropped = cropStrip(cg, y: y, h: h, maxHeight: maxHeight) {
                prepared = UIImage(cgImage: cropped, scale: 1, orientation: .up)
            } else {
                prepared = image.preparingForDisplay()
            }
        }
        guard let prepared else { throw ImagePipelineError.decodeFailed }
        return DecodedImage(image: prepared, sourcePixelSize: size)
    }
}
