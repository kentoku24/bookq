import SwiftUI
import UIKit

/// Tells the vigil about every touch that begins in the window it is on,
/// whichever view takes it. It recognizes nothing itself and neither delays
/// nor cancels what others make of the touch.
final class TouchWatcher: UIGestureRecognizer {
    private let vigil: Vigil

    init(vigil: Vigil) {
        self.vigil = vigil
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        vigil.touched()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        // Failing is how a recognizer gets ready for the next touch.
        if numberOfTouches <= touches.count { state = .failed }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        touchesEnded(touches, with: event)
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}
