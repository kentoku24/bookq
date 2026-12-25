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

/// Puts the shade and the watcher on the app's window, once it has one: one
/// of each per scene, for as long as the scene shows the app.
struct ShadeInstaller: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        private let watcher = TouchWatcher(vigil: .shared)
        /// A visible window lives only as long as somebody keeps it.
        private var shade: ShadeWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // Off the last window first, or a scene could end up with two.
            watcher.view?.removeGestureRecognizer(watcher)
            shade?.isHidden = true
            shade = nil
            guard let window, let scene = window.windowScene else { return }
            window.addGestureRecognizer(watcher)
            shade = ShadeWindow(in: scene, vigil: .shared)
        }
    }
}
