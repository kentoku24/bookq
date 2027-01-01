import BookqCore
import Foundation
import ImageIO
import UIKit

/// Off-main ImageIO decode for `ImagePipeline`. Every function here is
/// synchronous and must only be called from a detached task — a full
/// page decode is tens of milliseconds, which is exactly the hitch the
/// old main-actor `UIImage(data:)` path produced at Core Animation commit.
enum ImageDecoder {
    /// Decodes `data` for `target`.
    ///
    /// `onSourceSize` fires with the oriented source pixel size read from
    /// the header *before* the bitmap is decoded, so the aspect-ratio
    /// store learns a page's shape even if the decode itself later fails.
    static func decode(_ data: Data,
                       target: ImageRequest.Target,
                       onSourceSize: (CGSize) -> Void) throws -> DecodedImage {
        // ShouldCache=false: the source is only a header reader here; the
        // thumbnail call below produces the one bitmap we keep.
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
           CGImageSourceGetCount(source) > 0,
           let size = orientedPixelSize(of: source) {
            onSourceSize(size)
            let maxPixel: Int
            switch target {
            case .exact(let width, let height, let crop):
                guard let picture = PageRenderer.picture(of: source, size: size, crop: crop,
                                                         width: width, height: height)
                else { return try fallbackDecode(data, target: target, onSourceSize: onSourceSize) }
                return DecodedImage(image: UIImage(cgImage: picture, scale: 1, orientation: .up),
                                    sourcePixelSize: size, crop: crop)
            case .piece(let piece, let width):
                return try decodePiece(piece, width: width, of: source, size: size)
            case .fit(let width, let height):
                maxPixel = DecodeMath.maxPixelSize(
                    source: size, box: CGSize(width: width, height: height))
            case .original:
                maxPixel = Int(max(size.width, size.height).rounded(.up))
            }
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
                kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 1),
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary) {
                let image = UIImage(cgImage: cg, scale: 1, orientation: .up)
                return DecodedImage(image: image, sourcePixelSize: size)
            }
        }
        // ImageIO could not read it (e.g. SVG passed through by /view) —
        // let UIKit try, still forcing the decode off the main thread.
        return try fallbackDecode(data, target: target, onSourceSize: onSourceSize)
    }

    /// Draws one piece's rows out of the source. The page itself is never
    /// kept, and a format that is read row by row is not even unpacked whole.
    private static func decodePiece(_ piece: ImageRequest.Piece, width: Int,
                                    of source: CGImageSource,
                                    size: CGSize) throws -> DecodedImage {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let page: CGImage?
        if orientation == 1 {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            page = CGImageSourceCreateImageAtIndex(source, 0, options)
        } else {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height),
            ]
            page = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        guard let page, let image = draw(piece, width: width, of: page) else {
            throw ImagePipelineError.decodeFailed
        }
        return DecodedImage(image: image, sourcePixelSize: size, crop: piece.crop)
    }

    private static func draw(_ piece: ImageRequest.Piece, width: Int,
                             of page: CGImage) -> UIImage? {
        guard piece.count > 0, (0..<piece.count).contains(piece.index) else { return nil }
        let (columns, rows) = PageRenderer.pixels(of: piece.crop, in: page)
        let top = rows.start + rows.length * piece.index / piece.count
        let bottom = rows.start + rows.length * (piece.index + 1) / piece.count
        let width = min(max(width, 1), columns.length)
        let height = max((CGFloat((bottom - top) * width) / CGFloat(columns.length)).rounded(), 1)
        // The page's own colours where a bitmap can hold them.
        let own = page.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(page.alphaInfo)
        let info: CGImageAlphaInfo = opaque ? .noneSkipFirst : .premultipliedFirst
        guard bottom > top,
              let part = page.cropping(to: CGRect(x: columns.start, y: top, width: columns.length,
                                                  height: bottom - top)),
              let space = own ?? CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: Int(height), bitsPerComponent: 8,
                bytesPerRow: 0, space: space,
                bitmapInfo: info.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(part, in: CGRect(x: 0, y: 0, width: width, height: Int(height)))
        return context.makeImage().map { UIImage(cgImage: $0, scale: 1, orientation: .up) }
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
        // Such a page is shown whole, margins and all.
        case .fit(let width, let height), .exact(let width, let height, _):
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
        case .piece(let piece, let width):
            prepared = image.cgImage.flatMap { draw(piece, width: width, of: $0) }
        }
        guard let prepared else { throw ImagePipelineError.decodeFailed }
        return DecodedImage(image: prepared, sourcePixelSize: size,
                            crop: target.piece?.crop ?? .whole)
    }
}
