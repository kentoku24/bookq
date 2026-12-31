import Combine
import Foundation
import Observation

/// Tells the image views that the network is back, so the ones that failed
/// without it load again — a ⚠ stayed up until it was scrolled away or
/// tapped. SwiftUI covers follow `epoch`; the reader's UIKit pages listen
/// to the notification. And tells the covers that the user asked what is new.
@MainActor
@Observable
final class ImageRetry {
    static let shared = ImageRetry()
    nonisolated static let networkReturnedNotification =
        Notification.Name("dev.bookq.images.networkReturned")

    private(set) var epoch = 0

    /// Counts how often the user asked what is new: the covers on screen
    /// have themselves rechecked (`ImagePipeline.recheck`).
    private(set) var asks = 0
    /// The covers and thumbnails whose bytes the server has replaced.
    @ObservationIgnored let replaced = PassthroughSubject<URL, Never>()

    func askAgain() { asks &+= 1 }

    func wasReplaced(_ url: URL) { replaced.send(url) }

    func networkReturned() {
        epoch &+= 1
        NotificationCenter.default.post(name: Self.networkReturnedNotification, object: nil)
    }
}
