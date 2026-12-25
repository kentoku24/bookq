import SwiftUI

/// The picture of one 続きを読む card: the scene the reader stopped at, or
/// the whole cover in the middle of the same frame when there is none.
struct SceneView: View {
    let scenes: SceneStore
    /// nil: the page is not known.
    let request: SceneStore.Request?
    let coverURL: URL?

    /// What came last. It stays up while the next page's picture is made
    /// from what is on the device.
    @State private var outcome: SceneStore.Outcome?
    @State private var copy: Copy?

    /// A cover as the device had it when the server was asked for a page.
    private struct Copy {
        let cover: URL?
        let image: UIImage
    }

    private struct LoadKey: Hashable {
        var id: String?
        var cover: URL?
        /// A picture that failed without the network is tried again with it.
        var networkEpoch: Int
    }

    var body: some View {
        // Memory first: a card scrolled back into view must not blink.
        let shown = request.flatMap(scenes.kept).map(SceneStore.Outcome.scene) ?? outcome
        let copy = copy.flatMap { $0.cover == coverURL ? $0.image : nil }
        ZStack {
            switch shown {
            case .scene(let image):
                Image(uiImage: image).resizable()
            case nil where copy == nil:
                RemoteImageView(url: nil, contentMode: .fill)
            case .cover, nil:
                // One view for both: the copy stays up when the wait is over.
                CoverView(url: coverURL, copy: copy, isWanted: shown != nil).id(coverURL)
            }
        }
        .task(id: LoadKey(id: request?.id, cover: coverURL, networkEpoch: ImageRetry.shared.epoch)) {
            let cover = coverURL
            let made = await scenes.outcome(for: request, cover: cover) { image in
                if let image { self.copy = Copy(cover: cover, image: image) }
                // A scene must not pass for the next page's; a cover may stay.
                if case .scene? = outcome { outcome = nil }
            }
            if !Task.isCancelled { outcome = made }
        }
    }
}

/// A whole cover: the device's copy of it, if there is one, until the cover
/// itself is here — for good, when it never comes.
private struct CoverView: View {
    let url: URL?
    let copy: UIImage?
    /// false: the copy only, no request.
    let isWanted: Bool

    @State private var isHere = false

    var body: some View {
        ZStack {
            Theme.surface
            if let copy {
                Image(uiImage: copy).resizable().aspectRatio(contentMode: .fit)
            }
            if isWanted {
                RemoteImageView(url: url, contentMode: .fit) { _ in isHere = true }
                    // Without a picture it draws a grey one, over the copy.
                    .opacity(isHere || copy == nil ? 1 : 0)
            }
        }
    }
}
