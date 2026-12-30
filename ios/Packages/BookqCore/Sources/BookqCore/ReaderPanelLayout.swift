import Foundation

/// Where the reader's panel and everything on it goes: one panel at the
/// bottom of the screen, within reach of the thumb that holds the phone.
///
/// Pure arithmetic, so that every screen size can be checked without a
/// device of that size. From top to bottom the rows are the title, the
/// chapter jumps with the counter between them, the scrubber and the
/// buttons. A screen lower than `lowScreen` (a phone on its side) puts all
/// but the buttons into one row, or the panel would cover half the page.
/// A row with nothing in it takes no space.
///
/// What a button opens inside the panel, its drawer, goes right above the
/// buttons, so the button that closes it again stays under the thumb. On a
/// low screen it takes the place of the upper row, which is kept free for it
/// even with nothing else to go there: only the pictures of the pairs, higher
/// than a row, make the panel grow.
public struct ReaderPanelLayout: Equatable, Sendable {
    /// Height of a row and least size of a button.
    public static let target: CGFloat = 44
    static let lowScreen: CGFloat = 500
    static let maxWidth: CGFloat = 640
    static let maxWidthOnLowScreen: CGFloat = 760
    /// Between the panel and the edges of the safe area.
    static let marginSide: CGFloat = 12
    static let marginBottom: CGFloat = 6
    /// Between the panel's edge and its rows.
    static let paddingSide: CGFloat = 10
    static let paddingTop: CGFloat = 2
    static let paddingBottom: CGFloat = 4
    /// On a low screen the scrubber keeps at least this width, and the title
    /// gets what is left: nothing at all below `minTitleWidth`, and no more
    /// than `maxTitleWidth`, past which the scrubber has more use for it.
    static let minScrubberWidth: CGFloat = 320
    static let minTitleWidth: CGFloat = 80
    static let maxTitleWidth: CGFloat = 240

    public let panel: CGRect
    /// Same coordinate space as `panel`. The title is the one control that
    /// can be missing: a low screen may have no room for it.
    public let frames: [ReaderControl: CGRect]
    /// Where the open drawer goes; nil while none is open.
    public let drawer: CGRect?

    /// - Parameters:
    ///   - screenHeight: full height of the screen, safe area included.
    ///   - safeArea: what the notch and the home indicator leave of it. The
    ///     frames come out in the coordinate space of this rectangle.
    ///   - controls: what to show; the button row keeps their order.
    ///   - titleHeight: measured height of the title (its own row only).
    ///   - counterWidth: measured width of the counter.
    ///   - chapterButtonWidth: measured width of a chapter button, or
    ///     `target` for a bare arrow.
    ///   - drawerHeight: height of the open drawer; 0 = none is open.
    public init(screenHeight: CGFloat, safeArea: CGRect, controls: [ReaderControl],
                direction: ReadingDirection, titleHeight: CGFloat, counterWidth: CGFloat,
                chapterButtonWidth: CGFloat, drawerHeight: CGFloat = 0) {
        let low = Self.isLow(screenHeight: screenHeight)
        let width = max(min(safeArea.width - 2 * Self.marginSide,
                            low ? Self.maxWidthOnLowScreen : Self.maxWidth), 0)
        let content = Content(controls: controls, width: max(width - 2 * Self.paddingSide, 0),
                              direction: direction, titleHeight: max(titleHeight, Self.target),
                              counterWidth: counterWidth,
                              chapterButtonWidth: max(chapterButtonWidth, Self.target))
        let drawers = drawerHeight > 0 ? [Row(height: drawerHeight, spans: [], isDrawer: true)] : []
        let upper = low ? (drawers.isEmpty ? [content.lowRow] : []) : content.highRows
        let keepsUpper = low && controls.contains(.light)
        let rows = upper.filter { keepsUpper || !$0.spans.isEmpty } + drawers
            + content.buttonRows.filter { !$0.spans.isEmpty }

        let height = Self.paddingTop + rows.reduce(0) { $0 + $1.height } + Self.paddingBottom
        let panel = CGRect(x: safeArea.minX + (safeArea.width - width) / 2,
                           y: safeArea.maxY - Self.marginBottom - height,
                           width: width, height: height)
        var frames: [ReaderControl: CGRect] = [:]
        var drawer: CGRect?
        var y = panel.minY + Self.paddingTop
        for row in rows {
            if row.isDrawer {
                drawer = CGRect(x: panel.minX + Self.paddingSide, y: y,
                                width: content.width, height: row.height)
            }
            for span in row.spans {
                frames[span.control] = CGRect(x: panel.minX + Self.paddingSide + span.x, y: y,
                                              width: span.width, height: row.height)
            }
            y += row.height
        }
        self.panel = panel
        self.frames = frames
        self.drawer = drawer
    }

    public static func isLow(screenHeight: CGFloat) -> Bool {
        screenHeight < lowScreen
    }

    /// Kept free above and below a card that is as high as the screen.
    public static let cardMargin: CGFloat = 8

    /// Where the middle of a card of `height` goes that stands in for the
    /// pages, from the top of the safe area, which is `screen` high: into the
    /// middle of it, unless that would bring it to the panel. Then it goes
    /// between the top and the panel, and if it is higher than that, to the
    /// top, over the panel.
    public static func cardMiddle(height: CGFloat, screen: CGFloat, panelTop: CGFloat?) -> CGFloat {
        guard let panelTop, (screen + height) / 2 + cardMargin > panelTop else { return screen / 2 }
        return height <= panelTop ? panelTop / 2 : cardMargin + height / 2
    }

    /// How many of `count` buttons go into each row of `width`.
    static func rows(of count: Int, in width: CGFloat) -> [Int] {
        let perRow = max(Int(width / target), 1)
        return stride(from: 0, to: count, by: perRow).map { min(perRow, count - $0) }
    }
}

// MARK: - Rows

private struct Row {
    struct Span {
        var control: ReaderControl
        /// From the left end of the row.
        var x: CGFloat
        var width: CGFloat
    }

    var height = ReaderPanelLayout.target
    var spans: [Span]
    var isDrawer = false
}

private struct Content {
    var controls: [ReaderControl]
    var width: CGFloat
    var direction: ReadingDirection
    var titleHeight: CGFloat
    var counterWidth: CGFloat
    var chapterButtonWidth: CGFloat

    /// The chapter that comes next sits on the side the book advances
    /// toward (left in manga), as the chapter's end does on the scrubber.
    private var leftChapter: ReaderControl {
        direction == .rightToLeft ? .nextChapter : .previousChapter
    }

    private var rightChapter: ReaderControl {
        direction == .rightToLeft ? .previousChapter : .nextChapter
    }

    private func chapterWidth(_ control: ReaderControl) -> CGFloat {
        controls.contains(control) ? chapterButtonWidth : 0
    }

    /// Width between (or beside) the chapter buttons.
    private var free: CGFloat {
        max(width - chapterWidth(leftChapter) - chapterWidth(rightChapter), 0)
    }

    private var counter: CGFloat {
        controls.contains(.counter) ? min(counterWidth, free) : 0
    }

    private func row(height: CGFloat = ReaderPanelLayout.target, _ spans: [Row.Span]) -> Row {
        Row(height: height, spans: spans.filter { controls.contains($0.control) && $0.width > 0 })
    }

    var highRows: [Row] {
        let left = chapterWidth(leftChapter), right = chapterWidth(rightChapter)
        return [
            row(height: titleHeight, [.init(control: .title, x: 0, width: width)]),
            row([.init(control: leftChapter, x: 0, width: left),
                 .init(control: .counter, x: left + (free - counter) / 2, width: counter),
                 .init(control: rightChapter, x: width - right, width: right)]),
            row([.init(control: .scrubber, x: 0, width: width)]),
        ]
    }

    /// Title, chapter jump, scrubber, chapter jump, counter.
    var lowRow: Row {
        let room = free - counter
        var title: CGFloat = 0
        if controls.contains(.title) {
            title = controls.contains(.scrubber)
                ? min(room - ReaderPanelLayout.minScrubberWidth, ReaderPanelLayout.maxTitleWidth)
                : room
            if title < ReaderPanelLayout.minTitleWidth { title = 0 }
        }
        var x: CGFloat = 0
        return row([(.title, title), (leftChapter, chapterWidth(leftChapter)),
                    (.scrubber, room - title), (rightChapter, chapterWidth(rightChapter)),
                    (.counter, counter)].map { (control: ReaderControl, width: CGFloat) in
            defer { x += width }
            return Row.Span(control: control, x: x, width: width)
        })
    }

    /// Evenly spread columns; buttons that wrap stand under the first ones.
    var buttonRows: [Row] {
        let buttons = controls.filter { $0.isButton && !$0.isChapterJump }
        let rows = ReaderPanelLayout.rows(of: buttons.count, in: width)
        let column = width / CGFloat(rows.first ?? 1)
        var next = 0
        return rows.map { count in
            defer { next += count }
            return row(buttons[next..<(next + count)].enumerated().map { i, control in
                .init(control: control, x: (CGFloat(i) + 0.5) * column - ReaderPanelLayout.target / 2,
                      width: ReaderPanelLayout.target)
            })
        }
    }
}
