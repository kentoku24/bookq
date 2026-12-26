import SwiftUI
import UIKit

/// A page as the page list and the scrubber bubble show it: the server's
/// thumbnail, and until that is there the page's preview.
struct ReaderThumbnail: View {
    let session: ReaderSession
    let page: Int
    /// Width asked of `/thumb`.
    let width: Int

    /// The preview, once `PreviewStore` let go of it: a page list can show
    /// more pages than the store keeps decoded, and must not lose the
    /// picture of one that is still on screen. On white, for the paper can
    /// change under it.
    @State private var kept: UIImage?

    var body: some View {
        let preview = session.plainPreview(ofPage: page)
        RemoteImageView(url: session.thumbnailURL(ofPage: page, width: width),
                        contentMode: .fit, tone: session.tone,
                        standIn: (preview ?? kept).map(session.onPaper))
            .onChange(of: preview) { old, new in
                if new == nil { kept = old }
            }
            .onAppear { session.thumbnailAppeared(ofPage: page) }
            .onDisappear {
                session.thumbnailDisappeared(ofPage: page)
                kept = nil
            }
    }
}
