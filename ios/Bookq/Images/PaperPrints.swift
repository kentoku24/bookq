import BookqCore
import ObjectiveC
import UIKit

/// White pictures in the colours of a paper. Each is made once and kept with
/// the picture it was made from: gone with it, and let go of when memory runs
/// short. For one paper at a time.
@MainActor
final class PaperPrints: NSObject {
    private final class Print {
        let tone: Tone
        let image: UIImage

        init(_ image: UIImage, on tone: Tone) {
            self.tone = tone
            self.image = image
        }
    }

    /// Only its address counts.
    nonisolated(unsafe) private static var key: UInt8 = 0
    private let printed = NSHashTable<UIImage>.weakObjects()

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(letGo),
            name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    /// Small pictures only: made on the main thread.
    func print(of picture: UIImage, on tone: Tone) -> UIImage {
        guard tone != .white else { return picture }
        if let made = objc_getAssociatedObject(picture, &Self.key) as? Print, made.tone == tone {
            // The reader in another window may have made it, and be gone by
            // the time memory runs short.
            printed.add(picture)
            return made.image
        }
        let image = DecodedImage(image: picture, sourcePixelSize: picture.size).printed(on: tone).image
        // Where nothing could be printed: a picture must not keep itself.
        guard image !== picture else { return picture }
        objc_setAssociatedObject(picture, &Self.key, Print(image, on: tone), .OBJC_ASSOCIATION_RETAIN)
        printed.add(picture)
        return image
    }

    @objc private func letGo() {
        for picture in printed.allObjects {
            objc_setAssociatedObject(picture, &Self.key, nil, .OBJC_ASSOCIATION_RETAIN)
        }
        printed.removeAllObjects()
    }
}
