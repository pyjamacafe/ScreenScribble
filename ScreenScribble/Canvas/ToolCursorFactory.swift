import AppKit
import CoreGraphics

/// Cached, Retina-crisp custom cursor generator for Pen (color-matched macOS-style arrow)
/// and Sharpie (glowing dot matching the stroke diameter). Zero runtime allocation after first use.
@MainActor
enum ToolCursorFactory {
    private static var penCache: [PenColor: NSCursor] = [:]
    private static var sharpieCache: [String: NSCursor] = [:]

    static func cursor(for state: SessionState) -> NSCursor {
        switch state.activeTool {
        case .pen:
            return penCursor(color: state.penColor, width: state.penWidth)
        case .sharpie:
            return sharpieCursor(color: state.sharpieColor)
        case .eraser:
            return .disappearingItem
        case .focus:
            return .arrow
        }
    }

    static func penCursor(color: PenColor, width: PenWidth) -> NSCursor {
        if let cached = penCache[color] {
            return cached
        }

        let hotSpot = NSCursor.arrow.hotSpot
        let canvasSize = NSSize(width: max(hotSpot.x + 22, 28), height: max(hotSpot.y + 24, 28))

        let image = NSImage(size: canvasSize, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            // Classic macOS pointer geometry anchored with its tip at `hotSpot`.
            let ox = hotSpot.x
            let oy = hotSpot.y
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: ox, y: oy))
            arrow.line(to: NSPoint(x: ox, y: oy + 16.5))
            arrow.line(to: NSPoint(x: ox + 4.1, y: oy + 12.6))
            arrow.line(to: NSPoint(x: ox + 6.8, y: oy + 18.2))
            arrow.line(to: NSPoint(x: ox + 9.1, y: oy + 17.1))
            arrow.line(to: NSPoint(x: ox + 6.4, y: oy + 11.6))
            arrow.line(to: NSPoint(x: ox + 11.8, y: oy + 11.6))
            arrow.close()

            let outlineColor: NSColor = (color == .white)
                ? NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 0.95)
                : NSColor.white.withAlphaComponent(0.98)

            // 1. Subtle drop shadow + high-contrast outer border (drawn beneath the fill).
            ctx.saveGState()
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: -1.1)
            shadow.shadowBlurRadius = 1.8
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
            shadow.set()

            arrow.lineWidth = 2.6
            arrow.lineJoinStyle = .round
            arrow.lineCapStyle = .round
            outlineColor.setStroke()
            arrow.stroke()
            ctx.restoreGState()

            // 2. Crisp active pen-color fill on top.
            color.nsColor.setFill()
            arrow.fill()

            return true
        }

        let cursor = NSCursor(image: image, hotSpot: hotSpot)
        penCache[color] = cursor
        return cursor
    }

    static func sharpieCursor(color: SharpieColor) -> NSCursor {
        let key = color.rawValue
        if let cached = sharpieCache[key] {
            return cached
        }

        let canvasSide: CGFloat = 28.0
        let center = CGPoint(x: canvasSide * 0.5, y: canvasSide * 0.5)
        let strokeDiameter = SharpieStrokeLayer.baseLineWidth
        let coreDiameter = max(2.0, strokeDiameter * 0.42)
        let glowRadius: CGFloat = 11.5

        let image = NSImage(size: NSSize(width: canvasSide, height: canvasSide), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let baseColor = color.cgColor

            // 1. Soft radial outer glow matching Sharpie's luminous shadow halo.
            let glowStart = baseColor.copy(alpha: 0.60) ?? baseColor
            let glowMid = baseColor.copy(alpha: 0.25) ?? baseColor
            let glowEnd = baseColor.copy(alpha: 0.0) ?? baseColor
            if let gradient = CGGradient(
                colorsSpace: colorSpace,
                colors: [glowStart, glowMid, glowEnd] as CFArray,
                locations: [0.0, 0.45, 1.0]
            ) {
                ctx.drawRadialGradient(
                    gradient,
                    startCenter: center,
                    startRadius: strokeDiameter * 0.35,
                    endCenter: center,
                    endRadius: glowRadius,
                    options: []
                )
            }

            // 2. Vibrant dot matching exact Sharpie stroke diameter.
            let beamRect = CGRect(
                x: center.x - strokeDiameter * 0.5,
                y: center.y - strokeDiameter * 0.5,
                width: strokeDiameter,
                height: strokeDiameter
            )
            ctx.setFillColor(baseColor.copy(alpha: 0.95) ?? baseColor)
            ctx.fillEllipse(in: beamRect)

            // 3. White-hot center core.
            let coreRect = CGRect(
                x: center.x - coreDiameter * 0.5,
                y: center.y - coreDiameter * 0.5,
                width: coreDiameter,
                height: coreDiameter
            )
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
            ctx.fillEllipse(in: coreRect)

            return true
        }

        let cursor = NSCursor(image: image, hotSpot: NSPoint(x: center.x, y: center.y))
        sharpieCache[key] = cursor
        return cursor
    }
}
