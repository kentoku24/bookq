import SwiftUI

/// The reader's `Button`.
///
/// VoiceOver and a connected keyboard work a control without a touch, so the
/// shade cannot take the first of them as it takes the first touch. The
/// reader's controls ask the vigil before they do anything: what has just
/// ended the dark does nothing else.
///
/// Not a button style: VoiceOver runs the button's own action, past whatever
/// the style makes of it.
struct WakingButton<Label: View>: View {
    private let action: () -> Void
    private let label: Label
    @Environment(Vigil.self) private var vigil: Vigil?

    init(action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.action = action
        self.label = label()
    }

    var body: some View {
        Button {
            if vigil?.touched() != true { action() }
        } label: {
            label
        }
    }
}

extension WakingButton where Label == Text {
    init(_ title: String, action: @escaping () -> Void) {
        self.init(action: action) { Text(title) }
    }
}

extension Binding where Value: Sendable {
    /// The same for a control that sets a value.
    @MainActor
    func wakingFirst(_ vigil: Vigil?) -> Binding {
        Binding(get: { wrappedValue },
                set: { if vigil?.touched() != true { wrappedValue = $0 } })
    }
}
