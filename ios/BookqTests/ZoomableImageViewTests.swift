import XCTest
import UIKit
@testable import Bookq

final class ZoomableImageViewTests: XCTestCase {
    func testZoomEnablesPanOnlyWhileZoomed() {
        let view = ZoomableImageContainerView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        var changes: [Bool] = []
        view.onZoomChange = { changes.append($0) }
        view.layoutIfNeeded()

        XCTAssertFalse(view.scrollView.panGestureRecognizer.isEnabled)

        view.scrollView.setZoomScale(2, animated: false)
        view.scrollViewDidZoom(view.scrollView)
        XCTAssertTrue(view.scrollView.panGestureRecognizer.isEnabled)

        view.scrollView.setZoomScale(1, animated: false)
        view.scrollViewDidZoom(view.scrollView)
        XCTAssertFalse(view.scrollView.panGestureRecognizer.isEnabled)
        XCTAssertEqual(changes, [true, false])
    }

    func testRotationResizeKeepsContentInsetAndOffsetClear() {
        let view = ZoomableImageContainerView(frame: CGRect(x: 0, y: 0, width: 440, height: 660))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        view.setImage(image)
        view.layoutIfNeeded()

        // Rotation passes through an intermediate size (and a fresh container
        // is first laid out with an empty AutoLayout content size) before the
        // final landscape page frame. Centering math based on that transient
        // zero contentSize must never leak into the settled view.
        view.frame = CGRect(x: 0, y: 0, width: 475, height: 317)
        view.layoutIfNeeded()
        view.frame = CGRect(x: 0, y: 0, width: 658, height: 438)
        view.layoutIfNeeded()

        XCTAssertEqual(view.scrollView.contentInset, .zero)
        XCTAssertEqual(view.scrollView.contentOffset, .zero)
        XCTAssertEqual(view.scrollView.zoomScale, 1, accuracy: 0.001)
    }

    func testFreshContainerLayoutDoesNotSetInsetBeforeContentSizeResolves() {
        let view = ZoomableImageContainerView(frame: CGRect(x: 0, y: 0, width: 475, height: 317))
        view.layoutIfNeeded()
        XCTAssertEqual(view.scrollView.contentInset, .zero,
                       "a transient zero contentSize must not produce half-frame centering insets")
        XCTAssertEqual(view.scrollView.contentOffset, .zero)
    }

    func testFailureRetryAndLoadedImageStates() {
        let view = ZoomableImageContainerView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))

        view.beginLoading()
        XCTAssertTrue(view.retryButton.isHidden)

        view.showFailure(retryable: true)
        XCTAssertFalse(view.retryButton.isHidden)

        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 3)).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 3))
        }
        view.setImage(image)

        XCTAssertEqual(view.imageView.image, image)
        XCTAssertTrue(view.retryButton.isHidden)
        XCTAssertFalse(view.imageView.isAccessibilityElement)

        view.beginLoading()
        XCTAssertEqual(view.imageView.image, image)

        var retried = false
        view.onRetry = { retried = true }
        view.showFailure(retryable: true)
        view.retryButton.sendActions(for: .touchUpInside)
        XCTAssertTrue(retried)
    }
}
