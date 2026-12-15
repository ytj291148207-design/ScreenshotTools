import UIKit
import CoreGraphics

/// Shared drawing for the mosaic and magnifier tools. Both sample pixels from the document's background photo,
/// so the export renderer and the on-screen views produce the same picture.
enum MosaicMagnifierDrawing {
    /// Maps canvas coordinates to the pixels of the background photo.
    struct Mapping {
        let image: CGImage
        /// Background photo box frame, in canvas coordinates.
        let frame: CGRect

        var scaleX: CGFloat { CGFloat(image.width) / max(frame.width, 1) }
        var scaleY: CGFloat { CGFloat(image.height) / max(frame.height, 1) }

        func crop(canvasRect: CGRect) -> CGImage? {
            let r = CGRect(x: (canvasRect.minX - frame.minX) * scaleX,
                           y: (canvasRect.minY - frame.minY) * scaleY,
                           width: canvasRect.width * scaleX,
                           height: canvasRect.height * scaleY)
            let bounds = CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height))
            let clipped = r.intersection(bounds)
            guard clipped.width >= 1, clipped.height >= 1 else { return nil }
            return image.cropping(to: clipped.integral)
        }
    }

    /// Draws a pixelated rectangle. The context is in item-local coordinates (origin at the frame's top-left).
    static func drawMosaic(in ctx: CGContext, itemFrame: CGRect, blockSize: CGFloat, mapping: Mapping) {
        let visible = itemFrame.intersection(mapping.frame)
        guard visible.width >= 1, visible.height >= 1, let cropped = mapping.crop(canvasRect: visible) else { return }
        let localRect = CGRect(x: visible.minX - itemFrame.minX, y: visible.minY - itemFrame.minY,
                               width: visible.width, height: visible.height)
        let block = max(blockSize, 2)
        let cols = max(1, Int((localRect.width / block).rounded(.up)))
        let rows = max(1, Int((localRect.height / block).rounded(.up)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let small = CGContext(data: nil, width: cols, height: rows, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        small.interpolationQuality = .none
        small.draw(cropped, in: CGRect(x: 0, y: 0, width: cols, height: rows))
        guard let smallImage = small.makeImage() else { return }
        ctx.saveGState()
        ctx.interpolationQuality = .none
        UIImage(cgImage: smallImage).draw(in: localRect)
        ctx.restoreGState()
    }

    /// Draws a circular zoomed-in view of the photo centered on the item's center, with an optional border.
    static func drawMagnifier(in ctx: CGContext, itemFrame: CGRect, zoom: CGFloat, style: ItemStyle, mapping: Mapping) {
        let local = CGRect(origin: .zero, size: itemFrame.size)
        let diameter = min(local.width, local.height)
        guard diameter > 4 else { return }
        let circle = CGRect(x: local.midX - diameter / 2, y: local.midY - diameter / 2, width: diameter, height: diameter)
        let sourceSide = diameter / max(zoom, 1.05)
        let center = CGPoint(x: itemFrame.midX, y: itemFrame.midY)
        let sourceRect = CGRect(x: center.x - sourceSide / 2, y: center.y - sourceSide / 2,
                                width: sourceSide, height: sourceSide)
        if let cropped = mapping.crop(canvasRect: sourceRect) {
            ctx.saveGState()
            ctx.addEllipse(in: circle)
            ctx.clip()
            UIImage(cgImage: cropped).draw(in: circle)
            ctx.restoreGState()
        }
        if let stroke = style.strokeColor, style.lineWidth > 0 {
            ctx.saveGState()
            ctx.setStrokeColor(stroke.cgColor)
            ctx.setLineWidth(style.lineWidth)
            ctx.strokeEllipse(in: circle.insetBy(dx: style.lineWidth / 2, dy: style.lineWidth / 2))
            ctx.restoreGState()
        }
    }
}

/// A view that draws from the document's background photo: used by mosaic and magnifier items.
class BackgroundSamplingItemView: ItemView {
    private var backgroundImage: CGImage?
    private var backgroundFrame: CGRect = .zero
    private var loadedKey: String?

    override init(itemID: UUID) {
        super.init(itemID: itemID)
        contentMode = .redraw
        isOpaque = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func loadBackground(in document: MarkupDocument, context: ItemViewContext) {
        guard let bg = document.backgroundItem?.imageContent, let url = context.assetURL(bg.assetID) else { return }
        backgroundFrame = bg.box.frame
        let maxPixel = min(context.displayImageMaxPixel, max(bg.pixelSize.width, bg.pixelSize.height))
        let key = "\(url.path)#\(Int(maxPixel))"
        if key == loadedKey, backgroundImage != nil { return }
        loadedKey = key
        if let cached = ImageCache.shared.cachedImage(for: url, maxPixelSize: maxPixel) {
            backgroundImage = cached.cgImage
            return
        }
        ImageCache.shared.loadImage(for: url, maxPixelSize: maxPixel) { [weak self] image in
            guard let self, self.loadedKey == key else { return }
            self.backgroundImage = image?.cgImage
            self.setNeedsDisplay()
        }
    }

    func backgroundMapping() -> MosaicMagnifierDrawing.Mapping? {
        guard let backgroundImage else { return nil }
        return MosaicMagnifierDrawing.Mapping(image: backgroundImage, frame: backgroundFrame)
    }

    override func updateRenderScale(_ scale: CGFloat) {
        let area = max(bounds.width * bounds.height, 1)
        let cap = sqrt(4_000_000 / area)
        let target = min(max(scale, 1), max(cap, 1))
        if abs(contentScaleFactor - target) > 0.01 {
            contentScaleFactor = target
            setNeedsDisplay()
        }
    }
}

final class MosaicItemView: BackgroundSamplingItemView {
    private var content: MosaicContent?

    override func update(item: MarkupItem, in document: MarkupDocument, context: ItemViewContext) {
        guard case .mosaic(let content) = item.content else { return }
        self.content = content
        applyBox(content.box)
        loadBackground(in: document, context: context)
        applyCommonStyle(item.style)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), let content, let mapping = backgroundMapping() else { return }
        MosaicMagnifierDrawing.drawMosaic(in: ctx, itemFrame: content.box.frame, blockSize: content.blockSize, mapping: mapping)
    }
}

final class MagnifierItemView: BackgroundSamplingItemView {
    private var content: MagnifierContent?
    private var style: ItemStyle = ItemStyle()

    override func update(item: MarkupItem, in document: MarkupDocument, context: ItemViewContext) {
        guard case .magnifier(let content) = item.content else { return }
        self.content = content
        self.style = item.style
        applyBox(content.box)
        loadBackground(in: document, context: context)
        applyCommonStyle(item.style)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), let content, let mapping = backgroundMapping() else { return }
        MosaicMagnifierDrawing.drawMagnifier(in: ctx, itemFrame: content.box.frame, zoom: content.zoom, style: style, mapping: mapping)
    }
}
