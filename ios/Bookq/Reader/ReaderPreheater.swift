import BookqCore
import Foundation

struct ReaderPreheatPlan: Equatable {
    var decode: [ImageRequest] = []
    var warm: [ImageRequest] = []
}

enum ReaderPreheater {
    static let decodeNamespace = "reader-decode"
    static let warmNamespace = "reader-warm"

    static func request(api: BookqAPI,
                        page: PageRef,
                        fast: Bool,
                        originalImages: Bool,
                        fastWidth: Int = PageTurnMath.fastPageWidth) -> ImageRequest? {
        guard !page.isSpacer else { return nil }
        let width = fast ? fastWidth : nil
        let url = api.pageURL(
            folder: page.folder,
            name: page.name,
            original: fast ? false : originalImages,
            width: width)
        return ImageRequest(
            url: url,
            purpose: fast ? .pageFast : .pageFull,
            variantWidth: width)
    }

    static func openRequests(api: BookqAPI,
                             node: TreeNode,
                             folder: String,
                             savedPage: Int,
                             originalImages: Bool) -> [ImageRequest] {
        let images = (node.children ?? []).filter(\.isImage)
        guard !images.isEmpty else { return [] }
        let start = min(max(savedPage, 0), images.count - 1)
        return images[start...min(start + 1, images.count - 1)].compactMap { child in
            request(
                api: api,
                page: PageRef(name: child.name, folder: folder),
                fast: false,
                originalImages: originalImages)
        }
    }

    static func plan(work: ReaderWork,
                     centerSpread: Int,
                     direction: Int,
                     settled: Bool,
                     originalImages: Bool,
                     api: BookqAPI,
                     fastWidth: Int = PageTurnMath.fastPageWidth) -> ReaderPreheatPlan {
        guard work.spreads.indices.contains(centerSpread) else {
            return ReaderPreheatPlan()
        }
        let dir = direction < 0 ? -1 : 1
        let fast = !settled
        let spreadOffsets = settled ? [0, dir, -dir] : [0, dir, 2 * dir]
        var seenSpreads = Set<Int>()
        var decode: [ImageRequest] = []
        var seenPages = Set<Int>()

        for offset in spreadOffsets {
            let spread = centerSpread + offset
            guard work.spreads.indices.contains(spread),
                  seenSpreads.insert(spread).inserted else { continue }
            for pageIndex in work.spreads[spread] {
                guard seenPages.insert(pageIndex).inserted else { continue }
                if let request = request(
                    api: api, page: work.images[pageIndex], fast: fast,
                    originalImages: originalImages, fastWidth: fastWidth) {
                    decode.append(request)
                }
            }
        }

        guard let anchor = work.spreads[centerSpread].first else {
            return ReaderPreheatPlan(decode: decode, warm: [])
        }
        var corridor: [Int] = []
        for step in 1...8 { corridor.append(anchor + dir * step) }
        for step in 1...3 { corridor.append(anchor - dir * step) }

        var warm: [ImageRequest] = []
        for pageIndex in corridor {
            guard work.images.indices.contains(pageIndex),
                  seenPages.insert(pageIndex).inserted else { continue }
            if let request = request(
                api: api, page: work.images[pageIndex], fast: fast,
                originalImages: originalImages, fastWidth: fastWidth) {
                warm.append(request)
            }
        }
        return ReaderPreheatPlan(decode: decode, warm: warm)
    }
}
