import UIKit

extension UIColor {
    // `ink`, around the page, comes from the asset catalogue, so that the
    // launch screen has the very same colour. It is not quite black: a page in
    // the dark should not look cut out.
    static let panel = UIColor(red: 0.086, green: 0.08, blue: 0.073, alpha: 1)
    static let words = UIColor(red: 0.90, green: 0.87, blue: 0.82, alpha: 1)
    static let quiet = UIColor(red: 0.90, green: 0.87, blue: 0.82, alpha: 0.74)
    static let faint = UIColor(red: 0.90, green: 0.87, blue: 0.82, alpha: 0.16)
}

extension UIFont {
    static func text(_ style: TextStyle, _ weight: Weight = .regular) -> UIFont {
        let size = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
        return UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight))
    }

    /// Page numbers do not jitter while they count.
    /// For words that share a line with something else and must not push it off.
    @MainActor static func text(_ style: TextStyle, upTo limit: UIContentSizeCategory) -> UIFont {
        let now = UIApplication.shared.preferredContentSizeCategory
        return .preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: min(now, limit)))
    }

    static func figures(_ style: TextStyle, _ weight: Weight = .regular) -> UIFont {
        let size = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
        return UIFontMetrics(forTextStyle: style).scaledFont(for: .monospacedDigitSystemFont(ofSize: size, weight: weight))
    }
}

extension UILabel {
    convenience init(_ font: UIFont, _ color: UIColor = .words, lines: Int = 1) {
        self.init()
        self.font = font
        textColor = color
        numberOfLines = lines
        adjustsFontForContentSizeCategory = true
    }
}

extension UIButton {
    /// A symbol with its name under it. The name is never left out: a symbol
    /// alone has to be learned.
    static func named(_ title: String, _ symbol: String, spoken: String? = nil, _ action: @escaping () -> Void) -> UIButton {
        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: symbol)
        c.preferredSymbolConfigurationForImage = .init(pointSize: 19, weight: .regular)
        c.imagePlacement = .top
        c.imagePadding = 6
        c.contentInsets = .init(top: 8, leading: 2, bottom: 8, trailing: 2)
        c.baseForegroundColor = .words
        c.attributedTitle = AttributedString(title, attributes: AttributeContainer([.font: UIFont.text(.caption1)]))
        c.titleLineBreakMode = .byTruncatingTail
        let b = UIButton(configuration: c, primaryAction: UIAction { _ in action() })
        b.accessibilityLabel = spoken ?? title
        b.showsLargeContentViewer = true
        b.largeContentTitle = title
        b.largeContentImage = UIImage(systemName: symbol)
        b.addInteraction(UILargeContentViewerInteraction())
        b.maximumContentSizeCategory = .extraExtraLarge
        return b
    }

    func rename(_ title: String, _ symbol: String) {
        configuration?.image = UIImage(systemName: symbol)
        configuration?.attributedTitle = AttributedString(title, attributes: AttributeContainer([.font: UIFont.text(.caption1)]))
        accessibilityLabel = title
        largeContentTitle = title
    }
}
