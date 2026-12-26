import BookqCore
import UIKit

/// What was on screen of a long page before its margins changed. It lies over
/// the pieces of the new cut, each part of the page where it belongs now,
/// until those on screen are there (`LongStripView`).
@MainActor
final class LongStripRemains: UIView {
    private var parts: [(view: UIImageView, crop: PageCrop)] = []
    /// As much of the page as this holds in memory, in points of its height.
    private(set) var height: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        // A margin that is not there any more must not show beside the page.
        clipsToBounds = true
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("LongStripRemains is created in code only")
    }

    var isEmpty: Bool { parts.isEmpty }
    var images: [UIImage] { parts.compactMap(\.view.image) }

    /// Takes over the pictures of the pieces of `layout`, by index.
    func take(_ pictures: [Int: UIImage], of layout: LongStrip) {
        clear()
        let count = Double(layout.pieceCount), page = layout.crop
        for (index, picture) in pictures {
            let view = UIImageView(image: picture)
            view.contentMode = .scaleToFill
            addSubview(view)
            parts.append((view, PageCrop(x: page.x, y: page.heightOnPage(ofShown: Double(index) / count),
                                         width: page.width, height: page.height / count)))
        }
        height = layout.height / CGFloat(count) * CGFloat(parts.count)
    }

    /// The page is cut to `crop` now and fills `frame`.
    func lay(in frame: CGRect, showing crop: PageCrop) {
        self.frame = frame
        for part in parts { part.view.frame = crop.place(of: part.crop, in: bounds) }
    }

    func clear() {
        for part in parts { part.view.removeFromSuperview() }
        parts = []
        height = 0
    }
}
