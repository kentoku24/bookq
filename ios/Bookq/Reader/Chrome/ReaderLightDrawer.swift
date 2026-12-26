import BookqCore
import SwiftUI

/// 明るさ: the paper the pages are on, and the black over the whole app. Two
/// rows of the panel, or one with both side by side on a low screen
/// (`ReaderDrawer.height`).
struct ReaderLightDrawer: View {
    let session: ReaderSession
    let low: Bool

    @Environment(Vigil.self) private var vigil: Vigil?

    private static let paperTitle = "紙"
    private static let shadeTitle = "さらに暗く"

    var body: some View {
        let stack = low ? AnyLayout(HStackLayout(spacing: 24)) : AnyLayout(VStackLayout(spacing: 0))
        stack {
            row(Self.paperTitle) {
                Picker(Self.paperTitle, selection: paper) {
                    ForEach(ReaderPaper.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("readerPaper")
            }
            row(Self.shadeTitle) {
                Slider(value: shade, in: 0...1) { Text(Self.shadeTitle) }
                    .accessibilityIdentifier("readerShade")
            }
        }
        .padding(.horizontal, 8)
    }

    private func row(_ title: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .layoutPriority(1)
                // The control beside it says the same.
                .accessibilityHidden(true)
            control()
        }
        .frame(height: ReaderPanelLayout.target)
    }

    private var paper: Binding<ReaderPaper> {
        Binding(get: { session.prefs.paper }, set: { session.setPaper($0) }).wakingFirst(vigil)
    }

    private var shade: Binding<Double> {
        Binding(get: { session.prefs.shade }, set: { session.setShade($0) }).wakingFirst(vigil)
    }
}
