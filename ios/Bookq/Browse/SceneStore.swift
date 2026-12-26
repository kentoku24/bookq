import BookqCore
import UIKit

/// The pictures on the 続きを読む cards: a strip of the page the reader
/// stopped at. People remember the scene, not the page number.
///
/// The page is cut out of what the device has of it. Only without a copy is
/// its `/thumb` asked for — never the page itself, and never `/api/v1/book`:
/// what the server measured on the page helps when a reader has already
/// fetched it. Pictures live in memory only.
@MainActor
final class SceneStore {
    enum Outcome {
        case scene(UIImage)
        /// There is no picture of the page: show the book's cover.
        case cover
    }

    /// One picture to make.
    struct Request: Sendable {
        /// Tells two pictures apart: account, page file (by bytes), place in
        /// the leaf, width, and the version of the file the facts are about.
        let id: String
        fileprivate let scope: String
        fileprivate let leaf: String
        fileprivate let name: String
        fileprivate let facts: PageFacts?
        /// The page is its volume's first.
        fileprivate let opensBook: Bool
        fileprivate let width: Int
        fileprivate let height: Int
    }

    private static let mostPictures = 24
    private static let thumbWidth = 800

    private let apiProvider: () -> BookqAPI?
    private let facts: (String) -> LeafFacts?
    private let scopeProvider: () -> String
    private let pipeline: ImagePipeline
    private let pictures = NSCache<NSString, UIImage>()

    /// A picture being made, once for all cards that wait for it and only as
    /// long as one does.
    @MainActor
    private final class Job {
        /// From the page as the device has it.
        let local: Task<UIImage?, Never>
        /// From there, else from the server's `/thumb`.
        let picture: Task<UIImage?, Never>
        var cards = 0

        init(local: Task<UIImage?, Never>, picture: Task<UIImage?, Never>) {
            self.local = local
            self.picture = picture
        }
    }
    private var making: [String: Job] = [:]

    /// `facts` must answer from the device alone (`BookFactsStore.facts`).
    init(apiProvider: @escaping () -> BookqAPI?, facts: @escaping (String) -> LeafFacts?,
         scopeProvider: @escaping () -> String, pipeline: ImagePipeline = .shared) {
        self.apiProvider = apiProvider
        self.facts = facts
        self.scopeProvider = scopeProvider
        self.pipeline = pipeline
        pictures.countLimit = Self.mostPictures
    }

    // MARK: - Asking

    /// The picture for page `page` (from 0) of `leaf`, whose tree node is
    /// `node`, on a card of `size` points. nil when the leaf has no such
    /// page: its files can have changed since it was read.
    func request(leaf: String, page: Int, node: TreeNode?, size: CGSize,
                 scale: CGFloat) -> Request? {
        guard page >= 0, let name = node?.children?.lazy.filter(\.isImage)
            .dropFirst(page).first?.name else { return nil }
        let scope = scopeProvider()
        let leafFacts = facts(leaf)
        // Without a size the page has not been measured yet.
        let known = leafFacts?.page(named: name).flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        let width = Int((size.width * scale).rounded())
        let id = [scope, ServerPath.key(BrowseModel.fullPath(leaf, name)), "\(page)", "\(width)",
                  known.map { "v" + $0.version } ?? ""].joined(separator: "\n")
        return Request(id: id, scope: scope, leaf: leaf, name: name, facts: known,
                       opensBook: page == 0 && (leafFacts?.range.lowerBound ?? 0) == 0,
                       width: width, height: Int((size.height * scale).rounded()))
    }

    /// The picture if it is in memory.
    func kept(_ request: Request) -> UIImage? {
        pictures.object(forKey: request.id as NSString)
    }

    /// Makes the picture unless it is there. A server that does not answer
    /// takes minutes to fail: once it has to be asked, `waiting` is told,
    /// with the `cover` as the device has it. A copy, never a request.
    ///
    /// Cancelling the caller — its card is gone — stops the work and the
    /// request, unless another card waits for the same picture.
    func outcome(for request: Request?, cover: URL? = nil,
                 waiting: (UIImage?) -> Void = { _ in }) async -> Outcome {
        guard let request else { return .cover }
        if let hit = kept(request) { return .scene(hit) }
        let job = making[request.id] ?? start(request)
        job.cards += 1
        let made = await withTaskCancellationHandler { () -> UIImage? in
            if let made = await job.local.value { return made }
            if await !hasThumb(request) {
                let copy = await keptCover(cover, for: request)
                if !Task.isCancelled { waiting(copy) }
            }
            return await job.picture.value
        } onCancel: {
            Task { @MainActor in self.leave(job, making: request.id) }
        }
        return made.map(Outcome.scene) ?? .cover
    }

    private func start(_ request: Request) -> Job {
        let local = Task { await cutLocalPage(request) }
        let job = Job(local: local, picture: Task {
            var made = await local.value
            if made == nil { made = await cutThumb(request) }
            if let made { pictures.setObject(made, forKey: request.id as NSString) }
            // A cancelled job has made room for the next one already.
            if !Task.isCancelled { making[request.id] = nil }
            return made
        })
        making[request.id] = job
        return job
    }

    /// One card less waits for `job`.
    private func leave(_ job: Job, making id: String) {
        job.cards -= 1
        guard job.cards == 0, making[id] === job else { return }
        making[id] = nil
        job.local.cancel()
        job.picture.cancel()
    }

    // MARK: - Making

    private func thumbURL(_ request: Request) -> URL? {
        apiProvider()?.thumbURL(folder: request.leaf, name: request.name, w: Self.thumbWidth)
    }

    /// The page's `/thumb` is on the device: its picture is moments away.
    private func hasThumb(_ request: Request) async -> Bool {
        guard let thumb = thumbURL(request) else { return false }
        return await pipeline.localBytes(for: thumb) != nil
    }

    /// The device's copy of `cover`, at the nearest width there is one of:
    /// the screens that show the same cover smaller leave theirs.
    private func keptCover(_ cover: URL?, for request: Request) async -> UIImage? {
        for url in cover.map(Self.widths) ?? [] {
            guard let bytes = await pipeline.localBytes(for: url) else { continue }
            let copy = await Task.detached(priority: .userInitiated) {
                let target = ImageRequest.Target.fit(width: request.width, height: request.height)
                return (try? ImageDecoder.decode(bytes, target: target, onSourceSize: { _ in }))?.image
            }.value
            if let copy { return copy }
        }
        return nil
    }

    /// `cover`, a `BookqAPI.thumbURL`, at each width, its own first.
    private static func widths(of cover: URL) -> [URL] {
        guard var parts = URLComponents(url: cover, resolvingAgainstBaseURL: false),
              let width = parts.queryItems?.first(where: { $0.name == "w" })?.value.flatMap(Int.init)
        else { return [cover] }
        return ThumbWidth.nearest(to: width).compactMap {
            parts.percentEncodedQuery = "w=\($0)"
            return parts.url
        }
    }

    private func cutLocalPage(_ request: Request) async -> UIImage? {
        guard let api = apiProvider() else { return nil }
        for original in [false, true] {
            let url = api.pageURL(folder: request.leaf, name: request.name, original: original)
            guard let bytes = await pipeline.localBytes(for: url), !Task.isCancelled else { continue }
            let made = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                // The strip is at least half as wide as an upright page.
                let target = ImageRequest.Target.fit(width: request.width * 2, height: Int(Int32.max))
                return (try? ImageDecoder.decode(bytes, target: target, onSourceSize: { _ in }))
                    .flatMap { Self.scene(in: $0, for: request) }
            }.value
            if let made { return made }
        }
        return nil
    }

    private func cutThumb(_ request: Request) async -> UIImage? {
        // The card can be gone by now, its work hidden again. And the account
        // can have changed; its successor must not ask for this page.
        guard !Task.isCancelled, scopeProvider() == request.scope,
              let url = thumbURL(request),
              let picture = try? await pipeline.image(ImageRequest(url: url, target: .original))
        else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.scene(in: picture, for: request)
        }.value
    }

    nonisolated private static func scene(in picture: DecodedImage, for request: Request) -> UIImage? {
        guard let image = picture.image.cgImage else { return nil }
        let (crop, visible) = crop(facts: request.facts, picture: picture.sourcePixelSize,
                                   opensBook: request.opensBook)
        let strip = crop.rect(change: request.opensBook ? [] : change(in: image))
        // From fractions of the page to fractions of the picture.
        let part = CGRect(x: strip.minX, y: strip.minY / visible,
                          width: strip.width, height: strip.height / visible)
        return draw(image, part: part, width: request.width, height: request.height)?
            .makeImage().map { UIImage(cgImage: $0) }
    }

    /// Where to cut a picture of `picture` pixels, and how much of the page
    /// it shows from the top: `/thumb` ends at four times its width. Facts
    /// about a page of another shape are about a file that has been replaced
    /// since, and are left out.
    nonisolated static func crop(facts: PageFacts?, picture: CGSize,
                                 opensBook: Bool) -> (crop: SceneCrop, visible: Double) {
        let shape = Double(picture.width / picture.height)
        if let facts {
            let page = Double(facts.width) / Double(facts.height)
            for visible in [1, min(1, 4 * page)] where abs(shape * visible / page - 1) < 0.02 {
                return (SceneCrop(pageWidth: Double(facts.width), pageHeight: Double(facts.height),
                                  trim: facts.trim, cuts: facts.cuts, opensBook: opensBook,
                                  visible: visible), visible)
            }
        }
        return (SceneCrop(pageWidth: Double(picture.width), pageHeight: Double(picture.height),
                          opensBook: opensBook), 1)
    }

    /// How much changes in each row of the picture, shrunk to 120 pixels
    /// across: from every pixel to the ones left of and above it, per pixel.
    /// The first row and the first pixel of a row have nothing to compare to.
    nonisolated static func change(in picture: CGImage) -> [Double] {
        let width = 120
        let rows = (Double(width) * Double(picture.height) / Double(picture.width)).rounded()
        // Bounded: a header can claim any shape.
        let height = Int(min(max(rows, 1), 16_384))
        guard let context = draw(picture, part: CGRect(x: 0, y: 0, width: 1, height: 1),
                                 width: width, height: height),
              let data = context.data else { return [] }
        return withExtendedLifetime(context) {
            let row = context.bytesPerRow
            let bytes = data.assumingMemoryBound(to: UInt8.self)
            // Green, the second byte of a pixel, stands for all of it.
            func green(_ x: Int, _ y: Int) -> Int { Int(bytes[y * row + x * 4 + 1]) }
            return (0..<height).map { y in
                guard y > 0 else { return 0 }
                var sum = 0
                for x in 1..<width {
                    let here = green(x, y)
                    sum += abs(here - green(x - 1, y)) + abs(here - green(x, y - 1))
                }
                return Double(sum) / Double(width)
            }
        }
    }

    /// `part` of the picture (fractions of it, from its top left) at
    /// `width`×`height` pixels: sRGB, blue first, transparency on white as
    /// `/thumb` has it.
    nonisolated private static func draw(_ picture: CGImage, part: CGRect,
                                         width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let whole = CGSize(width: CGFloat(width) / part.width, height: CGFloat(height) / part.height)
        // The context counts from the bottom, `part` from the top.
        context.draw(picture, in: CGRect(
            x: -part.minX * whole.width,
            y: CGFloat(height) - whole.height * (1 - part.minY),
            width: whole.width, height: whole.height))
        return context
    }
}
