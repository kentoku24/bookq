import Accelerate
import BookqCore
import CoreGraphics
import ImageIO

/// Draws a page at exactly the pixels it is shown at.
///
/// Most scans have fewer pixels than the screen, so nearly every page is
/// enlarged. Doing that here with a Lanczos filter, instead of leaving it to
/// the screen's bilinear one, is what keeps small lettering crisp.
enum PageRenderer {
    /// How far a page's shape may be off its frame's (relative) and still be
    /// a matter of rounding.
    static let shapeTolerance: CGFloat = 0.01

    /// `crop` of the page in `source`, at `width`×`height` pixels. `size` is
    /// the page's own, upright. A page of another shape than the frame was
    /// made for — its size was not known then — is fitted into those pixels,
    /// not stretched to them. nil when ImageIO cannot read it.
    static func picture(of source: CGImageSource, size: CGSize, crop: PageCrop,
                        width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let shown = CGSize(width: size.width * crop.width, height: size.height * crop.height)
        var width = width, height = height
        let shape = shown.width / shown.height
        let off = shape / (CGFloat(width) / CGFloat(height))
        if off > 1 + shapeTolerance {
            height = max(Int((CGFloat(width) / shape).rounded()), 1)
        } else if off < 1 - shapeTolerance {
            width = max(Int((CGFloat(height) * shape).rounded()), 1)
        }
        // A scan several times larger than the frame need not be unpacked
        // whole. Twice the frame leaves the filter all it can make use of.
        let excess = min(shown.width / CGFloat(width), shown.height / CGFloat(height)) / 2
        let longest = (max(size.width, size.height) / max(excess, 1)).rounded(.up)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // Upright, so that the crop means what is seen.
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longest,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            .flatMap { draw($0, crop: crop, width: width, height: height) }
    }

    /// `crop` of `page` at `width`×`height` pixels, whatever that does to its
    /// shape. As many pixels as the crop has are copied as they are.
    static func draw(_ page: CGImage, crop: PageCrop, width: Int, height: Int) -> CGImage? {
        let (x, y) = pixels(of: crop, in: page)
        // The page's own colours where a bitmap can hold them.
        let own = page.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
        guard let part = page.cropping(to: CGRect(x: x.start, y: y.start,
                                                  width: x.length, height: y.length)),
              let space = own ?? CGColorSpace(name: CGColorSpace.sRGB),
              let unscaled = canvas(width: x.length, height: y.length, space: space)
        else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: x.length, height: y.length)
        if ![.none, .noneSkipFirst, .noneSkipLast].contains(part.alphaInfo) {
            // Paper where the page is transparent.
            unscaled.setFillColor(gray: 1, alpha: 1)
            unscaled.fill(bounds)
        }
        unscaled.interpolationQuality = .none
        unscaled.draw(part, in: bounds)
        if x.length == width, y.length == height { return unscaled.makeImage() }

        guard let scaled = canvas(width: width, height: height, space: space),
              var from = buffer(of: unscaled), var to = buffer(of: scaled) else { return nil }
        // One thread each: several pages are drawn at a time, and the finger
        // turning them needs a core as well.
        let flags = vImage_Flags(kvImageHighQualityResampling | kvImageDoNotTile)
        guard vImageScale_ARGB8888(&from, &to, nil, flags) == kvImageNoError else { return nil }
        return scaled.makeImage()
    }

    /// The columns and the rows of `page` that `crop` leaves.
    static func pixels(of crop: PageCrop, in page: CGImage)
        -> (x: (start: Int, length: Int), y: (start: Int, length: Int)) {
        func pixels(_ start: Double, _ length: Double, of all: Int) -> (start: Int, length: Int) {
            let first = min(max(Int((start * Double(all)).rounded()), 0), all - 1)
            return (first, min(max(Int((length * Double(all)).rounded()), 1), all - first))
        }
        return (pixels(crop.x, crop.width, of: page.width), pixels(crop.y, crop.height, of: page.height))
    }

    /// The pixels a frame of `width`×`height` pixels is drawn at while the
    /// page is held at `zoom`.
    static func zoomedSize(width: Int, height: Int, zoom: CGFloat) -> (width: Int, height: Int) {
        let factor = DecodeMath.zoomResolutionFactor(forZoomScale: zoom)
        guard factor > 1, width > 0, height > 0 else { return (width, height) }
        let area = CGFloat(width) * CGFloat(height)
        let most = max((DecodeMath.maxDecodePixels / area).squareRoot(), 1)
        func grow(_ side: Int) -> Int { Int((CGFloat(side) * min(factor, most)).rounded(.down)) }
        return (grow(width), grow(height))
    }

    private static func canvas(width: Int, height: Int, space: CGColorSpace) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    private static func buffer(of context: CGContext) -> vImage_Buffer? {
        context.data.map {
            vImage_Buffer(data: $0, height: vImagePixelCount(context.height),
                          width: vImagePixelCount(context.width), rowBytes: context.bytesPerRow)
        }
    }
}
