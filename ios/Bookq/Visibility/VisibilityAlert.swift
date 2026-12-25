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

    func makeUIView(context: Context) -> Anchor { Anchor(prompt) }
    func updateUIView(_ anchor: Anchor, context: Context) {}

    /// Knows the scene to show the alerts in.
    final class Anchor: UIView {
        private let prompt: VisibilityPrompt
        private var changes: AnyCancellable?
        private weak var scene: UIWindowScene?
        private var dialog: VisibilityPrompt.Dialog?
        private var alertWindow: UIWindow?

        init(_ prompt: VisibilityPrompt) {
            self.prompt = prompt
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            changes = prompt.$shown.sink { [weak self] in self?.show($0) }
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

        private func show(_ dialog: VisibilityPrompt.Dialog?) {
            self.dialog = dialog
            takeDown()
            guard let dialog, let scene else { return }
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
            window.isHidden = false
            window.rootViewController?.present(alert, animated: true)
            alertWindow = window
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
    }
}
