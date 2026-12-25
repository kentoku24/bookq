import SwiftUI
import UIKit

final class ZoomableImageContainerView: UIView, UIScrollViewDelegate {
    let scrollView = UIScrollView()
    let imageView = UIImageView()
    let retryButton = UIButton(type: .system)
    private let statusView = UIImageView()

    var onZoomChange: ((Bool) -> Void)?
    var onPinchOut: (() -> Void)?
    var onPinchState: ((Bool) -> Void)?
    var onRetry: (() -> Void)?

    private var zoomed = false
    private var pinchActive = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = .black
        isAccessibilityElement = false

        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 5
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.backgroundColor = .black
        scrollView.delegate = self
        scrollView.isAccessibilityElement = false
        scrollView.panGestureRecognizer.isEnabled = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .black
        imageView.isUserInteractionEnabled = false
        imageView.isAccessibilityElement = false
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])

        statusView.contentMode = .scaleAspectFit
        statusView.tintColor = UIColor.white.withAlphaComponent(0.35)
        statusView.isHidden = true
        statusView.isAccessibilityElement = false
        statusView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusView)
        NSLayoutConstraint.activate([
            statusView.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        var retryConfig = UIButton.Configuration.filled()
        retryConfig.title = "再読み込み"
        retryConfig.baseForegroundColor = .white
        retryConfig.baseBackgroundColor = UIColor.white.withAlphaComponent(0.18)
        retryConfig.cornerStyle = .capsule
        retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
        retryButton.configuration = retryConfig
        retryButton.isHidden = true
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)
        addSubview(retryButton)
        NSLayoutConstraint.activate([
            retryButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            retryButton.topAnchor.constraint(equalTo: statusView.bottomAnchor, constant: 14),
        ])

        scrollView.pinchGestureRecognizer?.addTarget(self, action: #selector(onPinch(_:)))
        updateZoomState()
    }

    func beginLoading() {
        retryButton.isHidden = true
        if imageView.image == nil {
            setStatus(symbol: "book.closed")
        } else {
            statusView.isHidden = true
        }
    }

    func setImage(_ image: UIImage) {
        imageView.image = image
        statusView.isHidden = true
        retryButton.isHidden = true
    }

    func showFailure(retryable: Bool) {
        setStatus(symbol: "exclamationmark.triangle")
        retryButton.isHidden = !retryable
    }

    func clear() {
        imageView.image = nil
        statusView.isHidden = true
        retryButton.isHidden = true
    }

    private func setStatus(symbol: String) {
        let config = UIImage.SymbolConfiguration(pointSize: 34, weight: .regular)
        statusView.image = UIImage(systemName: symbol, withConfiguration: config)
        statusView.isHidden = false
    }

    @objc private func retryTapped() {
        onRetry?()
    }

    @objc private func onPinch(_ recognizer: UIPinchGestureRecognizer) {
        let active = recognizer.state == .began || recognizer.state == .changed
        if active != pinchActive {
            pinchActive = active
            onPinchState?(active)
        }
        guard recognizer.state == .ended || recognizer.state == .cancelled else { return }
        if recognizer.scale < 0.75 && scrollView.zoomScale <= 1.05 {
            scrollView.setZoomScale(1, animated: false)
            onPinchOut?()
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateZoomState()
    }

    private func updateZoomState() {
        // A rotation lays out fresh containers with an empty AutoLayout
        // contentSize before the page frame settles. Centering against that
        // transient zero size would set a half-frame contentInset/contentOffset
        // (and shift the page into the bottom-right quadrant). Only center
        // once both bounds and content have real geometry.
        let bounds = scrollView.bounds.size
        let content = scrollView.contentSize
        if bounds.width > 0, bounds.height > 0,
           content.width > 0, content.height > 0 {
            let dx = max(0, (bounds.width - content.width) / 2)
            let dy = max(0, (bounds.height - content.height) / 2)
            let inset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
            if scrollView.contentInset != inset {
                scrollView.contentInset = inset
            }
        }
        let nowZoomed = scrollView.zoomScale > 1.05
        if nowZoomed != zoomed {
            zoomed = nowZoomed
            scrollView.panGestureRecognizer.isEnabled = nowZoomed
            onZoomChange?(nowZoomed)
        }
    }
}

struct ZoomableImageView: UIViewRepresentable {
    var url: URL?
    var fast: Bool
    /// Full-quality URL for the same page. Used as a no-downgrade guard: if
    /// the page was already displayed at full quality, starting a turn must
    /// not replace it with the fast rendition and fetch the page again.
    var fullURL: URL? = nil
    var retryable: Bool = true
    var onImageLoaded: ((UIImage, ImageRequest.Purpose) -> Void)? = nil
    var onZoomChange: ((Bool) -> Void)? = nil
    var onPinchOut: (() -> Void)? = nil
    var onPinchState: ((Bool) -> Void)? = nil

    private func makeRequest(url: URL?, purpose: ImageRequest.Purpose) -> ImageRequest? {
        guard let url else { return nil }
        let width = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "w" }?
            .value
            .flatMap(Int.init)
        return ImageRequest(url: url, purpose: purpose, variantWidth: width)
    }

    private var request: ImageRequest? {
        guard let fastRequest = makeRequest(
            url: url, purpose: fast ? .pageFast : .pageFull) else { return nil }
        guard fast, let fullURL,
              let fullRequest = makeRequest(url: fullURL, purpose: .pageFull),
              RemoteImageLoader.shared.image(for: fullURL, purpose: .pageFull) != nil
        else { return fastRequest }
        return fullRequest
    }

    func makeUIView(context: Context) -> ZoomableImageContainerView {
        ZoomableImageContainerView()
    }

    func updateUIView(_ uiView: ZoomableImageContainerView, context: Context) {
        let coordinator = context.coordinator
        coordinator.retryable = retryable
        coordinator.onImageLoaded = onImageLoaded
        uiView.onZoomChange = onZoomChange
        uiView.onPinchOut = onPinchOut
        uiView.onPinchState = onPinchState
        uiView.onRetry = retryable ? { [weak uiView, weak coordinator] in
            guard let uiView, let coordinator else { return }
            coordinator.reload(in: uiView)
        } : nil
        if coordinator.request != request {
            coordinator.load(request, in: uiView)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    static func dismantleUIView(_ uiView: ZoomableImageContainerView, coordinator: Coordinator) {
        coordinator.cancel()
    }

    @MainActor
    final class Coordinator {
        private(set) var request: ImageRequest?
        var retryable = true
        var onImageLoaded: ((UIImage, ImageRequest.Purpose) -> Void)?
        private var task: Task<Void, Never>?

        func load(_ request: ImageRequest?, in view: ZoomableImageContainerView) {
            task?.cancel()
            self.request = request
            guard let request else {
                view.clear()
                return
            }
            view.beginLoading()
            if let cached = RemoteImageLoader.shared.image(
                for: request.url, purpose: request.purpose) {
                view.setImage(cached)
                notify(cached, purpose: request.purpose)
                if !RemoteImageLoader.shared.needsRevalidation(
                    for: request.url, purpose: request.purpose) {
                    return
                }
            }
            // Fresh memory hits stay synchronous. Expired entries revalidate
            // asynchronously and can replace the pixels already painted.
            task = Task { @MainActor [weak self, weak view] in
                guard let self else { return }
                let image = await RemoteImageLoader.shared.load(
                    request.url, purpose: request.purpose)
                guard !Task.isCancelled,
                      self.request == request,
                      let view else { return }
                if let image {
                    view.setImage(image)
                    self.notify(image, purpose: request.purpose)
                } else {
                    view.showFailure(retryable: self.retryable)
                }
            }
        }

        func reload(in view: ZoomableImageContainerView) {
            load(request, in: view)
        }

        func cancel() {
            task?.cancel()
        }

        private func notify(_ image: UIImage, purpose: ImageRequest.Purpose) {
            guard let onImageLoaded else { return }
            DispatchQueue.main.async {
                onImageLoaded(image, purpose)
            }
        }
    }
}
