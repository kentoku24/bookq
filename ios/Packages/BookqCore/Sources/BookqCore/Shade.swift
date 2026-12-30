/// How dark the black laid over the whole app is, 0 (nothing) … 1.
public enum Shade {
    /// The slider's far end still leaves the page readable.
    static let strongest = 0.7
    /// Over a reader who has fallen asleep.
    static let asleep = 0.86

    /// The slider's value, whatever was stored for it.
    public static func clamped(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }

    /// - Parameter value: 「さらに暗く」, 0…1.
    public static func darkness(_ value: Double, isAsleep: Bool) -> Double {
        let usual = clamped(value) * strongest
        return isAsleep ? max(asleep, usual) : usual
    }
}
