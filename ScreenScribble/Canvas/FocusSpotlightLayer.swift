import AppKit
import CoreGraphics
import QuartzCore

/// Pure geometric layout for the 5-layer GPU-only Focus spotlight cutout.
/// Surrounding the cursor's center cutout tile with 4 solid strips eliminates full-screen CPU rasterization.
struct FocusCutoutLayout: Equatable, Sendable {
    let centerTileFrame: CGRect
    let topStrip: CGRect
    let bottomStrip: CGRect
    let leftStrip: CGRect
    let rightStrip: CGRect

    /// Computes layout for the 5 layers.
    /// Pass `overlap > 0` (e.g. `2.0`) when using 100%-opaque sublayers with parent `allowsGroupOpacity = true`
    /// so adjacent strips and the center tile overlap seamlessly with zero subpixel grid lines on any display scale.
    static func compute(bounds: CGRect, center: CGPoint, radius: CGFloat, overlap: CGFloat = 0) -> FocusCutoutLayout {
        let cx = round(center.x)
        let cy = round(center.y)
        let r = max(1, round(radius))
        let pad = max(0, round(overlap))

        // Center tile is padded by `pad` on each side (filled 100% opaque outside radius `r`)
        let tileHalf = r + pad
        let tile = CGRect(x: cx - tileHalf, y: cy - tileHalf, width: tileHalf * 2, height: tileHalf * 2)

        let topY = max(bounds.minY, cy + r)
        let topH = max(0, bounds.maxY - topY)
        let topStrip = CGRect(x: bounds.minX, y: topY, width: bounds.width, height: topH)

        let bottomH = max(0, min(bounds.maxY, cy - r) - bounds.minY)
        let bottomStrip = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bottomH)

        let midMinY = max(bounds.minY, (cy - r) - pad)
        let midMaxY = min(bounds.maxY, (cy + r) + pad)
        let midH = max(0, midMaxY - midMinY)

        let leftW = max(0, min(bounds.maxX, cx - r) - bounds.minX)
        let leftStrip = CGRect(x: bounds.minX, y: midMinY, width: leftW, height: midH)

        let rightX = max(bounds.minX, cx + r)
        let rightW = max(0, bounds.maxX - rightX)
        let rightStrip = CGRect(x: rightX, y: midMinY, width: rightW, height: midH)

        return FocusCutoutLayout(
            centerTileFrame: tile,
            topStrip: topStrip,
            bottomStrip: bottomStrip,
            leftStrip: leftStrip,
            rightStrip: rightStrip
        )
    }
}

/// Zero-offscreen-pass GPU Focus spotlight controller with a borderless, softly feathered circular cutout.
/// Uses `allowsGroupOpacity = false` and `opacity = 1.0` on the full-screen parent so WindowServer
/// composites the 5 exact integer-snapped, non-overlapping sublayers directly without allocating a
/// full-screen Retina offscreen FBO on every mouse move (preventing OBS ScreenCaptureKit frame drops).
@MainActor
final class FocusSpotlightLayer: CALayer {
    /// Solid outer rim baked into the cutout tile beyond `radius` so texture edges are 100% uniform
    /// dim color matching the 4 adjacent strips, with zero overlap and zero subpixel seams.
    static let solidRimPadding: CGFloat = 4.0

    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private let topLayer = CALayer()
    private let bottomLayer = CALayer()
    private let leftLayer = CALayer()
    private let rightLayer = CALayer()
    private let cutoutTileLayer = CALayer()

    private var cachedRadius: CGFloat = 0
    private var cachedScale: CGFloat = 0
    private var cachedDimAlphaByte: Int = -1
    private var appliedCenter: CGPoint = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
    private var appliedRadius: CGFloat = 0
    private var appliedBounds: CGRect = .zero
    private var currentRadius: CGFloat = 135
    private var currentCenter: CGPoint = .zero
    private var currentDimOpacity: Double = 0.62
    private var isActive: Bool = false

    override init() {
        super.init()
        MainActor.assumeIsolated {
            setupLayers()
        }
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayers() {
        masksToBounds = true
        // Critical for OBS / ScreenCaptureKit performance: keep parent opacity = 1.0 and
        // allowsGroupOpacity = false so Core Animation never allocates a full-screen offscreen FBO.
        allowsGroupOpacity = false
        opacity = 1.0
        isHidden = true
        actions = Self.noActions

        for strip in [topLayer, bottomLayer, leftLayer, rightLayer] {
            strip.actions = Self.noActions
            strip.isOpaque = false
            addSublayer(strip)
        }

        cutoutTileLayer.actions = Self.noActions
        cutoutTileLayer.isOpaque = false
        cutoutTileLayer.contentsGravity = .resize
        cutoutTileLayer.magnificationFilter = .nearest
        cutoutTileLayer.minificationFilter = .nearest
        addSublayer(cutoutTileLayer)
    }

    func setActive(_ active: Bool, center: CGPoint, radius: CGFloat, dimOpacity: Double, scale: CGFloat) {
        if !active && !isActive && isHidden {
            return
        }
        isActive = active
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if active {
            currentCenter = center
            currentRadius = radius
            currentDimOpacity = dimOpacity
            rebuildAppearanceIfNeeded(radius: radius, dimOpacity: dimOpacity, scale: scale)
            applyLayoutIfNeeded(center: center, radius: radius, force: isHidden)
            isHidden = false
        } else {
            isHidden = true
            appliedCenter = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
        }
        CATransaction.commit()
    }

    func updateCursor(to center: CGPoint, radius: CGFloat, dimOpacity: Double, scale: CGFloat) {
        guard isActive else { return }
        let snappedCenter = CGPoint(x: round(center.x), y: round(center.y))
        let snappedRadius = max(1, round(radius))
        let alphaByte = Self.quantizedAlphaByte(dimOpacity)
        let effectiveScale = max(1, scale)

        // Skip redundant CATransaction + WindowServer IPC when nothing visually changed.
        if snappedCenter == appliedCenter,
           bounds == appliedBounds,
           snappedRadius == appliedRadius,
           snappedRadius == cachedRadius,
           alphaByte == cachedDimAlphaByte,
           effectiveScale == cachedScale {
            return
        }

        currentCenter = center
        currentRadius = radius
        currentDimOpacity = dimOpacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rebuildAppearanceIfNeeded(radius: radius, dimOpacity: dimOpacity, scale: scale)
        applyLayoutIfNeeded(center: center, radius: radius, force: false)
        CATransaction.commit()
    }

    func updateAppearance(radius: CGFloat, dimOpacity: Double, scale: CGFloat) {
        guard isActive else { return }
        currentRadius = radius
        currentDimOpacity = dimOpacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rebuildAppearanceIfNeeded(radius: radius, dimOpacity: dimOpacity, scale: scale)
        applyLayoutIfNeeded(center: currentCenter, radius: radius, force: false)
        CATransaction.commit()
    }

    func relayoutIfActive() {
        guard isActive else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyLayoutIfNeeded(center: currentCenter, radius: currentRadius, force: true)
        CATransaction.commit()
    }

    private func applyLayoutIfNeeded(center: CGPoint, radius: CGFloat, force: Bool) {
        let snappedCenter = CGPoint(x: round(center.x), y: round(center.y))
        let snappedRadius = max(1, round(radius))
        guard force || snappedCenter != appliedCenter || snappedRadius != appliedRadius || bounds != appliedBounds else {
            return
        }
        appliedCenter = snappedCenter
        appliedRadius = snappedRadius
        appliedBounds = bounds

        let tileRadius = snappedRadius + Self.solidRimPadding
        let layout = FocusCutoutLayout.compute(
            bounds: bounds,
            center: snappedCenter,
            radius: tileRadius,
            overlap: 0
        )

        updateStrip(topLayer, frame: layout.topStrip)
        updateStrip(bottomLayer, frame: layout.bottomStrip)
        updateStrip(leftLayer, frame: layout.leftStrip)
        updateStrip(rightLayer, frame: layout.rightStrip)
        if cutoutTileLayer.frame != layout.centerTileFrame {
            cutoutTileLayer.frame = layout.centerTileFrame
        }
    }

    private func updateStrip(_ strip: CALayer, frame: CGRect) {
        let empty = frame.width <= 0 || frame.height <= 0
        if strip.isHidden != empty {
            strip.isHidden = empty
        }
        if !empty && strip.frame != frame {
            strip.frame = frame
        }
    }

    private static func quantizedAlphaByte(_ dimOpacity: Double) -> Int {
        Int((min(max(dimOpacity, 0.0), 1.0) * 255.0).rounded())
    }

    /// Rebuilds the cached cutout tile & strip colors ONLY when radius, dimOpacity, or backing scale changes
    /// (never during cursor movement). Quantizes alpha to an exact 8-bit byte so strips and tile match bit-for-bit.
    private func rebuildAppearanceIfNeeded(radius: CGFloat, dimOpacity: Double, scale: CGFloat) {
        let snappedRadius = max(1, round(radius))
        let effectiveScale = max(1, scale)
        let alphaByte = Self.quantizedAlphaByte(dimOpacity)
        guard snappedRadius != cachedRadius || effectiveScale != cachedScale || alphaByte != cachedDimAlphaByte else {
            return
        }

        cachedRadius = snappedRadius
        cachedScale = effectiveScale
        cachedDimAlphaByte = alphaByte

        let alpha = CGFloat(alphaByte) / 255.0
        let dimColor = CGColor(colorSpace: Self.sRGBColorSpace, components: [0.02, 0.03, 0.05, alpha])!

        for strip in [topLayer, bottomLayer, leftLayer, rightLayer] {
            strip.backgroundColor = dimColor
        }

        let tileHalf = snappedRadius + Self.solidRimPadding
        let tileSidePt = tileHalf * 2
        let pixelSide = max(2, Int(tileSidePt * effectiveScale))

        guard let ctx = CGContext(
            data: nil,
            width: pixelSide,
            height: pixelSide,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return
        }

        ctx.scaleBy(x: effectiveScale, y: effectiveScale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Draw a borderless, softly feathered cutout from alpha 0.0 -> `alpha` in sRGB,
        // leaving a 4pt uniform outer rim that matches the 4 strips bit-for-bit.
        let center = CGPoint(x: tileHalf, y: tileHalf)
        let featherWidth = min(14.0, max(4.0, snappedRadius * 0.12))
        let innerStop = max(0.0, (snappedRadius - featherWidth) / snappedRadius)
        let clearColor = CGColor(colorSpace: Self.sRGBColorSpace, components: [0.02, 0.03, 0.05, 0.0])!
        let midColor = CGColor(colorSpace: Self.sRGBColorSpace, components: [0.02, 0.03, 0.05, alpha * 0.5])!
        let midStop = (innerStop + 1.0) * 0.5

        if let gradient = CGGradient(
            colorsSpace: Self.sRGBColorSpace,
            colors: [clearColor, clearColor, midColor, dimColor] as CFArray,
            locations: [0.0, innerStop, midStop, 1.0]
        ) {
            ctx.drawRadialGradient(
                gradient,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: snappedRadius,
                options: [.drawsAfterEndLocation]
            )
        } else {
            ctx.setFillColor(dimColor)
            ctx.fill(CGRect(x: 0, y: 0, width: tileSidePt, height: tileSidePt))
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: CGRect(x: Self.solidRimPadding, y: Self.solidRimPadding, width: snappedRadius * 2, height: snappedRadius * 2))
            ctx.restoreGState()
        }

        cutoutTileLayer.contentsScale = effectiveScale
        cutoutTileLayer.contents = ctx.makeImage()
    }

    private static let noActions: [String: CAAction] = [
        "frame": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "contents": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "backgroundColor": NSNull(),
        "onOrderIn": NSNull(),
        "onOrderOut": NSNull()
    ]
}
