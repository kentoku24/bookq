import BookqCore
import XCTest
@testable import Bookq

/// Value-model rules for the UICollectionView browse cells. These tests pin
/// identity/accessibility stability and the server-resolved-cover migration
/// before UIKit rendering depends on them.
final class BrowseCellModelTests: XCTestCase {

    func testCellIDsAreByteExactForCanonicallyEquivalentPaths() {
        let precomposed = "\u{30AC}"
        let decomposed = "\u{30AB}\u{3099}"
        XCTAssertEqual(precomposed, decomposed)
        XCTAssertNotEqual(
            BrowseCellModel.id(for: .folder, path: precomposed),
            BrowseCellModel.id(for: .folder, path: decomposed))
    }

    private let api = StubURLProtocol.api()

    func testTileAndSelfTileIdentifiersRemainDistinctAndStable() {
        let base = BrowseCellModel.fixture(path: "Series", kind: .folder)
        let selfTile = BrowseCellModel.fixture(path: "Series", kind: .selfTile)

        XCTAssertEqual(base.id, "folder|Series")
        XCTAssertEqual(selfTile.id, "selfTile|Series")
        XCTAssertNotEqual(base.id, selfTile.id)
        XCTAssertEqual(base.mainAccessibilityIdentifier, "tile:Series")
        XCTAssertEqual(selfTile.mainAccessibilityIdentifier, "selfTile:Series")
    }

    func testServerResolvedCoverURLIsPreferredAndWidthMerged() {
        let node = TreeNode(
            name: "vol1", type: "folder",
            thumb: "legacy.jpg",
            coverUrl: "/thumb/Series/vol1/p00.jpg?source=server")

        let url = BrowseCellModel.coverURL(
            api: api, path: "Series/vol1", node: node, width: 400)

        XCTAssertEqual(url?.host, "unit.test")
        XCTAssertEqual(url?.path, "/thumb/Series/vol1/p00.jpg")
        let items = URLComponents(url: url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "source" }?.value, "server")
        XCTAssertEqual(items.first { $0.name == "w" }?.value, "400")
    }

    func testServerResolvedCoverWidthReplacesExistingWidthOnly() {
        let resolved = BrowseCellModel.serverResolvedCoverURL(
            "/thumb/a/p.jpg?w=200&token=yes",
            baseURL: api.baseURL,
            width: 400)

        let items = URLComponents(url: resolved!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.filter { $0.name == "w" }.count, 1)
        XCTAssertEqual(items.first { $0.name == "w" }?.value, "400")
        XCTAssertEqual(items.first { $0.name == "token" }?.value, "yes")
    }

    func testLegacyThumbFallbackMatchesExistingEndpoint() {
        let node = TreeNode(name: "vol1", type: "folder", thumb: "p 00.jpg")

        let actual = BrowseCellModel.coverURL(
            api: api, path: "Series/vol1", node: node, width: 400)
        let expected = api.thumbURL(
            folder: "Series/vol1", name: "p 00.jpg", w: 400)

        XCTAssertEqual(actual, expected)
    }

    func testMultiThumbTilesKeepCompositeSpriteEndpoint() {
        let node = TreeNode(
            name: "Shelf", type: "folder",
            thumb: "legacy.jpg",
            thumbs: ["a/p1.jpg", "b/p1.jpg", "c/p1.jpg"],
            coverUrl: "/thumb/Shelf/a/p1.jpg")

        let actual = BrowseCellModel.coverURL(
            api: api, path: "Shelf", node: node, width: 400)
        let spec = BrowseModel.multiThumbSpec(3)!
        let expected = api.thumbSpriteURL(
            folder: "Shelf", names: ["a/p1.jpg", "b/p1.jpg", "c/p1.jpg"],
            rows: spec.rows, w: 400)

        XCTAssertEqual(actual, expected)
    }

    func testOfflineStateAndProgressAffectModelEquality() {
        var model = BrowseCellModel.fixture(path: "Series", kind: .folder)
        model.showsOfflineButton = true
        model.offlineStateRaw = OfflineStore.BtnState.partial.rawValue
        model.offlineProgress = 0.4

        var changed = model
        changed.offlineStateRaw = OfflineStore.BtnState.complete.rawValue
        XCTAssertNotEqual(model, changed)

        changed = model
        changed.offlineProgress = 0.8
        XCTAssertNotEqual(model, changed)
    }

    func testVisibilityPresentationStateIsRepresentedInModel() {
        var model = BrowseCellModel.fixture(path: "Series", kind: .folder)
        model.visibilityBadge = "非表示"
        model.visibilityHidden = true
        model.showsVisibilityToggle = true

        XCTAssertEqual(model.visibilityBadge, "非表示")
        XCTAssertTrue(model.visibilityHidden)
        XCTAssertTrue(model.showsVisibilityToggle)

        var changed = model
        changed.visibilityHidden = false
        XCTAssertNotEqual(model, changed)
    }

    func testMetadataTextUsesWebBadgeCaps() {
        let meta = ComicMetadata.fixture(
            folderPath: "Series/vol1",
            artists: ["a1", "a2", "a3"],
            tags: ["t1", "t2", "t3", "t4", "t5"])

        XCTAssertEqual(
            BrowseCellModel.metadataText(for: meta),
            "🎨 a1  🎨 a2  🏷 t1  🏷 t2  🏷 t3  🏷 t4")
    }
}

private extension BrowseCellModel {
    static func fixture(path: String, kind: Kind) -> BrowseCellModel {
        BrowseCellModel(
            id: kind == .selfTile ? "selfTile|\(path)" : "folder|\(path)",
            path: path,
            kind: kind,
            title: "title",
            subtitle: nil,
            coverURL: nil,
            layoutRaw: AppConfig.LayoutMode.tile.rawValue,
            progress: 0,
            metadataText: nil,
            visibilityBadge: nil,
            visibilityHidden: false,
            showsVisibilityToggle: false,
            unavailable: false,
            showsOfflineButton: false,
            offlineStateRaw: OfflineStore.BtnState.idle.rawValue,
            offlineProgress: 0,
            offlineCached: 0,
            offlineTotal: 0,
            accessibilityLabel: "title")
    }
}

private extension ComicMetadata {
    static func fixture(folderPath: String, artists: [String], tags: [String]) -> ComicMetadata {
        let json: [String: Any] = [
            "folder_path": folderPath,
            "folder_name": folderPath.split(separator: "/").last.map(String.init) ?? folderPath,
            "title_jp": "",
            "title_en": "",
            "artist": artists,
            "tags": tags,
            "source": "test",
            "has_metadata": true,
            "total_pages": 0,
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(ComicMetadata.self, from: data)
    }
}
