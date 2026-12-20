import BookqCore
import SwiftUI
import UIKit

/// Full reader: single-page portrait / two-page spread landscape, chapter
/// concatenation, zoom, progress sync. Mirrors app.js loadImages +
/// spread.js semantics.
///
/// The page strip itself is rendered by the native `ReaderPagerView`
/// (UIKit + CADisplayLink up to 120 Hz); SwiftUI owns only the chrome
/// overlay, overview sheet and external-display snapshot, so chrome state
/// changes never re-evaluate or hitch the pager.
struct ReaderView: View {
    let path: String

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var progress: ReadingProgressStore
    @EnvironmentObject private var offline: OfflineStore
    @EnvironmentObject private var ext: ExternalDisplayStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var work: ReaderWork?
    @State private var currentIdx = 0            // global image index
    @State private var error: String?
    @State private var loading = true
    @State private var showChrome = true
    @State private var spreadOffset = 0          // 0=default pairs, 1=cover solo
    @State private var landscapeSpread = true    // spread in landscape
    @State private var pageAR: [Int: CGFloat] = [:]  // measured AR per page
    /// Web `lastAR` parity — aspect ratio assumed for pages not yet
    /// measured, so an unmeasured spread doesn't fall back to a fixed 0.7.
    @State private var lastAR: CGFloat = 0.7
    @State private var viewportSize: CGSize = .zero
    @State private var saveTask: Task<Void, Never>?
    @State private var showOverview = false
    /// tapForward equivalent — session-only like the web. true = left zone
    /// turns forward (web default), false = right zone turns forward.
    @State private var tapForwardLeft = true
    /// Imperative bridge to the native pager (slider / keyboard / overview
    /// navigation). The pager owns `pos` / drag / chase internally.
    @State private var pagerController = ReaderPagerController()
    /// While a slider is being dragged, only the thumb/value preview moves;
    /// `snapTo` (and its intermediate-spread loads) runs once on release.
    @State private var sliderPreview: Double?
    @State private var sliderEditing = false
    @State private var railSliderPreview: Double?
    @State private var railSliderEditing = false

    private var pageMode: ReaderPageMode {
        ReaderWork.pageMode(for: viewportSize, landscapeSpread: landscapeSpread)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                content(in: geo.size)
            }
            .onAppear { viewportSize = geo.size }
            .onChange(of: geo.size) { _, size in
                let wasLandscape = viewportSize.width >= viewportSize.height
                let isLandscape = size.width >= size.height
                viewportSize = size
                // Only an orientation change interrupts a drag (it swaps
                // the chrome). A size change of the same orientation
                // (split view) must not drop the editing flag while the
                // drag continues, or every value change would commit.
                if wasLandscape != isLandscape {
                    resetSliderEditingState()
                    onOrientationChange()
                }
            }
            .task { await load(viewport: geo.size) }
        }
        // Full-screen geometry: geo.size spans the unsafe regions too, so
        // spreadFit sizes pages against the whole display like the web
        // viewer's window.innerWidth/innerHeight. The chrome overlay keeps
        // its own safe-area insets — overlay content is inset by the
        // system even though the geometry underneath ignores them.
        .ignoresSafeArea()
        .statusBarHidden(!showChrome)
        .overlay(alignment: .top) { if showChrome { chrome } }
        .onDisappear {
            resetSliderEditingState()
            saveTask?.cancel()
            saveCurrentPosition()
            progress.sync?.flush()          // pagehide → flush pending PUT
            ext.endPresentation()           // external display → back to mirroring
        }
        .modifier(ExternalAccessoryModifier(ext: ext))
        .onChange(of: pageAR) { _, _ in publishExternal() }
        // lastAR can move without pageAR (re-measure of an already-recorded
        // value) — the external display's unmeasured-page fit would stay
        // stale until the next turn otherwise.
        .onChange(of: lastAR) { _, _ in publishExternal() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                // A drag gesture is cancelled when the app leaves the
                // foreground; a cancelled gesture may never deliver its
                // end callback, so the editing state is reset here too.
                resetSliderEditingState()
                saveCurrentPosition()
                progress.sync?.flush()
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func content(in size: CGSize) -> some View {
        if loading {
            ProgressView().tint(.white)
        } else if let error {
            errorView(error)
        } else if let work, !work.images.isEmpty {
            pager(work: work, in: size)
        } else {
            Text("📭 このフォルダに画像はありません")
                .foregroundStyle(.white)
        }
    }

    private func errorView(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle).foregroundStyle(.white)
            Text(msg).foregroundStyle(.white).font(.footnote)
                .multilineTextAlignment(.center)
            Button("閉じる") { dismiss() }.buttonStyle(.borderedProminent)
        }
        .padding()
    }

    /// Native pager + focusable keyboard handling. All page-turn
    /// interaction (taps, swipe, pinch zoom, neighbor preview taps) is
    /// handled inside the pager at display-link speed.
    private func pager(work: ReaderWork, in size: CGSize) -> some View {
        ReaderPagerView(
            work: work,
            currentIdx: currentIdx,
            pageAR: pageAR,
            lastAR: lastAR,
            landscapeSpread: landscapeSpread,
            spreadOffset: spreadOffset,
            tapForwardLeft: tapForwardLeft,
            controller: pagerController,
            urlFor: { page, fast in
                model.api?.pageURL(
                    folder: page.folder, name: page.name,
                    original: fast ? false : model.config.originalImages,
                    width: fast ? PageTurnMath.fastPageWidth : nil)
            },
            onLanding: { idx in handleLanding(idx, in: work) },
            onToggleChrome: { withAnimation(.easeInOut(duration: 0.16)) { showChrome.toggle() } },
            onImageAspect: { idx, ar in
                if lastAR != ar { lastAR = ar }
                if pageAR[idx] != ar { pageAR[idx] = ar }
            },
            onPinchOut: { showOverview = true })
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.rightArrow) { turn(-1, in: work); return .handled }
        .onKeyPress(.leftArrow) { turn(1, in: work); return .handled }
        .onKeyPress(keys: [.init("g"), .init("G")]) { _ in
            showOverview = true; return .handled
        }
        .onKeyPress(.home) {
            snapTo(chapterEdge(0, in: work), in: work, animated: false)
            return .handled
        }
        .onKeyPress(.end) {
            snapTo(chapterEdge(-1, in: work), in: work)
            return .handled
        }
        .sheet(isPresented: $showOverview) {
            if let api = model.api {
                OverviewView(
                    work: work, api: api,
                    currentIdx: Binding(
                        get: { currentIdx },
                        set: { snapTo($0, in: work) }),
                    onDismiss: { showOverview = false })
            }
        }
    }

    // MARK: - Chapter helpers

    /// Current page's chapter spread range — web
    /// `getChapterSpreadRange(getCurrentChapterInfo(currentIdx))`.
    private func chapterSpreadBounds(in work: ReaderWork) -> (lo: Int, hi: Int) {
        let ci = work.chapterInfo(at: currentIdx).chapterIdx
        return work.chapterSpreadRange(ci)
    }

    /// Global index of the current chapter's first (0) or last (-1)
    /// navigation target — web Home/End: `spreads[r.lo/hi].pages[0]`,
    /// i.e. the first page of the edge spread, not the chapter's last
    /// page itself.
    private func chapterEdge(_ which: Int, in work: ReaderWork) -> Int {
        let info = work.chapterInfo(at: currentIdx)
        if which == 0 {
            return work.resumeGlobalIndex(chapterIdx: info.chapterIdx, localIdx: 0)
        }
        let b = chapterSpreadBounds(in: work)
        if let first = work.spreads[safe: b.hi]?.first { return first }
        return work.resumeGlobalIndex(
            chapterIdx: info.chapterIdx,
            localIdx: work.chapters[info.chapterIdx].images.count - 1)
    }

    // MARK: - Chrome

    /// Wide viewport → landscape chrome (split side rails + bottom
    /// tap-direction corners, per the iPhone Duo HIG "vertical
    /// controls" pattern: side placement preserves the full-height
    /// spread's vertical space). Portrait keeps the classic top bar +
    /// bottom slider. Same predicate as pageMode's orientation term and
    /// the landscape-spread toggle's visibility.
    private var isLandscape: Bool {
        viewportSize.width >= viewportSize.height
    }

    private var chrome: some View {
        Group {
            if isLandscape { landscapeChrome } else { portraitChrome }
        }
        .transition(.opacity)
    }

    /// Portrait chrome — top bar (close / counter / mode buttons) plus
    /// the bottom chapter slider.
    private var portraitChrome: some View {
        VStack {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .padding(10)
                        .background(.black.opacity(0.5), in: Circle())
                }
                .accessibilityIdentifier("readerClose")
                Spacer()
                VStack(spacing: 2) {
                    Text(counterText).font(.subheadline).monospacedDigit()
                        .accessibilityIdentifier("readerCounter")
                    // External-display bring-up diagnostic (temporary):
                    // mode/bounds when connected, else availability state.
                    if let s = ext.externalScreen {
                        Text(ExternalDisplayStore.describe(s))
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    } else if ext.accessoryAvailable {
                        Text("ext: display available")
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .foregroundStyle(.white)
                .padding(6)
                .background(.black.opacity(0.5), in: Capsule())
                Spacer()
                modeButtons
            }
            .padding(10)
            Spacer()
            if let work {
                sliderRow(work)
            }
        }
    }

    private var modeButtons: some View {
        HStack(spacing: 8) {
            if pageMode == .spread {
                Button {
                    spreadOffset = spreadOffset == 0 ? 1 : 0
                    rebuild()
                } label: {
                    Image(systemName: spreadOffset == 1 ? "book" : "book.pages")
                        .padding(10)
                        .background(spreadOffset == 1 ? Color.accentColor : .black.opacity(0.5),
                                    in: Circle())
                }
                .accessibilityLabel("spread offset")
            }
            // web: #spread-controls is only shown in landscape — a visible
            // but inert toggle in portrait reads as a dead button.
            if viewportSize.width >= viewportSize.height {
                Button {
                    landscapeSpread.toggle()
                    rebuild()
                } label: {
                    Image(systemName: pageMode == .spread ? "rectangle.split.2x1" : "rectangle.portrait")
                        .padding(10)
                        .background(.black.opacity(0.5), in: Circle())
                }
                .accessibilityLabel("spread toggle")
            }
            // tapmode-controls equivalent: edge-zone direction selector.
            // Both directions shown like the web's two corner buttons.
            HStack(spacing: 0) {
                Button { tapForwardLeft = true } label: {
                    Image(systemName: "arrowtriangle.left.fill")
                        .frame(width: 33, height: 36)
                        .background(tapForwardLeft ? Color.accentColor : .clear,
                                    in: Circle())
                }
                .accessibilityLabel("左タップで次へ")
                Button { tapForwardLeft = false } label: {
                    Image(systemName: "arrowtriangle.right.fill")
                        .frame(width: 33, height: 36)
                        .background(!tapForwardLeft ? Color.accentColor : .clear,
                                    in: Circle())
                }
                .accessibilityLabel("右タップで次へ")
            }
            .background(.black.opacity(0.5), in: Capsule())
            Button {
                showOverview = true
            } label: {
                Image(systemName: "rectangle.grid.2x2")
                    .padding(10)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .accessibilityLabel("複数ページ")
            // External display toggle: shown while a display is attached
            // or projecting, and stays while disabled so it can be re-enabled.
            if ext.accessoryAvailable || ext.connected || !ext.userEnabled {
                Button {
                    ext.userEnabled.toggle()
                } label: {
                    Image(systemName: ext.connected && ext.userEnabled ? "tv.fill" : "tv")
                        .padding(10)
                        .background(ext.userEnabled ? Color.accentColor : .black.opacity(0.5),
                                    in: Circle())
                }
                .accessibilityLabel("外部ディスプレイ")
            }
        }
        .foregroundStyle(.white)
    }

    // MARK: - Landscape rail chrome

    private var landscapeChrome: some View {
        HStack(spacing: 0) {
            leftRailColumn
            Spacer(minLength: 0)
            railColumn
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) { tapDirectionCorners }
    }

    private var tapDirectionCorners: some View {
        HStack {
            tapDirectionButton(systemName: "arrowtriangle.left.fill",
                               label: "左タップで次へ",
                               active: tapForwardLeft) {
                tapForwardLeft = true
            }
            Spacer()
            tapDirectionButton(systemName: "arrowtriangle.right.fill",
                               label: "右タップで次へ",
                               active: !tapForwardLeft) {
                tapForwardLeft = false
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private func tapDirectionButton(systemName: String, label: String,
                                    active: Bool,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .padding(10)
                .background(active ? Color.accentColor : .black.opacity(0.5),
                            in: Circle())
        }
        .accessibilityLabel(label)
    }

    private var leftRailColumn: some View {
        VStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .padding(10)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .accessibilityIdentifier("readerClose")
            Button {
                landscapeSpread.toggle()
                rebuild()
            } label: {
                Image(systemName: pageMode == .spread
                      ? "rectangle.split.2x1" : "rectangle.portrait")
                    .padding(10)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .accessibilityLabel("spread toggle")
            if pageMode == .spread {
                Button {
                    spreadOffset = spreadOffset == 0 ? 1 : 0
                    rebuild()
                } label: {
                    Image(systemName: spreadOffset == 1 ? "book" : "book.pages")
                        .padding(10)
                        .background(spreadOffset == 1 ? Color.accentColor
                                    : .black.opacity(0.5), in: Circle())
                }
                .accessibilityLabel("spread offset")
            }
        }
        .foregroundStyle(.white)
        .padding(.top, 12)
        .padding(.leading, 6)
        .frame(width: 76)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(alignment: .leading) { leadingRailScrim }
    }

    private var railColumn: some View {
        VStack(spacing: 12) {
            counterRailBadge
            Button { showOverview = true } label: {
                Image(systemName: "rectangle.grid.2x2")
                    .padding(10)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .accessibilityLabel("複数ページ")
            railMenu
            if let work {
                verticalSliderRow(work)
            }
        }
        .foregroundStyle(.white)
        .padding(.top, 12)
        .padding(.bottom, 56)
        .padding(.trailing, 6)
        .frame(width: 76)
        .frame(maxHeight: .infinity)
        .background(alignment: .trailing) { railScrim }
    }

    @ViewBuilder
    private var counterRailBadge: some View {
        if !counterText.isEmpty {
            Text(counterText)
                .font(.caption2).monospacedDigit()
                .lineLimit(1)
                .accessibilityIdentifier("readerCounter")
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.black.opacity(0.5), in: Capsule())
        }
    }

    private var railScrim: some View {
        LinearGradient(colors: [.clear, .black.opacity(0.4)],
                       startPoint: .leading, endPoint: .trailing)
            .frame(width: 120)
            .allowsHitTesting(false)
    }

    private var leadingRailScrim: some View {
        LinearGradient(colors: [.black.opacity(0.4), .clear],
                       startPoint: .leading, endPoint: .trailing)
            .frame(width: 120)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private var railMenu: some View {
        if ext.accessoryAvailable || ext.connected || !ext.userEnabled
            || ext.externalScreen != nil {
            Menu {
                if ext.accessoryAvailable || ext.connected || !ext.userEnabled {
                    Button { ext.userEnabled.toggle() } label: {
                        Label("外部ディスプレイ",
                              systemImage: ext.connected && ext.userEnabled
                                ? "tv.fill" : "tv")
                    }
                }
                if let s = ext.externalScreen {
                    Text(ExternalDisplayStore.describe(s))
                } else if ext.accessoryAvailable {
                    Text("ext: display available")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .padding(10)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .accessibilityLabel("その他")
        }
    }

    private func commitSliderValue(_ v: Double, in work: ReaderWork) {
        if let idx = work.chapterSliderToIdx(
            Int(v.rounded()), at: currentIdx) {
            snapTo(idx, in: work)
        }
    }

    private func resetSliderEditingState() {
        sliderEditing = false
        sliderPreview = nil
        railSliderEditing = false
        railSliderPreview = nil
    }

    /// While a slider preview is active the counter should name the page
    /// under the thumb, even though the actual landing waits for release.
    static func sliderPreviewPageIndex(work: ReaderWork,
                                       preview: Double?,
                                       currentIdx: Int) -> Int {
        guard let preview,
              let idx = work.chapterSliderToIdx(Int(preview.rounded()),
                                                at: currentIdx) else {
            return currentIdx
        }
        return min(max(idx, 0), max(work.images.count - 1, 0))
    }

    /// Which page the counter names while a slider is active: the page
    /// under the rail's preview (it wins when both are set), else the
    /// slider's, else `currentIdx`. Pure so the wiring is testable.
    static func previewPageIndex(work: ReaderWork, railPreview: Double?,
                                 preview: Double?, currentIdx: Int) -> Int {
        sliderPreviewPageIndex(work: work, preview: railPreview ?? preview,
                               currentIdx: currentIdx)
    }

    /// Counter text for a drag state (pure; the view passes its state).
    static func counterText(work: ReaderWork, railPreview: Double?,
                            preview: Double?, currentIdx: Int) -> String {
        counterText(work: work, displayIdx: previewPageIndex(
            work: work, railPreview: railPreview, preview: preview,
            currentIdx: currentIdx))
    }

    private func verticalSliderRow(_ work: ReaderWork) -> some View {
        let span = work.chapterSliderMax(at: currentIdx)
        return VerticalSlider(
            value: Binding(
                get: { railSliderPreview ?? Double(work.idxToChapterSlider(currentIdx)) },
                set: { v in
                    if railSliderEditing {
                        railSliderPreview = v
                    } else {
                        railSliderPreview = nil
                        commitSliderValue(v, in: work)
                    }
                }),
            range: 0...Double(max(span, 1)),
            enabled: span > 0,
            onEditingChanged: { editing in
                if editing {
                    railSliderEditing = true
                } else {
                    railSliderEditing = false
                    if let v = railSliderPreview {
                        railSliderPreview = nil
                        commitSliderValue(v, in: work)
                    }
                }
            }
        )
        .accessibilityIdentifier("readerSlider")
        .onDisappear {
            railSliderEditing = false
            railSliderPreview = nil
        }
    }

    private func sliderRow(_ work: ReaderWork) -> some View {
        let span = work.chapterSliderMax(at: currentIdx)
        return Slider(
            value: Binding(
                get: { sliderPreview ?? Double(work.idxToChapterSlider(currentIdx)) },
                set: { v in
                    if sliderEditing {
                        sliderPreview = v
                    } else {
                        sliderPreview = nil
                        commitSliderValue(v, in: work)
                    }
                }),
            in: 0...Double(max(span, 1)),
            step: 1,
            onEditingChanged: { editing in
                if editing {
                    sliderEditing = true
                } else {
                    sliderEditing = false
                    if let v = sliderPreview {
                        sliderPreview = nil
                        commitSliderValue(v, in: work)
                    }
                }
            }
        )
        .disabled(span <= 0)
        .environment(\.layoutDirection, .rightToLeft)
        .padding(.horizontal, 20)
        .padding(.bottom, 30)
        .tint(.white)
        .accessibilityIdentifier("readerSlider")
        .onDisappear {
            sliderEditing = false
            sliderPreview = nil
        }
    }

    /// `idx+1 / total` — real index, or chapter-local when cross-chapter.
    static func counterText(work: ReaderWork, displayIdx: Int) -> String {
        let real = work.realIndex(at: displayIdx)
        if work.isCrossChapter {
            let info = work.chapterInfo(at: displayIdx)
            let total = work.chapters[info.chapterIdx].images.count
            return "\(info.localIdx + 1) / \(total)"
        }
        return "\(real + 1) / \(work.realCount)"
    }

    private var counterText: String {
        guard let work else { return "" }
        return Self.counterText(work: work, railPreview: railSliderPreview,
                                preview: sliderPreview, currentIdx: currentIdx)
    }

    // MARK: - Navigation

    /// Spread-granularity turn. Every accepted turn lands immediately:
    /// the pager target steps one spread and its display-link chase
    /// follows, so rapid taps each count as a turn.
    private func turn(_ dir: Int, in work: ReaderWork, crossChapter: Bool = true) {
        let s = work.spreadOf(currentIdx)
        var t = dir > 0 ? s + 1 : s - 1
        if !crossChapter {
            let b = chapterSpreadBounds(in: work)
            t = min(max(t, b.lo), b.hi)
            if t == s { return }
        }
        guard work.spreads.indices.contains(t),
              let first = work.spreads[t].first else { return }
        snapTo(first, in: work)
    }

    /// Navigate to `idx` (any page — the spread it belongs to is the turn
    /// unit). `currentIdx` lands immediately; the pager animates or snaps
    /// its strip position.
    private func snapTo(_ idx: Int, in work: ReaderWork, animated: Bool = true) {
        guard idx >= 0 && idx < work.images.count else { return }
        if pagerController.isAttached {
            pagerController.snapTo(pageIdx: idx, animated: animated)
        } else {
            handleLanding(idx, in: work)
        }
    }

    /// Side effects of arriving at `idx` — runs at turn START so the
    /// counter/slider/external display move with the gesture (web parity).
    private func handleLanding(_ idx: Int, in work: ReaderWork) {
        guard idx >= 0 && idx < work.images.count else { return }
        currentIdx = idx
        scheduleSave()
        publishExternal()
    }

    /// Publish the current snapshot to the external-display projection.
    private func publishExternal() {
        guard let work else { return }
        ext.updatePresentation(.init(
            work: work, currentIdx: currentIdx, pageAR: pageAR, lastAR: lastAR,
            spreadOffset: spreadOffset, landscapeSpread: landscapeSpread,
            urlFor: { [model] page in
                model.api?.pageURL(folder: page.folder, name: page.name,
                                   original: model.config.originalImages)
            }))
    }

    /// Rebuild spreads on mode/offset/orientation change (no re-pad).
    private func rebuild() {
        guard var w = work else { return }
        if pageMode != .spread { spreadOffset = 0 }
        if pageMode == .spread && w.pageMode != .spread {
            currentIdx = (currentIdx / 2) * 2
        }
        w = w.withMode(pageMode, offset: spreadOffset)
        work = w
        publishExternal()
    }

    private func onOrientationChange() {
        guard work != nil else { return }
        rebuild()
    }

    // MARK: - Progress

    /// 500ms local debounce → record() → store + ProgressSync.push.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { saveCurrentPosition() }
        }
    }

    private func saveCurrentPosition() {
        guard let work, !work.images.isEmpty else { return }
        let title = BrowseModel.splitDisplayName(path).leaf
        if work.isCrossChapter {
            let info = work.chapterInfo(at: currentIdx)
            let chapter = work.chapters[info.chapterIdx]
            progress.record(path: chapter.fullPath, page: info.localIdx,
                            total: chapter.images.count, title: chapter.name)
        } else {
            progress.record(path: path, page: currentIdx,
                            total: work.realCount, title: title)
        }
    }

    /// Fresh listing online; downloaded-subset listing when offline.
    private func namesForLeaf(_ leaf: String) async throws -> [String] {
        guard let api = model.api else {
            if let names = offline.downloadedNames(leaf: leaf) { return names }
            throw APIError.protocolError
        }
        do {
            return try await api.images(folder: leaf)
        } catch {
            if let names = offline.downloadedNames(leaf: leaf) { return names }
            throw error
        }
    }

    // MARK: - Load

    private func load(viewport: CGSize) async {
        guard model.api != nil, let library = model.library else {
            error = "未接続"; loading = false; return
        }
        viewportSize = viewport
        let openMode: ReaderPageMode =
            (viewport.width >= viewport.height && landscapeSpread) ? .spread : .single
        do {
            var (chapters, _) = ReaderWork.chapters(for: path, in: library.tree)
            if chapters.count == 1 && chapters[0].images.isEmpty {
                let names = try await namesForLeaf(path)
                chapters[0].images = names.map { PageRef(name: $0, folder: path) }
            }
            for (i, ch) in chapters.enumerated() where ch.images.isEmpty {
                let names = try await namesForLeaf(ch.fullPath)
                chapters[i].images = names.map { PageRef(name: $0, folder: ch.fullPath) }
            }
            for ch in chapters { offline.touchRead(leaf: ch.fullPath) }

            let w = ReaderWork.assemble(clickedPath: path, chapters: chapters,
                                      pageMode: openMode, spreadOffset: spreadOffset)
            let clickedChapterIdx = chapters.firstIndex(where: { $0.fullPath == path }) ?? 0
            let resumePath = chapters.indices.contains(clickedChapterIdx)
                ? chapters[clickedChapterIdx].fullPath : path
            let saved = progress.entries[resumePath] ?? progress.entries[path]
            let local = saved?.page ?? 0
            let start = w.resumeGlobalIndex(chapterIdx: clickedChapterIdx, localIdx: local)
            currentIdx = start
            work = w
            publishExternal()
        } catch APIError.status(let s) where [404, 401, 403].contains(s) {
            error = "フォルダが見つかりません (HTTP \(s))"
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}
