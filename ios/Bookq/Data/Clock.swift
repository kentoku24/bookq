import Foundation
import QuartzCore

/// Time as the server sees it.
///
/// The newest record wins on every device, and the server refuses times from
/// the future; a phone whose clock is off would lose every argument or none.
enum Clock {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var offset = UserDefaults.standard.double(forKey: "clockOffset")
    nonisolated(unsafe) private static var last = 0

    static var seconds: Int { Int(Date().timeIntervalSince1970) }

    /// How far ahead the server lets a record be, in milliseconds. One from
    /// further ahead was written by this device while its clock was wrong.
    static let future = 300_000

    /// Milliseconds, never the same twice.
    static func stamp() -> Int {
        lock.withLock {
            let now = Int((Date().timeIntervalSince1970 + offset) * 1000)
            // Someone set the clock back: do not hold on to the future.
            last = last - now > future ? now : max(last + 1, now)
            return last
        }
    }

    /// Learn from the `Date` header of a response that just arrived.
    static func observe(_ response: HTTPURLResponse) {
        guard let text = response.value(forHTTPHeaderField: "Date"), let date = parse(text) else { return }
        let seen = date.timeIntervalSinceNow
        lock.withLock {
            // The header counts whole seconds; ignore what that explains.
            let new = abs(seen) > 30 ? seen : 0
            if abs(new - offset) > 5 {
                offset = new
                UserDefaults.standard.set(new, forKey: "clockOffset")
            }
        }
    }

    private static func parse(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: s)
    }
}

/// Tells its listeners that something changed. A listener is forgotten when
/// its owner is gone.
@MainActor
final class Event<T> {
    private struct Weak { weak var it: AnyObject? }
    private var listeners: [(owner: Weak, call: (T) -> Void)] = []

    func listen(_ owner: AnyObject, _ call: @escaping (T) -> Void) {
        listeners.append((Weak(it: owner), call))
    }

    func send(_ value: T) {
        listeners.removeAll { $0.owner.it == nil }
        for l in listeners { l.call(value) }
    }
}

typealias Signal = Event<Void>

extension Event where T == Void {
    func send() { send(()) }
}
