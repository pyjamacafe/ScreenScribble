import AppKit
import CoreGraphics
import Foundation

// MARK: - Camera Appearance & Behavior Enums

enum CameraShape: String, CaseIterable, Identifiable, Codable, Sendable {
    case roundedRect
    case circle
    case squircle

    var id: String { rawValue }

    var title: String {
        switch self {
        case .roundedRect: return "Rounded"
        case .circle: return "Circle"
        case .squircle: return "Squircle"
        }
    }

    var symbolName: String {
        switch self {
        case .roundedRect: return "rectangle.roundedtop"
        case .circle: return "circle"
        case .squircle: return "app"
        }
    }
}

enum CameraOrientation: String, CaseIterable, Identifiable, Codable, Sendable {
    case landscape
    case portrait

    var id: String { rawValue }

    var title: String {
        switch self {
        case .landscape: return "Landscape"
        case .portrait: return "Portrait"
        }
    }
}

enum CameraAspectRatio: String, CaseIterable, Identifiable, Codable, Sendable {
    case ratio16x9
    case ratio7x5
    case ratio4x3
    case ratio1x1
    case ratio9x16
    case ratio5x7
    case ratio3x4

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ratio16x9: return "16:9"
        case .ratio7x5: return "7:5"
        case .ratio4x3: return "4:3"
        case .ratio1x1: return "1:1"
        case .ratio9x16: return "9:16"
        case .ratio5x7: return "5:7"
        case .ratio3x4: return "3:4"
        }
    }

    var orientation: CameraOrientation {
        switch self {
        case .ratio16x9, .ratio7x5, .ratio4x3, .ratio1x1:
            return .landscape
        case .ratio9x16, .ratio5x7, .ratio3x4:
            return .portrait
        }
    }

    static func cases(for orientation: CameraOrientation) -> [CameraAspectRatio] {
        switch orientation {
        case .landscape:
            return [.ratio16x9, .ratio7x5, .ratio4x3, .ratio1x1]
        case .portrait:
            return [.ratio9x16, .ratio5x7, .ratio3x4, .ratio1x1]
        }
    }

    func flipped(to targetOrientation: CameraOrientation) -> CameraAspectRatio {
        switch targetOrientation {
        case .landscape:
            switch self {
            case .ratio9x16: return .ratio16x9
            case .ratio5x7: return .ratio7x5
            case .ratio3x4: return .ratio4x3
            default: return self
            }
        case .portrait:
            switch self {
            case .ratio16x9: return .ratio9x16
            case .ratio7x5: return .ratio5x7
            case .ratio4x3: return .ratio3x4
            default: return self
            }
        }
    }

    /// Width / height ratio.
    var ratio: CGFloat {
        switch self {
        case .ratio16x9: return 16.0 / 9.0
        case .ratio7x5: return 7.0 / 5.0
        case .ratio4x3: return 4.0 / 3.0
        case .ratio1x1: return 1.0
        case .ratio9x16: return 9.0 / 16.0
        case .ratio5x7: return 5.0 / 7.0
        case .ratio3x4: return 3.0 / 4.0
        }
    }

    /// Computes overlay window dimensions for a given base width and shape.
    /// Circle shape always enforces a 1:1 bounding box so the cutout stays circular.
    func size(forBaseWidth width: CGFloat, shape: CameraShape) -> CGSize {
        let clampedWidth = min(max(width, CameraDeviceProfile.widthRange.lowerBound), CameraDeviceProfile.widthRange.upperBound)
        if shape == .circle {
            let side = round(clampedWidth)
            return CGSize(width: side, height: side)
        }
        let height = round(clampedWidth / ratio)
        return CGSize(width: round(clampedWidth), height: max(100, height))
    }
}

enum CameraEdgeStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case feathered
    case clean

    var id: String { rawValue }

    var title: String {
        switch self {
        case .feathered: return "Feathered"
        case .clean: return "Clean"
        }
    }

    var subtitle: String {
        switch self {
        case .feathered: return "Softly fades edges into the desktop."
        case .clean: return "Sharp cutout with a subtle border and drop shadow."
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        switch raw {
        case "clean", "liquidGlass":
            self = .clean
        default:
            self = .feathered
        }
    }
}

enum CameraBackgroundMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case off
    case transparentCutout
    case blurredBackground

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .transparentCutout: return "Transparent Cutout"
        case .blurredBackground: return "Blurred Background"
        }
    }

    var description: String {
        switch self {
        case .off:
            return "Full camera feed with zero extra processing."
        case .transparentCutout:
            return "Uses Person Segmentation so only you float over your screen."
        case .blurredBackground:
            return "Uses Person Segmentation to keep you sharp with a softly blurred background."
        }
    }
}

enum CameraHoverBehavior: String, CaseIterable, Identifiable, Codable, Sendable {
    case fade
    case fadeAndBlur
    case fadeClickThrough
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fade: return "Fade"
        case .fadeAndBlur: return "Fade & Blur"
        case .fadeClickThrough: return "Click-Through"
        case .off: return "Off"
        }
    }

    var description: String {
        switch self {
        case .fade: return "Fades out when your cursor approaches. Always click-through — hold ⌥ Option to drag."
        case .fadeAndBlur: return "Fades and blurs on hover. Always click-through — hold ⌥ Option to drag."
        case .fadeClickThrough: return "Fades and passes clicks through to windows underneath. Hold ⌥ Option to drag."
        case .off: return "Stays fully opaque and click-through. Hold ⌥ Option to drag."
        }
    }
}

enum CameraSmartPosition: String, CaseIterable, Identifiable, Codable, Sendable {
    case bottomRight
    case bottomLeft
    case topLeft
    case topRight
    case centerLeft
    case centerRight
    case bottomCenter

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bottomRight: return "Bottom Right"
        case .bottomLeft: return "Bottom Left"
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        case .centerLeft: return "Center Left"
        case .centerRight: return "Center Right"
        case .bottomCenter: return "Bottom Center"
        }
    }

    /// Corner presets cycled by the Cycle Camera Corner shortcut.
    static let cornerCycleOrder: [CameraSmartPosition] = [.bottomRight, .bottomLeft, .topLeft, .topRight]

    var nextCorner: CameraSmartPosition {
        guard let idx = Self.cornerCycleOrder.firstIndex(of: self) else {
            return .bottomRight
        }
        return Self.cornerCycleOrder[(idx + 1) % Self.cornerCycleOrder.count]
    }

    /// Returns the anchored frame inside `visibleFrame` with the given inset margin.
    func frame(for size: CGSize, in visibleFrame: NSRect, margin: CGFloat = 24) -> NSRect {
        let clampedW = min(size.width, max(80, visibleFrame.width - margin * 2))
        let clampedH = min(size.height, max(80, visibleFrame.height - margin * 2))

        let x: CGFloat
        let y: CGFloat
        switch self {
        case .bottomRight:
            x = visibleFrame.maxX - clampedW - margin
            y = visibleFrame.minY + margin
        case .bottomLeft:
            x = visibleFrame.minX + margin
            y = visibleFrame.minY + margin
        case .topLeft:
            x = visibleFrame.minX + margin
            y = visibleFrame.maxY - clampedH - margin
        case .topRight:
            x = visibleFrame.maxX - clampedW - margin
            y = visibleFrame.maxY - clampedH - margin
        case .centerLeft:
            x = visibleFrame.minX + margin
            y = visibleFrame.midY - clampedH * 0.5
        case .centerRight:
            x = visibleFrame.maxX - clampedW - margin
            y = visibleFrame.midY - clampedH * 0.5
        case .bottomCenter:
            x = visibleFrame.midX - clampedW * 0.5
            y = visibleFrame.minY + margin
        }
        return NSRect(x: round(x), y: round(y), width: round(clampedW), height: round(clampedH))
    }

    /// Clamps a free-dragged origin within `visibleFrame` and magnetically snaps to a corner/edge preset
    /// if released within `snapThreshold` points of any preset anchor.
    static func snappedFrame(
        from proposedOrigin: NSPoint,
        size: CGSize,
        in visibleFrame: NSRect,
        snapThreshold: CGFloat = 44,
        margin: CGFloat = 24
    ) -> (frame: NSRect, snappedPosition: CameraSmartPosition?) {
        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - size.width - 8)
        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - size.height - 8)

        let clampedOrigin = NSPoint(
            x: round(min(max(proposedOrigin.x, minX), maxX)),
            y: round(min(max(proposedOrigin.y, minY), maxY))
        )

        var bestPosition: CameraSmartPosition?
        var bestFrame: NSRect?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for preset in Self.allCases {
            let candidate = preset.frame(for: size, in: visibleFrame, margin: margin)
            let distance = hypot(clampedOrigin.x - candidate.origin.x, clampedOrigin.y - candidate.origin.y)
            if distance <= snapThreshold && distance < bestDistance {
                bestDistance = distance
                bestPosition = preset
                bestFrame = candidate
            }
        }

        if let bestPosition, let bestFrame {
            return (bestFrame, bestPosition)
        }

        return (
            NSRect(origin: clampedOrigin, size: CGSize(width: round(size.width), height: round(size.height))),
            nil
        )
    }

    /// Preferred horizontal screen edge when tucking from this preset position.
    var preferredTuckEdge: CameraTuckEdge {
        switch self {
        case .topLeft, .centerLeft, .bottomLeft:
            return .left
        case .topRight, .centerRight, .bottomRight, .bottomCenter:
            return .right
        }
    }

    /// Live magnetic latching while dragging a camera overlay.
    /// - Latches onto any preset anchor within `latchThreshold` points.
    /// - Uses `releaseThreshold` hysteresis once latched so dragging out feels intentional without jitter.
    /// - Automatically releases latch when pushing past the left/right screen edge so PiP tucking stays effortless.
    static func latchedDragOrigin(
        rawOrigin: NSPoint,
        size: CGSize,
        in visibleFrame: NSRect,
        currentLatchedPosition: CameraSmartPosition? = nil,
        latchThreshold: CGFloat = 32,
        releaseThreshold: CGFloat = 46,
        margin: CGFloat = 24
    ) -> (origin: NSPoint, latchedPosition: CameraSmartPosition?) {
        // Never trap the camera against a preset when the user is pushing it past an outer edge to tuck
        if rawOrigin.x < visibleFrame.minX || rawOrigin.x + size.width > visibleFrame.maxX {
            return (NSPoint(x: round(rawOrigin.x), y: round(rawOrigin.y)), nil)
        }

        if let current = currentLatchedPosition {
            let candidate = current.frame(for: size, in: visibleFrame, margin: margin)
            let distance = hypot(rawOrigin.x - candidate.origin.x, rawOrigin.y - candidate.origin.y)
            if distance <= releaseThreshold {
                return (candidate.origin, current)
            }
        }

        var bestPosition: CameraSmartPosition?
        var bestOrigin: NSPoint?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for preset in Self.allCases {
            let candidate = preset.frame(for: size, in: visibleFrame, margin: margin)
            let distance = hypot(rawOrigin.x - candidate.origin.x, rawOrigin.y - candidate.origin.y)
            if distance <= latchThreshold && distance < bestDistance {
                bestDistance = distance
                bestPosition = preset
                bestOrigin = candidate.origin
            }
        }

        if let bestPosition, let bestOrigin {
            return (bestOrigin, bestPosition)
        }

        return (NSPoint(x: round(rawOrigin.x), y: round(rawOrigin.y)), nil)
    }
}

/// Left/right screen edge where a floating camera overlay can be tucked (macOS PiP-style),
/// leaving a clickable chevron handle peeking out from the edge to slide it back on-screen.
enum CameraTuckEdge: String, Codable, Equatable, Sendable {
    case left
    case right

    /// Width of the peeking handle tab left visible at the screen edge when tucked.
    static let handlePeekWidth: CGFloat = 28

    /// Detects whether a dragged camera frame was pushed far enough past an outer left/right
    /// display edge to tuck. Avoids tucking on edges that border another connected display
    /// (checking neighbor adjacency against `screenFrame` when provided so a Dock-inset
    /// `visibleFrame` never hides an adjacent monitor).
    static func detectedTuckEdge(
        for frame: NSRect,
        in visibleFrame: NSRect,
        allScreenFrames: [NSRect],
        screenFrame: NSRect? = nil
    ) -> CameraTuckEdge? {
        let threshold = min(frame.width * 0.28, 68)
        let midY = frame.midY
        let boundaryFrame = screenFrame ?? visibleFrame

        let leftOverflow = visibleFrame.minX - frame.minX
        if leftOverflow >= threshold {
            let hasLeftNeighbor = allScreenFrames.contains { other in
                abs(other.maxX - boundaryFrame.minX) <= 4 && midY >= other.minY && midY <= other.maxY
            }
            if !hasLeftNeighbor {
                return .left
            }
        }

        let rightOverflow = frame.maxX - visibleFrame.maxX
        if rightOverflow >= threshold {
            let hasRightNeighbor = allScreenFrames.contains { other in
                abs(other.minX - boundaryFrame.maxX) <= 4 && midY >= other.minY && midY <= other.maxY
            }
            if !hasRightNeighbor {
                return .right
            }
        }

        return nil
    }

    func tuckedFrame(for size: CGSize, currentY: CGFloat, in visibleFrame: NSRect) -> NSRect {
        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - size.height - 8)
        let clampedY = round(min(max(currentY, minY), maxY))
        let x: CGFloat
        switch self {
        case .left:
            x = round(visibleFrame.minX - size.width + Self.handlePeekWidth)
        case .right:
            x = round(visibleFrame.maxX - Self.handlePeekWidth)
        }
        return NSRect(x: x, y: clampedY, width: round(size.width), height: round(size.height))
    }

    func untuckedFrame(for size: CGSize, currentY: CGFloat, in visibleFrame: NSRect, margin: CGFloat = 24) -> NSRect {
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - size.height - margin)
        let clampedY = round(min(max(currentY, minY), maxY))
        let x: CGFloat
        switch self {
        case .left:
            x = round(visibleFrame.minX + margin)
        case .right:
            x = round(visibleFrame.maxX - size.width - margin)
        }
        return NSRect(x: x, y: clampedY, width: round(size.width), height: round(size.height))
    }
}

// MARK: - Per-Camera Configuration Profile

struct CameraDeviceProfile: Codable, Equatable, Sendable {
    static let widthRange: ClosedRange<CGFloat> = 140...560
    static let cornerRadiusRange: ClosedRange<CGFloat> = 0...120
    static let edgeFeatherRange: ClosedRange<Double> = 0.04...0.35
    static let borderWidthRange: ClosedRange<CGFloat> = 0...8
    static let zoomRange: ClosedRange<Double> = 1.0...3.0
    static let hoverOpacityRange: ClosedRange<Double> = 0.0...0.60

    var aspectRatio: CameraAspectRatio
    var shape: CameraShape
    var edgeStyle: CameraEdgeStyle
    var backgroundMode: CameraBackgroundMode
    var width: CGFloat
    var cornerRadius: CGFloat
    var edgeFeatherAmount: Double
    var borderWidth: CGFloat
    var isMirrored: Bool
    var zoom: Double
    var position: CameraSmartPosition
    var customOrigin: CGPoint?
    var hoverBehavior: CameraHoverBehavior
    var hoverOpacity: Double
    var startTucked: Bool

    static let `default` = CameraDeviceProfile(
        aspectRatio: .ratio4x3,
        shape: .roundedRect,
        edgeStyle: .feathered,
        backgroundMode: .off,
        width: 280,
        cornerRadius: 28,
        edgeFeatherAmount: 0.16,
        borderWidth: 2.0,
        isMirrored: true,
        zoom: 1.0,
        position: .bottomRight,
        customOrigin: nil,
        hoverBehavior: .fade,
        hoverOpacity: 0.18,
        startTucked: false
    )

    init(
        aspectRatio: CameraAspectRatio = .ratio4x3,
        shape: CameraShape = .roundedRect,
        edgeStyle: CameraEdgeStyle = .feathered,
        backgroundMode: CameraBackgroundMode = .off,
        width: CGFloat = 280,
        cornerRadius: CGFloat = 28,
        edgeFeatherAmount: Double = 0.16,
        borderWidth: CGFloat = 2.0,
        isMirrored: Bool = true,
        zoom: Double = 1.0,
        position: CameraSmartPosition = .bottomRight,
        customOrigin: CGPoint? = nil,
        hoverBehavior: CameraHoverBehavior = .fade,
        hoverOpacity: Double = 0.18,
        startTucked: Bool = false
    ) {
        self.aspectRatio = aspectRatio
        self.shape = shape
        self.edgeStyle = edgeStyle
        self.backgroundMode = backgroundMode
        self.width = width
        self.cornerRadius = cornerRadius
        self.edgeFeatherAmount = edgeFeatherAmount
        self.borderWidth = borderWidth
        self.isMirrored = isMirrored
        self.zoom = zoom
        self.position = position
        self.customOrigin = customOrigin
        self.hoverBehavior = hoverBehavior
        self.hoverOpacity = hoverOpacity
        self.startTucked = startTucked
    }

    private enum CodingKeys: String, CodingKey {
        case aspectRatio, shape, edgeStyle, backgroundMode, width, cornerRadius, edgeFeatherAmount
        case borderWidth, isMirrored, zoom, position, customOrigin, hoverBehavior, hoverOpacity, startTucked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.aspectRatio = try c.decodeIfPresent(CameraAspectRatio.self, forKey: .aspectRatio) ?? .ratio4x3
        self.shape = try c.decodeIfPresent(CameraShape.self, forKey: .shape) ?? .roundedRect
        self.edgeStyle = try c.decodeIfPresent(CameraEdgeStyle.self, forKey: .edgeStyle) ?? .feathered
        self.backgroundMode = try c.decodeIfPresent(CameraBackgroundMode.self, forKey: .backgroundMode) ?? .off
        self.width = try c.decodeIfPresent(CGFloat.self, forKey: .width) ?? 280
        self.cornerRadius = try c.decodeIfPresent(CGFloat.self, forKey: .cornerRadius) ?? 28
        self.edgeFeatherAmount = try c.decodeIfPresent(Double.self, forKey: .edgeFeatherAmount) ?? 0.16
        self.borderWidth = try c.decodeIfPresent(CGFloat.self, forKey: .borderWidth) ?? 2.0
        self.isMirrored = try c.decodeIfPresent(Bool.self, forKey: .isMirrored) ?? true
        self.zoom = try c.decodeIfPresent(Double.self, forKey: .zoom) ?? 1.0
        self.position = try c.decodeIfPresent(CameraSmartPosition.self, forKey: .position) ?? .bottomRight
        self.customOrigin = try c.decodeIfPresent(CGPoint.self, forKey: .customOrigin)
        self.hoverBehavior = try c.decodeIfPresent(CameraHoverBehavior.self, forKey: .hoverBehavior) ?? .fade
        self.hoverOpacity = try c.decodeIfPresent(Double.self, forKey: .hoverOpacity) ?? 0.18
        self.startTucked = try c.decodeIfPresent(Bool.self, forKey: .startTucked) ?? false
    }

    func clamped() -> CameraDeviceProfile {
        CameraDeviceProfile(
            aspectRatio: aspectRatio,
            shape: shape,
            edgeStyle: edgeStyle,
            backgroundMode: backgroundMode,
            width: min(max(width, Self.widthRange.lowerBound), Self.widthRange.upperBound),
            cornerRadius: min(max(cornerRadius, Self.cornerRadiusRange.lowerBound), Self.cornerRadiusRange.upperBound),
            edgeFeatherAmount: min(max(edgeFeatherAmount, Self.edgeFeatherRange.lowerBound), Self.edgeFeatherRange.upperBound),
            borderWidth: min(max(borderWidth, Self.borderWidthRange.lowerBound), Self.borderWidthRange.upperBound),
            isMirrored: isMirrored,
            zoom: min(max(zoom, Self.zoomRange.lowerBound), Self.zoomRange.upperBound),
            position: position,
            customOrigin: customOrigin,
            hoverBehavior: hoverBehavior,
            hoverOpacity: min(max(hoverOpacity, Self.hoverOpacityRange.lowerBound), Self.hoverOpacityRange.upperBound),
            startTucked: startTucked
        )
    }

    func preferredTuckEdge(in visibleFrame: NSRect) -> CameraTuckEdge {
        if let customOrigin {
            let midX = customOrigin.x + overlaySize.width * 0.5
            return midX < visibleFrame.midX ? .left : .right
        }
        return position.preferredTuckEdge
    }

    var overlaySize: CGSize {
        aspectRatio.size(forBaseWidth: width, shape: shape)
    }
}

// MARK: - Discovered Camera Metadata

struct CameraDeviceInfo: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let isExternal: Bool
}
