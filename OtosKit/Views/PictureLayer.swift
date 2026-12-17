import AppKit
import SwiftUI

/// Picture layer guide (ADR 0087)
///
/// How a photo's own layer shows it: in HDR when the photo is HDR, the user wants it (Settings ▸
/// General, View Full HDR) and the window's screen can reach past white; as the SDR picture
/// otherwise. `DisplayImage` holds both, so this only says which one the layer's contents are,
/// and nothing is decoded again when the setting changes or the window moves to another screen.
///
/// The loupe, both Compare panes, the story player and the crop tool show a photo through here.
/// A tile, a face and a map pin are small SDR pictures, as they are in Photos on an iPhone.
enum PictureLayer {
    /// The contents and the range a layer shows `image` with.
    nonisolated static func contents(of image: DisplayImage?, showsHDR: Bool, screenHeadroom: CGFloat) -> (picture: CGImage?, isHDR: Bool) {
        guard showsHDR, screenHeadroom > 1, let hdr = image?.hdr else {
            return (image?.cgImage, false)
        }
        return (hdr, true)
    }

    /// Shows `image` on `view`'s layer. Contents that are the same image already are left alone.
    static func show(_ image: DisplayImage?, on view: NSView, showsHDR: Bool) {
        guard let layer = view.layer else { return }
        let headroom = view.window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1
        let (picture, isHDR) = contents(of: image, showsHDR: showsHDR, screenHeadroom: headroom)
        layer.preferredDynamicRange = isHDR ? .high : .standard
        if layer.contents as AnyObject? !== picture {
            layer.contents = picture
        }
    }
}

extension EnvironmentValues {
    /// Settings ▸ General's View Full HDR, for the views that show a photo.
    @Entry var viewsFullHDR = true
}

/// A photo fitted and centred in its frame: its picture as a layer's contents, which Core
/// Animation shows from the image's own pixels (an IOSurface from `PreviewImageLoader`), the
/// way the loupe shows it. A view taken down lets go of the photo.
struct FittedPictureView: NSViewRepresentable {
    let image: DisplayImage

    func makeNSView(context _: Context) -> FittedPictureLayerView {
        FittedPictureLayerView(frame: .zero)
    }

    func updateNSView(_ view: FittedPictureLayerView, context: Context) {
        view.show(image, showsHDR: context.environment.viewsFullHDR)
    }

    static func dismantleNSView(_ view: FittedPictureLayerView, coordinator _: ()) {
        view.show(nil, showsHDR: false)
    }
}

final class FittedPictureLayerView: NSView {
    private var image: DisplayImage?
    private var showsHDR = false

    func show(_ image: DisplayImage?, showsHDR: Bool) {
        self.image = image
        self.showsHDR = showsHDR
        PictureLayer.show(image, on: self, showsHDR: showsHDR)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
        layer?.minificationFilter = .trilinear
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("FittedPictureLayerView is never decoded")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        PictureLayer.show(image, on: self, showsHDR: showsHDR)
    }

    /// The window moved to a screen of another scale or color space: it may reach further.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        PictureLayer.show(image, on: self, showsHDR: showsHDR)
    }

    /// Clicks and the context menu belong to what is around it.
    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }
}
