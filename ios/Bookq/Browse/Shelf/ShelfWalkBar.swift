import UIKit

/// Where along the shelves you are: one mark per bookcase and a light on
/// the one in front. Dragging it runs along the shelves, with the
/// bookcase's sign above the finger.
final class ShelfWalkBar: UIControl {
    /// 0…1 along the shelves while a finger drags.
    var walk: (CGFloat) -> Void = { _ in }
    /// The finger left.
    var stop: () -> Void = {}
    /// One bookcase on (+1) or back (−1) — VoiceOver-style adjustment.
    var step: (Int) -> Void = { _ in }

    private let glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let marks = CAShapeLayer()
    private let light = CALayer()
    private let bubble = UILabel()
    private let bubbleGlass = UIVisualEffectView(
        effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let tick = UISelectionFeedbackGenerator()

    private var count = 0
    private var label: (Int) -> String = { _ in "" }
    private var bay = 0
    private var fraction: CGFloat = 0

    /// A 44 pt high target around a slimmer bar, at the bottom of `area`:
    /// centred where there is room beside the connectivity pill in the
    /// left corner, else right of it.
    static func frame(in area: CGRect) -> CGRect {
        let pill: CGFloat = 116, right: CGFloat = 16
        let centred = min(area.width - 2 * pill, 320)
        let y = area.maxY - 44 - 4
        guard centred < 240 else {
            return CGRect(x: area.midX - centred / 2, y: y, width: centred, height: 44)
        }
        return CGRect(x: area.minX + pill, y: y, width: max(area.width - pill - right, 60), height: 44)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.isUserInteractionEnabled = false
        glass.clipsToBounds = true
        addSubview(glass)
        marks.strokeColor = UIColor.white.withAlphaComponent(0.42).cgColor
        marks.lineWidth = 2
        marks.lineCap = .round
        glass.contentView.layer.addSublayer(marks)
        let accent = UIColor(red: 0.95, green: 0.68, blue: 0.33, alpha: 1)
        light.backgroundColor = accent.cgColor
        light.shadowColor = accent.cgColor
        light.shadowOpacity = 0.9
        light.shadowRadius = 5
        light.shadowOffset = .zero
        glass.contentView.layer.addSublayer(light)
        bubble.font = .systemFont(ofSize: 22, weight: .bold)
        bubble.textColor = .white
        bubble.textAlignment = .center
        bubbleGlass.clipsToBounds = true
        bubbleGlass.layer.cornerRadius = 14
        bubbleGlass.isUserInteractionEnabled = false
        bubbleGlass.contentView.addSubview(bubble)
        bubbleGlass.alpha = 0
        addSubview(bubbleGlass)
        isAccessibilityElement = true
        accessibilityIdentifier = "shelfWalkBar"
        accessibilityLabel = "棚の位置"
        accessibilityTraits = .adjustable
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(count: Int, label: @escaping (Int) -> String) {
        self.count = count
        self.label = label
        setNeedsLayout()
    }

    func show(bay: Int, fraction: CGFloat) {
        let moved = bay != self.bay
        self.bay = bay
        self.fraction = min(max(fraction, 0), 1)
        placeLight()
        accessibilityValue = "\(count) 棚中 \(bay + 1) 番目 \(label(bay))"
        if moved, isTracking {
            tick.selectionChanged()
            showBubble()
        }
    }

    /// Quiet while standing still, so that it does not cover the books —
    /// gone altogether on a phone on its side, where one row is all there
    /// is to see.
    func setAwake(_ awake: Bool) {
        let resting: CGFloat = traitCollection.verticalSizeClass == .compact ? 0 : 0.5
        let to: CGFloat = awake || isTracking ? 1 : resting
        guard alpha != to else { return }
        UIView.animate(withDuration: awake ? 0.15 : 0.6, delay: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) { self.alpha = to }
    }

    private var track: CGRect { glass.frame.insetBy(dx: 18, dy: 0) }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds.insetBy(dx: 0, dy: 9)
        glass.layer.cornerRadius = glass.bounds.height / 2
        // Past what fits as separate marks the bar shows a sample of them.
        let shown = min(max(count, 2), Int(track.width / 7))
        let path = UIBezierPath()
        for i in 0..<shown {
            let x = 18 + track.width * CGFloat(i) / CGFloat(shown - 1)
            path.move(to: CGPoint(x: x, y: glass.bounds.midY - 3))
            path.addLine(to: CGPoint(x: x, y: glass.bounds.midY + 3))
        }
        marks.path = path.cgPath
        placeLight()
    }

    private func placeLight() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let h: CGFloat = isTracking ? 18 : 14
        light.frame = CGRect(x: 18 + track.width * fraction - 2.5, y: glass.bounds.midY - h / 2,
                             width: 5, height: h)
        light.cornerRadius = 2.5
        CATransaction.commit()
    }

    private func showBubble() {
        bubble.text = label(bay)
        let text = bubble.sizeThatFits(CGSize(width: 260, height: 40))
        let size = CGSize(width: min(max(text.width + 36, 76), bounds.width + 60), height: 48)
        let x = min(max(18 + track.width * fraction - size.width / 2, -40),
                    bounds.width - size.width + 40)
        bubbleGlass.frame = CGRect(origin: CGPoint(x: x, y: -size.height - 6), size: size)
        bubble.frame = bubbleGlass.bounds.insetBy(dx: 12, dy: 6)
    }

    private func follow(_ touch: UITouch) {
        guard track.width > 0 else { return }
        walk(min(max((touch.location(in: self).x - 18) / track.width, 0), 1))
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        tick.prepare()
        showBubble()
        UIView.animate(withDuration: 0.15) { self.bubbleGlass.alpha = 1 }
        follow(touch)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        follow(touch)
        showBubble()
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) { finish() }

    override func cancelTracking(with event: UIEvent?) { finish() }

    private func finish() {
        UIView.animate(withDuration: 0.25, delay: 0.15) { self.bubbleGlass.alpha = 0 }
        stop()
    }

    override func accessibilityIncrement() { step(1) }

    override func accessibilityDecrement() { step(-1) }
}
