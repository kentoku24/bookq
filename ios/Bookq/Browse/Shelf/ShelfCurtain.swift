import BookqCore
import UIKit

/// The page a book is opened at, for the way in and the way out.
struct ShelfPage: Equatable {
    /// The work and the image in it.
    var path: String
    var name: String
    /// `/thumb` by width, and what the reader itself will ask for.
    var thumbs: [Int: URL]
    var full: URL

    var key: String { ServerPath.key(path + "/" + name) }

    /// The sharpest decode in memory right now.
    var image: UIImage? {
        let pipeline = ImagePipeline.shared
        if let page = pipeline.cachedAnySize(for: full) { return page.image }
        for url in thumbs.sorted(by: { $0.key > $1.key }).map(\.value) {
            if let thumb = pipeline.cachedAnySize(for: url) { return thumb.image }
        }
        return nil
    }
}

/// Lies over the whole window for the last steps into a book (and the
/// first ones out of it): the page grows from the paper to exactly where
/// the reader shows it, on the reader's background, and the reader is
/// swapped in underneath. Hides the bars and the moment the reader needs
/// to come up.
final class ShelfCurtain: UIView {
    private let backdrop = UIView()
    private let picture = UIImageView()
    var page: ShelfPage?

    init(page: ShelfPage?, background: UIColor) {
        self.page = page
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        backdrop.backgroundColor = background
        backdrop.alpha = 0
        addSubview(backdrop)
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.alpha = 0
        addSubview(picture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Draws the state at `t` (0 = on the shelf, 1 = in the reader) with
    /// the book's paper at `paper`.
    func show(_ t: Float, paper: CGRect) {
        guard let superview else { return }
        if frame != superview.bounds { frame = superview.bounds }
        backdrop.frame = bounds
        backdrop.alpha = CGFloat(ShelfMath.phase(t, 0.62, 0.97))
        // Side by side pages fill a wide screen: only the dark then.
        guard bounds.height > bounds.width, let image = page?.image,
              image.size.width > 0, image.size.height > 0 else {
            picture.alpha = 0
            return
        }
        if picture.image !== image { picture.image = image }
        picture.alpha = CGFloat(ShelfMath.phase(t, 0.60, 0.68))
        let s = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = CGSize(width: image.size.width * s, height: image.size.height * s)
        let rest = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        // Only once it covers the printed page: two of them would show.
        let m = CGFloat(ShelfMath.phase(t, 0.68, 1))
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * m }
        picture.frame = CGRect(x: mix(paper.minX, rest.minX), y: mix(paper.minY, rest.minY),
                               width: mix(paper.width, rest.width),
                               height: mix(paper.height, rest.height))
    }

    /// The reader stands behind it now.
    func lift() {
        UIView.animate(withDuration: 0.2, delay: 0, options: .curveEaseOut) {
            self.alpha = 0
        } completion: { _ in
            self.removeFromSuperview()
        }
    }
}
