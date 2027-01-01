import UIKit

/// The perf monitor's on-screen summary: a few monospaced lines in a small
/// window of its own at the bottom left, above the app's window and the
/// reader's full-screen cover.
///
/// It is a separate, small window so it never joins the app's layout, its
/// safe areas or its status-bar decisions, and it ignores every touch (the
/// window's hit test answers nil, so taps reach the app underneath). It
/// exists only while `PerfMonitor` runs. The label's accessibility value
/// is the machine-readable summary — UI tests read it as `perfHUD`.
@MainActor
final class PerfHUD {
    private var window: UIWindow?
    private let label = UILabel()

    var isShowing: Bool { window?.isHidden == false }
    /// The machine-readable one on show.
    var summary: String? { label.accessibilityValue }

    init() {
        label.numberOfLines = 0
        label.font = .monospacedSystemFont(ofSize: 9, weight: .medium)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        label.layer.cornerRadius = 4
        label.layer.masksToBounds = true
        label.isAccessibilityElement = true
        label.accessibilityIdentifier = "perfHUD"
        label.accessibilityLabel = "perf"
    }

    func show(lines: [String], summary: String) {
        label.text = lines.joined(separator: "\n")
        label.accessibilityValue = summary
        guard let window = window ?? makeWindow() else { return }
        layOut(window)
    }

    /// The window goes on the foreground scene once there is one.
    private func makeWindow() -> UIWindow? {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return nil }
        let window = PerfHUDWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.addSubview(label)
        window.isHidden = false
        self.window = window
        return window
    }

    /// Bottom left, inside the safe area, sized to the text. Re-run on
    /// every update so a rotation moves it along.
    private func layOut(_ window: UIWindow) {
        guard let scene = window.windowScene else { return }
        let bounds = scene.coordinateSpace.bounds
        let insets = scene.windows.first(where: { !($0 is PerfHUDWindow) })?.safeAreaInsets ?? .zero
        let maxWidth = min(bounds.width - 16, 360)
        let size = label.sizeThatFits(CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
        let frame = CGRect(x: insets.left + 4,
                           y: bounds.height - insets.bottom - size.height - 4,
                           width: min(size.width + 6, maxWidth), height: size.height + 2)
        if window.frame != frame { window.frame = frame }
        label.frame = window.bounds
    }
}

/// Never takes a touch: everything falls through to the app's window.
private final class PerfHUDWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }
}
