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
