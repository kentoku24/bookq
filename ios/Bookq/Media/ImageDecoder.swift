import Foundation
import ImageIO
import UIKit

/// Off-main ImageIO decode for the media pipeline. Decoding at a target pixel
/// cap never materializes the full-size bitmap for covers/thumbnails, and the
/// thumbnail path bakes EXIF orientation into the pixels so the result is
/// always display-ready.
enum ImageDecoder {
    /// Decode `data`, optionally bounding the width (`maxWidth`) or total
    /// pixels (`pixelBudget`). Width caps keep portrait pages from being
    /// shrunk below their requested rendition width; a pixel budget bounds
    /// peak memory without distorting extreme aspect ratios.
    static func decode(_ data: Data, maxWidth: Int? = nil,
                       pixelBudget: Int? = nil) -> UIImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
           CGImageSourceGetCount(source) > 0 {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any]
            let rawWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let rawHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let width = (5...8).contains(orientation) ? rawHeight : rawWidth
            let height = (5...8).contains(orientation) ? rawWidth : rawHeight
            let longEdge = max(width, height)
            var cap = longEdge
            if let maxWidth, width > 0 {
                cap = min(cap, longEdge * Double(maxWidth) / width)
            }
            if let pixelBudget, width > 0, height > 0,
               width * height > Double(pixelBudget) {
                cap = min(cap, longEdge * sqrt(Double(pixelBudget) / (width * height)))
            }
            if cap <= 0 { cap = Double(maxWidth ?? 4096) }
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
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        var scale = 1.0 as CGFloat
        if let maxWidth, pixelWidth > CGFloat(maxWidth) {
            scale = min(scale, CGFloat(maxWidth) / pixelWidth)
        }
        if let pixelBudget, pixelWidth > 0, pixelHeight > 0,
           pixelWidth * pixelHeight > CGFloat(pixelBudget) {
            scale = min(scale, sqrt(CGFloat(pixelBudget) / (pixelWidth * pixelHeight)))
        }
        if scale < 0.999 {
            let fit = CGSize(width: max(1, (pixelWidth * scale).rounded()),
                             height: max(1, (pixelHeight * scale).rounded()))
            return image.preparingThumbnail(of: fit) ?? image.preparingForDisplay() ?? image
        }
        return image.preparingForDisplay() ?? image
    }
}
