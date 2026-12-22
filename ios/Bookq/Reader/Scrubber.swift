import BookqCore
import UIKit

/// The volume as a line, read right to left like everything else.
@MainActor
final class Scrubber: UIControl {
    var count = 1 { didSet { setNeedsDisplay() } }
    var chapters: [Int] = [] { didSet { setNeedsDisplay() } }
    var marks: Set<Int> = [] { didSet { setNeedsDisplay() } }
    /// The place the reader came from.
    var origin: Int? { didSet { setNeedsDisplay() } }
    var page = 0 { didSet { if page != oldValue { setNeedsDisplay() } } }
    var onScrub: ((Int, CGFloat) -> Void)?
    var onDone: ((Int?) -> Void)?
    private let tick = UISelectionFeedbackGenerator()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = "ページ"
        accessibilityIdentifier = "scrubber"
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 44) }

    private let margin: CGFloat = 7

    private func at(_ p: Int) -> CGFloat {
        let f = count > 1 ? CGFloat(p) / CGFloat(count - 1) : 0
        return bounds.width - margin - f * (bounds.width - margin * 2)
    }

    override func draw(_ rect: CGRect) {
        let y = bounds.midY
        func bar(_ x0: CGFloat, _ x1: CGFloat, _ h: CGFloat, _ c: UIColor) {
            c.setFill()
            UIBezierPath(rect: CGRect(x: min(x0, x1), y: y - h / 2, width: abs(x1 - x0), height: h)).fill()
        }
        bar(at(0), at(count - 1), 2, .faint)
        bar(at(0), at(page), 2, .quiet)
        for c in chapters where c > 0 { bar(at(c) - 0.5, at(c) + 0.5, 12, .quiet) }
        for m in marks {
            UIColor.words.setFill()
            let x = at(m), p = UIBezierPath()
            p.move(to: CGPoint(x: x - 3.5, y: y - 17))
            p.addLine(to: CGPoint(x: x + 3.5, y: y - 17))
            p.addLine(to: CGPoint(x: x + 3.5, y: y - 8))
            p.addLine(to: CGPoint(x: x, y: y - 11))
            p.addLine(to: CGPoint(x: x - 3.5, y: y - 8))
            p.close()
            p.fill()
        }
        if let origin {
            UIColor.words.setStroke()
            let p = UIBezierPath(ovalIn: CGRect(x: at(origin) - 4, y: y - 4, width: 8, height: 8))
            p.lineWidth = 1.5
            p.stroke()
        }
        bar(at(page) - 1.5, at(page) + 1.5, isTracking ? 30 : 22, .words)
    }

    private func pageAt(_ t: UITouch) -> Int {
        let f = (bounds.width - margin - t.location(in: self).x) / max(bounds.width - margin * 2, 1)
        return min(max(Int((f * CGFloat(count - 1)).rounded()), 0), count - 1)
    }

    private func follow(_ t: UITouch) {
        let p = pageAt(t)
        if p != page {
            let lo = min(p, page), hi = max(p, page)
            if chapters.contains(where: { $0 > lo && $0 <= hi }) || p == origin { tick.selectionChanged() }
            page = p
        }
        onScrub?(p, at(p))
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        tick.prepare()
        setNeedsDisplay()
        follow(touch)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        follow(touch)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        setNeedsDisplay()
        onDone?(page)
    }

    override func cancelTracking(with event: UIEvent?) {
        setNeedsDisplay()
        onDone?(nil)
    }

    override func accessibilityIncrement() { go(1) }
    override func accessibilityDecrement() { go(-1) }
    private func go(_ d: Int) {
        page = min(max(page + d * max(1, count / 20), 0), count - 1)
        onDone?(page)
    }
}
