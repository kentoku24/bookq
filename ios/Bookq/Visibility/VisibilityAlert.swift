import Combine
import SwiftUI

/// Puts `VisibilityPrompt.shown` on screen.
///
/// UIKit's alert and not SwiftUI's: one often follows another at once (a
/// refusal right after 隠す), and SwiftUI leaves out an alert that is asked
/// for while the last one is closing. Each gets a window of its own, so it
/// comes up over the reader and does not depend on a cover, sheet or menu
/// that is opening or closing at that moment.
struct VisibilityAlert: UIViewRepresentable {
    let prompt: VisibilityPrompt
    @Environment(Vigil.self) private var vigil: Vigil?

    func makeUIView(context: Context) -> Anchor { Anchor(prompt, vigil: vigil) }
    func updateUIView(_ anchor: Anchor, context: Context) {}
    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) { anchor.end() }

    /// Knows the scene to show the alerts in.
    final class Anchor: UIView {
        private let prompt: VisibilityPrompt
        private let vigil: Vigil?
        private var changes: AnyCancellable?
        private weak var scene: UIWindowScene?
        private var dialog: VisibilityPrompt.Dialog?
        private var alertWindow: UIWindow?
        /// What the keys went to before the alert took them.
        private struct Behind {
            let window: UIWindow
            weak var responder: UIResponder?
            /// Who has them there meanwhile: UIKit passes them on from a
            /// field that gave them up.
            weak var standIn: UIResponder?
        }
        private var behind: Behind?

        init(_ prompt: VisibilityPrompt, vigil: Vigil? = nil) {
            self.prompt = prompt
            self.vigil = vigil
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            changes = prompt.$shown.sink { [weak self] in self?.show($0) }
            followVigil()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        /// The view leaves its window while the reader covers it; the scene
        /// stays the same.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let scene = window?.windowScene else { return }
            self.scene = scene
            if alertWindow == nil { show(dialog) }
        }

        /// The screen under the alerts goes away.
        func end() {
            changes = nil
            show(nil)
        }

        private func show(_ dialog: VisibilityPrompt.Dialog?) {
            self.dialog = dialog
            takeDown()
            guard let dialog, let scene else {
                giveKeysBack()
                return
            }
            let alert = UIAlertController(title: dialog.title, message: dialog.message,
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: dialog.dismiss, style: .cancel) { [prompt] _ in
                prompt.close(dialog)
            })
            if let change = dialog.change, let confirm = dialog.confirm {
                alert.addAction(UIAlertAction(title: confirm, style: .default) { [prompt] _ in
                    prompt.confirm(change)
                    prompt.close(dialog)
                })
            }
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert
            window.overrideUserInterfaceStyle = .dark   // as the whole app
            window.rootViewController = UIViewController()
            if let vigil { window.addGestureRecognizer(TouchWatcher(vigil: vigil)) }
            takeKeys(in: scene)
            window.isHidden = false
            alertWindow = window
            placeKeys()
            window.rootViewController?.present(alert, animated: true)
        }

        private func takeDown() {
            guard let window = alertWindow else { return }
            alertWindow = nil
            guard let root = window.rootViewController, root.presentedViewController != nil else {
                window.isHidden = true
                return
            }
            root.dismiss(animated: true) { window.isHidden = true }
        }

        /// Keys go to the key window: Esc would close the book behind the
        /// alert, and what is typed would go on into the search field.
        private func takeKeys(in scene: UIWindowScene) {
            guard behind == nil, let window = scene.keyWindow ?? window else { return }
            let responder = window.firstResponderInside
            // The keyboard on screen writes into the field it came up for,
            // whichever window is key.
            if responder is UIKeyInput { responder?.resignFirstResponder() }
            behind = Behind(window: window, responder: responder, standIn: window.firstResponderInside)
        }

        /// To the alert, but not while the screen is dark: the key that ends
        /// the dark must not answer it. The reader behind knows such a key.
        private func placeKeys() {
            guard let alertWindow else { return }
            let isDark = vigil?.isAsleep == true
            (isDark ? behind?.window ?? alertWindow : alertWindow).makeKey()
        }

        private func followVigil() {
            guard let vigil else { return }
            withObservationTracking { _ = vigil.isAsleep } onChange: { [weak self] in
                Task { @MainActor in
                    self?.placeKeys()
                    self?.followVigil()
                }
            }
        }

        /// At once, not when the alert has faded out: in the background
        /// nothing is animated.
        private func giveKeysBack() {
            guard let behind else { return }
            self.behind = nil
            behind.window.makeKey()
            // Unless a reader that came up meanwhile has them.
            if behind.window.firstResponderInside === behind.standIn {
                behind.responder?.becomeFirstResponder()
            }
        }
    }
}

private extension UIView {
    /// The view in here, or the controller of one, that is first responder.
    var firstResponderInside: UIResponder? {
        if isFirstResponder { return self }
        if let controller = next as? UIViewController, controller.isFirstResponder { return controller }
        for view in subviews {
            if let found = view.firstResponderInside { return found }
        }
        return nil
    }
}
