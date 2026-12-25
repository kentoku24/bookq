import BookqCore
import Metal
import QuartzCore
import simd

/// One book on the shelf, as the level describes it.
struct ShelfItem: Equatable {
    enum Kind {
        /// Opens the reader.
        case work
        /// A folder of volumes: the first one's cover, the others' spines.
        /// Opens the next room.
        case series
        /// Any other folder: a small bookcase with what stands in the next
        /// room, which it opens into.
        case shelf
        /// A mixed folder's own pages.
        case selfTile
        /// 続きを読む: a work at the page it was left.
        case resume
    }

    var kind: Kind
    var path: String
    var title: String
    var detail: String?
    var volumes = 0
    var pages = 0
    /// `/thumb` of this image inside `path`.
    var coverName: String?
    /// For VoiceOver and friends, where it differs from what is painted.
    var spokenLabel: String?
    var spokenValue: String?

    /// Unique on the shelf: one path can stand there as a work, as a
    /// mixed folder's own pages and under 続きを読む.
    var id: String {
        switch kind {
        case .work, .series, .shelf: "folder|" + ServerPath.key(path)
        case .selfTile: "self|" + ServerPath.key(path)
        case .resume: "resume|" + ServerPath.key(path)
        }
    }

    var accessibilityID: String {
        switch kind {
        case .work, .series, .shelf: "tile:\(path)"
        case .selfTile: "selfTile:\(path)"
        case .resume: "resume:\(path)"
        }
    }

    var coverKey: String { ServerPath.key(path + "/" + (coverName ?? "")) }

    /// Paths by bytes: `String`'s own `==` takes NFC and NFD spellings for
    /// one, and the shelf would go on opening the folder that is gone.
    static func == (a: ShelfItem, b: ShelfItem) -> Bool {
        a.kind == b.kind && ServerPath.same(a.path, b.path)
            && ServerPath.same(a.coverName ?? "", b.coverName ?? "")
            && a.title == b.title && a.detail == b.detail && a.volumes == b.volumes && a.pages == b.pages
            && a.spokenLabel == b.spokenLabel && a.spokenValue == b.spokenValue
    }

    /// One of the level's folders, not its own pages or 続きを読む.
    var isFolder: Bool { kind == .work || kind == .series || kind == .shelf }
}

struct ShelfSection: Equatable {
    var id: String
    var title: String
    var detail: String?
    var items: [ShelfItem]
}

/// What stands in the room behind a folder: its sign and first items.
struct ShelfInside: Equatable {
    var section: ShelfSection
    /// Items in the room; `section` holds the first of them.
    var total: Int
}

/// What the stores say about a book right now.
struct ShelfLook: Equatable {
    enum Badge: Equatable {
        case none, complete
        case downloading(Float), partial(Float), waiting
    }

    var progress: Float = 0
    /// Offline and not on this device.
    var unavailable = false
    /// 全表示モード: a hidden item.
    var hidden = false
    var badge = Badge.none
}

/// A book being opened or put back: 0 = on the shelf, 1 = inside it.
struct ShelfOpening: Equatable {
    enum Way {
        /// Its pages, in the reader.
        case reader
        /// The next room, by walking up to the small bookcase until it is
        /// that room …
        case shelf
        /// … or, for a work of volumes: they leave the shelf, turn their
        /// covers to the front and stand where the next room has them.
        case volumes
    }

    var id: String
    var way: Way
    /// What its pages show.
    var page: ShelfPage?
    var t: Float
    /// The next room as it will fill the view (`.volumes`).
    var room = ShelfSpace.room
}

/// What is already bright when one comes into a room: what one saw of it
/// from the last.
enum ShelfSpotlight {
    case none
    /// The first books, …
    case books
    /// … or the first bookcase with them.
    case bookcase
}

/// What `ShelfRenderer` draws.
struct ShelfFrame {
    /// Untextured boxes that cast shadows, then (`covers`) the cover
    /// boards, then boxes that cast none.
    var casters: [ShelfInstance] = []
    var covers: [ShelfInstance] = []
    var coverTextures: [MTLTexture?] = []
    var backdrop: [ShelfInstance] = []
    var texts: [ShelfInstance] = []
    var textTextures: [MTLTexture] = []
    var bars: [ShelfInstance] = []
    var badges: [ShelfInstance] = []

    mutating func clear() {
        casters.removeAll(keepingCapacity: true)
        covers.removeAll(keepingCapacity: true)
        coverTextures.removeAll(keepingCapacity: true)
        backdrop.removeAll(keepingCapacity: true)
        texts.removeAll(keepingCapacity: true)
        textTextures.removeAll(keepingCapacity: true)
        bars.removeAll(keepingCapacity: true)
        badges.removeAll(keepingCapacity: true)
    }

    var instanceCount: Int {
        casters.count + covers.count + backdrop.count + texts.count + bars.count + badges.count
    }
}

/// The level as furniture and books: turns the layout (BookqCore), the
/// stores' state and the running animations into boxes.
@MainActor
final class ShelfScene {
    /// The room behind a small bookcase, as far as it shows it.
    private struct Inside {
        var version: Int
        /// The folder it is the room of.
        var item: ShelfItem
        var drawnAt = 0
        var content: ShelfInside
        var layout: ShelfLayout
        var books: [Book]
        /// The covers' places on the sheet, by book.
        var cells: [Int?]
        var sheetKey: String
        /// 0 = one large cover stands for all of it, 1 = everything in its
        /// place. Nil: not drawn yet.
        var apart: ShelfSpring?
    }

    private struct Book {
        var item: ShelfItem
        var thickness: Float
        var look = ShelfLook()
        var lookVersion = -1
        /// Out of the row under a finger.
        var pull = ShelfSpring(0)
        /// From where it stood before the level changed, back to its slot.
        var slideX = ShelfSpring(0)
        var slideY = ShelfSpring(0)
        /// 1 = pushed to the back of the case (a book that just came).
        var tuck = ShelfSpring(0)
        var shakenAt: CFTimeInterval = -1
        /// The last painted title, kept until a sharper one is ready.
        var label: MTLTexture?
    }

    /// Inputs that change every frame.
    struct View {
        var window: ShelfWindow
        /// Pixels per wall unit at zoom 1, and now.
        var basePixels: CGFloat
        var pixels: CGFloat
        /// Title size at zoom 1, in pixels.
        var titlePixels: CGFloat
        var now: CFTimeInterval
        var dt: Float
        /// Pixels per wall unit in this picture, where the camera stands
        /// closer than the scroll view (a book being opened).
        var drawn: CGFloat = 0
        /// `basePixels` and `titlePixels` of a room with 1, 2, 3 columns.
        var rooms: [(base: CGFloat, title: CGFloat)] = []

        func room(_ columns: Int) -> (base: CGFloat, title: CGFloat) {
            rooms.indices.contains(columns - 1) ? rooms[columns - 1] : (basePixels, titlePixels)
        }
    }

    let textures: ShelfTextures
    private(set) var layout = ShelfLayout.make(sections: [], fittingRows: 1)
    private(set) var sections: [ShelfSection] = []
    private var books: [Book] = []
    private var index: [String: Int] = [:]
    private var signs: [Int: MTLTexture] = [:]
    private var signVersion = 0

    /// Bumped when any store changes; each book asks again when next drawn.
    private var lookVersion = 0
    var lookProvider: (ShelfItem) -> ShelfLook = { _ in ShelfLook() }
    var coverURL: (ShelfItem, Int) -> URL? = { _, _ in nil }
    var insideProvider: (ShelfItem) -> ShelfInside = { _ in
        ShelfInside(section: ShelfSection(id: "level", title: "", items: []), total: 0)
    }
    /// One picture of up to nine covers: of a folder, some items inside it.
    var sheetURL: (ShelfItem, [ShelfItem], Int) -> URL? = { _, _, _ in nil }
    private var insides: [String: Inside] = [:]

    var pressed: String?
    var opening: ShelfOpening?
    /// When the lights of this room went on.
    private var litAt: CFTimeInterval = 0
    private var litFrom: CGFloat = 0
    /// Came in through a small bookcase: what that showed was lit already
    /// (and stays bright while the rest of the room comes up).
    private var isHandedOver = false
    var spotlight = ShelfSpotlight.none
    private(set) var frame = ShelfFrame()

    init(textures: ShelfTextures) { self.textures = textures }

    // MARK: - Contents

    /// `moving`: books whose place changed walk there.
    func set(sections new: [ShelfSection], columns: Int = ShelfMetrics.columns, fittingRows: Int,
             moving: Bool = true) {
        let layout = ShelfLayout.make(
            sections: new.map { $0.items.map { ShelfBook(id: $0.id, volumes: $0.volumes) } },
            columns: columns, fittingRows: fittingRows)
        let old = self.layout, oldBooks = books, oldIndex = index
        let first = oldBooks.isEmpty
        self.layout = layout
        if sections != new || old.bays.count != layout.bays.count { signs = [:] }
        sections = new
        signVersion += 1
        var books: [Book] = []
        var index: [String: Int] = [:]
        for (n, item) in new.flatMap(\.items).enumerated() {
            index[item.id] = n
            var book: Book
            if let i = oldIndex[item.id] {
                book = oldBooks[i]
                if book.item.title != item.title || book.item.detail != item.detail {
                    book.label = nil
                }
                let a = old.slots[i].cover, b = layout.slots[n].cover
                if a != b, moving, item.id != opening?.id {
                    book.slideX.value += Float(a.x - b.x)
                    book.slideY.value -= Float(a.y - b.y)
                }
            } else {
                book = Book(item: item, thickness: 0)
                if !first, moving { book.tuck = ShelfSpring(1) }
            }
            book.item = item
            book.thickness = Float(ShelfThickness.of(pages: item.pages))
            book.lookVersion = -1
            books.append(book)
        }
        self.books = books
        self.index = index
        insides = [:]
        drawnBays = 0..<0
        paintIsUnsorted = true
    }

    func looksChanged() { lookVersion += 1 }

    /// Whether anything drawn last would now be drawn differently.
    func drawnLooksDiffer() -> Bool {
        for b in drawnBays where layout.bays.indices.contains(b) {
            for book in books[layout.bays[b].slots] {
                if lookProvider(book.item) != book.look { return true }
            }
        }
        for inside in insides.values where inside.drawnAt == frameCount {
            if insideProvider(inside.item) != inside.content { return true }
            if inside.books.contains(where: { lookProvider($0.item) != $0.look }) { return true }
        }
        return false
    }

    /// Lets go of painted titles and signs (they are painted again when
    /// next seen): of the bookcases out of sight, or of all.
    func forgetPaint(outside near: Range<Int>? = nil) {
        let bays = near == nil || paintIsUnsorted ? 0..<layout.bays.count : drawnBays
        for b in bays where near?.contains(b) != true && layout.bays.indices.contains(b) {
            for s in layout.bays[b].slots { books[s].label = nil }
            for n in 0..<16 { signs[b * 16 + n] = nil }
        }
        paintIsUnsorted = false
    }

    private var drawnBays = 0..<0
    /// Books moved since the last frame: titles may be anywhere.
    private var paintIsUnsorted = false

    func item(_ id: String) -> ShelfItem? { index[id].map { books[$0].item } }

    func slot(_ id: String) -> ShelfSlot? { index[id].map { layout.slots[$0] } }

    func item(at slot: ShelfSlot) -> ShelfItem { books[slot.index].item }

    func look(of id: String) -> ShelfLook? { index[id].map { lookProvider(books[$0].item) } }

    /// The room's lights go on, spreading from x (wall units).
    func lightUp(at now: CFTimeInterval, from x: CGFloat, handedOver: Bool = false) {
        litAt = now
        litFrom = x
        isHandedOver = handedOver
    }

    func shake(_ id: String, at now: CFTimeInterval) {
        if let i = index[id] { books[i].shakenAt = now }
    }

    /// What a bookcase's sign says: the section where one starts, else
    /// the range of titles standing in it.
    func signText(_ board: ShelfSignBoard, bay b: Int) -> (title: String, detail: String?)? {
        guard sections.indices.contains(board.section) else { return nil }
        let section = sections[board.section]
        if board.opensSection { return (section.title, section.detail) }
        let slots = layout.slots[layout.bays[b].slots].filter { $0.section == board.section }
        guard let first = slots.first, let last = slots.last else {
            return b == 0 ? (section.title, section.detail) : nil
        }
        let before = sections[..<board.section].reduce(0) { $0 + $1.items.count }
        return (ShelfSign.range(first: books[first.index].item.title,
                                last: books[last.index].item.title,
                                numbers: (first.index - before + 1)...(last.index - before + 1)),
                nil)
    }

    // MARK: - Frame

    /// Whether anything on the shelf is still moving by itself.
    private(set) var isAnimating = false
    /// Covers this frame would have drawn, had they been there.
    private var wanted: Set<String> = []

    /// Rebuilds `frame` for what `view` shows.
    func build(_ view: View) {
        frame.clear()
        isAnimating = false
        wanted = []
        frameCount += 1
        textures.beginFrame()
        let visible = layout.bays(from: CGFloat(view.window.minX), to: CGFloat(view.window.maxX))
        let near = layout.bays(from: CGFloat(view.window.minX), to: CGFloat(view.window.maxX),
                               margin: 1)
        if view.now - litAt < 1.6 { isAnimating = true }
        addRoom(view)
        let bucket = ShelfTextures.bucket(pixels: view.pixels)
        if let page = opening?.page { wanted.insert(page.key) }
        forgetPaint(outside: near)
        drawnBays = near
        for b in near {
            let shown = visible.contains(b)
            addBay(b, view: view)
            for s in layout.bays[b].slots {
                let slot = layout.slots[s]
                step(s, view: view)
                let place = roomPlace(bay: b, row: slot.row, view: view)
                if books[s].item.kind == .shelf {
                    addShelf(s, slot: slot, place: place, view: view, shown: shown)
                    continue
                }
                if books[s].item.kind == .series {
                    if let opening, opening.way == .volumes, opening.id == books[s].item.id {
                        addUnfolding(s, slot: slot, place: place, opening: opening, view: view)
                        continue
                    }
                    // The covers its volumes will show when they turn.
                    if shown { _ = sheet(of: books[s].item, inside(books[s].item), bucket: 200, priority: .low) }
                }
                let cover = cover(of: books[s].item, bucket: shown ? bucket : min(bucket, 400),
                                  priority: shown ? .high : .low)
                addBook(&books[s], slot: slot, cover: cover, model: self.place(books[s], slot: slot, now: view.now),
                        open: opening.flatMap { $0.id == books[s].item.id ? $0 : nil },
                        place: place, view: view)
            }
        }
        textures.keepLoads(wanted)
        if insides.count > 160 { insides = insides.filter { $0.value.drawnAt == frameCount } }
    }

    private var frameCount = 0

    private func cover(of item: ShelfItem, bucket: Int, priority: ImagePriority) -> ShelfTextures.Cover? {
        guard item.coverName != nil else { return nil }
        let key = item.coverKey
        wanted.insert(key)
        return textures.cover(key: key, bucket: bucket, priority: priority) { coverURL(item, $0) }
    }

    private func light(bay: Int, row: Int, _ now: CFTimeInterval) -> Float {
        if isHandedOver, bay == 0, row < ShelfMiniature.rows(columns: layout.columns) { return 1 }
        let away = abs(layout.bays[bay].midX - litFrom) / layout.bayPitch
        let delay = 0.05 + 0.07 * Double(row) + 0.10 * Double(min(away, 4))
        return ShelfMath.smooth(Float((now - litAt - delay) / 0.34))
    }

    /// Where a book or a bookcase stands: the room, the shelf's light, and
    /// how much of it can be made out from here.
    private struct Place {
        var space = ShelfSpace.room
        /// Light y, base y, light on 0…1, bookcase centre x.
        var row: SIMD4<Float>
        /// 100 = stays bright while the rest is dimmed.
        var focus: Float = 0
        var bookFocus: Float = 0
        /// Of the bookcase: how far its light reaches.
        var columns: Int
        /// The size titles are painted for, in pixels: of one unit, of type.
        var base: CGFloat
        var title: CGFloat
        /// Pixels per unit of `space`.
        var pixels: CGFloat
        /// Titles and signs, 0…1.
        var text: Float = 1
        /// Nil: titles are painted for the size this room is shown at.
        var textScale: CGFloat?
        /// Every board of a book, or only what shows from the front.
        var isDetailed = true
        var lost: Float = 0

        func box(_ material: ShelfMaterial, x: ClosedRange<CGFloat>, y: ClosedRange<CGFloat>,
                 z: ClosedRange<CGFloat>, color: SIMD4<Float> = SIMD4(1, 1, 1, 0),
                 row: SIMD4<Float>? = nil, extra: SIMD4<Float> = .zero) -> ShelfInstance {
            let c = SIMD3(Float(x.lowerBound + x.upperBound) / 2, -Float(y.lowerBound + y.upperBound) / 2,
                          Float(z.lowerBound + z.upperBound) / 2)
            return part(material, ShelfMath.translation(c),
                        size: SIMD3(Float(x.upperBound - x.lowerBound), Float(y.upperBound - y.lowerBound),
                                    Float(z.upperBound - z.lowerBound)),
                        color: color, row: row, extra: extra)
        }

        func part(_ material: ShelfMaterial, _ model: simd_float4x4, size: SIMD3<Float>,
                  color: SIMD4<Float>, row: SIMD4<Float>? = nil,
                  extra: SIMD4<Float> = .zero) -> ShelfInstance {
            ShelfInstance(model: space.model(model), color: color, row: row ?? self.row,
                          size: SIMD4(size, material.rawValue + focus + Float(columns * 1000)), extra: extra,
                          space: space.vector)
        }

        /// A title, sign, bar or badge.
        func flat(_ model: simd_float4x4, width: Float, height: Float, color: SIMD4<Float>,
                  extra: SIMD4<Float> = .zero) -> ShelfInstance {
            ShelfInstance(model: space.model(model), color: color, row: SIMD4(0, 0, row.z, 0),
                          size: SIMD4(width, height, 1, focus), extra: extra, space: space.vector)
        }
    }

    /// While volumes come out, the room steps back behind them.
    private var stepBack: ShelfSpace {
        guard let opening, opening.way == .volumes else { return .room }
        return ShelfSpace(origin: SIMD3(0, 0, -1.1 * ShelfMath.phase(opening.t, 0.1, 0.9)))
    }

    private func roomPlace(bay b: Int, row r: Int, view: View) -> Place {
        let bay = layout.bays[b], row = bay.rows[r]
        let seen = b == 0 && r < ShelfMiniature.rows(columns: layout.columns)
        return Place(space: stepBack, row: SIMD4(-Float(row.top), -Float(row.base), light(bay: b, row: r, view.now),
                                Float(bay.midX)),
                     focus: seen && spotlight == .bookcase ? 100 : 0,
                     bookFocus: seen && spotlight != .none ? 100 : 0,
                     columns: layout.columns, base: view.basePixels, title: view.titlePixels,
                     pixels: view.pixels)
    }

    /// Floor line in layout units.
    var floorY: CGFloat { layout.height - ShelfMetrics.floorHeight }

    private func addRoom(_ view: View) {
        let far: CGFloat = 14
        let x = (CGFloat(view.window.minX) - far)...(CGFloat(view.window.maxX) + far)
        let on = ShelfMath.smooth(Float((view.now - litAt) / 0.5))
        let room = Place(space: stepBack, row: SIMD4<Float>(0, 0, on, 0), columns: layout.columns, base: view.basePixels,
                         title: view.titlePixels, pixels: view.pixels)
        frame.backdrop.append(room.box(.wall, x: x, y: (min(-CGFloat(view.window.maxY), 0) - far)...floorY,
                                       z: -0.86 ... -0.80,
                                       extra: SIMD4(Float(ShelfMetrics.sideMargin),
                                                    Float(layout.width - ShelfMetrics.sideMargin), 0, 0)))
        // All the way under one's feet, however far back one stands.
        let front = max(7, CGFloat(view.window.height) * 1.1)
        frame.backdrop.append(room.box(.floor, x: x, y: floorY...(floorY + 0.04), z: -0.80...front))
    }

    // MARK: - Furniture

    private static let depth: CGFloat = 0.74

    private func addBay(_ b: Int, view: View) {
        let bay = layout.bays[b]
        let places = bay.rows.indices.map { roomPlace(bay: b, row: $0, view: view) }
        addCase(bay, places: places, bottom: floorY, isLast: b == layout.bays.count - 1,
                seed: Float(b % 7) * 0.137)
        for sign in bay.signs {
            let r = bay.rows.firstIndex { $0.top >= sign.y } ?? 0
            guard let text = signText(sign, bay: b) else { continue }
            let key = b * 16 + (sign.opensSection ? sign.section + 1 : 0)
            signs[key] = addSign(text, y: sign.y, in: bay, place: places[r],
                                 scale: textScale(view), last: signs[key])
        }
        // Plinth, set back under the last row.
        let m = ShelfMetrics.self
        let plinthTop = (bay.rows.last?.base ?? 0) + m.lipHeight
        if floorY > plinthTop, let last = places.last {
            let inner = bay.x...bay.maxX
            frame.casters.append(last.box(
                .wood, x: inner, y: plinthTop...floorY, z: -Self.depth ... -0.07,
                color: SIMD4(0.60, 0.60, 0.60, 0),
                row: SIMD4(-Float(floorY), -100, last.row.z * 0.7, last.row.w),
                extra: SIMD4(Float(b % 7) * 0.137, 0.9, 0, 0)))
            frame.backdrop.append(last.box(.light, x: (bay.x + 0.03)...(bay.maxX - 0.03),
                                           y: (floorY - 0.022)...floorY, z: -0.07 ... -0.05))
        }
    }

    /// Uprights, boards, sign boards and crown. `places`: one for each row
    /// it has (a small bookcase has only the first rows of its bay).
    private func addCase(_ bay: ShelfBay, places: [Place], bottom: CGFloat, isLast: Bool, seed: Float) {
        let m = ShelfMetrics.self
        guard let first = places.first else { return }
        let inner = bay.x...bay.maxX
        // Left upright (and the right one of the last bookcase), cut per
        // row so that each piece knows its light.
        var uprights = [(bay.x - m.postWidth)...bay.x]
        if isLast { uprights.append(bay.maxX...(bay.maxX + m.postWidth)) }
        var top = m.topMargin
        for (r, place) in places.enumerated() {
            let row = bay.rows[r], info = place.row
            let end = r == places.count - 1 ? bottom : row.base + m.lipHeight
            for x in uprights {
                frame.casters.append(place.box(.post, x: x, y: top...end, z: -Self.depth...0.075,
                                               extra: SIMD4(seed, 0.3, 0, 0)))
            }
            // Back panel, the board, its deep front edge, the light strip.
            frame.casters.append(place.box(.wood, x: inner, y: row.top...row.base,
                                           z: (-Self.depth - 0.03) ... -Self.depth,
                                           color: SIMD4(0.55, 0.55, 0.58, 0),
                                           extra: SIMD4(seed + 0.4, Float(r) * 0.21, 0, 0)))
            frame.casters.append(place.box(.wood, x: inner, y: row.base...(row.base + 0.07),
                                           z: -Self.depth...0, extra: SIMD4(seed, Float(r) * 0.33, 0, 0)))
            frame.casters.append(place.box(.wood, x: inner, y: row.base...(row.base + m.lipHeight),
                                           z: 0...0.05, color: SIMD4(0.80, 0.80, 0.80, 0),
                                           row: SIMD4(info.x, info.y - 2, info.z, info.w),
                                           extra: SIMD4(seed + 0.2, Float(r) * 0.33 + 0.1, 0, 0)))
            frame.backdrop.append(place.box(.light, x: (bay.x + 0.03)...(bay.maxX - 0.03),
                                            y: (row.top - 0.004)...(row.top + 0.018), z: 0.004...0.03))
            top = end
        }
        for sign in bay.signs {
            let r = bay.rows.firstIndex { $0.top >= sign.y } ?? 0
            guard places.indices.contains(r) else { continue }
            let info = places[r].row
            frame.casters.append(places[r].box(.wood, x: inner, y: sign.y...(sign.y + m.signHeight),
                                               z: -0.02...0.062, color: SIMD4(0.92, 0.92, 0.92, 0),
                                               row: SIMD4(info.x, info.y - 2, info.z, info.w),
                                               extra: SIMD4(seed + 0.6, 0.55, 0, 0)))
        }
        let whole = (bay.x - m.postWidth)...(bay.maxX + (isLast ? m.postWidth : 0))
        frame.casters.append(first.box(.wood, x: whole, y: (m.topMargin - ShelfMiniature.crown)...m.topMargin,
                                       z: -Self.depth...0.16, color: SIMD4(1.05, 1.05, 1.05, 0),
                                       row: SIMD4(first.row.x, -100, first.row.z, first.row.w),
                                       extra: SIMD4(seed + 0.1, 0.8, 0, 0)))
    }

    /// Returns what it painted: shown until a sharper one is ready.
    private func addSign(_ text: (title: String, detail: String?), y: CGFloat, in bay: ShelfBay,
                         place: Place, scale: CGFloat, last: MTLTexture?) -> MTLTexture? {
        let width = bay.innerWidth - 0.24, height = ShelfMetrics.signHeight - 0.06
        let request = ShelfTextures.TextRequest(
            style: .sign, title: text.title, detail: text.detail,
            width: Int(width * place.base * scale), height: Int(height * place.base * scale),
            fontPixels: Int(place.title * 1.5 * scale))
        guard let texture = textures.text(request) ?? last else { return nil }
        frame.texts.append(place.flat(
            ShelfMath.translation(SIMD3(Float(bay.midX), -Float(y + ShelfMetrics.signHeight / 2), 0.0635)),
            width: Float(width), height: Float(height), color: SIMD4(1.0, 0.80, 0.52, place.text)))
        frame.textTextures.append(texture)
        return texture
    }

    /// Titles are painted at one of three sizes: a texture per zoom step
    /// would be redrawn all the way through a pinch.
    private func textScale(_ view: View) -> CGFloat {
        let zoom = view.pixels / max(view.basePixels, 1)
        return zoom > 1.45 ? 2 : (zoom < 0.55 ? 0.5 : 1)
    }

    // MARK: - Books

    static let lean: Float = 0.055
    private static let restZ: Float = -0.035

    /// Moves what moves by itself, and asks the stores when they changed.
    private func step(_ i: Int, view: View) {
        let target: Float = pressed == books[i].item.id ? 1 : 0
        books[i].pull.step(to: target, dt: view.dt, response: target > 0 ? 0.20 : 0.34, damping: 0.62)
        books[i].slideX.step(to: 0, dt: view.dt, response: 0.46, damping: 0.86)
        books[i].slideY.step(to: 0, dt: view.dt, response: 0.46, damping: 0.86)
        books[i].tuck.step(to: 0, dt: view.dt, response: 0.42, damping: 0.72)
        if !books[i].pull.isResting(at: target) || !books[i].slideX.isResting(at: 0)
            || !books[i].slideY.isResting(at: 0) || !books[i].tuck.isResting(at: 0)
            || (books[i].shakenAt >= 0 && view.now - books[i].shakenAt < 0.7) {
            isAnimating = true
        }
        if books[i].lookVersion != lookVersion {
            books[i].lookVersion = lookVersion
            books[i].look = lookProvider(books[i].item)
        }
    }

    /// The book's own frame: origin at the bottom centre of its front.
    private func place(_ book: Book, slot: ShelfSlot, now: CFTimeInterval) -> simd_float4x4 {
        let open = opening.flatMap { $0.id == book.item.id ? $0.t : nil } ?? 0
        let out = ShelfMath.phase(open, 0, 0.42)
        let angle = -Self.lean * (1 - out) * (1 - min(max(book.pull.value, 0), 1) * 0.6)
        let z = Self.restZ + book.pull.value * 0.34 + out * 0.42 - book.tuck.value * 0.32
        let foot = SIMD3(Float(slot.cover.midX) + book.slideX.value,
                         -Float(slot.cover.maxY) + book.slideY.value
                             + max(book.pull.value, 0) * 0.035 + out * 0.03, z)
        return ShelfMath.translation(foot) * ShelfMath.rotationZ(shaking(book, now))
            * ShelfMath.rotationX(angle)
    }

    private func shaking(_ book: Book, _ now: CFTimeInterval) -> Float {
        guard book.shakenAt >= 0 else { return 0 }
        let t = Float(now - book.shakenAt)
        return t >= 0 && t < 0.7 ? sin(t * 46) * exp(-t * 6.5) * 0.055 : 0
    }

    private func addBook(_ book: inout Book, slot: ShelfSlot, cover: ShelfTextures.Cover?,
                         model: simd_float4x4, open: ShelfOpening?, place: Place, view: View,
                         volume: Int? = nil, cloth dyed: SIMD3<Float>? = nil) {
        let look = book.look
        // The book itself; its volumes, title and bar stay on the shelf.
        var lifted = place
        lifted.focus = open != nil ? 100 : max(place.focus, place.bookFocus)
        let lost = max(look.unavailable ? 1 : 0, place.lost)
        let tint = dyed ?? cover?.tint ?? Self.placeholder(book.item.id)
        let cloth = SIMD4(tint, lost)
        let t = book.thickness
        func part(_ material: ShelfMaterial, at centre: SIMD3<Float>, size: SIMD3<Float>,
                  color: SIMD4<Float>) -> ShelfInstance {
            lifted.part(material, model * ShelfMath.translation(centre), size: size, color: color)
        }
        if place.isDetailed {
            // Back board, spine (right: Japanese binding), pages.
            frame.casters.append(part(.cloth, at: SIMD3(0, 0.75, -t + 0.011),
                                      size: SIMD3(1, 1.5, 0.022), color: cloth))
            var spine = part(volume == nil ? .cloth : .spine, at: SIMD3(0.489, 0.75, -t / 2),
                             size: SIMD3(0.022, 1.5, t - 0.004), color: cloth)
            if let volume { spine.extra = SIMD4(Float(volume), 1, 0, 0) }
            frame.casters.append(spine)
            let paper = part(.pages,
                             at: SIMD3(-0.012, 0.75, -t / 2), size: SIMD3(0.958, 1.452, t - 0.046),
                             color: SIMD4(1, 1, 1, 0))
            if let page = open?.page, let print = textures.cover(
                key: page.key, bucket: 800, priority: .high, url: { page.thumbs[$0] }) {
                var printed = paper
                printed.extra.x = 1
                frame.covers.append(printed)
                frame.coverTextures.append(print.texture)
            } else {
                frame.casters.append(paper)
            }
        } else {
            frame.casters.append(part(.cloth, at: SIMD3(0, 0.75, -t / 2 - 0.011),
                                      size: SIMD3(0.99, 1.49, t - 0.022), color: cloth))
        }
        // Front board: turns about the hinge at the right edge.
        let turn = open.map { ShelfMath.phase($0.t, 0.24, 0.86) * 2.5 } ?? 0
        let board = turn == 0 ? model * ShelfMath.translation(SIMD3(0, 0.75, -0.011))
            : model * ShelfMath.translation(SIMD3(0.5, 0.75, 0))
                * ShelfMath.rotationY(turn) * ShelfMath.translation(SIMD3(-0.5, 0, -0.011))
        var front = lifted.part(.cover, board, size: SIMD3(1, 1.5, 0.022), color: cloth)
        front.extra = SIMD4(art(cover, view), look.hidden ? 1 : 0, Float(cover?.cell ?? 0), 0)
        frame.covers.append(front)
        frame.coverTextures.append(cover?.texture)

        if place.isDetailed { addRibbon(look: look, model: model, thickness: t, place: lifted, open: open) }
        guard volume == nil else { return }   // in the air
        addVolumes(book, slot: slot, tint: tint, lost: lost, place: place)
        if place.text > 0.01 { addTitle(&book, slot: slot, place: place, view: view) }
        addMarks(book, badges: board, on: lifted, slot: slot, place: place,
                 hide: open.map { ShelfMath.phase($0.t, 0, 0.2) } ?? 0)
    }

    /// How far the art has faded in.
    private func art(_ cover: ShelfTextures.Cover?, _ view: View) -> Float {
        guard let cover else { return 0 }
        let art = min(Float((view.now - cover.arrivedAt) / 0.28), 1)
        if art < 1 { isAnimating = true }
        return max(art, 0)
    }

    /// Hangs over the front from between the pages, longer the further
    /// the book was read.
    private func addRibbon(look: ShelfLook, model: simd_float4x4, thickness: Float,
                           place: Place, open: ShelfOpening?) {
        guard look.progress > 0, open.map({ $0.t < 0.2 }) ?? true else { return }
        let length = 0.16 + 1.02 * min(look.progress, 1)
        let done = look.progress >= 1
        let color: SIMD3<Float> = done ? SIMD3(0.13, 0.30, 0.17) : SIMD3(0.62, 0.075, 0.045)
        let x: Float = 0.31
        frame.casters.append(place.part(
            .ribbon, model * ShelfMath.translation(SIMD3(x, 1.505 - length / 2, 0.005)),
            size: SIMD3(0.058, length, 0.004), color: SIMD4(color, look.unavailable ? 1 : 0)))
        frame.casters.append(place.part(
            .cloth, model * ShelfMath.translation(SIMD3(x, 1.505, -thickness * 0.25)),
            size: SIMD3(0.058, 0.004, thickness * 0.5 + 0.01), color: SIMD4(color * 0.8, 0)))
    }

    private func addVolumes(_ book: Book, slot: ShelfSlot, tint: SIMD3<Float>, lost: Float, place: Place) {
        guard !slot.spines.isEmpty else { return }
        let slide = SIMD3(book.slideX.value, book.slideY.value, 0)
        let id = book.item.id
        // Lifting the front volume lets its neighbours lean after it.
        let give = max(book.pull.value, 0)
        for (n, spine) in slot.spines.enumerated() {
            let v = Float(ShelfLayout.unit(id, salt: n + 7))
            let h = Float(spine.height) * 1.5, d: Float = 0.60
            let z = -0.055 - 0.05 * Float(ShelfLayout.unit(id, salt: n + 90)) + give * 0.05 / Float(n + 1)
            let shade = 0.72 + 0.55 * v
            let centre = SIMD3(Float(spine.x + spine.width / 2),
                               -Float(slot.cover.maxY) + h / 2, z - d / 2) + slide
            frame.casters.append(place.part(
                .spine, ShelfMath.translation(centre), size: SIMD3(Float(spine.width), h, d),
                color: SIMD4(tint * shade, lost), extra: SIMD4(Float(spine.volume), 0, 0, 0)))
        }
    }

    private func addTitle(_ book: inout Book, slot: ShelfSlot, place: Place, view: View) {
        let item = book.item
        let scale = place.textScale ?? textScale(view)
        // From the cover's left edge to just short of the next book.
        let width = slot.hit.maxX - slot.cover.x - 0.02, height = ShelfMetrics.lipHeight - 0.07
        let request = ShelfTextures.TextRequest(
            style: .label, title: item.title, detail: item.detail,
            width: Int(width * place.base * scale), height: Int(height * place.base * scale),
            fontPixels: Int(place.title * scale))
        if let texture = textures.text(request) { book.label = texture }
        guard let texture = book.label else { return }
        let dim: Float = book.look.unavailable || book.look.hidden ? 0.5 : 1
        frame.texts.append(place.flat(
            ShelfMath.translation(SIMD3(
                Float(slot.cover.x + width / 2) + book.slideX.value,
                -Float(slot.cover.maxY + 0.045 + height / 2) + book.slideY.value, 0.0515)),
            width: Float(width), height: Float(height), color: SIMD4(0.93, 0.88, 0.80, dim * place.text)))
        frame.textTextures.append(texture)
    }

    /// Download state and "read this folder itself" on the cover; the
    /// progress line in the board's edge.
    private func addMarks(_ book: Book, badges model: simd_float4x4, on lifted: Place, slot: ShelfSlot,
                          place: Place, hide: Float) {
        let look = book.look
        func badge(_ kind: Float, _ amount: Float, x: Float, y: Float) {
            frame.badges.append(lifted.flat(
                model * ShelfMath.translation(SIMD3(x, y, 0.0125)), width: 0.21, height: 0.21,
                color: SIMD4(1, 1, 1, 1 - hide), extra: SIMD4(kind, amount, 0, 0)))
        }
        switch look.badge {
        case .none: break
        case .complete: badge(2, 1, x: -0.36, y: 0.61)
        case .downloading(let f):
            badge(1, max(f, 0.02), x: -0.36, y: 0.61)
        case .partial(let f): badge(3, f, x: -0.36, y: 0.61)
        case .waiting:
            badge(4, 0, x: -0.36, y: 0.61)
            isAnimating = true
        }
        if book.item.kind == .selfTile { badge(5, 0, x: -0.36, y: -0.61) }
        if look.progress > 0 {
            frame.bars.append(place.flat(
                ShelfMath.translation(SIMD3(
                    Float(slot.cover.midX), -Float(slot.cover.maxY + ShelfMetrics.lipHeight - 0.028),
                    0.0515)),
                width: 1, height: 0.020, color: .zero, extra: SIMD4(min(look.progress, 1), 0, 0, 0)))
        }
    }

    /// Cloth colour of a book whose cover has not arrived (or has none).
    private static func placeholder(_ id: String) -> SIMD3<Float> {
        let hue = Float(ShelfLayout.unit(id, salt: 5)) * 6
        let c = SIMD3(abs(hue - 3) - 1, 2 - abs(hue - 2), 2 - abs(hue - 4))
        let rgb = simd_clamp(c, SIMD3(repeating: 0), SIMD3(repeating: 1))
        return ShelfMath.mix(SIMD3(repeating: 0.10), rgb * 0.22 + 0.02, 0.6)
    }

    // MARK: - Bookcases in the bookcase

    /// Pixels per unit from which it is worth showing what stands in a
    /// bookcase; below, one cover stands for all of it.
    private static let legible: CGFloat = 34
    /// From here on a book has all its boards and its own cover.
    private static let near: CGFloat = 110

    private func inside(_ item: ShelfItem) -> Inside {
        let old = insides[item.id]
        if let old, old.version == lookVersion {
            insides[item.id]?.drawnAt = frameCount
            return old
        }
        let content = insideProvider(item)
        var new: Inside
        if let old, old.content == content {
            new = old
        } else {
            let items = content.section.items
            new = Inside(
                version: 0, item: item, content: content,
                layout: ShelfMiniature.layout(items.map { ShelfBook(id: $0.id, volumes: $0.volumes) },
                                              count: content.total),
                books: items.prefix(ShelfMiniature.capacity).map {
                    Book(item: $0, thickness: Float(ShelfThickness.of(pages: $0.pages)))
                },
                cells: [], sheetKey: "")
            new.books = Array(new.books.prefix(new.layout.slots.count))
            var next = 0
            new.cells = new.books.map { book in
                guard book.item.coverName != nil else { return nil }
                defer { next += 1 }
                return next
            }
            new.sheetKey = "sheet|" + new.books.map(\.item.coverKey).joined(separator: "|")
        }
        new.version = lookVersion
        new.apart = old?.apart
        new.drawnAt = frameCount
        for n in new.books.indices { new.books[n].look = lookProvider(new.books[n].item) }
        insides[item.id] = new
        return new
    }

    /// One picture of the first covers in a room.
    private func sheet(of item: ShelfItem, _ inside: Inside, bucket: Int,
                       priority: ImagePriority) -> ShelfTextures.Cover? {
        guard inside.cells.contains(where: { $0 != nil }) else { return nil }
        wanted.insert(inside.sheetKey)
        let covered = inside.books.map(\.item).filter { $0.coverName != nil }
        return textures.cover(key: inside.sheetKey, bucket: bucket, priority: priority, sheet: true) {
            sheetURL(item, covered, $0)
        }
    }

    /// The volumes on their way from the shelf (front cover and spines) to
    /// their places in the next room, or back.
    private func addUnfolding(_ i: Int, slot: ShelfSlot, place: Place, opening: ShelfOpening, view: View) {
        let series = books[i], inside = inside(series.item)
        let sheet = sheet(of: series.item, inside, bucket: 400, priority: .high)
        let tint = textures.present(series.item.coverKey)?.tint ?? Self.placeholder(series.item.id)
        let bay = inside.layout.bays[0]
        let size = view.room(inside.layout.columns)
        let lastDelay = min(Float(max(inside.books.count - 1, 0)) * 0.05, 0.36)
        for target in inside.layout.slots {
            let n = target.index
            var book = inside.books[n]
            // One after the other, all of them there at the end.
            let u = min(max(opening.t * (1 + lastDelay) - min(Float(n) * 0.05, lastDelay), 0), 1)
            let go = ShelfMath.phase(u, 0.18, 1), turn = ShelfMath.phase(u, 0.12, 0.85)

            // From: the front cover as it stands, or the spine of the
            // volume; those with no room on the shelf come from behind
            // the last one.
            var from = SIMD3(Float(slot.cover.midX), -Float(slot.cover.maxY), Self.restZ)
            var quarter: Float = 0, height: Float = 1, dyed = tint
            if n > 0, let last = slot.spines.last {
                let k = min(n - 1, slot.spines.count - 1), spine = n <= slot.spines.count ? slot.spines[k] : last
                quarter = -.pi / 2
                height = Float(spine.height)
                let hidden = n > slot.spines.count
                book.thickness = ShelfMath.mix(Float(spine.width), book.thickness, turn)
                from = SIMD3(Float(spine.x + spine.width / 2) - book.thickness / 2, from.y,
                             -0.56 - 0.05 * Float(ShelfLayout.unit(series.item.id, salt: k + 90))
                                 - (hidden ? 0.12 : 0))
                dyed = tint * (0.72 + 0.55 * Float(ShelfLayout.unit(series.item.id, salt: k + 7)))
            } else if n > 0 {
                from.z -= 0.3
            }
            let to = SIMD3(Float(target.cover.midX), -Float(target.cover.maxY), Self.restZ)
            var foot = ShelfMath.mix(from, to, go)
            // Out of the row first, then over the others.
            foot.z += sin(.pi * pow(u, 0.7)) * (n == 0 ? 0.7 : 1.15)
            let model = ShelfMath.translation(foot) * ShelfMath.rotationY(quarter * (1 - turn))
                * ShelfMath.rotationX(-Self.lean * (n == 0 ? 1 : turn))
                * ShelfMath.scaling(ShelfMath.mix(height, 1, turn))
            let row = bay.rows[target.row]
            var at = place
            at.space = ShelfSpace.room.mixed(with: opening.room, go)
            at.columns = inside.layout.columns
            at.row = place.row + (SIMD4(-Float(row.top), -Float(row.base), 1, Float(bay.midX)) - place.row) * go
            at.bookFocus = 100
            at.pixels = size.base
            var cover = sheet.flatMap { sheet in inside.cells[n].map(sheet.cover(at:)) }
            if let own = self.cover(of: book.item, bucket: ShelfTextures.bucket(pixels: size.base),
                                    priority: .high) { cover = own }
            let own = cover?.tint ?? Self.placeholder(book.item.id)
            addBook(&book, slot: target, cover: cover, model: model, open: nil, place: at, view: view,
                    volume: n + 1, cloth: ShelfMath.mix(dyed, own, turn))
        }
        // The title stays with the shelf, which goes dark.
        addTitle(&books[i], slot: slot, place: place, view: view)
    }

    /// The small bookcase in a slot of this level.
    private func addShelf(_ i: Int, slot: ShelfSlot, place: Place, view: View, shown: Bool) {
        let book = books[i], id = book.item.id
        let open = opening.flatMap { $0.id == id ? $0 : nil }
        let t = open?.t ?? 0
        var lifted = place
        if open != nil { lifted.focus = 100 }
        // Its own lamps are turned down until one stands in front of it.
        lifted.row.z *= ShelfMath.mix(0.62, 1, ShelfMath.phase(t, 0, 0.7))
        if view.drawn > 0 { lifted.pixels = view.drawn }
        lifted.lost = book.look.unavailable ? 1 : 0
        addMiniature(book.item, space: space(of: book, slot: slot, now: view.now, in: place.space), place: lifted,
                     isOpening: open != nil, view: view, shown: shown)
        // Title and state belong to the big shelf it stands on.
        addTitle(&books[i], slot: slot, place: place, view: view)
        let front = ShelfMath.translation(SIMD3(Float(slot.cover.midX) + book.slideX.value,
                                                -Float(slot.cover.midY) + book.slideY.value, 0.03))
        addMarks(book, badges: front, on: lifted, slot: slot, place: place,
                 hide: ShelfMath.phase(t, 0, 0.2))
    }

    /// Where the room in a small bookcase lies in this one.
    private func space(of book: Book, slot: ShelfSlot, now: CFTimeInterval,
                       in room: ShelfSpace = .room) -> ShelfSpace {
        let mini = ShelfMiniature(in: slot.cover, count: inside(book.item).content.total)
        let t = opening.flatMap { $0.id == book.item.id ? $0.t : nil } ?? 0
        // Ends exactly on the plane of the covers, where the next room's
        // camera will have it.
        let z = ShelfMath.mix(-0.02 + book.pull.value * 0.22 - book.tuck.value * 0.32, 0,
                              ShelfMath.phase(t, 0, 0.6))
        return room.space(
            of: mini,
            shift: SIMD3(book.slideX.value + shaking(book, now) * 0.7,
                         book.slideY.value + max(book.pull.value, 0) * 0.03, z))
    }

    /// The first bookcase of the room behind `item`, in `space`. Folders
    /// in there that are bookcases themselves are drawn the same way.
    ///
    /// Too small to make out what stands in it — or while its covers are
    /// on their way — it holds one large cover, the folder's own (`face`).
    /// That then shrinks into the first book's place and uncovers the rest.
    private func addMiniature(_ item: ShelfItem, space: ShelfSpace, place outer: Place,
                              face: ShelfTextures.Cover? = nil, isOpening: Bool, view: View, shown: Bool) {
        var inside = inside(item)
        let bay = inside.layout.bays[0], size = view.room(inside.layout.columns)
        let rowCount = ShelfMiniature.rows(columns: inside.layout.columns)
        var place = outer
        place.space = space
        place.textScale = 1
        place.columns = inside.layout.columns
        place.base = size.base
        place.title = size.title
        place.pixels = outer.pixels * CGFloat(space.scale / outer.space.scale)
        place.isDetailed = place.pixels > Self.near
        place.text = ShelfMath.phase(Float(place.pixels / max(size.base, 1)), 0.45, 0.80)

        // One picture for all its covers, until one stands close.
        let isLegible = isOpening || place.pixels >= Self.legible
        let sheet = !isLegible ? nil : sheet(of: item, inside, bucket: min(
            ShelfTextures.bucket(pixels: place.pixels * 3), 400), priority: shown ? .normal : .low)
        // The server makes no sheet with, say, a PDF's page on it.
        let single = isOpening || place.isDetailed || (sheet == nil && textures.hasFailed(inside.sheetKey))
        guard shown else { return }

        let isReady = isOpening || sheet != nil || single || !inside.cells.contains { $0 != nil }
        let target: Float = isLegible && isReady ? 1 : 0
        var spring = inside.apart ?? ShelfSpring(target)
        spring.step(to: target, dt: view.dt, response: 0.34, damping: 1)
        if !spring.isResting(at: target) { isAnimating = true }
        inside.apart = spring
        insides[item.id]?.apart = spring
        let apart = min(max(spring.value, 0), 1)

        func rowPlace(_ r: Int) -> Place {
            var p = place
            p.row = SIMD4(-Float(bay.rows[r].top), -Float(bay.rows[r].base), outer.row.z, Float(bay.midX))
            return p
        }
        let rows = (0..<rowCount).map(rowPlace)
        let bottom = bay.rows[rowCount - 1].base + ShelfMetrics.lipHeight
        if apart < 1, let first = inside.layout.slots.first {
            let cover = face ?? self.cover(of: item, bucket: 200, priority: .normal)
            let width = bay.innerWidth - 0.14, base = bay.rows[rowCount - 1].base
            let all = ShelfRect(x: bay.midX - width / 2, y: base - width * 1.5, width: width, height: width * 1.5)
            let k = CGFloat(apart), own = first.cover
            func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * k }
            let x = mix(all.x, own.x), y = mix(all.y, own.y), w = mix(all.width, own.width)
            var front = rows[0].box(.cover, x: x...(x + w), y: y...(y + w * 1.5), z: 0.10...0.14,
                                    color: SIMD4(cover?.tint ?? Self.placeholder(item.id), rows[0].lost))
            front.extra = SIMD4(art(cover, view), 0, Float(cover?.cell ?? 0), 0)
            frame.covers.append(front)
            frame.coverTextures.append(cover?.texture)
        }
        if place.pixels < 26 {
            addPlainCase(bay, places: rows, bottom: bottom)
        } else {
            addCase(bay, places: rows, bottom: bottom, isLast: true, seed: 0)
            if place.text > 0.01, let sign = bay.signs.first {
                let section = inside.content.section
                _ = addSign((section.title, section.detail), y: sign.y, in: bay, place: rows[0], scale: 1,
                            last: nil)
            }
        }
        guard apart > 0 else { return }
        for slot in inside.layout.slots {
            let child = inside.books[slot.index]
            var at = rows[slot.row]
            at.lost = max(at.lost, child.look.unavailable ? 1 : 0)
            var cover = sheet.flatMap { sheet in inside.cells[slot.index].map(sheet.cover(at:)) }
            if child.item.kind == .shelf {
                let mini = ShelfMiniature(in: slot.cover, count: self.inside(child.item).content.total)
                addMiniature(child.item, space: space.space(of: mini, shift: SIMD3(0, 0, -0.02)),
                             place: at, face: cover, isOpening: false, view: view, shown: true)
                if place.text > 0.01 { addTitle(&inside.books[slot.index], slot: slot, place: at, view: view) }
                continue
            }
            if single, let own = self.cover(of: child.item, bucket: isOpening || place.isDetailed
                                                ? ShelfTextures.bucket(pixels: size.base) : 200,
                                            priority: isOpening ? .high : .normal) {
                cover = own
            }
            addBook(&inside.books[slot.index], slot: slot, cover: cover,
                    model: self.place(child, slot: slot, now: view.now), open: nil, place: at, view: view)
        }
        insides[item.id]?.books = inside.books   // the painted titles
    }

    /// A bookcase too small for its boards to be told apart.
    private func addPlainCase(_ bay: ShelfBay, places: [Place], bottom: CGFloat) {
        let m = ShelfMetrics.self
        let left = bay.x - m.postWidth, right = bay.maxX + m.postWidth
        frame.casters.append(places[0].box(.wood, x: left...right,
                                           y: (m.topMargin - ShelfMiniature.crown)...bottom,
                                           z: -Self.depth ... -0.3, color: SIMD4(0.45, 0.45, 0.48, 0)))
        for x in [left...bay.x, bay.maxX...right] {
            frame.casters.append(places[0].box(.post, x: x, y: m.topMargin...bottom, z: -0.3...0.05))
        }
        frame.casters.append(places[0].box(
            .wood, x: left...right, y: (m.topMargin - ShelfMiniature.crown)...bay.rows[0].top, z: -0.3...0.08))
        for (row, place) in zip(bay.rows, places) {
            frame.casters.append(place.box(.wood, x: bay.x...bay.maxX, y: row.base...(row.base + m.lipHeight),
                                           z: -0.3...0.05, color: SIMD4(0.8, 0.8, 0.8, 0)))
        }
    }

    /// What the next room can go on with: the covers and texts it shares
    /// with the bookcase it was entered through.
    func handoff(_ id: String) -> (covers: [String: ShelfTextures.Cover],
                                   texts: [ShelfTextures.TextRequest: ShelfTextures.Text]) {
        guard let inside = insides[id] else { return ([:], textures.paintedTexts) }
        var covers: [String: ShelfTextures.Cover] = [:]
        let sheet = textures.present(inside.sheetKey)
        for (n, book) in inside.books.enumerated() where book.item.coverName != nil {
            covers[book.item.coverKey] = textures.present(book.item.coverKey)
                ?? sheet.flatMap { sheet in inside.cells[n].map(sheet.cover(at:)) }
        }
        return (covers, textures.paintedTexts)
    }

    func miniature(_ id: String) -> ShelfMiniature? {
        guard let item = item(id), item.kind == .shelf, let slot = slot(id) else { return nil }
        return ShelfMiniature(in: slot.cover, count: inside(item).content.total)
    }

    /// Items in the room behind a small bookcase.
    func insideCount(_ id: String) -> Int? { item(id).map { inside($0).content.total } }

    /// Pictures on a small bookcase's shelves, for a preview of it: where
    /// (0…1 of the slot's cover) and which cell of the sheet.
    func sheetPreview(_ id: String) -> (url: (Int) -> URL?, cells: [(ShelfRect, Int)])? {
        guard let item = item(id), item.kind == .shelf, let slot = slot(id) else { return nil }
        let inside = inside(item), mini = ShelfMiniature(in: slot.cover, count: inside.content.total)
        let covered = inside.books.map(\.item).filter { $0.coverName != nil }
        let cells = inside.layout.slots.compactMap { s -> (ShelfRect, Int)? in
            guard let cell = inside.cells[s.index] else { return nil }
            let r = mini.outer(s.cover), c = slot.cover
            return (ShelfRect(x: (r.x - c.x) / c.width, y: (r.y - c.y) / c.height,
                              width: r.width / c.width, height: r.height / c.height), cell)
        }
        return ({ [sheetURL] in sheetURL(item, covered, $0) }, cells)
    }

    // MARK: - Single books

    /// Two opposite corners of the paper inside a book (top left, bottom
    /// right), in the room.
    func paper(_ id: String) -> (SIMD3<Float>, SIMD3<Float>)? {
        guard let i = index[id] else { return nil }
        let slot = layout.slots[i]
        if books[i].item.kind == .shelf {
            // The book in there that is being read, or the whole case.
            let space = space(of: books[i], slot: slot, now: 0)
            let inside = inside(books[i].item)
            let path = opening?.page?.path
            let hit = inside.layout.slots.first { s in
                let at = inside.books[s.index].item.path
                return path.map { ServerPath.same($0, at) || ServerPath.isDescendant($0, of: at) } ?? false
            }
            let r = hit.flatMap { hit in miniature(id).map { $0.outer(hit.cover) } } ?? slot.cover
            return (SIMD3(Float(r.x), -Float(r.y), space.origin.z), SIMD3(Float(r.maxX), -Float(r.maxY), space.origin.z))
        }
        let model = place(books[i], slot: slot, now: 0)
        func at(_ x: Float, _ y: Float) -> SIMD3<Float> {
            let p = model * SIMD4(x, y, -0.023, 1)
            return SIMD3(p.x, p.y, p.z)
        }
        return (at(-0.491, 1.476), at(0.467, 0.024))
    }

    /// The cover's rectangle in layout units, as drawn at rest (the long
    /// press preview, the accessibility frame).
    func coverRect(_ id: String) -> ShelfRect? { slot(id)?.cover }
}
