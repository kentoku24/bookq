import QuartzCore
import UIKit

/// Measures page turns when the app is started with `-perfMonitor`.
///
/// The same things the previous reader measured, so that both can be put side
/// by side: from the finger lifting to the first frame that shows the page
/// itself, to the strip coming to rest, and frames the main thread was late
/// for. Results are in the accessibility value of the `perfHUD` label.
@MainActor
final class PerfMonitor: NSObject {
    static let shared: PerfMonitor? = ProcessInfo.processInfo.arguments.contains("-perfMonitor") ? PerfMonitor() : nil

    private var link: CADisplayLink?
    private var began: [CFTimeInterval] = []
    private var pending: CFTimeInterval?
    private weak var face: FaceView?
    private var sharp: [Double] = []
    private var firstMove: [Double] = []
    private var rest: [Double] = []
    private var late: [Double] = []
    private var frames = 0
    private var lastFrame: CFTimeInterval = 0
    private var opened: CFTimeInterval?
    private var openTime: Double?
    private var superseded = 0
    private let label = UILabel()

    func attach(to view: UIView) {
        label.accessibilityIdentifier = "perfHUD"
        label.isAccessibilityElement = true
        label.text = "perf"
        label.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        label.textColor = .systemGreen
        label.numberOfLines = 0
        label.frame = CGRect(x: 8, y: 60, width: 240, height: 60)
        view.addSubview(label)
        guard link == nil else { return }
        let l = CADisplayLink(target: self, selector: #selector(frame))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    func opening() { opened = CACurrentMediaTime() }
    func opened(_ v: FaceView) { face = v }

    func turnBegan() {
        if pending != nil { superseded += 1 }
        pending = CACurrentMediaTime()
        began.append(pending!)
    }

    func turning(to v: FaceView) { face = v }

    func settled() {
        if let last = began.last { rest.append((CACurrentMediaTime() - last) * 1000) }
        began = []
        report()
    }

    @objc private func frame(_ l: CADisplayLink) {
        if lastFrame > 0 {
            let gap = l.timestamp - lastFrame, expected = l.targetTimestamp - l.timestamp
            frames += 1
            if gap > expected * 1.5 { late.append(gap * 1000) }
        }
        lastFrame = l.timestamp
        // What was committed before this frame began is on screen by its end —
        // or a refresh later, when this callback itself comes late.
        var shown = l.targetTimestamp
        let now = CACurrentMediaTime(), every = l.targetTimestamp - l.timestamp
        if now > shown, every > 0 { shown += ((now - shown) / every).rounded(.up) * every }
        if let face, face.isSharp {
            if let p = pending {
                sharp.append((shown - p) * 1000)
                pending = nil
                report()
            }
            if let o = opened {
                openTime = (shown - o) * 1000
                opened = nil
                report()
            }
        }
    }

    private func report() {
        func line(_ v: [Double]) -> String {
            let s = v.sorted()
            guard !s.isEmpty else { return "n=0" }
            func q(_ p: Double) -> Int { Int(s[min(s.count - 1, Int((p * Double(s.count)).rounded(.up)) - 1)].rounded()) }
            return "n=\(s.count),p50=\(q(0.5)),p95=\(q(0.95)),max=\(Int(s.last!.rounded()))"
        }
        let text = "turn:\(line(sharp)),drop=\(superseded);rest:\(line(rest));hitch:\(line(late)),frames=\(frames);"
            + "open:\(openTime.map { "\(Int($0.rounded()))" } ?? "-")"
        label.text = text
        label.accessibilityValue = text
    }
}
