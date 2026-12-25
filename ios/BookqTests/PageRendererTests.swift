import BookqCore
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Bookq

/// `PageRenderer`: a page is drawn at the pixels it is shown at, and the part
/// of it that is shown.
final class PageRendererTests: XCTestCase {
    private struct Pixel: Equatable {
        var red: UInt8
        var green: UInt8
        var blue: UInt8

        static let red = Pixel(red: 255, green: 0, blue: 0)
        static let blue = Pixel(red: 0, green: 0, blue: 255)

        func isNear(_ other: Pixel, within slack: Int = 0) -> Bool {
            abs(Int(red) - Int(other.red)) <= slack && abs(Int(green) - Int(other.green)) <= slack
                && abs(Int(blue) - Int(other.blue)) <= slack
        }
    }

    // MARK: - Pictures

    private func image(width: Int, height: Int, _ pixel: (Int, Int) -> Pixel) throws -> CGImage {
        var bytes = Data(capacity: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let p = pixel(x, y)
                bytes.append(contentsOf: [p.red, p.green, p.blue, 255])
            }
        }
        return try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: XCTUnwrap(CGDataProvider(data: bytes as CFData)), decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
    }

    private func file(_ image: CGImage, _ type: UTType = .png, orientation: Int = 1) throws -> Data {
        let out = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 1,
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return out as Data
    }

    /// The pixels of `image`, row by row.
    private func pixels(_ image: CGImage) throws -> [[Pixel]] {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<image.height).map { y in
            (0..<image.width).map { x in
                let at = (y * image.width + x) * 4
                return Pixel(red: bytes[at], green: bytes[at + 1], blue: bytes[at + 2])
            }
        }
    }

    private func decode(_ data: Data, width: Int, height: Int,
                        crop: PageCrop = .whole) throws -> DecodedImage {
        try ImageDecoder.decode(data, target: .exact(width: width, height: height, crop: crop),
                                onSourceSize: { _ in })
    }

    private func pixels(_ decoded: DecodedImage) throws -> [[Pixel]] {
        try pixels(XCTUnwrap(decoded.image.cgImage))
    }

    // MARK: - Size and place

    func testDrawsExactlyTheAskedPixels() throws {
        let page = try file(image(width: 200, height: 300) { x, y in
            (20..<180).contains(x) && (30..<270).contains(y) ? .blue : .red
        })
        let crop = PageCrop(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        let decoded = try decode(page, width: 333, height: 500, crop: crop)
        XCTAssertEqual(decoded.pixelSize, CGSize(width: 333, height: 500))
        XCTAssertEqual(decoded.sourcePixelSize, CGSize(width: 200, height: 300))
        XCTAssertEqual(decoded.crop, crop)
        let drawn = try pixels(decoded)
        for (x, y) in [(3, 3), (329, 3), (3, 496), (329, 496)] {
            XCTAssertTrue(drawn[y][x].isNear(.blue, within: 1), "\(drawn[y][x]) at \(x),\(y)")
        }
    }

    func testTheSameSizeIsCopied() throws {
        func pixel(_ x: Int, _ y: Int) -> Pixel {
            Pixel(red: UInt8(x * 4), green: UInt8(y * 2), blue: UInt8((x * 7 + y * 13) % 256))
        }
        let page = try file(image(width: 64, height: 96, pixel))
        let drawn = try pixels(decode(page, width: 64, height: 96))
        XCTAssertEqual(drawn, (0..<96).map { y in (0..<64).map { x in pixel(x, y) } })

        // Of a part of the page too.
        let part = try pixels(decode(page, width: 32, height: 48, crop: PageCrop(
            x: 0.25, y: 0.5, width: 0.5, height: 0.5)))
        XCTAssertEqual(part, (48..<96).map { y in (16..<48).map { x in pixel(x, y) } })
    }

    /// A page is stretched to its frame by the rounding of its edges at most.
    /// One of another shape was asked for before its size was known.
    func testAPageOfAnotherShapeIsNotStretched() throws {
        let page = try file(image(width: 300, height: 200) { _, _ in .blue })
        XCTAssertEqual(try decode(page, width: 1170, height: 1671).pixelSize,
                       CGSize(width: 1170, height: 780))
        XCTAssertEqual(try decode(page, width: 900, height: 200).pixelSize,
                       CGSize(width: 300, height: 200))
        XCTAssertEqual(try decode(page, width: 1000, height: 666).pixelSize,
                       CGSize(width: 1000, height: 666))
    }

    func testZoomedSizeIsCapped() {
        func size(_ zoom: CGFloat) -> [Int] {
            let size = PageRenderer.zoomedSize(width: 1170, height: 2031, zoom: zoom)
            return [size.width, size.height]
        }
        XCTAssertEqual(size(1), [1170, 2031])
        XCTAssertEqual(size(1.4), [1170, 2031])
        XCTAssertEqual(size(2), [2340, 4062])
        for zoom: CGFloat in [3, 4] {
            let most = size(zoom)
            XCTAssertTrue((11_900_000...12_000_000).contains(most[0] * most[1]), "\(most)")
            XCTAssertEqual(Double(most[0]) / Double(most[1]) / (1170.0 / 2031), 1, accuracy: 0.001)
        }
    }

    // MARK: - Pixels

    /// Lanczos overshoots at an edge, which is what makes it look sharp; a
    /// bilinear filter never leaves the values on either side of it.
    func testEnlargingUsesLanczos() throws {
        let halves = try image(width: 60, height: 20) { x, _ in
            let value: UInt8 = x < 30 ? 64 : 192
            return Pixel(red: value, green: value, blue: value)
        }
        let drawn = try XCTUnwrap(PageRenderer.draw(halves, crop: .whole, width: 180, height: 20))
        XCTAssertEqual([drawn.width, drawn.height], [180, 20])
        let row = try pixels(drawn)[10].map(\.green)
        let edge = row[75..<105]
        XCTAssertLessThan(try XCTUnwrap(edge.min()), 60)
        XCTAssertGreaterThan(try XCTUnwrap(edge.max()), 196)
        XCTAssertEqual(row[20], 64)
        XCTAssertEqual(row[160], 192)
    }

    func testTheCropFollowsTheUprightPicture() throws {
        // Orientation 6 is turned to the right: its left half ends up on top.
        let turned = try file(image(width: 200, height: 100) { x, _ in x < 100 ? .red : .blue },
                              .jpeg, orientation: 6)
        let top = try decode(turned, width: 100, height: 100,
                             crop: PageCrop(x: 0, y: 0, width: 1, height: 0.5))
        XCTAssertEqual(top.sourcePixelSize, CGSize(width: 100, height: 200))
        XCTAssertEqual(top.pixelSize, CGSize(width: 100, height: 100))
        // JPEG does not keep colours to the last bit.
        let other = try pixels(top).joined().first { !$0.isNear(.red, within: 24) }
        XCTAssertNil(other)
    }

    // MARK: - What cannot be read

    /// Bytes that are no picture fail as they do for any other request, or a
    /// broken page would come up black instead of saying so.
    @MainActor
    func testBytesWithoutAPictureFail() throws {
        let broken = try ImagePipelineTests.headerOnlyJPEG()
        XCTAssertTrue(ImageDecoder.looksLikeImage(broken))
        XCTAssertThrowsError(try decode(broken, width: 64, height: 64)) {
            XCTAssertEqual($0 as? ImagePipelineError, .decodeFailed)
        }
    }
}
