import UIKit

/// Reusable UIKit browse cell. The full-cell main button sits behind the
/// visual hierarchy (visual views disable hit-testing), while offline and
/// visibility controls are real sibling buttons above it. Images load through
/// the media pipeline and stale/reused cells are protected by a generation.
final class BrowseItemCell: UICollectionViewCell {
    static let reuseIdentifier = "BrowseItemCell"

    private let mainButton = UIButton(type: .system)
    private let coverImageView = UIImageView()
    private let textStack = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let metadataLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .bar)
    private let visibilityBadgeLabel = BrowsePaddingLabel()
    private let unavailableBadgeLabel = BrowsePaddingLabel()
    private let bookBadgeView = UIImageView()
    private let trailingIconView = UIImageView()
    private let failureBadgeView = UIImageView()
    private let offlineButton = UIButton(type: .system)
    private let visibilityButton = UIButton(type: .system)
    private let offlineProgressLayer = CAShapeLayer()

    private var openAction: (() -> Void)?
    private var offlineAction: (() -> Void)?
    private var visibilityAction: (() -> Void)?
    private var imageTask: Task<Void, Never>?
    private var presentedCoverURL: URL?
    private var loadGeneration = 0
    private var modeConstraints: [NSLayoutConstraint] = []
    private var currentModel: BrowseCellModel?
    private var appliedLayoutMode: AppConfig.LayoutMode?
    private var appliedLayoutKind: BrowseCellModel.Kind?
    private var appliedShowsVisibilityToggle: Bool?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUpViews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUpViews()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        imageTask?.cancel()
        imageTask = nil
        loadGeneration += 1
        currentModel = nil
        appliedLayoutMode = nil
        appliedLayoutKind = nil
        appliedShowsVisibilityToggle = nil
        openAction = nil
        offlineAction = nil
        visibilityAction = nil
        coverImageView.image = nil
        presentedCoverURL = nil
        failureBadgeView.isHidden = true
        progressView.progress = 0
        progressView.isHidden = true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        offlineButton.layer.cornerRadius = offlineButton.bounds.width / 2
        visibilityButton.layer.cornerRadius = visibilityButton.bounds.width / 2
        let ringRect = offlineButton.bounds.insetBy(dx: 6, dy: 6)
        offlineProgressLayer.path = UIBezierPath(ovalIn: ringRect).cgPath
    }

    // MARK: - Setup

    private func setUpViews() {
        contentView.clipsToBounds = false

        mainButton.showsTouchWhenHighlighted = true
        mainButton.addTarget(self, action: #selector(mainTapped), for: .touchUpInside)
        contentView.addSubview(mainButton)
        mainButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            mainButton.topAnchor.constraint(equalTo: contentView.topAnchor),
            mainButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            mainButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            mainButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])

        coverImageView.contentMode = .scaleAspectFill
        coverImageView.clipsToBounds = true
        coverImageView.backgroundColor = UIColor(white: 0.16, alpha: 1)
        coverImageView.isUserInteractionEnabled = false

        textStack.axis = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.isUserInteractionEnabled = false
        titleLabel.numberOfLines = 2
        subtitleLabel.numberOfLines = 1
        subtitleLabel.textColor = .secondaryLabel
        metadataLabel.numberOfLines = 2
        metadataLabel.textColor = .secondaryLabel
        metadataLabel.font = UIFontMetrics(forTextStyle: .caption2)
            .scaledFont(for: .systemFont(ofSize: 8))
        [titleLabel, subtitleLabel, metadataLabel].forEach {
            $0.adjustsFontForContentSizeCategory = true
            $0.isUserInteractionEnabled = false
            // The cell's main button already exposes the title as its
            // accessibility label; keep sublabels out of VoiceOver so the
            // title is not announced twice.
            $0.isAccessibilityElement = false
            textStack.addArrangedSubview($0)
        }

        progressView.trackTintColor = UIColor.black.withAlphaComponent(0.25)
        progressView.progressTintColor = tintColor
        progressView.isUserInteractionEnabled = false
        coverImageView.addSubview(progressView)

        configureBadge(visibilityBadgeLabel)
        configureBadge(unavailableBadgeLabel)

        bookBadgeView.image = UIImage(systemName: "book.fill")
        bookBadgeView.tintColor = .white
        bookBadgeView.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        bookBadgeView.layer.cornerRadius = 11
        bookBadgeView.clipsToBounds = true
        bookBadgeView.contentMode = .center
        bookBadgeView.isUserInteractionEnabled = false

        trailingIconView.tintColor = .tertiaryLabel
        trailingIconView.contentMode = .scaleAspectFit
        trailingIconView.isUserInteractionEnabled = false

        failureBadgeView.image = UIImage(systemName: "exclamationmark.triangle.fill")
        failureBadgeView.tintColor = .systemOrange
        failureBadgeView.contentMode = .scaleAspectFit
        failureBadgeView.isHidden = true
        failureBadgeView.isUserInteractionEnabled = false

        offlineButton.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        offlineButton.clipsToBounds = true
        offlineButton.addTarget(self, action: #selector(offlineTapped), for: .touchUpInside)
        offlineProgressLayer.fillColor = UIColor.clear.cgColor
        offlineProgressLayer.strokeColor = UIColor.white.cgColor
        offlineProgressLayer.lineWidth = 2.5
        offlineProgressLayer.lineCap = .round
        offlineProgressLayer.strokeEnd = 0
        offlineProgressLayer.zPosition = 10
        offlineProgressLayer.transform = CATransform3DMakeRotation(-.pi / 2, 0, 0, 1)
        offlineButton.layer.addSublayer(offlineProgressLayer)

        visibilityButton.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        visibilityButton.clipsToBounds = true
        visibilityButton.tintColor = .white
        visibilityButton.addTarget(self, action: #selector(visibilityTapped), for: .touchUpInside)

        [coverImageView, textStack, visibilityBadgeLabel, unavailableBadgeLabel,
         bookBadgeView, trailingIconView, failureBadgeView,
         offlineButton, visibilityButton].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview($0)
        }
        progressView.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            progressView.leadingAnchor.constraint(equalTo: coverImageView.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: coverImageView.trailingAnchor),
            progressView.bottomAnchor.constraint(equalTo: coverImageView.bottomAnchor),
            progressView.heightAnchor.constraint(equalToConstant: 3),

            visibilityBadgeLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            visibilityBadgeLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),

            unavailableBadgeLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            unavailableBadgeLabel.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),

            bookBadgeView.topAnchor.constraint(equalTo: coverImageView.topAnchor, constant: 4),
            bookBadgeView.leadingAnchor.constraint(equalTo: coverImageView.leadingAnchor, constant: 4),
            bookBadgeView.widthAnchor.constraint(equalToConstant: 22),
            bookBadgeView.heightAnchor.constraint(equalToConstant: 22),

            failureBadgeView.centerXAnchor.constraint(equalTo: coverImageView.centerXAnchor),
            failureBadgeView.centerYAnchor.constraint(equalTo: coverImageView.centerYAnchor),
            failureBadgeView.widthAnchor.constraint(equalToConstant: 26),
            failureBadgeView.heightAnchor.constraint(equalToConstant: 26),

            trailingIconView.widthAnchor.constraint(equalToConstant: 14),
            trailingIconView.heightAnchor.constraint(equalToConstant: 18),

            offlineButton.widthAnchor.constraint(equalToConstant: 34),
            offlineButton.heightAnchor.constraint(equalToConstant: 34),
            visibilityButton.widthAnchor.constraint(equalToConstant: 30),
            visibilityButton.heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    private func configureBadge(_ label: BrowsePaddingLabel) {
        label.font = .systemFont(ofSize: 9, weight: .semibold)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        label.layer.cornerRadius = 4
        label.clipsToBounds = true
        label.padding = UIEdgeInsets(top: 2, left: 5, bottom: 2, right: 5)
        label.isHidden = true
        label.isUserInteractionEnabled = false
    }

    // MARK: - Configuration

    func configure(model: BrowseCellModel,
                   onOpen: @escaping () -> Void,
                   onOffline: @escaping () -> Void,
                   onVisibility: @escaping () -> Void) {
        currentModel = model
        openAction = onOpen
        offlineAction = onOffline
        visibilityAction = onVisibility

        mainButton.accessibilityIdentifier = model.mainAccessibilityIdentifier
        mainButton.accessibilityLabel = model.accessibilityLabel
        let details = [model.subtitle, model.metadataText]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "、")
        mainButton.accessibilityValue = details.isEmpty ? nil : details
        titleLabel.text = model.title
        subtitleLabel.text = model.subtitle
        subtitleLabel.isHidden = model.subtitle?.isEmpty != false
        metadataLabel.text = model.metadataText
        metadataLabel.isHidden = model.metadataText?.isEmpty != false

        progressView.progress = Float(min(max(model.progress, 0), 1))
        progressView.isHidden = model.progress <= 0

        visibilityBadgeLabel.text = model.visibilityBadge
        visibilityBadgeLabel.isHidden = model.visibilityBadge == nil
        visibilityBadgeLabel.accessibilityIdentifier = "visBadge:\(model.path)"
        unavailableBadgeLabel.text = model.unavailable ? "オフライン" : nil
        unavailableBadgeLabel.isHidden = !model.unavailable

        let unavailableAlpha: CGFloat = model.unavailable ? 0.55 : 1
        coverImageView.alpha = unavailableAlpha
        textStack.alpha = unavailableAlpha
        trailingIconView.alpha = unavailableAlpha

        configureOfflineControl(model)
        configureVisibilityControl(model)
        // Reconfigure calls this on every progress/offline state update.
        // Tearing down and rebuilding the layout constraints each time is
        // unnecessary when the layout inputs did not change.
        if appliedLayoutMode != model.layoutMode
            || appliedLayoutKind != model.kind
            || appliedShowsVisibilityToggle != model.showsVisibilityToggle {
            applyLayout(model.layoutMode, kind: model.kind,
                        showsVisibilityToggle: model.showsVisibilityToggle)
            appliedLayoutMode = model.layoutMode
            appliedLayoutKind = model.kind
            appliedShowsVisibilityToggle = model.showsVisibilityToggle
        }
        loadCover(model)
    }

    private func configureOfflineControl(_ model: BrowseCellModel) {
        guard model.showsOfflineButton else {
            offlineButton.isHidden = true
            return
        }
        offlineButton.isHidden = false
        let state = OfflineStore.BtnState(rawValue: model.offlineStateRaw) ?? .idle
        let symbol: String
        let color: UIColor
        switch state {
        case .idle:
            symbol = "arrow.down"; color = .white
        case .partial:
            symbol = "arrow.down.circle"; color = .systemYellow
        case .complete:
            symbol = "checkmark"; color = .systemGreen
        case .confirmDelete:
            symbol = "trash.fill"; color = .systemRed
        case .stopping, .deleting, .listing:
            symbol = "ellipsis"; color = .white
        case .downloading:
            symbol = "stop.fill"; color = .white
        }
        let config = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        offlineButton.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        offlineButton.tintColor = color

        let active = state == .downloading || state == .listing
        offlineProgressLayer.isHidden = !active
        if active {
            offlineProgressLayer.strokeEnd = state == .listing
                ? 0.25 : CGFloat(min(max(model.offlineProgress, 0.02), 1))
        }

        offlineButton.accessibilityIdentifier = "offlineBtn:\(model.path)"
        offlineButton.accessibilityLabel = offlineAccessibilityLabel(state)
    }

    private func offlineAccessibilityLabel(_ state: OfflineStore.BtnState) -> String {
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

    private func configureVisibilityControl(_ model: BrowseCellModel) {
        guard model.showsVisibilityToggle else {
            visibilityButton.isHidden = true
            return
        }
        visibilityButton.isHidden = false
        let symbol = model.visibilityHidden ? "eye.slash.fill" : "eye.fill"
        let config = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        visibilityButton.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        visibilityButton.accessibilityLabel = model.visibilityHidden ? "再表示する" : "非表示にする"
        visibilityButton.accessibilityIdentifier = "visToggle:\(model.path)"
    }

    private func applyLayout(_ mode: AppConfig.LayoutMode, kind: BrowseCellModel.Kind, showsVisibilityToggle: Bool) {
        NSLayoutConstraint.deactivate(modeConstraints)
        modeConstraints = []

        let isTile = mode == .tile
        coverImageView.layer.cornerRadius = isTile ? 6 : 4
        titleLabel.font = UIFont.preferredFont(forTextStyle: isTile ? .caption1 : .subheadline)
        subtitleLabel.font = UIFont.preferredFont(forTextStyle: .caption2)
        bookBadgeView.isHidden = !(isTile && kind == .selfTile)
        trailingIconView.isHidden = isTile
        trailingIconView.image = UIImage(systemName: kind == .selfTile ? "book" : "chevron.right")

        if isTile {
            let aspect = coverImageView.heightAnchor.constraint(
                equalTo: coverImageView.widthAnchor, multiplier: 1.5)
            modeConstraints = [
                coverImageView.topAnchor.constraint(equalTo: contentView.topAnchor),
                coverImageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                coverImageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                aspect,
                textStack.topAnchor.constraint(equalTo: coverImageView.bottomAnchor, constant: 4),
                textStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                textStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                textStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -2),
                offlineButton.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
                offlineButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
                visibilityButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
                visibilityButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
            ]
        } else {
            let thumbHeight: CGFloat = mode == .card ? 72 : 44
            let thumbWidth = thumbHeight * 2 / 3
            modeConstraints = [
                coverImageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
                coverImageView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
                coverImageView.widthAnchor.constraint(equalToConstant: thumbWidth),
                coverImageView.heightAnchor.constraint(equalToConstant: thumbHeight),
                textStack.leadingAnchor.constraint(equalTo: coverImageView.trailingAnchor, constant: 10),
                textStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
                textStack.trailingAnchor.constraint(
                    equalTo: (showsVisibilityToggle ? visibilityButton : trailingIconView).leadingAnchor,
                    constant: -8),
                trailingIconView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
                trailingIconView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -44),
                offlineButton.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
                offlineButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
                visibilityButton.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
                visibilityButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -64),
            ]
        }
        NSLayoutConstraint.activate(modeConstraints)
    }

    private func loadCover(_ model: BrowseCellModel) {
        imageTask?.cancel()
        imageTask = nil
        loadGeneration += 1
        let generation = loadGeneration
        failureBadgeView.isHidden = true

        // Diffable reloads frequently change only progress/offline state.
        // When the cover identity is unchanged, the pixels already on screen
        // are the best placeholder: keep them while the pipeline revalidates
        // or restores the same image from disk. Only a different/missing URL
        // clears the view, avoiding one-frame placeholder flashes on
        // back-scroll and state updates.
        let preservedImage = model.coverURL != nil
            && model.coverURL == presentedCoverURL
            && coverImageView.image != nil
        if !preservedImage {
            coverImageView.image = nil
            presentedCoverURL = nil
        }

        guard let url = model.coverURL else { return }
        if let hit = RemoteImageLoader.shared.image(for: url, purpose: .cover) {
            coverImageView.image = hit
            presentedCoverURL = url
            if !RemoteImageLoader.shared.needsRevalidation(for: url, purpose: .cover) {
                return
            }
        }
        // Fresh memory hits stay on the zero-task hot path. Expired ETag
        // hits keep their pixels as placeholders and continue through the
        // async pipeline so changed server bytes can replace them in-place.
        imageTask = Task { [weak self] in
            let image = await RemoteImageLoader.shared.load(url, purpose: .cover)
            guard let self, !Task.isCancelled,
                  self.loadGeneration == generation,
                  self.currentModel?.coverURL == url else { return }
            if let image {
                self.coverImageView.image = image
                self.presentedCoverURL = url
                self.failureBadgeView.isHidden = true
            } else if !preservedImage {
                self.coverImageView.image = nil
                self.presentedCoverURL = nil
                self.failureBadgeView.isHidden = false
            }
        }
    }

    // MARK: - Actions

    @objc private func mainTapped() { openAction?() }
    @objc private func offlineTapped() { offlineAction?() }
    @objc private func visibilityTapped() { visibilityAction?() }
}

/// Tiny padded label used for badge capsules in UIKit cells.
final class BrowsePaddingLabel: UILabel {
    var padding = UIEdgeInsets.zero {
        didSet { invalidateIntrinsicContentSize() }
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: padding))
    }

    override var intrinsicContentSize: CGSize {
        var size = super.intrinsicContentSize
        size.width += padding.left + padding.right
        size.height += padding.top + padding.bottom
        return size
    }
}
