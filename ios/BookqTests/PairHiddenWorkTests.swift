import BookqCore
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// C21–C26: hidden works never reach the wire, a hidden or unknown shared
/// book never shows its name or page count (and never fetches its image),
/// and show-all opens/closes it in place.
@MainActor
final class PairHiddenWorkTests: XCTestCase {

    private struct Hosted {
        let window: UIWindow
        let host: UIHostingController<AnyView>
    }

    private func host(_ model: AppModel) -> Hosted {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: AnyView(
            PairedReaderView()
                .environmentObject(model)
                .environmentObject(model.pair)))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        return Hosted(window: window, host: host)
    }

    private func settle(_ hosted: Hosted, rounds: Int = 8) async throws {
        for _ in 0..<rounds {
            hosted.host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    private func imageRequestCount() -> Int {
        StubURLProtocol.requests.filter { rec in
            let path = rec.request.url?.path ?? ""
            return path.hasPrefix("/view/") || path.hasPrefix("/image/") ||
                path.hasPrefix("/thumb/")
        }.count
    }

    private func assertNoSecret(_ texts: [String],
                                file: StaticString = #filePath,
                                line: UInt = #line) {
        for t in texts {
            XCTAssertFalse(t.contains("Secret"), "leaked 'Secret' in '\(t)'",
                           file: file, line: line)
            XCTAssertFalse(t.contains("1/"), "leaked page count in '\(t)'",
                           file: file, line: line)
        }
    }

    // MARK: - C21

    func testHiddenWorksNeverReachTheWire() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1,
                                     roots: ["Secret"])
        h.model.progress.record(path: "Secret/1", page: 0, total: 2)
        XCTAssertEqual(h.model.progress.lastRead?.path, "Secret/1")

        // Establish a fresh pair as leader: the auto-bootstrap shares the
        // last-read work — except when that work is hidden.
        try await h.bind(role: .leader)
        h.emit(h.stateFrame(rev: 9, epoch: 0, mv: 0, phase: "selecting",
                            spreadId: nil))
        _ = await h.waitUntil { h.model.pair.phase == .selecting }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.frames("OPEN_WORK").isEmpty,
                      "hidden last-read work was auto-shared")
        XCTAssertTrue(h.wire.sent().allSatisfy { !$0.contains("Secret") })

        // A manual pick of the hidden work sends nothing either.
        h.model.openWork("Secret/1")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.frames("OPEN_WORK").isEmpty)
        XCTAssertTrue(h.wire.sent().allSatisfy { !$0.contains("Secret") })
        XCTAssertNil(h.model.openReader)

        // A visible work goes out once.
        h.model.openWork("Other")
        let other = await h.waitForSent("OPEN_WORK")
        XCTAssertEqual((other["payload"] as? [String: Any])?["folder"]
                       as? String, "Other")
        XCTAssertEqual(h.frames("OPEN_WORK").count, 1)
        XCTAssertTrue(h.wire.sent().allSatisfy { !$0.contains("Secret") })

        // Show-all mode sends the hidden work like any other.
        h.model.visibility.showAll = true
        h.model.openWork("Secret/1")
        _ = await h.waitUntil { h.frames("OPEN_WORK").count == 2 }
        let hidden = h.frames("OPEN_WORK").last
        XCTAssertEqual((hidden?["payload"] as? [String: Any])?["folder"]
                       as? String, "Secret/1")
        XCTAssertEqual(h.frames("OPEN_WORK").count, 2)
    }

    // MARK: - C22

    func testAnUnknownVerdictIsAskedFirst() async throws {
        enum Outcome { case hidden, fail, empty }
        enum Trigger { case manual, bootstrap }

        for trigger in [Trigger.manual, .bootstrap] {
            for outcome in [Outcome.hidden, .fail, .empty] {
                let h = PairHarness()
                defer { h.cleanup() }
                // A fresh pair with no book yet (selecting, manifestVersion 0).
                if trigger == .bootstrap {
                    h.model.progress.record(path: "Secret/1", page: 0,
                                            total: 2)
                }
                StubURLProtocol.handler = { req in
                    let path = req.url?.path ?? ""
                    if path == "/api/v1/folder-visibility" {
                        switch outcome {
                        case .hidden:
                            return StubURLProtocol.json([
                                "owner": "o", "revision": 1,
                                "hiddenRoots": ["Secret"],
                            ])
                        case .fail:
                            return StubURLProtocol.Response(status: 500,
                                                            body: Data())
                        case .empty:
                            return StubURLProtocol.json([
                                "owner": "o", "revision": 1,
                                "hiddenRoots": [String](),
                            ])
                        }
                    }
                    if path == "/api/v1/images" {
                        return StubURLProtocol.json([
                            "folder": "Secret/1",
                            "images": ["p1.png", "p2.png"],
                        ])
                    }
                    return StubURLProtocol.json(["status": "ok"])
                }
                // Confirm the verdict is unknown before the action.
                XCTAssertEqual(h.model.visibility.hasSnapshot, false)

                try await h.bind(role: .leader)
                if trigger == .manual {
                    h.emit(h.stateFrame(rev: 9, epoch: 0, mv: 0,
                                        phase: "selecting", spreadId: nil))
                    _ = await h.waitUntil { h.model.pair.phase == .selecting }
                    try await Task.sleep(nanoseconds: 60_000_000)
                    h.model.openWork("Secret/1")
                } else {
                    h.emit(h.stateFrame(rev: 9, epoch: 0, mv: 0,
                                        phase: "selecting", spreadId: nil))
                }
                // The GET must be asked before deciding.
                let asked = await h.waitUntil {
                    StubURLProtocol.requests.contains {
                        $0.request.url?.path == "/api/v1/folder-visibility"
                    }
                }
                XCTAssertTrue(asked, "\(trigger)/\(outcome) never asked visibility")
                _ = await h.waitUntil {
                    h.model.visibility.status == .ready ||
                        h.model.visibility.status == .error
                }
                if outcome == .empty {
                    let sent = await h.waitUntil {
                        h.frames("OPEN_WORK").count == 1
                    }
                    XCTAssertTrue(sent, "\(trigger)/empty should share once")
                } else {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    XCTAssertTrue(h.frames("OPEN_WORK").isEmpty,
                                  "\(trigger)/\(outcome) must not share")
                    XCTAssertTrue(h.wire.sent().allSatisfy {
                        !$0.contains("Secret")
                    }, "\(trigger)/\(outcome) leaked Secret")
                    XCTAssertNil(h.model.openReader)
                }
            }
        }
    }

    // MARK: - C23, C24

    func testAHiddenSharedBookShowsNothing() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1,
                                     roots: ["Secret"])
        _ = try await h.establishReading(
            role: .follower, folder: "Secret/1",
            pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
        let hosted = host(h.model)
        defer { hosted.window.isHidden = true }
        try await settle(hosted)

        XCTAssertEqual(h.model.pairedReaderDisplay, .unreadable)
        XCTAssertEqual(h.model.pairedReaderMessage,
                       "この端末では開けない作品です")
        XCTAssertEqual(h.model.pairShelfNote,
                       "ペア中: この端末では開けない作品です")
        XCTAssertEqual(h.model.pairShelfNote, "ペア中: この端末では開けない作品です",
                       "exact shelf line")
        XCTAssertTrue(h.model.pairedReaderShowsOnlyMessage)
        XCTAssertFalse(h.model.pairedReaderShowsPage)
        assertNoSecret([h.model.pairedReaderMessage ?? "",
                        h.model.pairShelfNote ?? ""])

        XCTAssertEqual(imageRequestCount(), 0,
                       "hidden book must not fetch images")
        XCTAssertEqual(h.frames("READY").count, 1)

        let before = h.frames().count
        XCTAssertFalse(h.model.pair.turn(delta: 1, crossChapter: true,
                                         fromChapter: "Secret/1"))
        XCTAssertFalse(h.model.pair.goto(page: PairPageRef(
            folder: "Secret/1", name: "p1.png")))
        XCTAssertFalse(h.model.pair.setOffset(0))
        XCTAssertFalse(h.model.pair.swapSides())
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(h.frames().count, before, "no operations while barred")
        XCTAssertEqual(imageRequestCount(), 0)
    }

    // MARK: - C23 (missing page)

    func testAMissingPageLooksTheSame() async throws {
        // 404: this device cannot open the work.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
            StubURLProtocol.handler = { req in
                let path = req.url?.path ?? ""
                if path.hasPrefix("/view/") || path.hasPrefix("/image/") ||
                    path.hasPrefix("/thumb/") {
                    return StubURLProtocol.Response(status: 404, body: Data())
                }
                if path == "/api/v1/folder-visibility" {
                    return StubURLProtocol.json(["owner": "o", "revision": 1,
                                                 "hiddenRoots": [String]()])
                }
                return StubURLProtocol.json(["status": "ok"])
            }
            _ = try await h.establishReading(
                role: .follower, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10,
                leaderSide: "left")
            let hosted = host(h.model)
            defer { hosted.window.isHidden = true }
            let missing = await h.waitUntil {
                h.model.pairedReaderDisplay == .unreadable
            }
            XCTAssertTrue(missing, "404 never became unreadable")
            try await settle(hosted, rounds: 4)
            XCTAssertEqual(h.model.pairedReaderMessage,
                           "この端末では開けない作品です")
            XCTAssertEqual(h.model.pairShelfNote,
                           "ペア中: この端末では開けない作品です")
            XCTAssertGreaterThan(imageRequestCount(), 0)
        }
        // 500 and no-connection: same page stays, shelf says 同期中: n/N.
        for status in [500, nil] as [Int?] {
            let h = PairHarness()
            defer { h.cleanup() }
            h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
            if let status {
                StubURLProtocol.handler = { req in
                    let path = req.url?.path ?? ""
                    if path.hasPrefix("/view/") || path.hasPrefix("/image/") ||
                        path.hasPrefix("/thumb/") {
                        return StubURLProtocol.Response(status: status,
                                                        body: Data())
                    }
                    if path == "/api/v1/folder-visibility" {
                        return StubURLProtocol.json([
                            "owner": "o", "revision": 1,
                            "hiddenRoots": [String](),
                        ])
                    }
                    return StubURLProtocol.json(["status": "ok"])
                }
            } else {
                StubURLProtocol.failWith = .notConnectedToInternet
            }
            _ = try await h.establishReading(
                role: .follower, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10,
                leaderSide: "left")
            let hosted = host(h.model)
            defer { hosted.window.isHidden = true }
            let attempted = await h.waitUntil {
                self.imageRequestCount() > 0
            }
            XCTAssertTrue(attempted, "image fetch never happened for \(String(describing: status))")
            try await settle(hosted, rounds: 4)
            XCTAssertFalse(h.model.pairedPageMissing)
            XCTAssertEqual(h.model.pairedReaderDisplay, .page)
            XCTAssertNil(h.model.pairedReaderMessage)
            XCTAssertEqual(h.model.pairShelfNote, "同期中: 1/1")
        }
    }

    // MARK: - C25

    func testShowAllOpensAndClosesTheBook() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1,
                                     roots: ["Secret"])
        let png = PairHarness.tinyPNG()
        StubURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/v1/folder-visibility" {
                return StubURLProtocol.json(["owner": "o", "revision": 1,
                                             "hiddenRoots": ["Secret"]])
            }
            if path.hasPrefix("/view/") || path.hasPrefix("/image/") ||
                path.hasPrefix("/thumb/") {
                return StubURLProtocol.Response(
                    status: 200, body: png,
                    headers: ["Content-Type": "image/png"])
            }
            return StubURLProtocol.json(["status": "ok"])
        }
        _ = try await h.establishReading(
            role: .follower, folder: "Secret/1",
            pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
        let hosted = host(h.model)
        defer { hosted.window.isHidden = true }
        try await settle(hosted)
        XCTAssertEqual(h.model.pairedReaderDisplay, .unreadable)
        XCTAssertEqual(imageRequestCount(), 0)

        h.model.visibility.showAll = true
        let opened = await h.waitUntil {
            h.model.pairedReaderDisplay == .page && self.imageRequestCount() >= 1
        }
        XCTAssertTrue(opened, "show-all did not draw the page")
        try await settle(hosted, rounds: 4)
        XCTAssertNil(h.model.pairedReaderMessage)
        XCTAssertTrue(h.model.pairedReaderShowsPage)
        XCTAssertEqual(imageRequestCount(), 1)

        h.model.visibility.showAll = false
        let closed = await h.waitUntil {
            h.model.pairedReaderDisplay == .unreadable
        }
        XCTAssertTrue(closed)
        try await settle(hosted, rounds: 4)
        XCTAssertEqual(h.model.pairedReaderMessage,
                       "この端末では開けない作品です")
        XCTAssertEqual(h.model.pairShelfNote,
                       "ペア中: この端末では開けない作品です")
        assertNoSecret([h.model.pairedReaderMessage ?? "",
                        h.model.pairShelfNote ?? ""])
        XCTAssertEqual(imageRequestCount(), 1, "no extra fetch after closing")
    }

    // MARK: - C26

    func testAnUnknownSharedBookIsNotShownYet() async throws {
        for hiddenRoots in [["Secret"], [String]()] {
            let h = PairHarness()
            defer { h.cleanup() }
            let gate = AsyncGate()
            let png = PairHarness.tinyPNG()
            StubURLProtocol.asyncHandler = { req in
                let path = req.url?.path ?? ""
                if path == "/api/v1/folder-visibility" {
                    await gate.wait()
                    return StubURLProtocol.json([
                        "owner": "o", "revision": 1,
                        "hiddenRoots": hiddenRoots,
                    ])
                }
                if path.hasPrefix("/view/") || path.hasPrefix("/image/") ||
                    path.hasPrefix("/thumb/") {
                    return StubURLProtocol.Response(
                        status: 200, body: png,
                        headers: ["Content-Type": "image/png"])
                }
                if path == "/api/v1/images" {
                    return StubURLProtocol.json([
                        "folder": "Secret/1",
                        "images": ["p1.png", "p2.png"],
                    ])
                }
                return StubURLProtocol.json(["status": "ok"])
            }
            _ = try await h.establishReading(
                role: .follower, folder: "Secret/1",
                pages: ["p1.png", "p2.png"], stateRev: 10,
                leaderSide: "left")
            let hosted = host(h.model)
            defer { hosted.window.isHidden = true }
            _ = await h.waitUntil {
                StubURLProtocol.requests.contains {
                    $0.request.url?.path == "/api/v1/folder-visibility"
                }
            }
            try await settle(hosted)
            XCTAssertEqual(h.model.pairedReaderDisplay, .loading)
            XCTAssertEqual(h.model.pairedReaderMessage, "読込中…")
            XCTAssertEqual(h.model.pairShelfNote, "ペア中: 読み込み中…")
            XCTAssertTrue(h.model.pairedReaderShowsOnlyMessage)
            XCTAssertFalse(h.model.pairedReaderShowsPage)
            assertNoSecret([h.model.pairedReaderMessage ?? "",
                            h.model.pairShelfNote ?? ""])
            XCTAssertEqual(imageRequestCount(), 0,
                           "unknown shared book must not fetch its image")
            XCTAssertEqual(h.frames("READY").count, 1)
            let before = h.frames().count
            XCTAssertFalse(h.model.pair.turn(delta: 1, crossChapter: true,
                                             fromChapter: "Secret/1"))
            XCTAssertFalse(h.model.pair.goto(page: PairPageRef(
                folder: "Secret/1", name: "p1.png")))
            XCTAssertFalse(h.model.pair.setOffset(0))
            XCTAssertFalse(h.model.pair.swapSides())
            try await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertEqual(h.frames().count, before)

            gate.resume()
            if hiddenRoots.isEmpty {
                let opened = await h.waitUntil {
                    h.model.pairedReaderDisplay == .page &&
                        self.imageRequestCount() >= 1
                }
                XCTAssertTrue(opened, "empty visibility never opened the page")
                try await settle(hosted, rounds: 4)
                XCTAssertEqual(imageRequestCount(), 1)
                XCTAssertNil(h.model.pairedReaderMessage)
            } else {
                let barred = await h.waitUntil {
                    h.model.pairedReaderDisplay == .unreadable
                }
                XCTAssertTrue(barred)
                try await settle(hosted, rounds: 4)
                XCTAssertEqual(h.model.pairedReaderMessage,
                               "この端末では開けない作品です")
                XCTAssertEqual(h.model.pairShelfNote,
                               "ペア中: この端末では開けない作品です")
                assertNoSecret([h.model.pairedReaderMessage ?? "",
                                h.model.pairShelfNote ?? ""])
                XCTAssertEqual(imageRequestCount(), 0)
            }
        }
    }
}
