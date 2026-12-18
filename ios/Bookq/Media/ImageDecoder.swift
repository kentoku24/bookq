import Foundation
import ImageIO
import UIKit

/// Off-main ImageIO decode for the media pipeline. Decoding at a target pixel
/// cap never materializes the full-size bitmap for covers/thumbnails, and the
/// thumbnail path bakes EXIF orientation into the pixels so the result is
/// always display-ready.
enum ImageDecoder {
    /// Decode `data`, optionally bounding the longest edge to `maxPixelSize`.
    /// Pass nil for full-fidelity reader pages that need zoom detail.
    static func decode(_ data: Data, maxPixelSize: Int?) -> UIImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
           CGImageSourceGetCount(source) > 0 {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any]
            let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            let longEdge = max(width, height)
            let cap = maxPixelSize.map { Double(max($0, 1)) } ?? max(longEdge, 1)
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(Int(cap.rounded(.up)), 1),
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary) {
                return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
            }
        }
        // ImageIO could not produce a thumbnail (e.g. SVG passed through by
        // /view) — fall back to UIKit, still off the main thread.
        guard let image = UIImage(data: data, scale: 1) else { return nil }
        if let maxPixelSize {
            let pixelWidth = image.size.width * image.scale
            let pixelHeight = image.size.height * image.scale
            let long = max(pixelWidth, pixelHeight)
            if long > CGFloat(maxPixelSize) {
                let scale = CGFloat(maxPixelSize) / long
                let fit = CGSize(width: max(1, (pixelWidth * scale).rounded()),
                                 height: max(1, (pixelHeight * scale).rounded()))
                return image.preparingThumbnail(of: fit) ?? image.preparingForDisplay() ?? image
            }
        }
        return image.preparingForDisplay() ?? image
    }
}
