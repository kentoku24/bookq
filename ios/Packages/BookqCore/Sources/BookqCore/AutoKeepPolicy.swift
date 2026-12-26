import Foundation

/// When pages may be fetched that nobody asked for.
public struct AutoKeepPolicy: Sendable {
    /// What the device and its connection are like right now.
    public struct Conditions: Sendable {
        public var isOnline: Bool
        /// A line that is paid for by what goes over it.
        public var isExpensive: Bool
        /// 省データモード.
        public var isConstrained: Bool
        public var isLowPower: Bool
        /// Free bytes on the device.
        public var free: Int64

        public init(isOnline: Bool, isExpensive: Bool, isConstrained: Bool,
                    isLowPower: Bool, free: Int64) {
            self.isOnline = isOnline
            self.isExpensive = isExpensive
            self.isConstrained = isConstrained
            self.isLowPower = isLowPower
            self.free = free
        }
    }

    /// Below this the device is short of space …
    public static let leastFree: Int64 = 500_000_000
    /// … and stays so until it has this much again: at a single line every
    /// page fetched, and every page removed for it, would cross it.
    public static let enoughFree: Int64 = 1_500_000_000

    public private(set) var isShortOfSpace = false

    public init() {}

    /// Whether the next page may be fetched. To be asked before every one.
    public mutating func mayFetch(_ now: Conditions) -> Bool {
        if now.free < Self.leastFree {
            isShortOfSpace = true
        } else if now.free >= Self.enoughFree {
            isShortOfSpace = false
        }
        return now.isOnline && !now.isExpensive && !now.isConstrained && !now.isLowPower
            && !isShortOfSpace
    }

    // MARK: - Pages the system fetches while the app is away

    /// What a page is taken for before it is here.
    public static let bytesPerPage: Int64 = 400_000
    /// The system creates and reports every transfer by itself.
    public static let mostTransfers = 3_000
    /// Free bytes that the transfers leave: nobody watches them.
    public static let untouchedFree: Int64 = 1_000_000_000

    /// How many pages may be handed to the system with `free` bytes left.
    public static func transfers(free: Int64) -> Int {
        min(mostTransfers, pages(in: free - untouchedFree))
    }

    /// How many pages fit into `bytes`.
    public static func pages(in bytes: Int64) -> Int {
        Int(max(0, bytes) / bytesPerPage)
    }
}
