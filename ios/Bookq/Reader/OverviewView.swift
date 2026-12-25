import BookqCore
import SwiftUI

/// Full-screen page overview (spec 2026-12-15 §6.6), `viewer/overview.js`
/// equivalent. Drawn over the reader rather than as a sheet, so opening it
/// keeps the page underneath in place and a jump lands without a sheet
/// dismissal animation in between.
///
/// Every real page appears once (spacers never), grouped under a heading
/// per chapter when there are several, numbered chapter-locally like the
/// counter. Cells take each page's real aspect ratio, so a double-page
/// scan reads as one. The spread being read is outlined and scrolled to a
/// third of the height on open; a tap lands there without animation and
/// closes. Closing is ✕, Esc, or G (the key that opened it).
struct OverviewView: View {
    let session: ReaderSession

    init(session: ReaderSession) {
        self.session = session
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Entrance settle: the sheet of pages grows the last few percent into
    /// place while the presenter's opacity transition fades it in. Skipped
    /// under Reduce Motion, leaving the fade alone.
    @State private var settled = false

    private static let thumbWidth = 400

    /// One heading's worth of pages (a chapter, or the whole work).
    private struct PageGroup: Identifiable {
        let id: Int
        let title: String?
        let pages: [Int]
    }

    var body: some View {
        ZStack {
            Theme.canvas
                .ignoresSafeArea()
            VStack(spacing: 0) {
                header
                if let work = session.work {
                    grid(work)
                } else {
                    Spacer(minLength: 0)
                }
            }
            // Content only: scaling the backdrop would open a rim onto
            // the page underneath.
            .scaleEffect(settled || reduceMotion ? 1 : 0.97)
            keyboardShortcuts
        }
        .environment(\.colorScheme, .dark)
        .tint(Theme.accent)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("readerOverview")
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { close() }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.smooth(duration: 0.26)) { settled = true }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("ページ一覧")
                    .font(.headline)
                    .foregroundStyle(.white)
                if !session.workTitle.isEmpty {
                    Text(session.workTitle)
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Theme.surfaceRaised, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("閉じる")
            .accessibilityIdentifier("overviewClose")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    /// G closes too (it is the reader's "open overview" key), with or
    /// without Shift. A bare key needs a control to hang the shortcut on;
    /// these are invisible and outside the accessibility tree — ✕ is the
    /// accessible way out.
    private var keyboardShortcuts: some View {
        ZStack {
            closeShortcut(modifiers: [])
            closeShortcut(modifiers: .shift)
        }
    }

    private func closeShortcut(modifiers: EventModifiers) -> some View {
        Button("ページ一覧を閉じる", action: close)
            .keyboardShortcut("g", modifiers: modifiers)
            .frame(width: 0, height: 0)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    // MARK: - Grid

    /// ~3 columns on a phone in portrait, proportionally more on wider
    /// screens; spacing is tight so pages read as a contact sheet.
    private let columns = [
        GridItem(.adaptive(minimum: 104, maximum: 180), spacing: 10, alignment: .bottom)
    ]

    private func grid(_ work: ReaderWork) -> some View {
        let groups = pageGroups(work)
        let current = currentPages(work)
        let anchor = current.first ?? groups.first?.pages.first
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: columns, spacing: 14, pinnedViews: [.sectionHeaders]) {
                    ForEach(groups) { group in
                        Section {
                            ForEach(group.pages, id: \.self) { page in
                                cell(page, isCurrent: current.contains(page))
                                    .id(page)
                            }
                        } header: {
                            if let title = group.title {
                                sectionHeader(title)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .onAppear {
                // Third of the height (overview.js scrollCurToThird): the
                // current page and what follows it are both in view.
                if let anchor {
                    proxy.scrollTo(anchor, anchor: UnitPoint(x: 0.5, y: 0.33))
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            // Pinned headers must be opaque or cells show through them.
            .background(Theme.canvas)
            .accessibilityAddTraits(.isHeader)
    }

    private func cell(_ page: Int, isCurrent: Bool) -> some View {
        let number = session.chapterLocalPageNumber(ofPage: page)
        let ar = Self.usableAspectRatio(session.aspectRatio(ofPage: page))
        let frame = RoundedRectangle(cornerRadius: 4, style: .continuous)
        return Button {
            jump(to: page)
        } label: {
            VStack(spacing: 4) {
                RemoteImageView(url: session.thumbnailURL(ofPage: page, width: Self.thumbWidth),
                                contentMode: .fit, tone: session.tone)
                    .aspectRatio(ar, contentMode: .fit)
                    .background(Theme.placeholder)
                    .clipShape(frame)
                    .overlay {
                        frame.strokeBorder(isCurrent ? Theme.accent : Theme.hairline,
                                           lineWidth: isCurrent ? 3 : 0.5)
                    }
                Text("\(number)")
                    .font(.caption2.monospacedDigit().weight(isCurrent ? .bold : .regular))
                    .foregroundStyle(isCurrent ? Theme.accent : Theme.secondaryText)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(number) ページ")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityIdentifier("overviewCell:\(page)")
    }

    /// A broken ratio would make `aspectRatio` collapse or explode the
    /// cell; fall back to the session's own default page shape.
    private static func usableAspectRatio(_ ar: CGFloat) -> CGFloat {
        guard ar.isFinite, ar > 0 else { return 0.7 }
        return min(max(ar, 0.2), 5)
    }

    // MARK: - Model

    /// Real pages grouped by chapter. One untitled group for a single-
    /// chapter work. Walks `boundaries` once, so it stays linear in the
    /// page count however many chapters there are.
    private func pageGroups(_ work: ReaderWork) -> [PageGroup] {
        let multi = work.chapters.count > 1
        guard multi, !work.boundaries.isEmpty else {
            let reals = work.images.indices.filter { !work.images[$0].isSpacer }
            return [PageGroup(id: 0, title: nil, pages: reals)]
        }
        var groups: [PageGroup] = []
        for (c, start) in work.boundaries.enumerated() {
            let end = c + 1 < work.boundaries.count ? work.boundaries[c + 1] : work.images.count
            let lo = min(max(start, 0), work.images.count)
            let hi = min(max(end, lo), work.images.count)
            let pages = (lo..<hi).filter { !work.images[$0].isSpacer }
            guard !pages.isEmpty else { continue }
            let title = work.chapters.indices.contains(c) ? work.chapters[c].name : nil
            groups.append(PageGroup(id: c, title: title, pages: pages))
        }
        return groups
    }

    /// Pages of the spread being read — outlined together, so a two-page
    /// spread reads as the current position rather than just its first page.
    private func currentPages(_ work: ReaderWork) -> [Int] {
        let s = work.spreadOf(session.currentIdx)
        guard work.spreads.indices.contains(s) else { return [session.currentIdx] }
        return work.spreads[s]
    }

    // MARK: - Actions

    /// A close already started (`overviewPresented` went false): a second
    /// cell tap during the exit transition must not jump again. Read from
    /// the session, not kept in view state: reopening during the 0.2 s fade
    /// can make SwiftUI reuse this view, and a `@State` flag set by the
    /// close would then outlive it — every cell and ✕ refusing for good
    /// (an overview seen once accepting no touch at all).
    private func jump(to page: Int) {
        guard session.overviewPresented else { return }
        session.goTo(page: page, animated: false)
        close()
    }

    /// Dismiss through the session; the presenter's removal transition
    /// fades the overlay out. After a jump the page underneath has already
    /// landed, so the fade reveals it in place.
    private func close() {
        // Its keys never pass the pager, which asks this for all others.
        guard !session.keySpentOnWaking() else { return }
        guard session.overviewPresented else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            session.overviewPresented = false
        }
    }
}
