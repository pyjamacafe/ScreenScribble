import AppKit
import CoreGraphics
import Foundation
import os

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

enum CameraCaptionFontPreset: String, CaseIterable, Identifiable, Sendable {
    case system = ""
    case systemRounded = ".systemRounded"
    case systemSerif = ".systemSerif"
    case systemMonospaced = ".systemMonospaced"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System (SF Pro)"
        case .systemRounded: return "System Rounded"
        case .systemSerif: return "System Serif (New York)"
        case .systemMonospaced: return "System Monospaced"
        }
    }
}

struct CameraCaptionLayout: Equatable, Sendable {
    static let empty = CameraCaptionLayout(
        pillSize: .zero,
        textSize: .zero,
        gap: 0,
        horizontalPadding: 0,
        verticalPadding: 0
    )

    let pillSize: CGSize
    let textSize: CGSize
    let gap: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat

    var totalHeight: CGFloat {
        pillSize.height > 0 ? gap + pillSize.height : 0
    }
}

/// Optional text caption rendered centered underneath a floating camera overlay.
/// When `text` is empty or whitespace-only, nothing is rendered and overlay height is unchanged.
struct CameraCaptionStyle: Codable, Hashable, Sendable {
    static let fontSizeRange: ClosedRange<CGFloat> = 10...48
    static let defaultFontSize: CGFloat = 14
    static let maxTextLength: Int = 120
    static let maxLines: Int = 3
    static let systemFontFamily: String = CameraCaptionFontPreset.system.rawValue

    private static let maxFontCacheEntries: Int = 64
    private static let maxLayoutCacheEntries: Int = 128

    private struct ResolvedFontKey: Hashable, Sendable {
        let fontFamily: String
        let size: CGFloat
        let isBold: Bool
        let isItalic: Bool
    }

    private struct ResolvedFontEntry: @unchecked Sendable {
        let font: NSFont
        let needsSyntheticBold: Bool
        let needsSyntheticItalic: Bool
    }

    private struct LayoutCacheKey: Hashable, Sendable {
        let style: CameraCaptionStyle
        let videoWidth: CGFloat
        let edgeStyle: CameraEdgeStyle
    }

    private struct BoundedCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
        let capacity: Int
        var storage: [Key: Value] = [:]
        var insertionOrder: [Key] = []

        mutating func get(_ key: Key) -> Value? {
            storage[key]
        }

        mutating func set(_ value: Value, for key: Key) {
            if storage[key] == nil {
                if insertionOrder.count >= capacity, let evicted = insertionOrder.first {
                    insertionOrder.removeFirst()
                    storage.removeValue(forKey: evicted)
                }
                insertionOrder.append(key)
            }
            storage[key] = value
        }
    }

    private static let fontCache = OSAllocatedUnfairLock(
        initialState: BoundedCache<ResolvedFontKey, ResolvedFontEntry>(capacity: maxFontCacheEntries)
    )
    private static let layoutCache = OSAllocatedUnfairLock(
        initialState: BoundedCache<LayoutCacheKey, CameraCaptionLayout>(capacity: maxLayoutCacheEntries)
    )

    static var cachedFontCountForTesting: Int {
        fontCache.withLock { $0.storage.count }
    }

    static var cachedLayoutCountForTesting: Int {
        layoutCache.withLock { $0.storage.count }
    }

    var text: String
    /// Installed macOS font family name, or one of `CameraCaptionFontPreset.rawValue` (`""` = System).
    var fontFamily: String
    var fontSize: CGFloat
    var isBold: Bool
    var isItalic: Bool
    var isUnderlined: Bool

    static let `default` = CameraCaptionStyle(
        text: "",
        fontFamily: Self.systemFontFamily,
        fontSize: Self.defaultFontSize,
        isBold: false,
        isItalic: false,
        isUnderlined: false
    )

    init(
        text: String = "",
        fontFamily: String = Self.systemFontFamily,
        fontSize: CGFloat = Self.defaultFontSize,
        isBold: Bool = false,
        isItalic: Bool = false,
        isUnderlined: Bool = false
    ) {
        self.text = text
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.isBold = isBold
        self.isItalic = isItalic
        self.isUnderlined = isUnderlined
    }

    private enum CodingKeys: String, CodingKey {
        case text, fontFamily, fontSize, isBold, isItalic, isUnderlined
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.fontFamily = try c.decodeIfPresent(String.self, forKey: .fontFamily) ?? Self.systemFontFamily
        self.fontSize = try c.decodeIfPresent(CGFloat.self, forKey: .fontSize) ?? Self.defaultFontSize
        self.isBold = try c.decodeIfPresent(Bool.self, forKey: .isBold) ?? false
        self.isItalic = try c.decodeIfPresent(Bool.self, forKey: .isItalic) ?? false
        self.isUnderlined = try c.decodeIfPresent(Bool.self, forKey: .isUnderlined) ?? false
    }

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasVisibleText: Bool {
        !trimmedText.isEmpty
    }

    func clamped() -> CameraCaptionStyle {
        let boundedText: String
        if text.count > Self.maxTextLength {
            let withoutLeadingWhitespace = text.drop(while: { $0.isWhitespace || $0.isNewline })
            boundedText = withoutLeadingWhitespace.isEmpty
                ? ""
                : String(withoutLeadingWhitespace.prefix(Self.maxTextLength))
        } else {
            boundedText = text
        }
        let safeSize = fontSize.isFinite ? fontSize : Self.defaultFontSize
        let clampedSize = min(max(round(safeSize), Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        return CameraCaptionStyle(
            text: boundedText,
            fontFamily: fontFamily,
            fontSize: clampedSize,
            isBold: isBold,
            isItalic: isItalic,
            isUnderlined: isUnderlined
        )
    }

    func resolvedFontInfo() -> (font: NSFont, needsSyntheticBold: Bool, needsSyntheticItalic: Bool) {
        let safeSize = fontSize.isFinite ? fontSize : Self.defaultFontSize
        let size = min(max(safeSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        let cacheKey = ResolvedFontKey(fontFamily: fontFamily, size: size, isBold: isBold, isItalic: isItalic)
        if let cached = Self.fontCache.withLock({ $0.get(cacheKey) }) {
            return (cached.font, cached.needsSyntheticBold, cached.needsSyntheticItalic)
        }

        let weight: NSFont.Weight = isBold ? .bold : .regular

        let base: NSFont
        switch fontFamily {
        case CameraCaptionFontPreset.system.rawValue:
            base = NSFont.systemFont(ofSize: size, weight: weight)
        case CameraCaptionFontPreset.systemRounded.rawValue:
            let sys = NSFont.systemFont(ofSize: size, weight: weight)
            let desc = sys.fontDescriptor.withDesign(.rounded) ?? sys.fontDescriptor
            base = NSFont(descriptor: desc, size: size) ?? sys
        case CameraCaptionFontPreset.systemSerif.rawValue:
            let sys = NSFont.systemFont(ofSize: size, weight: weight)
            let desc = sys.fontDescriptor.withDesign(.serif) ?? sys.fontDescriptor
            base = NSFont(descriptor: desc, size: size) ?? sys
        case CameraCaptionFontPreset.systemMonospaced.rawValue:
            base = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        default:
            var requestedTraits: NSFontDescriptor.SymbolicTraits = []
            if isBold { requestedTraits.insert(.bold) }
            if isItalic { requestedTraits.insert(.italic) }
            let familyDesc = NSFontDescriptor(fontAttributes: [.family: fontFamily])
            let styledDesc = requestedTraits.isEmpty ? familyDesc : familyDesc.withSymbolicTraits(requestedTraits)
            if let matched = NSFont(descriptor: styledDesc, size: size),
               matched.familyName?.caseInsensitiveCompare(fontFamily) == .orderedSame {
                base = matched
            } else if let plain = NSFont(descriptor: familyDesc, size: size),
                      plain.familyName?.caseInsensitiveCompare(fontFamily) == .orderedSame {
                base = plain
            } else if let named = NSFont(name: fontFamily, size: size) {
                base = named
            } else {
                base = NSFont.systemFont(ofSize: size, weight: weight)
            }
        }

        var resolved = base
        if isBold && !resolved.fontDescriptor.symbolicTraits.contains(.bold) {
            let candidateDesc = resolved.fontDescriptor.withSymbolicTraits(
                resolved.fontDescriptor.symbolicTraits.union(.bold)
            )
            if let candidate = NSFont(descriptor: candidateDesc, size: size),
               candidate.fontDescriptor.symbolicTraits.contains(.bold),
               Self.isSameFontFamily(candidate, as: base, requestedFamily: fontFamily) {
                resolved = candidate
            }
        }
        if isItalic && !resolved.fontDescriptor.symbolicTraits.contains(.italic) {
            let candidateDesc = resolved.fontDescriptor.withSymbolicTraits(
                resolved.fontDescriptor.symbolicTraits.union(.italic)
            )
            if let candidate = NSFont(descriptor: candidateDesc, size: size),
               candidate.fontDescriptor.symbolicTraits.contains(.italic),
               Self.isSameFontFamily(candidate, as: base, requestedFamily: fontFamily) {
                resolved = candidate
            }
        }

        let finalTraits = resolved.fontDescriptor.symbolicTraits
        let needsSyntheticBold = isBold && !finalTraits.contains(.bold)
        let needsSyntheticItalic = isItalic && !finalTraits.contains(.italic)
        let entry = ResolvedFontEntry(
            font: resolved,
            needsSyntheticBold: needsSyntheticBold,
            needsSyntheticItalic: needsSyntheticItalic
        )
        Self.fontCache.withLock { $0.set(entry, for: cacheKey) }
        return (resolved, needsSyntheticBold, needsSyntheticItalic)
    }

    private static func isSameFontFamily(_ candidate: NSFont, as base: NSFont, requestedFamily: String) -> Bool {
        if requestedFamily.isEmpty || requestedFamily.hasPrefix(".") {
            return true
        }
        if let candFamily = candidate.familyName, let baseFamily = base.familyName {
            return candFamily.caseInsensitiveCompare(baseFamily) == .orderedSame
        }
        return true
    }

    func attributedString(
        textColor: NSColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.98)
    ) -> NSAttributedString {
        attributedString(textColor: textColor, resolvedFont: resolvedFontInfo())
    }

    private func attributedString(
        textColor: NSColor,
        resolvedFont: (font: NSFont, needsSyntheticBold: Bool, needsSyntheticItalic: Bool)
    ) -> NSAttributedString {
        let displayText = trimmedText
        guard !displayText.isEmpty else { return NSAttributedString() }

        let (font, needsSyntheticBold, needsSyntheticItalic) = resolvedFont
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping

        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2.0
        shadow.shadowColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45)

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
            .shadow: shadow
        ]
        if isUnderlined {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if needsSyntheticItalic {
            attrs[.obliqueness] = NSNumber(value: 0.22)
        }
        if needsSyntheticBold {
            attrs[.strokeWidth] = NSNumber(value: -2.8)
            attrs[.strokeColor] = textColor
        }
        return NSAttributedString(string: displayText, attributes: attrs)
    }

    func measuredLayout(forVideoWidth videoWidth: CGFloat, edgeStyle: CameraEdgeStyle) -> CameraCaptionLayout {
        guard videoWidth.isFinite, videoWidth > 0 else { return .empty }
        let clampedSelf = clamped()
        guard clampedSelf.hasVisibleText else { return .empty }
        var cacheStyle = clampedSelf
        cacheStyle.text = clampedSelf.trimmedText
        let cacheKey = LayoutCacheKey(style: cacheStyle, videoWidth: videoWidth, edgeStyle: edgeStyle)
        if let cached = Self.layoutCache.withLock({ $0.get(cacheKey) }) {
            return cached
        }

        let fontInfo = clampedSelf.resolvedFontInfo()
        let attr = clampedSelf.attributedString(
            textColor: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.98),
            resolvedFont: fontInfo
        )
        guard attr.length > 0 else { return .empty }
        let (font, _, needsSyntheticItalic) = fontInfo

        let hPad = max(10, round(clampedSelf.fontSize * 0.65))
        let vPad = max(4, round(clampedSelf.fontSize * 0.28))
        let italicSlop: CGFloat = (clampedSelf.isItalic || needsSyntheticItalic) ? ceil(clampedSelf.fontSize * 0.22) : 2
        let maxTextWidth = max(40, videoWidth - hPad * 2 - italicSlop)
        let lineHeight = max(ceil(font.ascender - font.descender + font.leading), ceil(clampedSelf.fontSize * 1.25))
        let maxTextHeight = lineHeight * CGFloat(Self.maxLines) + 2

        let measured = attr.boundingRect(
            with: NSSize(width: maxTextWidth, height: maxTextHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        )

        let textW = min(maxTextWidth, ceil(measured.width) + italicSlop)
        let textH = max(lineHeight, min(maxTextHeight, ceil(measured.height)))
        let pillW = min(round(videoWidth), max(36, textW + hPad * 2))
        let pillH = textH + vPad * 2
        let gap: CGFloat = (edgeStyle == .feathered) ? 4 : 8
        let layout = CameraCaptionLayout(
            pillSize: CGSize(width: round(pillW), height: round(pillH)),
            textSize: CGSize(width: round(textW), height: round(textH)),
            gap: gap,
            horizontalPadding: hPad,
            verticalPadding: vPad
        )
        Self.layoutCache.withLock { $0.set(layout, for: cacheKey) }
        return layout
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

    /// Scales `size` down proportionally when either dimension exceeds `visibleFrame` inset by `margin`,
    /// preserving aspect ratio (e.g. portrait `9:16` @ `560×996 pt` on a `720p` display).
    static func fittedSize(_ size: CGSize, in visibleFrame: NSRect, margin: CGFloat = 24) -> CGSize {
        let maxW = max(80, visibleFrame.width - margin * 2)
        let maxH = max(80, visibleFrame.height - margin * 2)
        guard size.width > 0, size.height > 0 else {
            return CGSize(
                width: min(max(80, round(size.width)), maxW),
                height: min(max(80, round(size.height)), maxH)
            )
        }
        let scale = min(1.0, min(maxW / size.width, maxH / size.height))
        let scaledW = round(size.width * scale)
        let scaledH = round(size.height * scale)
        return CGSize(
            width: min(maxW, max(min(80, round(size.width)), scaledW)),
            height: min(maxH, max(min(80, round(size.height)), scaledH))
        )
    }

    /// Returns the anchored frame inside `visibleFrame` with the given inset margin.
    func frame(for size: CGSize, in visibleFrame: NSRect, margin: CGFloat = 24) -> NSRect {
        let fitted = Self.fittedSize(size, in: visibleFrame, margin: margin)
        let clampedW = fitted.width
        let clampedH = fitted.height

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
        let fitted = Self.fittedSize(size, in: visibleFrame, margin: margin)
        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - fitted.width - 8)
        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - fitted.height - 8)

        let clampedOrigin = NSPoint(
            x: round(min(max(proposedOrigin.x, minX), maxX)),
            y: round(min(max(proposedOrigin.y, minY), maxY))
        )

        var bestPosition: CameraSmartPosition?
        var bestFrame: NSRect?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for preset in Self.allCases {
            let candidate = preset.frame(for: fitted, in: visibleFrame, margin: margin)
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
            NSRect(origin: clampedOrigin, size: fitted),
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
        let fitted = Self.fittedSize(size, in: visibleFrame, margin: margin)
        // Never trap the camera against a preset when the user is pushing it past an outer edge to tuck
        if rawOrigin.x < visibleFrame.minX || rawOrigin.x + fitted.width > visibleFrame.maxX {
            return (NSPoint(x: round(rawOrigin.x), y: round(rawOrigin.y)), nil)
        }

        if let current = currentLatchedPosition {
            let candidate = current.frame(for: fitted, in: visibleFrame, margin: margin)
            let distance = hypot(rawOrigin.x - candidate.origin.x, rawOrigin.y - candidate.origin.y)
            if distance <= releaseThreshold {
                return (candidate.origin, current)
            }
        }

        var bestPosition: CameraSmartPosition?
        var bestOrigin: NSPoint?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for preset in Self.allCases {
            let candidate = preset.frame(for: fitted, in: visibleFrame, margin: margin)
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

    /// Width of the peeking handle tab left visible at the screen edge when tucked (matches native macOS PiP).
    static let handlePeekWidth: CGFloat = 32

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
        let fitted = CameraSmartPosition.fittedSize(size, in: visibleFrame)
        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - fitted.height - 8)
        let clampedY = round(min(max(currentY, minY), maxY))
        let x: CGFloat
        switch self {
        case .left:
            x = round(visibleFrame.minX - fitted.width + Self.handlePeekWidth)
        case .right:
            x = round(visibleFrame.maxX - Self.handlePeekWidth)
        }
        return NSRect(x: x, y: clampedY, width: fitted.width, height: fitted.height)
    }

    func untuckedFrame(for size: CGSize, currentY: CGFloat, in visibleFrame: NSRect, margin: CGFloat = 24) -> NSRect {
        let fitted = CameraSmartPosition.fittedSize(size, in: visibleFrame, margin: margin)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - fitted.height - margin)
        let clampedY = round(min(max(currentY, minY), maxY))
        let x: CGFloat
        switch self {
        case .left:
            x = round(visibleFrame.minX + margin)
        case .right:
            x = round(visibleFrame.maxX - fitted.width - margin)
        }
        return NSRect(x: x, y: clampedY, width: fitted.width, height: fitted.height)
    }

    /// Picks the nearest horizontal edge (`.left` or `.right`) of `visibleFrame` for `frame`,
    /// falling back to `fallback` when the frame is horizontally centered.
    static func nearestTuckEdge(
        for frame: NSRect,
        in visibleFrame: NSRect,
        fallback: CameraTuckEdge = .right
    ) -> CameraTuckEdge {
        let delta = frame.midX - visibleFrame.midX
        if abs(delta) < 1.0 {
            return fallback
        }
        return delta < 0 ? .left : .right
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
    static let layerIndexRange: ClosedRange<Int> = 0...99
    static let defaultLayerIndex: Int = 1

    var aspectRatio: CameraAspectRatio
    var shape: CameraShape
    var edgeStyle: CameraEdgeStyle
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
    var optionDoubleClickFullScreen: Bool
    var shiftOptionClickToTuck: Bool
    var layerIndex: Int
    var caption: CameraCaptionStyle

    static let `default` = CameraDeviceProfile(
        aspectRatio: .ratio4x3,
        shape: .roundedRect,
        edgeStyle: .feathered,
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
        startTucked: false,
        optionDoubleClickFullScreen: false,
        shiftOptionClickToTuck: false,
        layerIndex: defaultLayerIndex,
        caption: .default
    )

    init(
        aspectRatio: CameraAspectRatio = .ratio4x3,
        shape: CameraShape = .roundedRect,
        edgeStyle: CameraEdgeStyle = .feathered,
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
        startTucked: Bool = false,
        optionDoubleClickFullScreen: Bool = false,
        shiftOptionClickToTuck: Bool = false,
        layerIndex: Int = CameraDeviceProfile.defaultLayerIndex,
        caption: CameraCaptionStyle = .default
    ) {
        self.aspectRatio = aspectRatio
        self.shape = shape
        self.edgeStyle = edgeStyle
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
        self.optionDoubleClickFullScreen = optionDoubleClickFullScreen
        self.shiftOptionClickToTuck = shiftOptionClickToTuck
        self.layerIndex = layerIndex
        self.caption = caption
    }

    private enum CodingKeys: String, CodingKey {
        case aspectRatio, shape, edgeStyle, width, cornerRadius, edgeFeatherAmount
        case borderWidth, isMirrored, zoom, position, customOrigin, hoverBehavior, hoverOpacity, startTucked
        case optionDoubleClickFullScreen, shiftOptionClickToTuck, layerIndex
        case caption
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.aspectRatio = try c.decodeIfPresent(CameraAspectRatio.self, forKey: .aspectRatio) ?? .ratio4x3
        self.shape = try c.decodeIfPresent(CameraShape.self, forKey: .shape) ?? .roundedRect
        self.edgeStyle = try c.decodeIfPresent(CameraEdgeStyle.self, forKey: .edgeStyle) ?? .feathered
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
        self.optionDoubleClickFullScreen = try c.decodeIfPresent(Bool.self, forKey: .optionDoubleClickFullScreen) ?? false
        self.shiftOptionClickToTuck = try c.decodeIfPresent(Bool.self, forKey: .shiftOptionClickToTuck) ?? false
        self.layerIndex = try c.decodeIfPresent(Int.self, forKey: .layerIndex) ?? Self.defaultLayerIndex
        self.caption = try c.decodeIfPresent(CameraCaptionStyle.self, forKey: .caption) ?? .default
    }

    func clamped() -> CameraDeviceProfile {
        CameraDeviceProfile(
            aspectRatio: aspectRatio,
            shape: shape,
            edgeStyle: edgeStyle,
            width: min(max(width.isFinite ? width : 280, Self.widthRange.lowerBound), Self.widthRange.upperBound),
            cornerRadius: min(max(cornerRadius.isFinite ? cornerRadius : 28, Self.cornerRadiusRange.lowerBound), Self.cornerRadiusRange.upperBound),
            edgeFeatherAmount: min(max(edgeFeatherAmount.isFinite ? edgeFeatherAmount : 0.16, Self.edgeFeatherRange.lowerBound), Self.edgeFeatherRange.upperBound),
            borderWidth: min(max(borderWidth.isFinite ? borderWidth : 2.0, Self.borderWidthRange.lowerBound), Self.borderWidthRange.upperBound),
            isMirrored: isMirrored,
            zoom: min(max(zoom.isFinite ? zoom : 1.0, Self.zoomRange.lowerBound), Self.zoomRange.upperBound),
            position: position,
            customOrigin: customOrigin,
            hoverBehavior: hoverBehavior,
            hoverOpacity: min(max(hoverOpacity.isFinite ? hoverOpacity : 0.18, Self.hoverOpacityRange.lowerBound), Self.hoverOpacityRange.upperBound),
            startTucked: startTucked,
            optionDoubleClickFullScreen: optionDoubleClickFullScreen,
            shiftOptionClickToTuck: shiftOptionClickToTuck,
            layerIndex: min(max(layerIndex, Self.layerIndexRange.lowerBound), Self.layerIndexRange.upperBound),
            caption: caption.clamped()
        )
    }

    func preferredTuckEdge(in visibleFrame: NSRect) -> CameraTuckEdge {
        if let customOrigin {
            let midX = customOrigin.x + overlaySize.width * 0.5
            return midX < visibleFrame.midX ? .left : .right
        }
        return position.preferredTuckEdge
    }

    /// Bounding size of the camera video cutout itself (excluding any caption pill underneath).
    var videoSize: CGSize {
        aspectRatio.size(forBaseWidth: width, shape: shape)
    }

    func captionLayout(forVideoWidth videoWidth: CGFloat? = nil) -> CameraCaptionLayout {
        caption.measuredLayout(forVideoWidth: videoWidth ?? videoSize.width, edgeStyle: edgeStyle)
    }

    /// Total overlay panel size (matches `videoSize` exactly when caption text is empty).
    var overlaySize: CGSize {
        let base = videoSize
        let extra = captionLayout(forVideoWidth: base.width).totalHeight
        guard extra > 0 else { return base }
        return CGSize(width: base.width, height: base.height + extra)
    }
}

// MARK: - Discovered Camera Metadata

struct CameraDeviceInfo: Identifiable, Equatable, Hashable, Sendable {
    static let featureSymbolName = "web.camera"
    static let featureFilledSymbolName = "web.camera.fill"
    static let emptySelectionSymbolName = "camera.badge.ellipsis"

    let id: String
    let name: String
    let isExternal: Bool

    var symbolName: String {
        Self.symbolName(forName: name, isExternal: isExternal)
    }

    static func symbolName(forName name: String, isExternal: Bool) -> String {
        if name.localizedCaseInsensitiveContains("iphone") {
            return "iphone"
        }
        return isExternal ? "web.camera.fill" : "web.camera"
    }
}
