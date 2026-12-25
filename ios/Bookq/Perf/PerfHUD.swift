import SwiftUI

/// Host inserted once at the app root. It renders nothing at all unless the
/// process was launched in measurement mode.
struct PerfHUDHost: View {
    var body: some View {
        if PerfRuntime.enabled {
            PerfHUDView()
        }
    }
}

private struct PerfHUDView: View {
    @ObservedObject private var monitor = PerfMonitor.shared
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if PerfRuntime.hudEnabled {
                visiblePanel
            }
            controlStrip(visible: PerfRuntime.hudEnabled && expanded)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding(.bottom, 18)
        .padding(.trailing, 8)
    }

    private var visiblePanel: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("perf")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .bold))
            }
            Text(monitor.hudPrimary)
                .font(.system(size: 9, design: .monospaced))
            if expanded {
                Text(monitor.hudSecondary)
                    .font(.system(size: 9, design: .monospaced))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 7))
        .foregroundStyle(.white)
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture { expanded.toggle() }
        .accessibilityIdentifier("perfHUD")
    }

    /// XCUITest-facing controls. In HUD mode they appear in the expanded panel;
    /// otherwise they remain as 1pt low-opacity controls so automated sessions
    /// can flush without exposing UI to normal users (perf mode itself is the gate).
    @ViewBuilder
    private func controlStrip(visible: Bool) -> some View {
        let strip = HStack(spacing: 6) {
            Button("flush") { monitor.flush() }
                .accessibilityIdentifier("perfFlush")
            Button("clear img") {
                RemoteImageLoader.shared.clearForMeasurement()
                monitor.mark("bookq.ux.imageCacheCleared")
            }
            .accessibilityIdentifier("perfClearImageCache")
            Text("epoch:\(monitor.flushCompletedEpoch)")
                .accessibilityIdentifier("perfFlushStatus")
            Text(monitor.compactSummaryJSON())
                .accessibilityIdentifier("perfSummary")
        }
        .font(.system(size: 8, design: .monospaced))

        if visible {
            strip
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 7))
                .foregroundStyle(.white)
        } else {
            // Keep natural finite frames and alpha above UIKit's hit-test
            // cutoff; otherwise XCUITest taps pass through to the grid.
            strip
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 5))
                .foregroundStyle(.white.opacity(0.75))
                .accessibilityHidden(false)
        }
    }
}
