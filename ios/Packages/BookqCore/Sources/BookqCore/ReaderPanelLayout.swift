import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Safe-area edges in points. A plain value type so the panel layout stays
/// UIKit-free and can be tested for every screen size on the host.
public struct ReaderPanelInsets: Equatable, Sendable {
    public var top: CGFloat
    public var left: CGFloat
    public var bottom: CGFloat
    public var right: CGFloat

    public init(top: CGFloat = 0, left: CGFloat = 0,
                bottom: CGFloat = 0, right: CGFloat = 0) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }

    public static let zero = ReaderPanelInsets()
}

/// Pure geometry of the reader's single bottom panel (#778).
///
/// The panel lives inside the safe area, at most 640 pt wide on normal
/// screens and 760 pt wide on screens shorter than 500 pt. Rows from top to
/// bottom (normal height): title, chapter jumps + counter, scrubber, button
/// rows. On a low screen (< 500 pt) the top row folds title, chapter jumps,
/// scrubber and counter into one line and the buttons sit on the next row.
///
/// All inputs are measured by the view (title height ≥ 44, counter width,
/// chapter-button width); the result is the panel frame and the frame of
/// every shown control, all in screen points.
public struct ReaderPanelLayout: Equatable, Sendable {
    public struct Result: Equatable, Sendable {
        public var panel: CGRect
        public var frames: [ReaderControl: CGRect]

        public init(panel: CGRect, frames: [ReaderControl: CGRect]) {
            self.panel = panel
            self.frames = frames
        }
    }

    // Fixed measurements from #744/#747.
    public static let outerHorizontal: CGFloat = 12
    public static let outerBottom: CGFloat = 6
    public static let innerHorizontal: CGFloat = 10
    public static let innerTop: CGFloat = 2
    public static let innerBottom: CGFloat = 4
    public static let rowHeight: CGFloat = 44
    public static let buttonSize: CGFloat = 44
    public static let lowScreenHeight: CGFloat = 500
    public static let maxWidthHigh: CGFloat = 640
    public static let maxWidthLow: CGFloat = 760
    /// Low screens omit the title below this allocation and keep the
    /// scrubber at its 320 pt minimum.
    public static let lowTitleMinWidth: CGFloat = 80
    public static let lowScrubberMinWidth: CGFloat = 320

    public let size: CGSize
    public let safeArea: ReaderPanelInsets
    public let controls: Set<ReaderControl>
    public let direction: ReadingDirection
    public let titleHeight: CGFloat
    public let counterWidth: CGFloat
    public let chapterButtonWidth: CGFloat

    public init(size: CGSize,
                safeArea: ReaderPanelInsets = .zero,
                controls: Set<ReaderControl>,
                direction: ReadingDirection = .rightToLeft,
                titleHeight: CGFloat = 44,
                counterWidth: CGFloat = 44,
                chapterButtonWidth: CGFloat = 44) {
        self.size = size
        self.safeArea = safeArea
        self.controls = controls
        self.direction = direction
        self.titleHeight = titleHeight
        self.counterWidth = counterWidth
        self.chapterButtonWidth = chapterButtonWidth
    }

    /// Screens shorter than 500 pt use the two-row (title/chapter/scrubber/
    /// counter + buttons) arrangement.
    public var isLow: Bool { size.height < Self.lowScreenHeight }

    /// How many buttons go on each row when wrapping into `width`: at most
    /// `floor(width / 44)` buttons per row, remainder on the next row.
    public static func buttonRows(count: Int, width: CGFloat) -> [Int] {
        guard count > 0 else { return [] }
        let perRow = max(1, Int(floor(max(width, 0) / buttonSize)))
        var rows: [Int] = []
        var left = count
        while left > 0 {
            let n = min(perRow, left)
            rows.append(n)
            left -= n
        }
        return rows
    }

    public func layout() -> Result {
        let safeWidth = max(0, size.width - safeArea.left - safeArea.right)
        let safeHeight = max(0, size.height - safeArea.top - safeArea.bottom)
        let safe = CGRect(x: safeArea.left, y: safeArea.top,
                          width: safeWidth, height: safeHeight)
        let maxWidth = isLow ? Self.maxWidthLow : Self.maxWidthHigh
        let panelWidth = max(0, min(maxWidth, safe.width - 2 * Self.outerHorizontal))
        let panelX = safe.midX - panelWidth / 2
        let innerX = panelX + Self.innerHorizontal
        let innerWidth = max(0, panelWidth - 2 * Self.innerHorizontal)

        let hasTitle = controls.contains(.title)
        let hasPrevious = controls.contains(.previousChapter)
        let hasNext = controls.contains(.nextChapter)
        let hasChapters = hasPrevious || hasNext
        let hasCounter = controls.contains(.counter)
        let hasSlider = controls.contains(.slider)
        // Chapter jumps live in their own slot of the chapter/counter row
        // (or the low-screen top row); the wrapped button rows hold the
        // remaining controls in panel order.
        let buttons = ReaderControl.allCases.filter {
            $0.isButton && $0 != .previousChapter && $0 != .nextChapter
                && controls.contains($0)
        }

        return isLow
            ? lowLayout(safe: safe, panelX: panelX, panelWidth: panelWidth,
                        innerX: innerX, innerWidth: innerWidth,
                        hasTitle: hasTitle, hasPrevious: hasPrevious, hasNext: hasNext,
                        hasChapters: hasChapters, hasCounter: hasCounter,
                        hasSlider: hasSlider, buttons: buttons)
            : highLayout(safe: safe, panelX: panelX, panelWidth: panelWidth,
                         innerX: innerX, innerWidth: innerWidth,
                         hasTitle: hasTitle, hasPrevious: hasPrevious, hasNext: hasNext,
                         hasChapters: hasChapters, hasCounter: hasCounter,
                         hasSlider: hasSlider, buttons: buttons)
    }

    // MARK: - High screens (>= 500 pt)

    private func highLayout(safe: CGRect, panelX: CGFloat, panelWidth: CGFloat,
                            innerX: CGFloat, innerWidth: CGFloat,
                            hasTitle: Bool, hasPrevious: Bool, hasNext: Bool,
                            hasChapters: Bool, hasCounter: Bool,
                            hasSlider: Bool, buttons: [ReaderControl]) -> Result {
        let titleRowHeight = hasTitle ? max(Self.rowHeight, titleHeight) : 0
        let chapterRowHeight: CGFloat = (hasChapters || hasCounter) ? Self.rowHeight : 0
        let sliderRowHeight: CGFloat = hasSlider ? Self.rowHeight : 0
        let buttonRows = Self.buttonRows(count: buttons.count, width: innerWidth)
        let buttonRowsHeight = CGFloat(buttonRows.count) * Self.rowHeight
        let panelHeight = Self.innerTop + titleRowHeight + chapterRowHeight
            + sliderRowHeight + buttonRowsHeight + Self.innerBottom
        let panelY = safe.maxY - Self.outerBottom - panelHeight
        let panel = CGRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight)
        var frames: [ReaderControl: CGRect] = [:]
        var y = panelY + Self.innerTop

        if hasTitle {
            frames[.title] = CGRect(x: innerX, y: y, width: innerWidth, height: titleRowHeight)
            y += titleRowHeight
        }

        if hasChapters || hasCounter {
            var chapterWidth = max(Self.buttonSize, chapterButtonWidth)
            var counterWidthValue = hasCounter ? max(0, counterWidth) : 0
            if hasChapters && hasCounter {
                // Keep the centered counter between both edge buttons.
                counterWidthValue = min(counterWidthValue, max(0, innerWidth - 2 * Self.buttonSize))
                let maxChapter = max(Self.buttonSize,
                                     (innerWidth - counterWidthValue) / 2)
                if chapterWidth > maxChapter { chapterWidth = maxChapter }
            } else if hasChapters {
                chapterWidth = min(chapterWidth, max(Self.buttonSize, innerWidth / 2))
            }

            let previousOnLeft = direction == .leftToRight
            if hasPrevious {
                let x = previousOnLeft ? innerX : innerX + innerWidth - chapterWidth
                frames[.previousChapter] = CGRect(x: x, y: y, width: chapterWidth,
                                                  height: Self.rowHeight)
            }
            if hasNext {
                let x = previousOnLeft ? innerX + innerWidth - chapterWidth : innerX
                frames[.nextChapter] = CGRect(x: x, y: y, width: chapterWidth,
                                              height: Self.rowHeight)
            }
            if hasCounter {
                let x = innerX + (innerWidth - counterWidthValue) / 2
                frames[.counter] = CGRect(x: x, y: y, width: counterWidthValue,
                                          height: Self.rowHeight)
            }
            y += Self.rowHeight
        }

        if hasSlider {
            frames[.slider] = CGRect(x: innerX, y: y, width: innerWidth, height: Self.rowHeight)
            y += Self.rowHeight
        }

        placeButtons(buttons, innerX: innerX, innerWidth: innerWidth, y: y, into: &frames)
        return Result(panel: panel, frames: frames)
    }

    // MARK: - Low screens (< 500 pt)

    private func lowLayout(safe: CGRect, panelX: CGFloat, panelWidth: CGFloat,
                           innerX: CGFloat, innerWidth: CGFloat,
                           hasTitle: Bool, hasPrevious: Bool, hasNext: Bool,
                           hasChapters: Bool, hasCounter: Bool,
                           hasSlider: Bool, buttons: [ReaderControl]) -> Result {
        let hasTopRow = hasTitle || hasChapters || hasCounter || hasSlider
        let topRowHeight = hasTopRow ? Self.rowHeight : 0
        let buttonRows = Self.buttonRows(count: buttons.count, width: innerWidth)
        let buttonRowsHeight = CGFloat(buttonRows.count) * Self.rowHeight
        let panelHeight = Self.innerTop + topRowHeight + buttonRowsHeight + Self.innerBottom
        let panelY = safe.maxY - Self.outerBottom - panelHeight
        let panel = CGRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight)
        var frames: [ReaderControl: CGRect] = [:]
        var y = panelY + Self.innerTop

        if hasTopRow {
            // Low screens always use arrow-only chapter buttons (44 pt).
            let chapterWidth = Self.buttonSize
            let counterWidthValue = hasCounter ? max(0, counterWidth) : 0
            let chapterCount = (hasPrevious ? 1 : 0) + (hasNext ? 1 : 0)
            let fixed = CGFloat(chapterCount) * chapterWidth + counterWidthValue
            let available = max(0, innerWidth - fixed)

            var titleShown = false
            var titleWidth: CGFloat = 0
            var sliderWidth: CGFloat = 0
            if hasSlider {
                if hasTitle && available >= Self.lowTitleMinWidth + Self.lowScrubberMinWidth {
                    titleShown = true
                    titleWidth = available - Self.lowScrubberMinWidth
                    sliderWidth = Self.lowScrubberMinWidth
                } else {
                    // The title is dropped before the scrubber shrinks below
                    // its 320 pt minimum.
                    sliderWidth = available
                }
            } else if hasTitle {
                if available >= Self.lowTitleMinWidth {
                    titleShown = true
                    titleWidth = available
                }
            }

            var x = innerX
            func place(_ control: ReaderControl, width: CGFloat) {
                frames[control] = CGRect(x: x, y: y, width: max(0, width),
                                         height: Self.rowHeight)
                x += width
            }

            // Right-to-left: title, next, scrubber, previous, counter.
            // Left-to-right: title, previous, scrubber, next, counter.
            let firstChapter: ReaderControl? = direction == .rightToLeft
                ? (hasNext ? .nextChapter : (hasPrevious ? .previousChapter : nil))
                : (hasPrevious ? .previousChapter : (hasNext ? .nextChapter : nil))
            let secondChapter: ReaderControl? = direction == .rightToLeft
                ? (hasPrevious ? .previousChapter : nil)
                : (hasNext ? .nextChapter : nil)

            if titleShown {
                place(.title, width: titleWidth)
            }
            if let firstChapter {
                place(firstChapter, width: chapterWidth)
            }
            if hasSlider {
                place(.slider, width: sliderWidth)
            }
            if let secondChapter {
                place(secondChapter, width: chapterWidth)
            }
            if hasCounter {
                place(.counter, width: counterWidthValue)
            }
            y += topRowHeight
        }

        placeButtons(buttons, innerX: innerX, innerWidth: innerWidth, y: y, into: &frames)
        return Result(panel: panel, frames: frames)
    }

    // MARK: - Button rows

    private func placeButtons(_ buttons: [ReaderControl], innerX: CGFloat,
                              innerWidth: CGFloat, y: CGFloat,
                              into frames: inout [ReaderControl: CGRect]) {
        let rows = Self.buttonRows(count: buttons.count, width: innerWidth)
        var index = 0
        var rowY = y
        for count in rows {
            let total = CGFloat(count) * Self.buttonSize
            let spacing = max(0, (innerWidth - total) / CGFloat(count + 1))
            for i in 0..<count {
                let x = innerX + spacing + CGFloat(i) * (Self.buttonSize + spacing)
                frames[buttons[index]] = CGRect(x: x, y: rowY,
                                                width: Self.buttonSize,
                                                height: Self.buttonSize)
                index += 1
            }
            rowY += Self.rowHeight
        }
    }
}
