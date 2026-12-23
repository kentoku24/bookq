import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import IOSurface

/// Draws a page once, at exactly the pixels it is shown at.
///
/// Most scans are smaller than an iPad's screen, so nearly every page is
/// enlarged; doing that here with a Lanczos filter, instead of leaving it to
/// the screen's bilinear one, is what keeps small lettering crisp.
enum Renderer {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let layout = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    static func size(of file: URL) -> CGSize? {
        guard let s = CGImageSourceCreateWithURL(file as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        let turned = (p[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        return turned ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    /// `crop` in fractions of the page, `width`×`height` in pixels.
    static func page(_ file: URL, crop: CGRect, width: Int, height: Int, tone: Tone) -> Picture? {
        guard width > 0, height > 0,
              let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pw = p[kCGImagePropertyPixelWidth] as? Int, pw > 0 else { return nil }
        let turned = (p[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let ph = p[kCGImagePropertyPixelHeight] as? Int ?? pw
        let shown = Double(turned ? ph : pw) * crop.width
        var options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        // A scan several times larger than the screen need not be decoded whole.
        let factor = shown / Double(width)
        if factor >= 3 { options[kCGImageSourceSubsampleFactor] = factor >= 6 ? 4 : 2 }
        guard var image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else { return nil }
        if let o = p[kCGImagePropertyOrientation] as? Int, o > 1 {
            let most = max(image.width, image.height)
            let upright: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: most,
            ]
            if let t = CGImageSourceCreateThumbnailAtIndex(source, 0, upright as CFDictionary) { image = t }
        }
        return draw(image, crop: crop, width: width, height: height, tone: tone)
    }

    /// A preview or a cover, at its own size.
    static func small(_ data: Data, tone: Tone) -> Picture? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return draw(image, crop: CGRect(x: 0, y: 0, width: 1, height: 1),
                    width: image.width, height: image.height, tone: tone)
    }

    static func draw(_ image: CGImage, crop: CGRect, width: Int, height: Int, tone: Tone) -> Picture? {
        let w = image.width, h = image.height
        let x0 = min(max(Int((crop.minX * Double(w)).rounded()), 0), w - 1)
        let y0 = min(max(Int((crop.minY * Double(h)).rounded()), 0), h - 1)
        let cw = min(max(Int((crop.width * Double(w)).rounded()), 1), w - x0)
        let ch = min(max(Int((crop.height * Double(h)).rounded()), 1), h - y0)
        guard let picture = Picture(width: width, height: height) else { return nil }
        let done = picture.write { target in
            // Unpack into 32-bit pixels on white, which also settles
            // transparency and foreign colour spaces.
            func unpack(_ data: UnsafeMutableRawPointer, _ row: Int) -> Bool {
                guard let context = CGContext(data: data, width: cw, height: ch, bitsPerComponent: 8,
                                              bytesPerRow: row, space: space, bitmapInfo: layout) else { return false }
                switch image.alphaInfo {
                case .none, .noneSkipFirst, .noneSkipLast: break
                default:
                    context.setFillColor(gray: 1, alpha: 1)
                    context.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
                }
                context.interpolationQuality = .none
                context.draw(image, in: CGRect(x: -x0, y: ch + y0 - h, width: w, height: h))
                return true
            }
            if cw == width, ch == height {
                guard unpack(target.data, target.rowBytes) else { return false }
            } else {
                let row = (cw * 4 + 63) & ~63
                guard let full = malloc(row * ch) else { return false }
                defer { free(full) }
                guard unpack(full, row) else { return false }
                var source = vImage_Buffer(data: full, height: vImagePixelCount(ch), width: vImagePixelCount(cw), rowBytes: row)
                // One thread each: several pages are drawn at a time, and the
                // reader's finger needs a core as well.
                guard vImageScale_ARGB8888(&source, &target, nil,
                                           vImage_Flags(kvImageHighQualityResampling | kvImageDoNotTile)) == kvImageNoError
                else { return false }
            }
            if let t = tone.tables {
                vImageTableLookUp_ARGB8888(&target, &target, t.b, t.g, t.r, nil, vImage_Flags(kvImageDoNotTile))
            }
            return true
        }
        return done ? picture : nil
    }
}

/// Pixels the render server can use where they lie, so that putting a page on
/// screen costs the main thread nothing.
final class Picture: @unchecked Sendable {
    let surface: IOSurface
    let width: Int
    let height: Int

    init?(width: Int, height: Int) {
        guard width > 0, height > 0, let s = IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4,
            .pixelFormat: 0x4247_5241 as UInt32, // BGRA
        ]) else { return nil }
        surface = s
        self.width = width
        self.height = height
    }

    /// How much changes from one point to the next, row by row.
    func liveliness() -> [Double] {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let row = surface.bytesPerRow, p = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        return (0..<height).map { y in
            guard y > 0, width > 1 else { return 0 }
            var sum = 0
            for x in 1..<width {
                // Green stands for all of it.
                let v = Int(p[y * row + x * 4 + 1])
                sum += abs(v - Int(p[y * row + x * 4 - 3])) + abs(v - Int(p[(y - 1) * row + x * 4 + 1]))
            }
            return Double(sum) / Double(width)
        }
    }

    fileprivate func write(_ body: (inout vImage_Buffer) -> Bool) -> Bool {
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        var b = vImage_Buffer(data: surface.baseAddress, height: vImagePixelCount(height),
                              width: vImagePixelCount(width), rowBytes: surface.bytesPerRow)
        return body(&b)
    }
}
