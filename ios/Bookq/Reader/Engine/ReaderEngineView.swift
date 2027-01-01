import BookqCore
import SwiftUI
import UIKit

/// SwiftUI host of the UIKit reading engine. Reading state flows through
/// `ReaderSession` (the controller registers itself as its engine); the
/// only values passed here are the ones the controller cannot observe on
/// its own.
struct ReaderEngineView: UIViewControllerRepresentable {
    let session: ReaderSession
    /// Drives the page-frame colour shown before a bitmap lands.
    var background: ReaderBackground
    /// Colour of the paper, which a white background follows.
    var tone: Tone
    /// Pages turn as paper; may change while the book is open.
    var paperPageTurn: Bool
    /// The overview or the settings sheet is over the pager.
    var isCovered: Bool
    /// Down from the middle takes the reader along.
    var slide = CloseSlide()
    /// Esc on a hardware keyboard.
    var onClose: () -> Void

    func makeUIViewController(context: Context) -> ReaderPagerController {
        let controller = ReaderPagerController(session: session, onClose: onClose)
        controller.slide = slide
        controller.apply(background: background, tone: tone)
        return controller
    }

    func updateUIViewController(_ controller: ReaderPagerController, context: Context) {
        controller.onClose = onClose
        controller.apply(background: background, tone: tone)
        controller.apply(paperPageTurn: paperPageTurn)
        controller.setCovered(isCovered)
    }

    static func dismantleUIViewController(_ controller: ReaderPagerController,
                                          coordinator: ()) {
        controller.teardown()
    }
}
