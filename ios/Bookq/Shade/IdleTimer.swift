import UIKit

/// The device's own switch for turning the screen off when nobody touches
/// it. There is one for all windows: the screen stays on while anybody is
/// awake over a book in any of them, and the switch is put back once the
/// last book is closed or out of sight.
@MainActor
final class IdleTimer {
    static let device = IdleTimer(
        isDisabled: { UIApplication.shared.isIdleTimerDisabled },
        disable: { UIApplication.shared.isIdleTimerDisabled = $0 })

    private let isDisabled: () -> Bool
    private let disable: (Bool) -> Void
    /// What the switch said before the first book.
    private var before = false
    /// The windows with a book, and whether its reader is awake.
    private var awake: [ObjectIdentifier: Bool] = [:]

    init(isDisabled: @escaping () -> Bool, disable: @escaping (Bool) -> Void) {
        self.isDisabled = isDisabled
        self.disable = disable
    }

    func watch(_ vigil: Vigil, isAwake: Bool) {
        if awake.isEmpty { before = isDisabled() }
        awake[ObjectIdentifier(vigil)] = isAwake
        disable(awake.values.contains(true))
    }

    func forget(_ vigil: Vigil) {
        guard awake.removeValue(forKey: ObjectIdentifier(vigil)) != nil else { return }
        disable(awake.isEmpty ? before : awake.values.contains(true))
    }
}
