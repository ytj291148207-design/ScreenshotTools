import UIKit
import CoreGraphics

/// Drawing for the highlight (spotlight) tool: the area inside the rounded rectangle stays bright, everything
/// else is dimmed by `strength`.
enum SpotlightDrawing {
    /// Even-odd path in the item's local space: the whole canvas plus the rounded highlight window.
    static func path(content: SpotlightContent, cornerRadius: CGFloat, canvas: CGRect) -> CGPath {
        let box = content.box
        let frame = box.frame
        let corners = [
            CGPoint(x: canvas.minX, y: canvas.minY),
            CGPoint(x: canvas.maxX, y: canvas.minY),
            CGPoint(x: canvas.maxX, y: canvas.maxY),
            CGPoint(x: canvas.minX, y: canvas.maxY),
        ].map { point -> CGPoint in
            let q = box.toLocal(point)
            return CGPoint(x: q.x - frame.minX, y: q.y - frame.minY)
        }
        let path = CGMutablePath()
        path.move(to: corners[0])
        path.addLine(to: corners[1])
        path.addLine(to: corners[2])
        path.addLine(to: corners[3])
        path.closeSubpath()
        let local = CGRect(origin: .zero, size: frame.size)
        let radius = max(0, min(cornerRadius, min(local.width, local.height) / 2))
        path.addRoundedRect(in: local, cornerWidth: radius, cornerHeight: radius)
        return path
    }

    static func fillColor(strength: CGFloat) -> CGColor {
        UIColor.black.withAlphaComponent(min(max(strength, 0), 1)).cgColor
    }

    /// Draws the dimming layer. The context is already in the item's local coordinates.
    static func draw(content: SpotlightContent, cornerRadius: CGFloat, canvas: CGRect, in ctx: CGContext) {
        let path = path(content: content, cornerRadius: cornerRadius, canvas: canvas)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(fillColor(strength: content.strength))
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
    }
}

/// On-screen view for a spotlight item.
final class SpotlightItemView: ItemView {
    override class var layerClass: AnyClass { CAShapeLayer.self }
    private var shapeLayer: CAShapeLayer { layer as! CAShapeLayer }

    override func update(item: MarkupItem, in document: MarkupDocument, context: ItemViewContext) {
        guard case .spotlight(let content) = item.content else { return }
        applyBox(content.box)
        let canvas = document.policy.canvasRect ?? content.box.boundingRect
        shapeLayer.path = SpotlightDrawing.path(content: content, cornerRadius: item.style.cornerRadius, canvas: canvas)
        shapeLayer.fillRule = .evenOdd
        shapeLayer.strokeColor = nil
        shapeLayer.lineWidth = 0
        shapeLayer.fillColor = SpotlightDrawing.fillColor(strength: content.strength)
        applyCommonStyle(item.style)
    }
}
