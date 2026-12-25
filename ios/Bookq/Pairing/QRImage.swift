import CoreImage.CIFilterBuiltins
import UIKit

enum QRImage {
    /// One pixel for each module; to be enlarged without smoothing.
    static func make(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        // As coarse as can be: it is read from a screen, never from paper.
        filter.correctionLevel = "L"
        return filter.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }.map(UIImage.init(cgImage:))
    }
}
