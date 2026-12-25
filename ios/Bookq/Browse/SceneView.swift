import SwiftUI

/// The picture of one 続きを読む card: the scene the reader stopped at, or
/// the whole cover in the middle of the same frame when there is none.
struct SceneView: View {
    let scenes: SceneStore
    /// nil: the page is not known.
    let request: SceneStore.Request?
    let coverURL: URL?

    /// What came last. It stays up while the next page's picture is made.
    @State private var outcome: SceneStore.Outcome?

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
                RemoteImageView(url: nil, contentMode: .fill)
            }
        }
        .task(id: LoadKey(id: request?.id, networkEpoch: ImageRetry.shared.epoch)) {
            let made = await scenes.outcome(for: request)
            if !Task.isCancelled { outcome = made }
        }
    }
}
