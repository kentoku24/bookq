import SwiftUI
import UIKit

/// Gives the window whose root this is on a vigil of its own, which the
/// reader in it finds in the environment.
struct WindowVigil: ViewModifier {
    @State private var vigil = Vigil()
    @Environment(\.scenePhase) private var scenePhase
    private let prefs = ReaderPreferences.shared

    func body(content: Content) -> some View {
        content
            .background { ShadeInstaller(vigil: vigil).accessibilityHidden(true) }
            .environment(vigil)
            .onChange(of: scenePhase, initial: true) { _, phase in vigil.sceneChanged(to: phase) }
            // One setting for the app: the other windows follow the slider.
            .onChange(of: prefs.shade) { vigil.shadeChanged() }
    }
}

/// Puts the shade and the watcher on the app's window, once it has one: one
/// of each per scene, for as long as the scene shows the app.
private struct ShadeInstaller: UIViewRepresentable {
    let vigil: Vigil

    func makeUIView(context: Context) -> Probe { Probe(vigil: vigil) }
    func updateUIView(_ view: Probe, context: Context) {}
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.end() }

    final class Probe: UIView {
        private let vigil: Vigil
        private let watcher: TouchWatcher
        /// A visible window lives only as long as somebody keeps it.
        private var shade: ShadeWindow?

        init(vigil: Vigil) {
            self.vigil = vigil
            watcher = TouchWatcher(vigil: vigil)
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("Probe is created in code only")
        }

        /// A full screen above can take the view out of its window. UIKit's
        /// own does; SwiftUI's cover does not on iOS 27, but nothing promises
        /// that. Both stay on the window then: the reader needs them.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, window !== watcher.view, let scene = window.windowScene else { return }
            // Off the last window first, or a scene could end up with two.
            end()
            window.addGestureRecognizer(watcher)
            shade = ShadeWindow(in: scene, vigil: vigil)
        }

        /// The app's root goes away.
        func end() {
            watcher.view?.removeGestureRecognizer(watcher)
            shade?.isHidden = true
            shade = nil
        }
    }
}
