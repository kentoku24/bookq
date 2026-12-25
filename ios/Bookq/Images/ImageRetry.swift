import Foundation
import Observation

/// Tells the image views that the network is back, so the ones that failed
/// without it load again — a ⚠ stayed up until it was scrolled away or
/// tapped. SwiftUI covers follow `epoch`; the reader's UIKit pages listen
/// to the notification.
@MainActor
@Observable
final class ImageRetry {
    static let shared = ImageRetry()
    nonisolated static let networkReturnedNotification =
        Notification.Name("dev.bookq.images.networkReturned")

    private(set) var epoch = 0

    func networkReturned() {
        epoch &+= 1
        NotificationCenter.default.post(name: Self.networkReturnedNotification, object: nil)
    }
}
