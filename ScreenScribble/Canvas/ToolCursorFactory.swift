import AppKit
import CoreGraphics

/// Cached, Retina-crisp custom cursor generator for Pen (color-matched macOS-style arrow)
/// and Sharpie (glowing dot matching the stroke diameter). Zero runtime allocation after first use.
@MainActor
enum ToolCursorFactory {
    private static let penCache: NSCache<NSString, NSCursor> = {
        let cache = NSCache<NSString, NSCursor>()
        cache.countLimit = 64
        return cache
    }()
    private static let sharpieCache: NSCache<NSString, NSCursor> = {
        let cache = NSCache<NSString, NSCursor>()
        cache.countLimit = 64
        return cache
    }()
    private static var twinCursors: [ObjectIdentifier: NSCursor] = [:]
    private static let fallbackSRGBBlack = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    nonisolated private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func cursor(for state: SessionState) -> NSCursor {
        switch state.activeTool {
        case .pen, .fill:
            return penCursor(nsColor: state.activePenNSColor)
        case .sharpie:
            return sharpieCursor(nsColor: state.activeSharpieNSColor)
        case .eraser:
            return .disappearingItem
        case .select:
            return .crosshair
        case .focus:
            return .arrow
        }
    }

    /// Returns a cached secondary `NSCursor` sharing the exact same image & hotspot as `cursor`,
    /// allowing `forceApply(_:)` to bypass AppKit's in-process `sCurrentCursor == self` cache when
    /// another app or WindowServer overwrote the hardware cursor while ScreenScribble is inactive.
    static func twinCursor(for cursor: NSCursor) -> NSCursor {
        let image = cursor.image
        guard image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0 else {
            return cursor
        }
        let key = ObjectIdentifier(cursor)
        if let existing = twinCursors[key] {
            return existing
        }
        if twinCursors.count > 128 {
            twinCursors.removeAll(keepingCapacity: true)
        }
        let twin = NSCursor(image: image, hotSpot: cursor.hotSpot)
        twinCursors[key] = twin
        return twin
    }

    /// Forces WindowServer to apply `cursor` even when AppKit's in-process `NSCursor.current`
    /// already points to `cursor` (which happens after another app or Menu Bar resets the cursor).
    static func forceApply(_ cursor: NSCursor) {
        if NSCursor.current === cursor {
            twinCursor(for: cursor).set()
        } else {
            cursor.set()
        }
    }

    static func penCursor(color: PenColor, width: PenWidth) -> NSCursor {
        penCursor(nsColor: color.nsColor)
    }

    static func penCursor(nsColor: NSColor) -> NSCursor {
        let srgb = (nsColor.usingColorSpace(.sRGB) ?? fallbackSRGBBlack).withAlphaComponent(1.0)
        let key = String(format: "%.3f_%.3f_%.3f", srgb.redComponent, srgb.greenComponent, srgb.blueComponent) as NSString
        if let cached = penCache.object(forKey: key) {
            return cached
        }

        let arrow = NSCursor.arrow
        let arrowImage = arrow.image
        let hotSpot = arrow.hotSpot

        guard let recolored = recolorNativeArrowImage(arrowImage, fillNS: srgb) else {
            // Never poison `penCache` with the default arrow if WindowServer image data isn't ready yet.
            return arrow
        }

        let cursor = NSCursor(image: recolored, hotSpot: hotSpot)
        penCache.setObject(cursor, forKey: key)
        return cursor
    }

    /// Recolors the dark interior fill of the system's native `NSCursor.arrow.image` to `fillNS`
    /// while preserving its exact native size, silhouette, hotspot, Retina anti-aliasing, and drop shadow.
    private static func recolorNativeArrowImage(_ source: NSImage, fillNS: NSColor) -> NSImage? {
        let size = source.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }

        let scale: CGFloat = 2.0
        let pixelW = max(1, Int((size.width * scale).rounded()))
        let pixelH = max(1, Int((size.height * scale).rounded()))

        let srgbFill = (fillNS.usingColorSpace(.sRGB) ?? fallbackSRGBBlack).withAlphaComponent(1.0)
        let fr = Double(srgbFill.redComponent)
        let fg = Double(srgbFill.greenComponent)
        let fb = Double(srgbFill.blueComponent)
        let fillLum = 0.2126 * fr + 0.7152 * fg + 0.0722 * fb
        // Use a dark charcoal outline for very light board swatches (e.g. Chalk White / Lemon) so the
        // colored cursor stays clearly visible on light content; keep crisp white border for all other colors.
        let (br, bg, bb): (Double, Double, Double) = (fillLum > 0.82)
            ? (0.12, 0.12, 0.14)
            : (1.0, 1.0, 1.0)

        var pixels = [UInt8](repeating: 0, count: pixelW * pixelH * 4)
        let cgImage: CGImage? = pixels.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: pixelW,
                      height: pixelH,
                      bitsPerComponent: 8,
                      bytesPerRow: pixelW * 4,
                      space: Self.sRGBColorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return nil
            }

            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            ctx.scaleBy(x: scale, y: scale)
            source.draw(
                in: NSRect(origin: .zero, size: size),
                from: .zero,
                operation: .copy,
                fraction: 1.0
            )
            NSGraphicsContext.restoreGraphicsState()

            let bytes = rawBuf.bindMemory(to: UInt8.self)
            for i in stride(from: 0, to: bytes.count, by: 4) {
                let aByte = bytes[i + 3]
                guard aByte >= 180 else { continue } // Keep transparent background & soft outer drop shadow untouched

                let a = Double(aByte) / 255.0
                let r = min(1.0, (Double(bytes[i]) / 255.0) / a)
                let g = min(1.0, (Double(bytes[i + 1]) / 255.0) / a)
                let b = min(1.0, (Double(bytes[i + 2]) / 255.0) / a)

                // Native arrow maps interior fill -> lum ≈ 0.0 and white outline -> lum ≈ 1.0.
                // Linearly blending between `fill` and `border` by luminance preserves exact Retina anti-aliasing.
                let lum = min(1.0, max(0.0, 0.2126 * r + 0.7152 * g + 0.0722 * b))
                let outR = fr * (1.0 - lum) + br * lum
                let outG = fg * (1.0 - lum) + bg * lum
                let outB = fb * (1.0 - lum) + bb * lum

                bytes[i] = UInt8(min(255, max(0, (outR * a * 255.0).rounded())))
                bytes[i + 1] = UInt8(min(255, max(0, (outG * a * 255.0).rounded())))
                bytes[i + 2] = UInt8(min(255, max(0, (outB * a * 255.0).rounded())))
            }

            return ctx.makeImage()
        }

        guard let cgImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = size
        let result = NSImage(size: size)
        result.addRepresentation(rep)
        return result
    }

    static func sharpieCursor(color: SharpieColor) -> NSCursor {
        sharpieCursor(nsColor: color.nsColor)
    }

    static func sharpieCursor(nsColor: NSColor) -> NSCursor {
        let opaqueSRGB = (nsColor.usingColorSpace(.sRGB) ?? fallbackSRGBBlack).withAlphaComponent(1.0)
        let key = String(format: "%.3f_%.3f_%.3f", opaqueSRGB.redComponent, opaqueSRGB.greenComponent, opaqueSRGB.blueComponent) as NSString
        if let cached = sharpieCache.object(forKey: key) {
            return cached
        }

        let canvasSide: CGFloat = 28.0
        let center = CGPoint(x: canvasSide * 0.5, y: canvasSide * 0.5)
        let strokeDiameter = SharpieStrokeLayer.baseLineWidth
        let coreDiameter = max(2.0, strokeDiameter * 0.42)
        let glowRadius: CGFloat = 11.5
        let colorSpace = Self.sRGBColorSpace
        let baseColor = opaqueSRGB.cgColor

        let image = NSImage(size: NSSize(width: canvasSide, height: canvasSide), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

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
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
            ctx.fillEllipse(in: coreRect)

            return true
        }

        let cursor = NSCursor(image: image, hotSpot: NSPoint(x: center.x, y: center.y))
        sharpieCache.setObject(cursor, forKey: key)
        return cursor
    }
}
