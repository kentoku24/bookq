import XCTest
@testable import BookqCore

/// When pages are fetched that nobody asked for.
final class AutoKeepPolicyTests: XCTestCase {
    private func conditions(free: Int64 = 10_000_000_000) -> AutoKeepPolicy.Conditions {
        .init(isOnline: true, isExpensive: false, isConstrained: false, isLowPower: false, free: free)
    }

    func testOnlyAFreeLineFetches() {
        func mayFetch(_ change: (inout AutoKeepPolicy.Conditions) -> Void) -> Bool {
            var policy = AutoKeepPolicy()
            var now = conditions()
            change(&now)
            return policy.mayFetch(now)
        }
        XCTAssertTrue(mayFetch { _ in })
        XCTAssertFalse(mayFetch { $0.isOnline = false }, "offline")
        XCTAssertFalse(mayFetch { $0.isExpensive = true }, "an expensive line")
        XCTAssertFalse(mayFetch { $0.isConstrained = true }, "a constrained line")
        XCTAssertFalse(mayFetch { $0.isLowPower = true }, "low power")
        XCTAssertFalse(mayFetch { $0.free = 499_999_999 }, "no space")
    }

    func testRoomOnTheDeviceComesBackLater() {
        var policy = AutoKeepPolicy()
        let answers = [600_000_000, 490_000_000, 1_000_000_000, 1_500_000_000].map {
            policy.mayFetch(conditions(free: $0))
        }
        XCTAssertEqual(answers, [true, false, false, true])
        // Also when the space came and went while something else was in the way.
        var offline = conditions(free: 490_000_000)
        offline.isOnline = false
        XCTAssertFalse(policy.mayFetch(offline))
        XCTAssertFalse(policy.mayFetch(conditions(free: 1_499_999_999)))
    }

    func testTransfersLeaveSpaceOnTheDevice() {
        XCTAssertEqual(AutoKeepPolicy.transfers(free: 10_000_000_000), 3_000)
        XCTAssertEqual(AutoKeepPolicy.transfers(free: 1_000_800_000), 2)
        XCTAssertEqual(AutoKeepPolicy.transfers(free: 900_000_000), 0)
    }
}
