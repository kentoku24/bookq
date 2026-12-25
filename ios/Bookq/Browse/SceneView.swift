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
    /// The device's copy of the cover, for as long as the server is asked.
    @State private var waitingCover: UIImage?

    private struct LoadKey: Hashable {
        var id: String?
        /// A picture that failed without the network is tried again with it.
        var networkEpoch: Int
    }

    var body: some View {
        // Memory first: a card scrolled back into view must not blink.
        let shown = request.flatMap(scenes.kept).map(SceneStore.Outcome.scene) ?? outcome
        ZStack {
            switch shown {
            case .scene(let image):
                Image(uiImage: image).resizable()
            case .cover:
                Theme.surface
                RemoteImageView(url: coverURL, contentMode: .fit)
            case nil:
                if let waitingCover {
                    Theme.surface
                    Image(uiImage: waitingCover).resizable().aspectRatio(contentMode: .fit)
                } else {
                    RemoteImageView(url: nil, contentMode: .fill)
                }
            }
        }
        .task(id: LoadKey(id: request?.id, networkEpoch: ImageRetry.shared.epoch)) {
            let made = await scenes.outcome(for: request, cover: coverURL) { cover in
                waitingCover = cover
                outcome = nil
            }
            if !Task.isCancelled { outcome = made }
        }
    }
}
