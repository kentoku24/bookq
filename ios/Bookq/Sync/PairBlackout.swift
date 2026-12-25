import SwiftUI
import UIKit

/// The follower's screen while the pair is cut: black from edge to edge. A
/// UIKit view, because it has to be the one that every touch lands on;
/// nothing is attached to it, so nothing happens.
struct PairBlackout: UIViewRepresentable {
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ surface: Surface, context: Context) {}

    final class Surface: UIView {
        init() {
            super.init(frame: .zero)
            backgroundColor = .black
            isMultipleTouchEnabled = true
            isAccessibilityElement = true
            accessibilityIdentifier = "pairBlackout"
            accessibilityLabel = "ペアの接続が切れています"
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    }
}
