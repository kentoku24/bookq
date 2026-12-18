import BookqCore
import UIKit

// MARK: - Metrics (deterministic, computed once per layout pass)

@MainActor
enum BrowseCellMetrics {
    static let horizontalInset: CGFloat = 8
    static let spacing: CGFloat = 8
    static let coverCorner: CGFloat = 8
    static let titleFont = UIFont.preferredFont(forTextStyle: .caption1)
    static let parentFont = UIFont.preferredFont(forTextStyle: .caption2)
    static let metaFont = UIFont.systemFont(ofSize: 9, weight: .medium)
    static let listThumbHeight: CGFloat = 44
    static let cardThumbHeight: CGFloat = 72

    static func titleHeight() -> CGFloat { ceil(titleFont.lineHeight) * 2 }
    static func parentHeight(_ item: BrowseItem) -> CGFloat {
        item.parentTitle == nil ? 0 : ceil(parentFont.lineHeight) + 1
    }
    static func metaHeight(_ item: BrowseItem) -> CGFloat {
        item.metadataText == nil ? 0 : 15
    }

    static func columns(layoutMode: AppConfig.LayoutMode, width: CGFloat,
                        regular: Bool) -> Int {
        switch layoutMode {
        case .tile:
            return BrowseModel.gridColumns(
                isTileLayout: true,
                minimum: regular ? 150 : 110,
                availableWidth: width - horizontalInset * 2,
                spacing: spacing)
        case .list, .card:
            return 1
        }
    }

    static func itemWidth(collectionWidth: CGFloat,
                          layoutMode: AppConfig.LayoutMode,
                          regular: Bool,
                          scale: CGFloat = 2) -> CGFloat {
        let available = max(collectionWidth - horizontalInset * 2, 1)
        let cols = columns(layoutMode: layoutMode, width: collectionWidth,
                           regular: regular)
        let gaps = spacing * CGFloat(max(cols - 1, 0))
        let raw = max(1, (available - gaps) / CGFloat(cols))
        // Floor to the pixel grid so n columns never overflow the row by
        // a sub-point rounding remainder in UICollectionViewFlowLayout.
        let s = max(scale, 1)
        return max(1, floor(raw * s) / s)
    }

    static func thumbHeight(layoutMode: AppConfig.LayoutMode) -> CGFloat {
        switch layoutMode {
        case .list: return listThumbHeight
        case .card: return cardThumbHeight
        case .tile: return 0
        }
    }

    static func size(for item: BrowseItem, layoutMode: AppConfig.LayoutMode,
                     collectionWidth: CGFloat, regular: Bool,
                     scale: CGFloat = 2) -> CGSize {
        let width = itemWidth(collectionWidth: collectionWidth,
                              layoutMode: layoutMode, regular: regular,
                              scale: scale)
        switch layoutMode {
        case .tile:
            let coverH = width * 1.5
            let textH = 4 + titleHeight() + parentHeight(item) + metaHeight(item)
            return CGSize(width: width, height: ceil(coverH + textH))
        case .list, .card:
            let thumbH = thumbHeight(layoutMode: layoutMode)
            let textH = 6 + titleHeight() + parentHeight(item) + metaHeight(item) + 4
            return CGSize(width: width, height: ceil(max(thumbH + 12, textH)))
        }
    }

    /// Decode target for a cell's cover at the current layout width. Both
    /// the cell and the collection-view prefetcher use this exact formula
    /// so prefetched images hit the cache key the cell asks for.
    static func coverPixelSize(layoutMode: AppConfig.LayoutMode,
                               itemWidth: CGFloat,
                               scale: CGFloat) -> Int {
        switch layoutMode {
        case .tile:
            return RemoteImageLoader.pixelSize(
                for: CGSize(width: itemWidth, height: itemWidth * 1.5),
                scale: scale)
        case .list:
            return RemoteImageLoader.pixelSize(
                for: CGSize(width: listThumbHeight * 2 / 3,
                            height: listThumbHeight), scale: scale)
        case .card:
            return RemoteImageLoader.pixelSize(
                for: CGSize(width: cardThumbHeight * 2 / 3,
                            height: cardThumbHeight), scale: scale)
        }
    }
}

// MARK: - Small drawing helpers

private final class ProgressStripView: UIView {
    private let fillLayer = CALayer()
    private var fractionWidth: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
        fillLayer.backgroundColor = UIColor.systemBlue.cgColor
        layer.addSublayer(fillLayer)
        fillLayer.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func setProgress(_ progress: Double) {
        fractionWidth = CGFloat(min(max(progress, 0), 1))
        fillLayer.isHidden = fractionWidth <= 0
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.frame = CGRect(x: 0, y: bounds.height - 3,
                                 width: bounds.width * fractionWidth, height: 3)
        CATransaction.commit()
    }
}

private final class PillLabel: UILabel {
    var hInset: CGFloat = 6
    var vInset: CGFloat = 2

    override init(frame: CGRect) {
        super.init(frame: frame)
        font = .systemFont(ofSize: 9, weight: .semibold)
        textColor = .white
        backgroundColor = UIColor.black.withAlphaComponent(0.72)
        layer.cornerRadius = 8
        layer.masksToBounds = true
        textAlignment = .center
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + hInset * 2, height: s.height + vInset * 2)
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.insetBy(dx: hInset, dy: vInset - 1))
    }
}

/// Download-state button — same state machine as the old SwiftUI
/// `OfflineButton`, drawn natively so scrolling cells never mount a
/// hosting controller.
@MainActor
final class OfflineIconButton: UIButton {
    private let ringLayer = CAShapeLayer()
    private let iconView = UIImageView()
    private let stopView = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.black.withAlphaComponent(0.58)
        layer.cornerRadius = 17
        clipsToBounds = true
        ringLayer.fillColor = UIColor.clear.cgColor
        ringLayer.strokeColor = UIColor.white.cgColor
        ringLayer.lineWidth = 2.5
        ringLayer.lineCap = .round
        layer.addSublayer(ringLayer)
        iconView.contentMode = .center
        iconView.tintColor = .white
        iconView.isUserInteractionEnabled = false
        addSubview(iconView)
        stopView.backgroundColor = .white
        stopView.layer.cornerRadius = 1.5
        stopView.isUserInteractionEnabled = false
        addSubview(stopView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        iconView.frame = bounds
        let side: CGFloat = 8
        stopView.frame = CGRect(x: (bounds.width - side) / 2,
                                y: (bounds.height - side) / 2,
                                width: side, height: side)
        let radius = bounds.width / 2 - 6
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let path = UIBezierPath(arcCenter: center, radius: radius,
                                startAngle: -.pi / 2,
                                endAngle: .pi * 1.5, clockwise: true)
        ringLayer.frame = bounds
        ringLayer.path = path.cgPath
    }

    func update(state: OfflineStore.BtnState, pct: Double) {
        let symbolPoint = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        switch state {
        case .downloading, .listing:
            iconView.isHidden = true
            ringLayer.isHidden = false
            ringLayer.strokeStart = 0
            ringLayer.strokeEnd = state == .listing ? 0.25 : CGFloat(max(pct, 0.02))
            stopView.isHidden = state != .downloading
        case .idle, .partial, .complete, .confirmDelete, .stopping, .deleting:
            ringLayer.isHidden = true
            stopView.isHidden = true
            iconView.isHidden = false
            let name: String
            switch state {
            case .idle: name = "arrow.down"
            case .partial: name = "arrow.down.circle"
            case .complete: name = "checkmark"
            case .confirmDelete: name = "trash.fill"
            case .stopping, .deleting: name = "ellipsis"
            default: name = "arrow.down"
            }
            iconView.image = UIImage(systemName: name, withConfiguration: symbolPoint)
            switch state {
            case .complete: iconView.tintColor = .systemGreen
            case .confirmDelete: iconView.tintColor = .systemRed
            case .partial: iconView.tintColor = .systemYellow
            default: iconView.tintColor = .white
            }
        }
        accessibilityLabel = Self.accessibility(for: state)
    }

    static func accessibility(for state: OfflineStore.BtnState) -> String {
        switch state {
        case .idle: return "ダウンロード"
        case .downloading: return "ダウンロード中（タップで停止）"
        case .partial: return "一部ダウンロード済み"
        case .complete: return "完了（タップで削除確認）"
        case .confirmDelete: return "確認: もう一度タップで削除"
        case .deleting: return "削除中"
        case .stopping: return "停止中"
        case .listing: return "一覧取得中"
        }
    }
}

// MARK: - Cell

@MainActor
final class BrowseCell: UICollectionViewCell {
    static let reuseIdentifier = "BrowseCell"

    private let coverContainer = UIView()
    private let coverImageView = UIImageView()
    private let placeholderIcon = UIImageView()
    private let failureIcon = UIImageView()
    private let progressStrip = ProgressStripView()
    private let titleLabel = UILabel()
    private let parentLabel = UILabel()
    private let metaLabel = UILabel()
    private let unavailableBadge = PillLabel()
    private let visBadge = PillLabel()
    private let selfBadge = UIImageView()
    private let tileButton = UIButton(type: .custom)
    private let offlineButton = OfflineIconButton()
    private let visibilityButton = UIButton(type: .custom)

    private var item: BrowseItem?
    private var layoutMode: AppConfig.LayoutMode = .tile
    private var onTap: ((BrowseItem) -> Void)?
    private var onOffline: ((BrowseItem, UIView) -> Void)?
    private var onVisibility: ((BrowseItem) -> Void)?
    private var imageTask: Task<Void, Never>?
    private var imageURL: URL?
    private var imagePixelSize: Int?
    private var imageToken = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        backgroundColor = .clear
        setupViews()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupViews() {
        coverContainer.clipsToBounds = true
        coverContainer.layer.cornerRadius = BrowseCellMetrics.coverCorner
        coverContainer.backgroundColor = UIColor(white: 0.14, alpha: 1)
        coverContainer.isUserInteractionEnabled = false
        coverImageView.contentMode = .scaleAspectFill
        coverImageView.clipsToBounds = true
        coverImageView.isAccessibilityElement = false
        coverContainer.addSubview(coverImageView)

        placeholderIcon.contentMode = .center
        placeholderIcon.tintColor = UIColor(white: 0.55, alpha: 1)
        placeholderIcon.image = UIImage(
            systemName: "book.closed",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
        placeholderIcon.isAccessibilityElement = false
        coverContainer.addSubview(placeholderIcon)

        failureIcon.contentMode = .center
        failureIcon.tintColor = .systemOrange
        failureIcon.image = UIImage(
            systemName: "exclamationmark.triangle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        failureIcon.isHidden = true
        failureIcon.isAccessibilityElement = false
        coverContainer.addSubview(failureIcon)

        progressStrip.isAccessibilityElement = false
        coverContainer.addSubview(progressStrip)

        unavailableBadge.text = "オフライン"
        unavailableBadge.isHidden = true
        unavailableBadge.isAccessibilityElement = true
        coverContainer.addSubview(unavailableBadge)

        visBadge.isHidden = true
        visBadge.isAccessibilityElement = true
        coverContainer.addSubview(visBadge)

        selfBadge.image = UIImage(
            systemName: "book.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        selfBadge.tintColor = .white
        selfBadge.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        selfBadge.layer.cornerRadius = 11
        selfBadge.clipsToBounds = true
        selfBadge.contentMode = .center
        selfBadge.isHidden = true
        selfBadge.isAccessibilityElement = false
        coverContainer.addSubview(selfBadge)

        titleLabel.font = BrowseCellMetrics.titleFont
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isAccessibilityElement = false

        parentLabel.font = BrowseCellMetrics.parentFont
        parentLabel.textColor = .secondaryLabel
        parentLabel.numberOfLines = 1
        parentLabel.lineBreakMode = .byTruncatingMiddle
        parentLabel.isAccessibilityElement = false

        metaLabel.font = BrowseCellMetrics.metaFont
        metaLabel.textColor = .secondaryLabel
        metaLabel.numberOfLines = 1
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.isAccessibilityElement = false

        tileButton.backgroundColor = .clear
        tileButton.addTarget(self, action: #selector(tileTapped), for: .touchUpInside)
        tileButton.accessibilityTraits = .button

        offlineButton.addTarget(self, action: #selector(offlineTapped), for: .touchUpInside)
        visibilityButton.backgroundColor = UIColor.black.withAlphaComponent(0.58)
        visibilityButton.layer.cornerRadius = 15
        visibilityButton.clipsToBounds = true
        visibilityButton.tintColor = .white
        visibilityButton.addTarget(self, action: #selector(visibilityTapped), for: .touchUpInside)

        contentView.addSubview(coverContainer)
        contentView.addSubview(titleLabel)
        contentView.addSubview(parentLabel)
        contentView.addSubview(metaLabel)
        contentView.addSubview(tileButton)
        contentView.addSubview(offlineButton)
        contentView.addSubview(visibilityButton)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        imageTask?.cancel()
        imageTask = nil
        imageToken += 1
        imageURL = nil
        imagePixelSize = nil
        coverImageView.image = nil
        placeholderIcon.isHidden = false
        failureIcon.isHidden = true
        item = nil
        onTap = nil
        onOffline = nil
        onVisibility = nil
    }

    func configure(item: BrowseItem,
                   layout: AppConfig.LayoutMode,
                   coverPixelSize: Int,
                   offlineStore: OfflineStore,
                   onTap: @escaping (BrowseItem) -> Void,
                   onOffline: @escaping (BrowseItem, UIView) -> Void,
                   onVisibility: @escaping (BrowseItem) -> Void) {
        self.item = item
        self.layoutMode = layout
        self.onTap = onTap
        self.onOffline = onOffline
        self.onVisibility = onVisibility

        tileButton.accessibilityIdentifier = item.accessibilityIdentifier
        tileButton.accessibilityLabel = item.title
        titleLabel.text = item.title
        parentLabel.text = item.parentTitle
        parentLabel.isHidden = item.parentTitle == nil
        metaLabel.text = item.metadataText
        metaLabel.isHidden = item.metadataText == nil

        unavailableBadge.isHidden = !item.unavailable
        if let badge = item.visBadge {
            visBadge.text = badge
            visBadge.isHidden = false
            visBadge.accessibilityIdentifier = "visBadge:\(item.path)"
        } else {
            visBadge.isHidden = true
        }
        selfBadge.isHidden = item.kind != .selfTile

        visibilityButton.isHidden = !item.visToggle
        visibilityButton.accessibilityIdentifier = "visToggle:\(item.path)"
        visibilityButton.accessibilityLabel = item.visHidden ? "再表示する" : "非表示にする"
        let eyeConfig = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        visibilityButton.setImage(
            UIImage(systemName: item.visHidden ? "eye.slash.fill" : "eye.fill",
                    withConfiguration: eyeConfig), for: .normal)

        offlineButton.isHidden = !item.showOffline
        offlineButton.accessibilityIdentifier = "offlineBtn:\(item.path)"
        refreshOffline(store: offlineStore)

        contentView.alpha = item.unavailable ? 0.55 : 1
        progressStrip.setProgress(item.progress)

        setCover(url: item.coverURL, pixelSize: coverPixelSize)
        // Badges (offline / hidden) are positioned in layoutSubviews, and
        // a same-id reconfigure can toggle them without changing the cell
        // geometry. Always re-run layout so their frames leave `.zero`.
        setNeedsLayout()
    }

    func refreshOffline(store: OfflineStore) {
        guard let item, item.showOffline else { return }
        let state = store.buttonState(item.path, leaves: item.leaves)
        let pct = store.progressPct[item.path]
            ?? store.partialProgress(leaves: item.leaves).pct
        offlineButton.update(state: state, pct: pct)
    }

    private func setCover(url: URL?, pixelSize: Int) {
        if imageURL == url && imagePixelSize == pixelSize,
           coverImageView.image != nil || imageTask != nil {
            return
        }
        if imageURL == url, coverImageView.image != nil,
           let oldSize = imagePixelSize, oldSize >= pixelSize {
            return
        }
        imageTask?.cancel()
        imageTask = nil
        imageToken += 1
        imageURL = url
        imagePixelSize = pixelSize
        coverImageView.image = nil
        placeholderIcon.isHidden = false
        failureIcon.isHidden = true
        guard let url else { return }
        let loader = RemoteImageLoader.shared
        if let cached = loader.image(for: url, maxPixelSize: pixelSize) {
            applyImage(cached)
            return
        }
        let token = imageToken
        imageTask = Task { @MainActor [weak self] in
            let image = await loader.load(url, maxPixelSize: pixelSize)
            guard let self, !Task.isCancelled,
                  self.imageToken == token, self.imageURL == url else { return }
            self.imageTask = nil
            if let image {
                self.applyImage(image)
            } else {
                self.coverImageView.image = nil
                self.placeholderIcon.isHidden = true
                self.failureIcon.isHidden = false
            }
        }
    }

    private func applyImage(_ image: UIImage) {
        coverImageView.image = image
        placeholderIcon.isHidden = true
        failureIcon.isHidden = true
    }

    // MARK: Actions

    @objc private func tileTapped() {
        guard let item else { return }
        onTap?(item)
    }

    @objc private func offlineTapped() {
        guard let item else { return }
        onOffline?(item, offlineButton)
    }

    @objc private func visibilityTapped() {
        guard let item else { return }
        onVisibility?(item)
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        let h = contentView.bounds.height
        guard w > 0, h > 0 else { return }
        let item = self.item
        switch layoutMode {
        case .tile:
            let coverH = w * 1.5
            coverContainer.layer.cornerRadius = BrowseCellMetrics.coverCorner
            coverContainer.frame = CGRect(x: 0, y: 0, width: w, height: coverH)
            coverImageView.frame = coverContainer.bounds
            placeholderIcon.frame = coverContainer.bounds
            failureIcon.frame = coverContainer.bounds
            progressStrip.frame = coverContainer.bounds
            selfBadge.frame = CGRect(x: 8, y: coverH - 30, width: 22, height: 22)
            layoutBadges(in: coverContainer.bounds)
            var y = coverH + 4
            let titleH = BrowseCellMetrics.titleHeight()
            titleLabel.frame = CGRect(x: 0, y: y, width: w, height: titleH)
            y += titleH
            if let item, item.parentTitle != nil {
                let ph = BrowseCellMetrics.parentHeight(item)
                parentLabel.frame = CGRect(x: 0, y: y, width: w, height: ph)
                y += ph
            } else {
                parentLabel.frame = .zero
            }
            if let item, item.metadataText != nil {
                metaLabel.frame = CGRect(x: 0, y: y, width: w,
                                         height: BrowseCellMetrics.metaHeight(item))
            } else {
                metaLabel.frame = .zero
            }
            tileButton.frame = contentView.bounds
            offlineButton.frame = CGRect(x: w - 39, y: 5, width: 34, height: 34)
            visibilityButton.frame = CGRect(x: w - 35, y: coverH - 35,
                                            width: 30, height: 30)
        case .list, .card:
            let thumbH = BrowseCellMetrics.thumbHeight(layoutMode: layoutMode)
            let thumbW = floor(thumbH * 2 / 3)
            let thumbFrame = CGRect(x: 0, y: (h - thumbH) / 2,
                                    width: thumbW, height: thumbH)
            coverContainer.frame = thumbFrame
            coverContainer.layer.cornerRadius = 5
            coverImageView.frame = coverContainer.bounds
            placeholderIcon.frame = coverContainer.bounds
            failureIcon.frame = coverContainer.bounds
            progressStrip.frame = coverContainer.bounds
            selfBadge.frame = CGRect(x: thumbW - 24, y: thumbH - 24,
                                     width: 18, height: 18)
            layoutBadges(in: coverContainer.bounds, compact: true)
            let textX = thumbW + 10
            let textW = max(10, w - textX)
            var y: CGFloat = 6
            let titleH = BrowseCellMetrics.titleHeight()
            titleLabel.frame = CGRect(x: textX, y: y, width: textW, height: titleH)
            y += titleH
            if let item, item.parentTitle != nil {
                let ph = BrowseCellMetrics.parentHeight(item)
                parentLabel.frame = CGRect(x: textX, y: y, width: textW, height: ph)
                y += ph
            } else {
                parentLabel.frame = .zero
            }
            if let item, item.metadataText != nil {
                metaLabel.frame = CGRect(x: textX, y: y, width: textW,
                                         height: BrowseCellMetrics.metaHeight(item))
            } else {
                metaLabel.frame = .zero
            }
            tileButton.frame = contentView.bounds
            offlineButton.frame = CGRect(x: w - 39, y: 5, width: 34, height: 34)
            visibilityButton.frame = CGRect(x: w - 39 - 34, y: 5,
                                            width: 30, height: 30)
        }
    }

    private func layoutBadges(in bounds: CGRect, compact: Bool = false) {
        let x: CGFloat = compact ? 3 : 5
        let badgeH: CGFloat = compact ? 14 : 17
        var y: CGFloat = compact ? 3 : 5
        func sized(_ label: UILabel) -> CGSize {
            let fit = label.sizeThatFits(CGSize(width: bounds.width - 10, height: badgeH))
            return CGSize(width: min(fit.width, bounds.width - 12), height: badgeH)
        }
        unavailableBadge.hInset = compact ? 4 : 6
        visBadge.hInset = compact ? 4 : 6
        if !unavailableBadge.isHidden {
            let s = sized(unavailableBadge)
            unavailableBadge.frame = CGRect(x: x, y: y, width: s.width, height: badgeH)
            y += badgeH + 3
        } else {
            unavailableBadge.frame = .zero
        }
        if !visBadge.isHidden {
            let s = sized(visBadge)
            visBadge.frame = CGRect(x: x, y: y, width: s.width, height: badgeH)
        } else {
            visBadge.frame = .zero
        }
    }
}
