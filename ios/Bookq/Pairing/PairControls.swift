import BookqCore
import UIKit

/// What there is to operate while two devices show one book.
@MainActor
final class PairControls: UIView {
    enum Action { case shelf, swap, shift, pairing }
    var onAction: ((Action) -> Void)?
    /// To this spread of the chapter.
    var onJump: ((Int) -> Void)?

    struct Content: Equatable {
        var title = ""
        /// The spread in the whole book.
        var index = 0
        var total = 0
        /// The chapter: where it begins, and how many spreads it has.
        var first = 0
        var count = 1
        var isShifted = false
        /// The book can be moved now.
        var isLive = false
    }

    var content = Content() { didSet { if content != oldValue { refresh() } } }
    /// A phone on its side: the page must stay in view.
    var isLow = false { didSet { if isLow != oldValue { UIView.performWithoutAnimation(flatten) } } }

    private let title = UILabel(.text(.headline, .semibold))
    private let count = UILabel(.figures(.subheadline), .quiet)
    private let scrubber = Scrubber()
    private lazy var swap = UIButton.named("左右を入れ替え", "arrow.left.arrow.right") { [weak self] in self?.onAction?(.swap) }
    private lazy var shift = UIButton.named("1ページずらす", "book.pages") { [weak self] in self?.onAction?(.shift) }
    private let line = UIStackView()
    private let buttons = UIStackView()
    private let all = UIStackView()
    private var above: NSLayoutConstraint!
    private var below: NSLayoutConstraint!

    init() {
        super.init(frame: .zero)
        backgroundColor = .panel
        accessibilityIdentifier = "pairControls"
        maximumContentSizeCategory = .accessibilityMedium
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        count.accessibilityIdentifier = "pairCount"
        for v in [title, count] { line.addArrangedSubview(v) }
        line.spacing = 12
        for b in [
            .named("棚", "books.vertical") { [weak self] in self?.onAction?(.shelf) },
            swap, shift,
            .named("ペアリング", "person.2") { [weak self] in self?.onAction?(.pairing) },
        ] as [UIButton] { buttons.addArrangedSubview(b) }
        buttons.distribution = .fillEqually
        for v in [line, scrubber, buttons] { all.addArrangedSubview(v) }
        all.axis = .vertical
        all.spacing = 4
        all.translatesAutoresizingMaskIntoConstraints = false
        addSubview(all)
        let width = all.widthAnchor.constraint(equalToConstant: 640)
        width.priority = .init(990)
        above = all.topAnchor.constraint(equalTo: topAnchor, constant: 14)
        below = all.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -2)
        NSLayoutConstraint.activate([
            above, below,
            all.centerXAnchor.constraint(equalTo: centerXAnchor),
            all.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: 20),
            width,
        ])
        scrubber.onScrub = { [weak self] page, _ in self?.tell(page) }
        scrubber.onDone = { [weak self] page in
            guard let self else { return }
            if let page, page != content.index - content.first { onJump?(page) }
            // Until the other device has agreed, it is where it was.
            refresh()
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// `page`: of the chapter.
    private func tell(_ page: Int) {
        count.text = content.total == 0 ? nil : "\(content.first + page + 1) / \(content.total)"
        count.accessibilityLabel = content.total == 0 ? nil : "見開き\(content.total)のうち\(content.first + page + 1)"
    }

    private func refresh() {
        let c = content
        title.text = c.title
        swap.isEnabled = c.isLive
        shift.isEnabled = c.isLive
        c.isShifted ? shift.rename("ずらしを戻す", "book") : shift.rename("1ページずらす", "book.pages")
        guard !scrubber.isTracking else { return }
        tell(c.index - c.first)
        scrubber.count = c.count
        scrubber.page = c.index - c.first
        scrubber.isEnabled = c.isLive && c.count > 1
        scrubber.alpha = scrubber.isEnabled ? 1 : 0.4
        scrubber.accessibilityValue = count.text
    }

    /// Title, line and count in one row; the names beside their symbols.
    private func flatten() {
        scrubber.removeFromSuperview()
        if isLow { line.insertArrangedSubview(scrubber, at: 1) } else { all.insertArrangedSubview(scrubber, at: 1) }
        line.alignment = isLow ? .center : .fill
        least.isActive = isLow
        above.constant = isLow ? 2 : 14
        below.constant = isLow ? 9 : -2
        for case let b as UIButton in buttons.arrangedSubviews {
            b.configuration?.imagePlacement = isLow ? .leading : .top
            b.configuration?.contentInsets = .init(top: isLow ? 4 : 8, leading: 2, bottom: isLow ? 4 : 8, trailing: 2)
        }
    }
    private lazy var least = scrubber.widthAnchor.constraint(greaterThanOrEqualToConstant: 260)
}
