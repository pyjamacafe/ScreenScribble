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

/// Partial-dirty-rect GPU/CoreGraphics Focus spotlight layer with a borderless, softly feathered cutout.
///
/// Why a single `CABackingStore` layer with `setNeedsDisplay(dirtyRect)` instead of 5 resizing `CALayer`s:
/// - Resizing 4 full-width/height strip sublayers on every mouse move marks 100% of the display dirty in
///   WindowServer, forcing Sidecar (iPad H.265 stream) and OBS (ScreenCaptureKit) to re-capture and encode
///   the entire screen on every move — choking hover rate from 60Hz down to ~12Hz and dropping OBS frames.
/// - With a single `CABackingStore` layer (`allowsGroupOpacity = false`, `opacity = 1.0`, `RGBA8Uint`),
///   moving the cursor only invalidates `oldTileRect ∪ newTileRect` (~8–10% of the display) and stamps a
///   pre-rendered `CGImage` cutout in ~0.06ms, leaving ~90% of the display completely untouched in WindowServer.
@MainActor
final class FocusSpotlightLayer: CALayer {
    /// Solid outer rim baked into the cutout tile beyond `radius` so texture edges are 100% uniform dim color.
    static let solidRimPadding: CGFloat = 4.0

    private struct CutoutCacheKey: Equatable {
        let radius: CGFloat
        let alphaByte: Int
        let scale: CGFloat
    }

    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static var sharedCutoutKey: CutoutCacheKey?
    private static var sharedCutoutImage: CGImage?
    private static var sharedDimColor: CGColor?

    private var cachedCutoutImage: CGImage?
    private var cachedDimColor: CGColor?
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
    private var needsFullRedraw: Bool = true

    /// Exposed for unit testing & diagnostics: current integer-snapped cutout tile rect.
    var currentTileFrame: CGRect {
        guard isActive, appliedCenter.x.isFinite, appliedCenter.y.isFinite, appliedRadius > 0 else {
            return .zero
        }
        return Self.tileRect(center: appliedCenter, radius: appliedRadius)
    }

    /// Exposed for unit testing: rects invalidated on the most recent update.
    private(set) var lastInvalidatedRects: [CGRect] = []

    override init() {
        super.init()
        masksToBounds = true
        allowsGroupOpacity = false
        opacity = 1.0
        isOpaque = false
        drawsAsynchronously = false
        contentsFormat = .RGBA8Uint
        isHidden = true
        actions = Self.noActions
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Releases the pre-rendered Retina cutout tile from both this layer and the shared multi-display cache.
    func releaseCachedCutoutImage() {
        cachedCutoutImage = nil
        cachedDimColor = nil
        cachedRadius = 0
        cachedScale = 0
        cachedDimAlphaByte = -1
        Self.sharedCutoutKey = nil
        Self.sharedCutoutImage = nil
        Self.sharedDimColor = nil
    }

    func setActive(_ active: Bool, center: CGPoint, radius: CGFloat, dimOpacity: Double, scale: CGFloat) {
        if !active && !isActive && isHidden {
            return
        }
        if active {
            guard center.x.isFinite, center.y.isFinite, radius.isFinite, scale.isFinite else {
                return
            }
        }
        isActive = active
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if active {
            let safeDimOpacity = dimOpacity.isFinite ? dimOpacity : currentDimOpacity
            let snappedCenter = CGPoint(x: round(center.x), y: round(center.y))
            let snappedRadius = max(1, round(radius))
            let effectiveScale = max(1, scale)
            currentCenter = center
            currentRadius = radius
            currentDimOpacity = safeDimOpacity
            contentsScale = effectiveScale
            rebuildAppearanceIfNeeded(radius: snappedRadius, dimOpacity: safeDimOpacity, scale: effectiveScale)
            appliedCenter = snappedCenter
            appliedRadius = snappedRadius
            appliedBounds = bounds
            needsFullRedraw = true
            isHidden = false
            invalidateFullBounds()
        } else {
            isHidden = true
            contents = nil
            appliedCenter = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
            appliedRadius = 0
            needsFullRedraw = true
            lastInvalidatedRects = []
        }
        CATransaction.commit()
    }

    func updateCursor(to center: CGPoint, radius: CGFloat, dimOpacity: Double, scale: CGFloat) {
        guard isActive, center.x.isFinite, center.y.isFinite, radius.isFinite, scale.isFinite else { return }
        let safeDimOpacity = dimOpacity.isFinite ? dimOpacity : currentDimOpacity
        let snappedCenter = CGPoint(x: round(center.x), y: round(center.y))
        let snappedRadius = max(1, round(radius))
        let alphaByte = Self.quantizedAlphaByte(safeDimOpacity)
        let effectiveScale = max(1, scale)

        // Skip redundant commits when nothing visually changed.
        if !needsFullRedraw,
           cachedCutoutImage != nil,
           snappedCenter == appliedCenter,
           snappedRadius == appliedRadius,
           bounds == appliedBounds,
           alphaByte == cachedDimAlphaByte,
           effectiveScale == cachedScale {
            return
        }

        let prevCenter = appliedCenter
        let prevRadius = appliedRadius
        let appearanceRequiresFullRedraw = needsFullRedraw
            || cachedCutoutImage == nil
            || alphaByte != cachedDimAlphaByte
            || effectiveScale != cachedScale
            || bounds != appliedBounds
            || !prevCenter.x.isFinite
            || !prevCenter.y.isFinite
            || prevRadius <= 0

        currentCenter = center
        currentRadius = radius
        currentDimOpacity = safeDimOpacity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if contentsScale != effectiveScale {
            contentsScale = effectiveScale
        }
        rebuildAppearanceIfNeeded(radius: snappedRadius, dimOpacity: safeDimOpacity, scale: effectiveScale)
        appliedCenter = snappedCenter
        appliedRadius = snappedRadius
        appliedBounds = bounds

        if appearanceRequiresFullRedraw {
            needsFullRedraw = true
            invalidateFullBounds()
        } else {
            let oldRect = Self.tileRect(center: prevCenter, radius: prevRadius).insetBy(dx: -1, dy: -1)
            let newRect = Self.tileRect(center: snappedCenter, radius: snappedRadius).insetBy(dx: -1, dy: -1)
            invalidateDirtySpotlightRegion(oldRect: oldRect, newRect: newRect)
        }
        CATransaction.commit()
    }

    func updateAppearance(radius: CGFloat, dimOpacity: Double, scale: CGFloat) {
        guard isActive else { return }
        updateCursor(to: currentCenter, radius: radius, dimOpacity: dimOpacity, scale: scale)
    }

    func relayoutIfActive() {
        guard isActive else { return }
        guard bounds != appliedBounds || needsFullRedraw else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        appliedBounds = bounds
        needsFullRedraw = true
        invalidateFullBounds()
        CATransaction.commit()
    }

    override nonisolated func draw(in ctx: CGContext) {
        nonisolated(unsafe) let layer = self
        nonisolated(unsafe) let context = ctx
        MainActor.assumeIsolated {
            layer.drawSpotlight(in: context)
        }
    }

    private func drawSpotlight(in ctx: CGContext) {
        guard isActive else { return }

        let dirty = ctx.boundingBoxOfClipPath
        guard !dirty.isEmpty else { return }
        needsFullRedraw = false

        ctx.saveGState()
        ctx.setBlendMode(.copy)
        let dimColor = cachedDimColor ?? CGColor(srgbRed: 0.02, green: 0.03, blue: 0.05, alpha: 0.62)
        ctx.setFillColor(dimColor)
        ctx.fill(dirty)

        let tileRect = currentTileFrame
        if !tileRect.isEmpty, dirty.intersects(tileRect), let image = cachedCutoutImage {
            ctx.interpolationQuality = .none
            ctx.draw(image, in: tileRect)
        }
        ctx.restoreGState()
    }

    // MARK: - Helpers

    private func invalidateFullBounds() {
        lastInvalidatedRects = bounds.isEmpty ? [] : [bounds]
        setNeedsDisplay()
    }

    private func invalidateDirtySpotlightRegion(oldRect: CGRect, newRect: CGRect) {
        if oldRect.intersects(newRect) {
            let dirty = oldRect.union(newRect).intersection(bounds)
            if !dirty.isEmpty {
                lastInvalidatedRects = [dirty]
                setNeedsDisplay(dirty)
            } else {
                lastInvalidatedRects = []
            }
        } else {
            var rects: [CGRect] = []
            let a = oldRect.intersection(bounds)
            let b = newRect.intersection(bounds)
            if !a.isEmpty {
                rects.append(a)
                setNeedsDisplay(a)
            }
            if !b.isEmpty {
                rects.append(b)
                setNeedsDisplay(b)
            }
            lastInvalidatedRects = rects
        }
    }

    private static func tileRect(center: CGPoint, radius: CGFloat) -> CGRect {
        guard center.x.isFinite, center.y.isFinite, radius.isFinite else { return .zero }
        let half = max(1, round(radius)) + solidRimPadding
        return CGRect(
            x: round(center.x) - half,
            y: round(center.y) - half,
            width: half * 2,
            height: half * 2
        )
    }

    private static func quantizedAlphaByte(_ dimOpacity: Double) -> Int {
        let sanitized = dimOpacity.isFinite ? dimOpacity : 0.62
        return Int((min(max(sanitized, 0.0), 1.0) * 255.0).rounded())
    }

    /// Rebuilds the cached cutout `CGImage` & dim color ONLY when radius, dimOpacity, or backing scale changes
    /// (never during cursor movement). Quantizes alpha to an exact 8-bit byte so background and tile match bit-for-bit.
    private func rebuildAppearanceIfNeeded(radius: CGFloat, dimOpacity: Double, scale: CGFloat) {
        guard radius.isFinite, scale.isFinite else { return }
        let snappedRadius = max(1, round(radius))
        let effectiveScale = max(1, scale)
        let alphaByte = Self.quantizedAlphaByte(dimOpacity)
        guard snappedRadius != cachedRadius
            || effectiveScale != cachedScale
            || alphaByte != cachedDimAlphaByte
            || cachedCutoutImage == nil else {
            return
        }

        let cacheKey = CutoutCacheKey(radius: snappedRadius, alphaByte: alphaByte, scale: effectiveScale)
        if Self.sharedCutoutKey == cacheKey,
           let sharedImage = Self.sharedCutoutImage,
           let sharedDim = Self.sharedDimColor {
            cachedCutoutImage = sharedImage
            cachedDimColor = sharedDim
            cachedRadius = snappedRadius
            cachedScale = effectiveScale
            cachedDimAlphaByte = alphaByte
            return
        }

        let alpha = CGFloat(alphaByte) / 255.0
        let dimColor = CGColor(srgbRed: 0.02, green: 0.03, blue: 0.05, alpha: alpha)
        cachedDimColor = dimColor

        let tileHalf = snappedRadius + Self.solidRimPadding
        let tileSidePt = tileHalf * 2
        let rawPixelSide = tileSidePt * effectiveScale
        guard tileSidePt.isFinite, rawPixelSide.isFinite, rawPixelSide <= CGFloat(Int32.max) else {
            cachedCutoutImage = nil
            cachedRadius = 0
            cachedScale = 0
            cachedDimAlphaByte = -1
            return
        }
        let pixelSide = max(2, Int(rawPixelSide))

        guard let ctx = CGContext(
            data: nil,
            width: pixelSide,
            height: pixelSide,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            cachedCutoutImage = nil
            cachedRadius = 0
            cachedScale = 0
            cachedDimAlphaByte = -1
            return
        }

        ctx.scaleBy(x: effectiveScale, y: effectiveScale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Draw a borderless, softly feathered cutout from alpha 0.0 -> `alpha` in sRGB,
        // leaving a 4pt uniform outer rim that matches `cachedDimColor` bit-for-bit.
        let center = CGPoint(x: tileHalf, y: tileHalf)
        let featherWidth = min(14.0, max(4.0, snappedRadius * 0.12))
        let innerStop = max(0.0, (snappedRadius - featherWidth) / snappedRadius)
        let clearColor = CGColor(srgbRed: 0.02, green: 0.03, blue: 0.05, alpha: 0.0)
        let midColor = CGColor(srgbRed: 0.02, green: 0.03, blue: 0.05, alpha: alpha * 0.5)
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

        guard let image = ctx.makeImage() else {
            cachedCutoutImage = nil
            cachedRadius = 0
            cachedScale = 0
            cachedDimAlphaByte = -1
            return
        }

        cachedCutoutImage = image
        cachedRadius = snappedRadius
        cachedScale = effectiveScale
        cachedDimAlphaByte = alphaByte
        Self.sharedCutoutKey = cacheKey
        Self.sharedCutoutImage = image
        Self.sharedDimColor = dimColor
    }

    nonisolated(unsafe) private static let noActions: [String: CAAction] = [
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
