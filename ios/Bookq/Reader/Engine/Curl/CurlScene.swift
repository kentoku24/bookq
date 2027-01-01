import BookqCore
import CoreGraphics
import Metal

/// One frame of turning pages: what lies open, and the sheets over it.
/// Positions are points on screen, y down.
struct CurlScene {
    /// What is printed on one page.
    enum Print {
        case picture(any MTLTexture)
        /// No bitmap of the page yet: the frame colour the strip shows too.
        case colour(CurlColour)
    }

    struct Page {
        /// Where the whole page is…
        var frame: CGRect
        /// …and the part of it to draw.
        var shown: CGRect
        var print: Print
    }

    struct Leaf {
        var layout: LeafLayout
        var pose: LeafLayout.Pose
        var front: Print
        /// nil: blank paper, the front showing through.
        var back: Print?
    }

    var size: CGSize
    var direction: ReadingDirection
    var background: CurlColour
    /// Of a sheet's blank back.
    var paper = CurlColour.paper
    /// Where the spine is, along the turn (`LeafLayout.spine(of:)`).
    var spine: Double
    var pages: [Page] = []
    /// From the one furthest over to the one that left last.
    var leaves: [Leaf] = []

    /// The sheets of `run` in the air over the pages on either side of them,
    /// the whole book `shift` out of its place (along the turn).
    init(run: [(layout: LeafLayout, leaf: CurlLeaf)], shift: Double = 0, size: CGSize,
         direction: ReadingDirection, background: CurlColour, print: (_ page: Int) -> Print) {
        self.size = size
        self.direction = direction
        self.background = background
        spine = LeafLayout.spine(of: run) + shift
        leaves = run.map { layout, leaf in
            Leaf(layout: layout, pose: layout.pose(of: leaf), front: print(layout.front.page),
                 back: layout.back.map { print($0.page) })
        }
        if let last = run.last, let page = last.layout.revealed,
           let shown = last.layout.revealed(at: last.leaf.travel) {
            pages.append(Page(frame: frame(of: page, turned: false),
                              shown: frame(of: shown, turned: false), print: print(page.page)))
        }
        if let first = run.first, let page = first.layout.covered,
           let shown = first.layout.covered(at: first.leaf.travel) {
            pages.append(Page(frame: frame(of: page, turned: true),
                              shown: frame(of: shown, turned: true), print: print(page.page)))
        }
    }

    /// Pages lying open and no sheet in the air.
    init(resting pages: [Page], size: CGSize, direction: ReadingDirection,
         background: CurlColour) {
        self.size = size
        self.direction = direction
        self.background = background
        spine = 0
        self.pages = pages
    }

    /// Screen x of a position along the turn.
    func screenX(ofSpine x: Double) -> Double {
        direction == .rightToLeft ? x : Double(size.width) - x
    }

    /// Screen frame of a page lying on the side the sheets leave (or, if
    /// `turned`, the one they come down on).
    private func frame(of page: LeafPrint, turned: Bool) -> CGRect {
        let a = screenX(ofSpine: turned ? spine + page.minU : spine - page.minU)
        let b = screenX(ofSpine: turned ? spine + page.maxU : spine - page.maxU)
        return CGRect(x: min(a, b), y: page.minY, width: page.width, height: page.height)
    }
}

/// A colour as the display's encoded values (Display P3), opaque.
struct CurlColour: Equatable {
    var red: Float
    var green: Float
    var blue: Float

    static let black = CurlColour(red: 0, green: 0, blue: 0)
    static let paper = CurlColour(red: 0.965, green: 0.955, blue: 0.935)

    /// Blank paper in the light the pages are read in.
    static func paper(_ tone: Tone) -> CurlColour {
        CurlColour(red: paper.red * Float(tone.paper.red) / 255,
                   green: paper.green * Float(tone.paper.green) / 255,
                   blue: paper.blue * Float(tone.paper.blue) / 255)
    }

    var vector: SIMD4<Float> { SIMD4(red, green, blue, 1) }
}
