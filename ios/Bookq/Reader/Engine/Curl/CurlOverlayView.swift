import Metal
import QuartzCore
import UIKit

/// The opaque layer that shows the pages while they turn. It lies over the
/// strip, takes no touches, and is hidden whenever nothing moves.
@MainActor
final class CurlOverlayView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private let renderer: CurlRenderer
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    init(renderer: CurlRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        isHidden = true
        metalLayer.device = renderer.pipelines.device
        metalLayer.pixelFormat = CurlPipelines.pixelFormat
        metalLayer.colorspace = CurlTexture.colorSpace
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("CurlOverlayView is created in code only")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = max(traitCollection.displayScale, 1)
        contentScaleFactor = scale
        let size = CGSize(width: (bounds.width * scale).rounded(),
                          height: (bounds.height * scale).rounded())
        if size.width > 0, size.height > 0, size != metalLayer.drawableSize {
            metalLayer.drawableSize = size
        }
    }

    /// Draw `scene`, and appear if not up yet. False when there was nothing
    /// to draw into; the view then stays as it was.
    ///
    /// The frame that makes the overlay appear is shown in the same screen
    /// update as every view change made around it. Without that the strip
    /// underneath would already show the page turned to — or the overlay the
    /// last frame of the turn before — for a frame.
    @discardableResult
    func show(_ scene: CurlScene) -> Bool {
        let appears = isHidden
        if appears { layoutIfNeeded() }
        metalLayer.presentsWithTransaction = appears
        guard metalLayer.drawableSize.width > 0,
              let drawable = metalLayer.nextDrawable(),
              let commands = renderer.pipelines.queue.makeCommandBuffer() else { return false }
        renderer.draw(scene, into: drawable.texture, with: commands)
        if appears {
            commands.commit()
            commands.waitUntilScheduled()
            drawable.present()
            isHidden = false
        } else {
            commands.present(drawable)
            commands.commit()
        }
        return true
    }

    func hide() {
        isHidden = true
    }
}
