import AppKit
import AVFoundation
import CoreImage
import QuartzCore

/// Always-on-top, borderless, non-activating floating camera overlay panel.
/// Sits at `.statusBar` level — above regular/full-screen apps AND above `CanvasPanel` (`.mainMenu`)
/// so ScreenScribble annotations draw underneath the presenter's camera feed.
final class CameraOverlayPanel: NSPanel {
    let cameraID: String
    let overlayContentView: CameraOverlayContentView

    var onPositionCommitted: ((NSPoint, CameraSmartPosition?) -> Void)? {
        get { overlayContentView.onPositionCommitted }
        set { overlayContentView.onPositionCommitted = newValue }
    }

    var onContextMenuAction: ((CameraContextMenuAction) -> Void)? {
        get { overlayContentView.onContextMenuAction }
        set { overlayContentView.onContextMenuAction = newValue }
    }

    var onToggleFullScreen: (() -> Void)? {
        get { overlayContentView.onToggleFullScreen }
        set { overlayContentView.onToggleFullScreen = newValue }
    }

    var onShiftOptionClickTuck: (() -> Void)? {
        get { overlayContentView.onShiftOptionClickTuck }
        set { overlayContentView.onShiftOptionClickTuck = newValue }
    }

    var onNeedsZOrderSync: (() -> Void)? {
        get { overlayContentView.onNeedsZOrderSync }
        set { overlayContentView.onNeedsZOrderSync = newValue }
    }

    var onTuckStateChanged: ((CameraTuckEdge?) -> Void)?
    private(set) var tuckedEdge: CameraTuckEdge? = nil
    var isTucked: Bool { tuckedEdge != nil }

    private(set) var isFullScreen: Bool = false
    private(set) var preFullScreenFrame: NSRect? = nil

    private struct ShadowSilhouetteSignature: Equatable {
        let width: Int
        let height: Int
        let shape: CameraShape
        let edgeStyle: CameraEdgeStyle
        let cornerRadiusX10: Int
        let captionWidth: Int
        let captionHeight: Int
        let isTucked: Bool
        let isFullScreen: Bool
        let hasShadow: Bool
    }

    private var isCurrentlyHovered = false
    private var lastHoverBehavior: CameraHoverBehavior = .fade
    private var lastHoverOpacity: Double = 0.18
    private var lastOptionHeld = false
    private var lastShadowSignature: ShadowSilhouetteSignature?

    var isDragging: Bool { overlayContentView.isDragging }

    init(cameraID: String, cameraName: String, session: AVCaptureSession, profile: CameraDeviceProfile) {
        self.cameraID = cameraID
        let clampedProfile = profile.clamped()
        let initialSize = clampedProfile.overlaySize
        self.overlayContentView = CameraOverlayContentView(
            frame: NSRect(origin: .zero, size: initialSize),
            cameraName: cameraName,
            session: session,
            profile: clampedProfile
        )

        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        // Sit above regular & full-screen apps and above CanvasPanel (including Whiteboard/Blackboard mode).
        level = CanvasPanel.floatingOverlayLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = (profile.edgeStyle == .clean)
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        // Always click-through unless ⌥ Option is held so users can draw or click behind the overlay.
        ignoresMouseEvents = true

        overlayContentView.autoresizingMask = [.width, .height]
        contentView = overlayContentView
        lastShadowSignature = currentShadowSignature()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Computes the window level for a camera overlay:
    /// - When cursor hover/pass-through is `.off` (and `⌥ Option` is not held while overlay is visible),
    ///   sits below `CanvasPanel` strokes (and above `BoardBackdropPanel` in whiteboard mode) so strokes draw ON TOP of the camera.
    /// - Otherwise floats above strokes at `CanvasPanel.floatingOverlayLevel`.
    nonisolated static func targetWindowLevel(
        hoverBehavior: CameraHoverBehavior,
        isOverlayVisible: Bool,
        boardMode: BoardMode,
        optionKeyHeld: Bool,
        isTucked: Bool = false,
        isFullScreen: Bool = false
    ) -> NSWindow.Level {
        if isTucked || isFullScreen || optionKeyHeld || hoverBehavior != .off || !isOverlayVisible {
            return CanvasPanel.floatingOverlayLevel
        }
        return (boardMode == .transparent)
            ? CanvasPanel.transparentCameraUnderStrokesLevel
            : CanvasPanel.boardCameraUnderStrokesLevel
    }

    @discardableResult
    func applyWindowLevel(_ target: NSWindow.Level) -> Bool {
        if level != target {
            level = target
            orderFrontRegardless()
            return true
        }
        return false
    }

    @discardableResult
    func updateWindowLevel(
        hoverBehavior: CameraHoverBehavior,
        isOverlayVisible: Bool,
        boardMode: BoardMode,
        optionKeyHeld: Bool
    ) -> Bool {
        let target = Self.targetWindowLevel(
            hoverBehavior: hoverBehavior,
            isOverlayVisible: isOverlayVisible,
            boardMode: boardMode,
            optionKeyHeld: optionKeyHeld,
            isTucked: isTucked,
            isFullScreen: isFullScreen
        )
        return applyWindowLevel(target)
    }

    func tuck(to edge: CameraTuckEdge, in visibleFrame: NSRect, animated: Bool) {
        tuckedEdge = edge
        if ignoresMouseEvents {
            ignoresMouseEvents = false
        }
        if alphaValue != 1.0 {
            alphaValue = 1.0
        }
        isCurrentlyHovered = false
        if hasShadow {
            hasShadow = false
        }
        level = CanvasPanel.floatingOverlayLevel
        overlayContentView.setHoverBlurVisible(false, animated: false)
        overlayContentView.setTuckedEdge(edge, animated: animated)

        let target = edge.tuckedFrame(for: frame.size, currentY: frame.origin.y, in: visibleFrame)
        updateFrame(target, animated: animated)
        invalidateShadowIfNeeded()
        orderFrontRegardless()
        onTuckStateChanged?(edge)
    }

    func untuck(in visibleFrame: NSRect? = nil, animated: Bool) {
        guard let edge = tuckedEdge else { return }
        tuckedEdge = nil
        overlayContentView.setTuckedEdge(nil, animated: animated)
        if !isDragging {
            let shouldIgnoreMouse = !lastOptionHeld
            if ignoresMouseEvents != shouldIgnoreMouse {
                ignoresMouseEvents = shouldIgnoreMouse
            }
        }
        let wantsShadow = overlayContentView.wantsWindowShadow
        if hasShadow != wantsShadow {
            hasShadow = wantsShadow
        }

        let screenFrame = visibleFrame
            ?? screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
        if let screenFrame {
            let untucked = edge.untuckedFrame(for: frame.size, currentY: frame.origin.y, in: screenFrame)
            let snapped = CameraSmartPosition.snappedFrame(
                from: untucked.origin,
                size: untucked.size,
                in: screenFrame
            )
            updateFrame(snapped.frame, animated: animated)
            onPositionCommitted?(snapped.frame.origin, snapped.snappedPosition)
        }
        invalidateShadowIfNeeded()
        onTuckStateChanged?(nil)
    }

    func clearTuckState() {
        guard tuckedEdge != nil else { return }
        tuckedEdge = nil
        overlayContentView.setTuckedEdge(nil, animated: false)
        if !isDragging {
            let shouldIgnoreMouse = !lastOptionHeld
            if ignoresMouseEvents != shouldIgnoreMouse {
                ignoresMouseEvents = shouldIgnoreMouse
            }
        }
        let wantsShadow = !isFullScreen && overlayContentView.wantsWindowShadow
        if hasShadow != wantsShadow {
            hasShadow = wantsShadow
        }
        invalidateShadowIfNeeded()
    }

    func enterFullScreen(
        in screenFrame: NSRect,
        visibleFrame: NSRect? = nil,
        animated: Bool
    ) {
        guard !isFullScreen else {
            updateFrame(screenFrame, animated: animated)
            return
        }
        let savedPreFullScreenFrame: NSRect
        let didClearTuck: Bool
        if let edge = tuckedEdge {
            // Match the target `screenFrame` first (never an unrelated `panel.screen` when 90% of the tucked
            // panel sits off-edge), falling back to `screenFrame` when a synthetic rect is supplied.
            let matchingScreenVisible = NSScreen.screens.first(where: { $0.frame == screenFrame })?.visibleFrame
            let resolvedVisible = visibleFrame
                ?? matchingScreenVisible
                ?? ((screen?.frame == screenFrame) ? screen?.visibleFrame : nil)
                ?? screenFrame
            let untucked = edge.untuckedFrame(for: frame.size, currentY: frame.origin.y, in: resolvedVisible)
            savedPreFullScreenFrame = CameraSmartPosition.snappedFrame(
                from: untucked.origin,
                size: untucked.size,
                in: resolvedVisible
            ).frame
            clearTuckState()
            didClearTuck = true
        } else {
            savedPreFullScreenFrame = frame
            didClearTuck = false
        }
        preFullScreenFrame = savedPreFullScreenFrame
        isFullScreen = true
        isCurrentlyHovered = false
        let shouldIgnoreMouse = !lastOptionHeld
        if ignoresMouseEvents != shouldIgnoreMouse {
            ignoresMouseEvents = shouldIgnoreMouse
        }
        if level.rawValue < CanvasPanel.floatingOverlayLevel.rawValue {
            level = CanvasPanel.floatingOverlayLevel
        }
        if alphaValue != 1.0 {
            alphaValue = 1.0
        }
        if hasShadow {
            hasShadow = false
        }
        overlayContentView.setHoverBlurVisible(false, animated: false)
        overlayContentView.setFullScreen(true)
        updateFrame(screenFrame, animated: animated)
        invalidateShadowIfNeeded()
        orderFrontRegardless()
        if didClearTuck {
            onTuckStateChanged?(nil)
        }
    }

    func exitFullScreen(
        fallbackVisibleFrame: NSRect? = nil,
        expectedSize: CGSize? = nil,
        animated: Bool
    ) {
        guard isFullScreen else { return }
        let savedFrame = preFullScreenFrame
        isFullScreen = false
        preFullScreenFrame = nil
        let targetSize = expectedSize ?? savedFrame?.size ?? overlayContentView.currentProfile.overlaySize
        let visibleFrame = fallbackVisibleFrame
            ?? screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
        let targetFrame = Self.restoredFrame(
            from: savedFrame,
            expectedSize: targetSize,
            in: visibleFrame,
            fallbackPosition: overlayContentView.currentProfile.position
        )

        if frame != targetFrame {
            if animated {
                _ = overlayContentView.beginAnimatedFrameTransition()
            }
            overlayContentView.setFullScreen(false, deferMaskRebuild: true)
        } else {
            overlayContentView.setFullScreen(false)
        }

        let wantsShadow = !isTucked && overlayContentView.wantsWindowShadow
        if hasShadow != wantsShadow {
            hasShadow = wantsShadow
        }

        updateFrame(targetFrame, animated: animated)
        invalidateShadowIfNeeded()
    }

    func clearFullScreenState() {
        guard isFullScreen else { return }
        isFullScreen = false
        preFullScreenFrame = nil
        overlayContentView.setFullScreen(false)
        let wantsShadow = !isTucked && overlayContentView.wantsWindowShadow
        if hasShadow != wantsShadow {
            hasShadow = wantsShadow
        }
        invalidateShadowIfNeeded()
    }

    nonisolated static func restoredFrame(
        from savedFrame: NSRect?,
        expectedSize: CGSize,
        in visibleFrame: NSRect?,
        fallbackPosition: CameraSmartPosition = .bottomRight
    ) -> NSRect {
        let size: CGSize
        if let visibleFrame {
            size = CameraSmartPosition.fittedSize(expectedSize, in: visibleFrame)
        } else {
            size = CGSize(width: round(expectedSize.width), height: round(expectedSize.height))
        }
        if let savedFrame {
            if let visibleFrame {
                let minX = visibleFrame.minX + 8
                let maxX = max(minX, visibleFrame.maxX - size.width - 8)
                let minY = visibleFrame.minY + 8
                let maxY = max(minY, visibleFrame.maxY - size.height - 8)
                let x = round(min(max(savedFrame.origin.x, minX), maxX))
                let y = round(min(max(savedFrame.origin.y, minY), maxY))
                return NSRect(x: x, y: y, width: size.width, height: size.height)
            }
            return NSRect(origin: savedFrame.origin, size: size)
        }
        if let visibleFrame {
            return fallbackPosition.frame(for: size, in: visibleFrame)
        }
        return NSRect(origin: .zero, size: size)
    }

    func apply(profile: CameraDeviceProfile, animated: Bool = false) {
        let wantsShadow = !isTucked && !isFullScreen && (profile.edgeStyle == .clean)
        if hasShadow != wantsShadow {
            hasShadow = wantsShadow
        }
        overlayContentView.apply(profile: profile)
        invalidateShadowIfNeeded()
    }

    private func currentShadowSignature() -> ShadowSilhouetteSignature {
        let profile = overlayContentView.currentProfile
        let captionSize = profile.captionLayout(forVideoWidth: frame.size.width).pillSize
        return ShadowSilhouetteSignature(
            width: Int(frame.size.width.rounded()),
            height: Int(frame.size.height.rounded()),
            shape: profile.shape,
            edgeStyle: profile.edgeStyle,
            cornerRadiusX10: Int((profile.cornerRadius * 10).rounded()),
            captionWidth: Int(captionSize.width.rounded()),
            captionHeight: Int(captionSize.height.rounded()),
            isTucked: isTucked,
            isFullScreen: isFullScreen,
            hasShadow: hasShadow
        )
    }

    private func invalidateShadowIfNeeded() {
        let signature = currentShadowSignature()
        guard signature != lastShadowSignature else { return }
        lastShadowSignature = signature
        if hasShadow {
            invalidateShadow()
        }
    }

    func updateSession(_ session: AVCaptureSession) {
        overlayContentView.updateSession(session)
    }

    func detachSession() {
        overlayContentView.detachSession()
    }

    func updateFrame(_ targetFrame: NSRect, animated: Bool) {
        guard frame != targetFrame else {
            overlayContentView.layoutSubtreeIfNeeded()
            return
        }
        let sizeChanged = frame.size != targetFrame.size
        if animated {
            let animGeneration: UInt64? = (sizeChanged || overlayContentView.isAnimatingFrameTransition)
                ? overlayContentView.beginAnimatedFrameTransition()
                : nil
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().setFrame(targetFrame, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let animGeneration {
                        self.overlayContentView.endAnimatedFrameTransition(generation: animGeneration)
                    }
                    if sizeChanged {
                        self.invalidateShadowIfNeeded()
                    }
                }
            })
        } else {
            setFrame(targetFrame, display: true)
            if sizeChanged {
                invalidateShadowIfNeeded()
            }
        }
    }

    func updateHoverState(
        hovered: Bool,
        behavior: CameraHoverBehavior,
        hoverOpacity: Double,
        optionKeyHeld: Bool
    ) {
        if isTucked || isDragging {
            isCurrentlyHovered = false
            if ignoresMouseEvents {
                ignoresMouseEvents = false
            }
            if alphaValue != 1.0 {
                alphaValue = 1.0
            }
            overlayContentView.setHoverBlurVisible(false, animated: false)
            return
        }

        if isFullScreen {
            isCurrentlyHovered = false
            lastOptionHeld = optionKeyHeld
            let shouldIgnoreMouse = !optionKeyHeld
            if ignoresMouseEvents != shouldIgnoreMouse {
                ignoresMouseEvents = shouldIgnoreMouse
            }
            if alphaValue != 1.0 {
                alphaValue = 1.0
            }
            overlayContentView.setHoverBlurVisible(false, animated: false)
            return
        }

        // Never allow dragging or intercepting clicks without ⌥ Option held.
        let shouldIgnoreMouse = !optionKeyHeld
        if ignoresMouseEvents != shouldIgnoreMouse {
            ignoresMouseEvents = shouldIgnoreMouse
        }

        let effectiveHovered = hovered && behavior != .off && !optionKeyHeld
        let targetAlpha: CGFloat = effectiveHovered ? CGFloat(min(max(hoverOpacity, 0.0), 0.85)) : 1.0
        let wantsHoverBlur = effectiveHovered && (behavior == .fadeAndBlur)

        guard effectiveHovered != isCurrentlyHovered
                || behavior != lastHoverBehavior
                || abs(hoverOpacity - lastHoverOpacity) > 0.005
                || optionKeyHeld != lastOptionHeld else {
            return
        }

        isCurrentlyHovered = effectiveHovered
        lastHoverBehavior = behavior
        lastHoverOpacity = hoverOpacity
        lastOptionHeld = optionKeyHeld

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = effectiveHovered ? 0.16 : 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().alphaValue = targetAlpha
            self.overlayContentView.setHoverBlurVisible(wantsHoverBlur, animated: true)
        }
    }

    func resetHoverState(optionKeyHeld: Bool = false) {
        isCurrentlyHovered = false
        lastOptionHeld = optionKeyHeld
        let shouldIgnoreMouse = (isTucked || isDragging) ? false : !optionKeyHeld
        if ignoresMouseEvents != shouldIgnoreMouse {
            ignoresMouseEvents = shouldIgnoreMouse
        }
        if alphaValue != 1.0 {
            alphaValue = 1.0
        }
        overlayContentView.setHoverBlurVisible(false, animated: false)
    }
}

enum CameraContextMenuAction: Equatable, Sendable {
    case cycleCorner
    case snapTo(CameraSmartPosition)
    case setLayerIndex(Int)
    case tuck(CameraTuckEdge)
    case untuck
    case toggleFullScreen
    case setEdgeStyle(CameraEdgeStyle)
    case setShape(CameraShape)
    case setAspectRatio(CameraAspectRatio)
    case setHoverBehavior(CameraHoverBehavior)
    case toggleMirror
    case hideThisCamera
    case hideAllCameras
}

// MARK: - Camera Caption Pill View

/// Translucent, click-through caption badge rendered underneath a floating camera overlay
/// (and reused inside Settings for an exact live style preview).
final class CameraCaptionPillView: NSView {
    private var style: CameraCaptionStyle = .default
    private var cachedAttributedString: NSAttributedString = NSAttributedString()
    private var captionLayout: CameraCaptionLayout = .empty

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.08, blue: 0.11, alpha: 0.78).cgColor
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18).cgColor
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        updateCornerRadius()
    }

    func update(style: CameraCaptionStyle, layout: CameraCaptionLayout) {
        let clamped = style.clamped()
        let styleChanged = (clamped != self.style)
        let layoutChanged = (layout != self.captionLayout)
        guard styleChanged || layoutChanged else { return }
        self.style = clamped
        self.captionLayout = layout
        if styleChanged {
            self.cachedAttributedString = clamped.attributedString()
        }
        updateCornerRadius()
        needsDisplay = true
    }

    private func updateCornerRadius() {
        layer?.cornerRadius = min(bounds.height * 0.5, 14)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard cachedAttributedString.length > 0, bounds.width > 2, bounds.height > 2 else { return }
        let hPad = min(captionLayout.horizontalPadding, bounds.width * 0.4)
        let availableW = max(1, bounds.width - hPad * 2)
        let drawHeight = min(bounds.height, max(1, captionLayout.textSize.height))
        let drawY = max(0, (bounds.height - drawHeight) * 0.5)
        let textRect = NSRect(x: hPad, y: drawY, width: availableW, height: drawHeight)
        cachedAttributedString.draw(
            with: textRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        )
    }
}

// MARK: - Native macOS Picture-in-Picture Edge Tuck Tab

/// Dark smoked-glass edge tab styled after macOS `PIPAgent`'s stashed Picture-in-Picture handle:
/// flush square corners against the screen bezel, continuous rounded inner corners, open-bezel
/// hairline rim, and a tall white `chevron.compact.*` indicator that illuminates subtly on hover.
@MainActor
final class CameraPiPTuckTabView: NSView {
    private let visualEffectView: NSVisualEffectView
    private let overlayView: NSView
    private let scrimLayer = CALayer()
    private let overlayMaskLayer = CAShapeLayer()
    private let outerBorderLayer = CAShapeLayer()
    private let innerRimLayer = CAShapeLayer()
    private let chevronImageView = NSImageView(frame: .zero)

    private var currentEdge: CameraTuckEdge = .right
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?
    private var lastMaskCacheKey: MaskCacheKey?
    private var lastSymbolKey: SymbolCacheKey?

    private struct MaskCacheKey: Equatable {
        let widthX2: Int
        let heightX2: Int
        let edge: CameraTuckEdge
    }

    private struct SymbolCacheKey: Equatable {
        let edge: CameraTuckEdge
        let pointSize: Int
    }

    var onHoverExited: (() -> Void)?

    private(set) var currentSymbolNameForTesting: String?
    private(set) var configuredEdgeForTesting: CameraTuckEdge?
    var isHoveredForTesting: Bool { isHovered }

    override init(frame frameRect: NSRect) {
        self.visualEffectView = NSVisualEffectView(frame: NSRect(origin: .zero, size: frameRect.size))
        self.overlayView = NSView(frame: NSRect(origin: .zero, size: frameRect.size))

        super.init(frame: frameRect)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        visualEffectView.material = .hudWindow
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.state = .active
        visualEffectView.appearance = NSAppearance(named: .vibrantDark)
        visualEffectView.autoresizingMask = [.width, .height]

        overlayView.wantsLayer = true
        overlayView.layer?.backgroundColor = NSColor.clear.cgColor
        overlayView.autoresizingMask = [.width, .height]

        let noActions: [String: CAAction] = [
            "path": NSNull(),
            "frame": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "backgroundColor": NSNull(),
            "strokeColor": NSNull()
        ]
        scrimLayer.actions = noActions
        overlayMaskLayer.actions = noActions
        outerBorderLayer.actions = noActions
        innerRimLayer.actions = noActions

        scrimLayer.backgroundColor = Self.scrimColor(hovered: false)
        overlayView.layer?.addSublayer(scrimLayer)

        outerBorderLayer.fillColor = nil
        outerBorderLayer.strokeColor = NSColor(white: 0.0, alpha: 0.36).cgColor
        outerBorderLayer.lineWidth = 0.75
        outerBorderLayer.lineCap = .round
        outerBorderLayer.lineJoin = .round
        overlayView.layer?.addSublayer(outerBorderLayer)

        innerRimLayer.fillColor = nil
        innerRimLayer.strokeColor = Self.innerRimColor(hovered: false)
        innerRimLayer.lineWidth = 1.0
        innerRimLayer.lineCap = .round
        innerRimLayer.lineJoin = .round
        overlayView.layer?.addSublayer(innerRimLayer)

        overlayView.layer?.mask = overlayMaskLayer

        chevronImageView.imageScaling = .scaleNone
        chevronImageView.contentTintColor = Self.chevronTintColor(hovered: false)
        chevronImageView.wantsLayer = true
        chevronImageView.layer?.shadowColor = NSColor.black.cgColor
        chevronImageView.layer?.shadowOpacity = 0.38
        chevronImageView.layer?.shadowRadius = 2.0
        chevronImageView.layer?.shadowOffset = CGSize(width: 0, height: -0.5)

        addSubview(visualEffectView)
        addSubview(overlayView)
        addSubview(chevronImageView)

        setAccessibilityRole(.button)
        setAccessibilityLabel("Show Camera Overlay")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        superview?.menu(for: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.pointingHand.set()
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true, animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false, animated: true)
        onHoverExited?()
    }

    func resetHoverState() {
        setHovered(false, animated: false)
    }

    func configure(for edge: CameraTuckEdge) {
        currentEdge = edge
        configuredEdgeForTesting = edge
        updateSymbolIfNeeded()
        updateGeometryAndMasks()
        layoutChevron(animated: false)
    }

    override func layout() {
        super.layout()
        updateSymbolIfNeeded()
        updateGeometryAndMasks()
        layoutChevron(animated: false)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        lastMaskCacheKey = nil
        updateGeometryAndMasks()
    }

    private func setHovered(_ hovered: Bool, animated: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        let targetScrim = Self.scrimColor(hovered: hovered)
        let targetRim = Self.innerRimColor(hovered: hovered)
        let targetTint = Self.chevronTintColor(hovered: hovered)

        if animated {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.14)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            scrimLayer.backgroundColor = targetScrim
            innerRimLayer.strokeColor = targetRim
            CATransaction.commit()
            chevronImageView.contentTintColor = targetTint
            layoutChevron(animated: true)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scrimLayer.backgroundColor = targetScrim
            innerRimLayer.strokeColor = targetRim
            CATransaction.commit()
            chevronImageView.contentTintColor = targetTint
            layoutChevron(animated: false)
        }
    }

    private func updateSymbolIfNeeded() {
        let pointSize = bounds.height < 80 ? max(18, Int(round(bounds.height * 0.28))) : 26
        let key = SymbolCacheKey(edge: currentEdge, pointSize: pointSize)
        guard lastSymbolKey != key else { return }
        lastSymbolKey = key
        let symbolName = (currentEdge == .left) ? "chevron.compact.right" : "chevron.compact.left"
        currentSymbolNameForTesting = symbolName
        let config = NSImage.SymbolConfiguration(pointSize: CGFloat(pointSize), weight: .semibold)
        chevronImageView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Show Camera")?
            .withSymbolConfiguration(config)
    }

    private func layoutChevron(animated: Bool) {
        let nudge: CGFloat = isHovered ? (currentEdge == .left ? 1.5 : -1.5) : 0
        // Slight optical bias away from the bezel edge so the compact chevron feels centered inside the rounded tab.
        let opticalOffset: CGFloat = (currentEdge == .left) ? -0.5 : 0.5
        let targetFrame = NSRect(
            x: opticalOffset + nudge,
            y: 0,
            width: bounds.width,
            height: bounds.height
        )
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.chevronImageView.animator().frame = targetFrame
            }
        } else {
            chevronImageView.frame = targetFrame
        }
    }

    private func updateGeometryAndMasks() {
        let rect = bounds
        guard rect.width > 1, rect.height > 1 else { return }

        visualEffectView.frame = rect
        overlayView.frame = rect
        let r = Self.effectiveCornerRadius(for: rect.size)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrimLayer.frame = rect
        overlayMaskLayer.frame = rect
        overlayMaskLayer.path = Self.bezelFlushTabPath(in: rect, edge: currentEdge, cornerRadius: r)
        outerBorderLayer.frame = rect
        outerBorderLayer.path = Self.openBezelRimPath(in: rect, edge: currentEdge, cornerRadius: r, inset: 0.375)
        innerRimLayer.frame = rect
        innerRimLayer.path = Self.openBezelRimPath(in: rect, edge: currentEdge, cornerRadius: max(0, r - 0.75), inset: 0.75)
        CATransaction.commit()

        let cacheKey = MaskCacheKey(
            widthX2: Int((rect.width * 2).rounded()),
            heightX2: Int((rect.height * 2).rounded()),
            edge: currentEdge
        )
        if lastMaskCacheKey != cacheKey {
            lastMaskCacheKey = cacheKey
            visualEffectView.maskImage = Self.makeMaskImage(size: rect.size, edge: currentEdge, cornerRadius: r)
        }
    }

    static func effectiveCornerRadius(for size: CGSize) -> CGFloat {
        min(12, min(size.width * 0.45, size.height * 0.25))
    }

    /// Closed silhouette path: square (`0 pt`) corners flush with the screen bezel, rounded (`cornerRadius`) inner corners.
    nonisolated static func bezelFlushTabPath(in rect: CGRect, edge: CameraTuckEdge, cornerRadius: CGFloat) -> CGPath {
        let r = max(0, min(cornerRadius, min(rect.width, rect.height * 0.5)))
        let path = CGMutablePath()
        switch edge {
        case .right:
            // Flush against right bezel (maxX): rounded top-left & bottom-left, square top-right & bottom-right.
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                tangent2End: CGPoint(x: rect.minX, y: rect.maxY),
                radius: r
            )
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.maxX, y: rect.maxY),
                radius: r
            )
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.closeSubpath()
        case .left:
            // Flush against left bezel (minX): rounded top-right & bottom-right, square top-left & bottom-left.
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                tangent2End: CGPoint(x: rect.maxX, y: rect.maxY),
                radius: r
            )
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.minX, y: rect.maxY),
                radius: r
            )
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }

    /// Open 3-sided border/specular rim path omitting the vertical bezel-flush edge so no seam appears on the monitor edge.
    nonisolated static func openBezelRimPath(
        in rect: CGRect,
        edge: CameraTuckEdge,
        cornerRadius: CGFloat,
        inset: CGFloat
    ) -> CGPath {
        let minY = rect.minY + inset
        let maxY = rect.maxY - inset
        let path = CGMutablePath()
        guard maxY > minY else { return path }
        let r = max(0, min(cornerRadius, (maxY - minY) * 0.5))
        switch edge {
        case .right:
            let innerX = rect.minX + inset
            let rClamped = min(r, max(0, rect.maxX - innerX))
            path.move(to: CGPoint(x: rect.maxX, y: minY))
            path.addArc(
                tangent1End: CGPoint(x: innerX, y: minY),
                tangent2End: CGPoint(x: innerX, y: maxY),
                radius: rClamped
            )
            path.addArc(
                tangent1End: CGPoint(x: innerX, y: maxY),
                tangent2End: CGPoint(x: rect.maxX, y: maxY),
                radius: rClamped
            )
            path.addLine(to: CGPoint(x: rect.maxX, y: maxY))
        case .left:
            let innerX = rect.maxX - inset
            let rClamped = min(r, max(0, innerX - rect.minX))
            path.move(to: CGPoint(x: rect.minX, y: minY))
            path.addArc(
                tangent1End: CGPoint(x: innerX, y: minY),
                tangent2End: CGPoint(x: innerX, y: maxY),
                radius: rClamped
            )
            path.addArc(
                tangent1End: CGPoint(x: innerX, y: maxY),
                tangent2End: CGPoint(x: rect.minX, y: maxY),
                radius: rClamped
            )
            path.addLine(to: CGPoint(x: rect.minX, y: maxY))
        }
        return path
    }

    private static func makeMaskImage(size: CGSize, edge: CameraTuckEdge, cornerRadius: CGFloat) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.addPath(bezelFlushTabPath(in: rect, edge: edge, cornerRadius: cornerRadius))
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillPath()
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func scrimColor(hovered: Bool) -> CGColor {
        NSColor(white: 0.06, alpha: hovered ? 0.28 : 0.44).cgColor
    }

    private static func innerRimColor(hovered: Bool) -> CGColor {
        NSColor(white: 1.0, alpha: hovered ? 0.32 : 0.18).cgColor
    }

    private static func chevronTintColor(hovered: Bool) -> NSColor {
        NSColor(white: 1.0, alpha: hovered ? 1.0 : 0.84)
    }
}

// MARK: - GPU-Composited Camera Overlay Content View

final class CameraOverlayContentView: NSView {
    private static let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])
    private static let featheredMaskDecode: [CGFloat] = [1, 0]

    private struct MaskSignature: Equatable {
        let width: Int
        let height: Int
        let scaleX100: Int
        let shape: CameraShape
        let edgeStyle: CameraEdgeStyle
        let cornerRadiusX10: Int
        let featherX1000: Int
        let borderWidthX10: Int
        let isFullScreen: Bool

        func hasSameStyleAndScale(as other: MaskSignature) -> Bool {
            scaleX100 == other.scaleX100
                && shape == other.shape
                && edgeStyle == other.edgeStyle
                && cornerRadiusX10 == other.cornerRadiusX10
                && featherX1000 == other.featherX1000
                && borderWidthX10 == other.borderWidthX10
        }
    }

    private let cameraName: String
    private var session: AVCaptureSession
    private var profile: CameraDeviceProfile
    private(set) var isFullScreen: Bool = false

    var currentProfile: CameraDeviceProfile { profile }
    var isCaptionVisible: Bool { !captionPillView.isHidden }
    var videoFrameInContent: CGRect { sharpVideoHostView.frame }
    var captionFrameInContent: CGRect { captionPillView.frame }
    var tuckHandleFrameInContent: CGRect { tuckHandleView.frame }
    var tuckHandleSymbolNameForTesting: String? { tuckHandleView.currentSymbolNameForTesting }
    var tuckHandleConfiguredEdgeForTesting: CameraTuckEdge? { tuckHandleView.configuredEdgeForTesting }
    var isTuckHandleHoveredForTesting: Bool { tuckHandleView.isHoveredForTesting }
    var onTuckHandleHoverExited: (() -> Void)? {
        get { tuckHandleView.onHoverExited }
        set { tuckHandleView.onHoverExited = newValue }
    }
    var captionAlphaForTesting: CGFloat { captionPillView.alphaValue }
    var isVideoHostHiddenForTesting: Bool { sharpVideoHostView.isHidden }

    func setCaptionAlphaForTesting(_ alpha: CGFloat) {
        captionPillView.alphaValue = alpha
    }

    // Primary sharp video host
    private let sharpVideoHostView: NSView
    private let sharpPreviewLayer: AVCaptureVideoPreviewLayer

    // Optional un-mirrored caption pill centered underneath the video cutout
    private let captionPillView = CameraCaptionPillView(frame: .zero)

    // Reused mask layers to avoid allocating new CALayers on every rebuild
    private let hoverMaskLayer = CAShapeLayer()
    private let sharpMaskLayer = CAShapeLayer()
    private let featheredMaskLayer = CALayer()

    // Optional crisp border overlay (Clean style)
    private let borderLayer = CAShapeLayer()

    // Hover blur overlay (for Fade & Blur cursor hover behavior).
    // Intentionally kept as NSVisualEffectView rather than NSGlassEffectView per Liquid Glass HIG:
    // blurring raw live camera media should use blur/vibrancy, never refractive Liquid Glass.
    private let hoverBlurView: NSVisualEffectView
    private var wantsHoverBlur = false

    // PiP-style edge tuck handle (dark smoked-glass tab flush to the screen bezel)
    private let tuckHandleView: CameraPiPTuckTabView
    private var tuckedEdge: CameraTuckEdge? = nil

    // Drag tracking state
    private var dragStartMouseScreen: NSPoint?
    private var dragStartWindowOrigin: NSPoint?
    private var dragStartedWhileTucked: Bool = false
    private var activeLatchedPosition: CameraSmartPosition? = nil

    var isDragging: Bool { dragStartMouseScreen != nil }

    // Cached mask signature to avoid redundant CGImage regeneration
    private var lastMaskSignature: MaskSignature?
    private(set) var isAnimatingFrameTransition: Bool = false
    private var frameAnimationGeneration: UInt64 = 0
    private var isAnimatingTuckVisibility: Bool = false
    private var tuckAnimationGeneration: UInt64 = 0
    private(set) var featheredMaskRebuildCountForTesting: Int = 0
    var featheredMaskImageForTesting: CGImage? {
        guard let contents = featheredMaskLayer.contents else { return nil }
        let ref = contents as CFTypeRef
        guard CFGetTypeID(ref) == CGImage.typeID else { return nil }
        return (ref as! CGImage)
    }

    var wantsWindowShadow: Bool {
        profile.edgeStyle == .clean
    }

    var onPositionCommitted: ((NSPoint, CameraSmartPosition?) -> Void)?
    var onContextMenuAction: ((CameraContextMenuAction) -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onShiftOptionClickTuck: (() -> Void)?
    var onNeedsZOrderSync: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func isPointInTuckHandle(_ localPoint: NSPoint) -> Bool {
        !tuckHandleView.isHidden && tuckHandleView.frame.contains(localPoint)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // M7: While tucked, restrict hit-testing strictly to the peeking chevron handle so the
        // rest of the borderless panel never intercepts clicks.
        if tuckedEdge != nil && !isDragging {
            let localPoint = convert(point, from: superview)
            guard isPointInTuckHandle(localPoint) else {
                return nil
            }
        }
        return super.hitTest(point)
    }

    init(frame: NSRect, cameraName: String, session: AVCaptureSession, profile: CameraDeviceProfile) {
        self.cameraName = cameraName
        self.session = session
        self.profile = profile

        self.sharpVideoHostView = NSView(frame: NSRect(origin: .zero, size: frame.size))
        self.sharpVideoHostView.wantsLayer = true

        self.sharpPreviewLayer = AVCaptureVideoPreviewLayer()
        self.sharpPreviewLayer.videoGravity = .resizeAspectFill
        self.sharpPreviewLayer.session = session

        self.captionPillView.isHidden = true

        self.hoverBlurView = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        self.hoverBlurView.material = .hudWindow
        self.hoverBlurView.blendingMode = .withinWindow
        self.hoverBlurView.state = .inactive
        self.hoverBlurView.wantsLayer = true
        self.hoverBlurView.alphaValue = 0
        self.hoverBlurView.isHidden = true

        self.tuckHandleView = CameraPiPTuckTabView(frame: NSRect(x: 0, y: 0, width: CameraTuckEdge.handlePeekWidth, height: 96))
        self.tuckHandleView.isHidden = true
        self.tuckHandleView.alphaValue = 0

        super.init(frame: frame)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        addSubview(sharpVideoHostView)
        addSubview(hoverBlurView)
        addSubview(captionPillView)
        addSubview(tuckHandleView)

        sharpVideoHostView.layer?.addSublayer(sharpPreviewLayer)

        borderLayer.fillColor = NSColor.clear.cgColor
        layer?.addSublayer(borderLayer)

        apply(profile: profile)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        layoutLayersAndMasks(forceMaskUpdate: false)
        layoutTuckHandle()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutLayersAndMasks(forceMaskUpdate: false)
    }

    func setTuckedEdge(_ edge: CameraTuckEdge?, animated: Bool) {
        tuckAnimationGeneration &+= 1
        let animGen = tuckAnimationGeneration
        tuckedEdge = edge
        let isTucked = (edge != nil)
        if let edge {
            tuckHandleView.isHidden = false
            layoutTuckHandle()
            tuckHandleView.configure(for: edge)
            wantsHoverBlur = false
            hoverBlurView.alphaValue = 0
            hoverBlurView.isHidden = true
            hoverBlurView.state = .inactive
        } else {
            tuckHandleView.resetHoverState()
            sharpVideoHostView.isHidden = false
            sharpPreviewLayer.isHidden = false
            if profile.caption.hasVisibleText {
                captionPillView.isHidden = false
            }
        }

        let targetVideoAlpha: CGFloat = isTucked ? 0.0 : 1.0
        let targetHandleAlpha: CGFloat = isTucked ? 1.0 : 0.0
        borderLayer.isHidden = isTucked || !(profile.edgeStyle == .clean && profile.borderWidth > 0.1)

        if animated {
            isAnimatingTuckVisibility = true
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.sharpVideoHostView.animator().alphaValue = targetVideoAlpha
                self.captionPillView.animator().alphaValue = targetVideoAlpha
                self.tuckHandleView.animator().alphaValue = targetHandleAlpha
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.tuckAnimationGeneration == animGen else { return }
                    self.isAnimatingTuckVisibility = false
                    if self.tuckedEdge == nil {
                        self.tuckHandleView.isHidden = true
                        self.sharpVideoHostView.alphaValue = 1.0
                        self.captionPillView.alphaValue = 1.0
                    } else {
                        self.sharpVideoHostView.isHidden = true
                        self.sharpPreviewLayer.isHidden = true
                        self.captionPillView.isHidden = true
                    }
                }
            })
        } else {
            isAnimatingTuckVisibility = false
            sharpVideoHostView.alphaValue = targetVideoAlpha
            sharpVideoHostView.isHidden = isTucked
            sharpPreviewLayer.isHidden = isTucked
            captionPillView.alphaValue = targetVideoAlpha
            tuckHandleView.alphaValue = targetHandleAlpha
            tuckHandleView.isHidden = !isTucked
            if isTucked {
                captionPillView.isHidden = true
            } else {
                layoutLayersAndMasks(forceMaskUpdate: false)
            }
        }
    }

    private func layoutTuckHandle() {
        guard let edge = tuckedEdge else { return }
        let videoRect = sharpVideoHostView.frame.height > 1 ? sharpVideoHostView.frame : bounds
        let handleW = CameraTuckEdge.handlePeekWidth
        let handleH = min(112, max(68, round(videoRect.height * 0.56)))
        let y = videoRect.minY + round((videoRect.height - handleH) * 0.5)
        let x: CGFloat = (edge == .left) ? (bounds.width - handleW) : 0
        tuckHandleView.frame = NSRect(x: x, y: y, width: handleW, height: handleH)
        tuckHandleView.configure(for: edge)
    }

    func setFullScreen(_ fullScreen: Bool, deferMaskRebuild: Bool = false) {
        guard isFullScreen != fullScreen else { return }
        isFullScreen = fullScreen
        if !deferMaskRebuild {
            layoutLayersAndMasks(forceMaskUpdate: true)
        }
    }

    @discardableResult
    func beginAnimatedFrameTransition() -> UInt64 {
        frameAnimationGeneration &+= 1
        isAnimatingFrameTransition = true
        return frameAnimationGeneration
    }

    func endAnimatedFrameTransition(generation: UInt64) {
        guard generation == frameAnimationGeneration else { return }
        isAnimatingFrameTransition = false
        layoutLayersAndMasks(forceMaskUpdate: false)
    }

    func apply(profile: CameraDeviceProfile) {
        self.profile = profile.clamped()
        let expectedSize = self.profile.overlaySize
        let roundedBounds = CGSize(width: round(bounds.width), height: round(bounds.height))
        // M10: Defer mask rebuild when a non-fullscreen edit also changes overlay dimensions so
        // the imminent `setFrame` / `layout()` pass builds the feathered CGImage mask once at the
        // final bounds rather than twice (old bounds + new bounds).
        if !isFullScreen && roundedBounds.width > 1 && roundedBounds != expectedSize {
            needsLayout = true
            return
        }
        layoutLayersAndMasks(forceMaskUpdate: false)
    }

    func updateSession(_ newSession: AVCaptureSession) {
        guard session !== newSession else { return }
        session = newSession
        sharpPreviewLayer.session = newSession
    }

    func detachSession() {
        sharpPreviewLayer.session = nil
    }

    func setHoverBlurVisible(_ visible: Bool, animated: Bool) {
        let targetAlpha: CGFloat = visible ? 0.72 : 0.0
        if visible == wantsHoverBlur
            && hoverBlurView.isHidden == !visible
            && (animated || abs(hoverBlurView.alphaValue - targetAlpha) < 0.001) {
            return
        }
        wantsHoverBlur = visible
        if visible {
            hoverBlurView.state = .active
            hoverBlurView.isHidden = false
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                self.hoverBlurView.animator().alphaValue = targetAlpha
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.wantsHoverBlur else { return }
                    self.hoverBlurView.isHidden = true
                    self.hoverBlurView.state = .inactive
                }
            })
        } else {
            hoverBlurView.alphaValue = targetAlpha
            hoverBlurView.isHidden = !visible
            hoverBlurView.state = visible ? .active : .inactive
        }
    }

    // MARK: - Layer Layout & Edge Style Composition

    private func layoutLayersAndMasks(forceMaskUpdate: Bool) {
        let bounds = self.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let captionLayout = profile.captionLayout(forVideoWidth: bounds.width)
        let reservedCaptionHeight: CGFloat
        if isFullScreen {
            reservedCaptionHeight = 0
        } else {
            reservedCaptionHeight = captionLayout.totalHeight > 0
                ? min(captionLayout.totalHeight, max(0, bounds.height - 40))
                : 0
        }
        let videoRect = CGRect(
            x: 0,
            y: reservedCaptionHeight,
            width: bounds.width,
            height: max(1, bounds.height - reservedCaptionHeight)
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        sharpVideoHostView.frame = videoRect
        hoverBlurView.frame = videoRect

        // Set bounds + position (never `frame`) so non-identity zoom/mirror transforms are preserved.
        let hostBounds = sharpVideoHostView.bounds
        let hostCenter = CGPoint(x: hostBounds.midX, y: hostBounds.midY)
        sharpPreviewLayer.bounds = hostBounds
        sharpPreviewLayer.position = hostCenter

        // Apply horizontal mirroring and digital zoom solely to the video layer (caption stays un-mirrored).
        let z = CGFloat(profile.zoom)
        let xScale: CGFloat = profile.isMirrored ? -z : z
        sharpPreviewLayer.transform = CATransform3DMakeScale(xScale, z, 1.0)

        if sharpPreviewLayer.session !== session {
            sharpPreviewLayer.session = session
        }
        sharpPreviewLayer.isHidden = (tuckedEdge != nil && !isAnimatingTuckVisibility)

        // Position optional un-mirrored caption pill centered underneath the PiP cutout, or overlaid near the
        // bottom-center when full-screened so video fills the display edge-to-edge.
        if captionLayout.pillSize.height > 0 && (isFullScreen || reservedCaptionHeight > 0) {
            if isFullScreen {
                let maxPillW = max(36, bounds.width - 48)
                let pillW = min(maxPillW, captionLayout.pillSize.width)
                let pillH = min(max(24, bounds.height - 48), captionLayout.pillSize.height)
                captionPillView.frame = CGRect(
                    x: round((bounds.width - pillW) * 0.5),
                    y: 24,
                    width: pillW,
                    height: pillH
                )
            } else {
                let pillW = min(bounds.width, captionLayout.pillSize.width)
                let pillH = min(reservedCaptionHeight, captionLayout.pillSize.height)
                captionPillView.frame = CGRect(
                    x: round((bounds.width - pillW) * 0.5),
                    y: 0,
                    width: pillW,
                    height: pillH
                )
            }
            captionPillView.update(style: profile.caption, layout: captionLayout)
            captionPillView.isHidden = (tuckedEdge != nil && !isAnimatingTuckVisibility)
            if !isAnimatingTuckVisibility {
                captionPillView.alphaValue = (tuckedEdge != nil) ? 0.0 : 1.0
            }
        } else {
            captionPillView.isHidden = true
            captionPillView.frame = .zero
        }

        let maskSignature = MaskSignature(
            width: Int(videoRect.width.rounded()),
            height: Int(videoRect.height.rounded()),
            scaleX100: Int((scale * 100).rounded()),
            shape: profile.shape,
            edgeStyle: profile.edgeStyle,
            cornerRadiusX10: Int((profile.cornerRadius * 10).rounded()),
            featherX1000: Int((profile.edgeFeatherAmount * 1000).rounded()),
            borderWidthX10: Int((profile.borderWidth * 10).rounded()),
            isFullScreen: isFullScreen
        )

        let canDeferFeatheredMask = isAnimatingFrameTransition
            && !isFullScreen
            && profile.edgeStyle == .feathered
            && !forceMaskUpdate
            && (lastMaskSignature?.hasSameStyleAndScale(as: maskSignature) ?? true)

        if canDeferFeatheredMask {
            let localBounds = CGRect(origin: .zero, size: videoRect.size)
            hoverMaskLayer.frame = localBounds
            hoverMaskLayer.path = Self.shapePath(in: localBounds, shape: profile.shape, cornerRadius: profile.cornerRadius)
            if hoverBlurView.layer?.mask !== hoverMaskLayer {
                hoverBlurView.layer?.mask = hoverMaskLayer
            }
            if featheredMaskLayer.contents != nil {
                featheredMaskLayer.frame = localBounds
                if sharpVideoHostView.layer?.mask !== featheredMaskLayer {
                    sharpVideoHostView.layer?.mask = featheredMaskLayer
                }
            } else {
                sharpVideoHostView.layer?.mask = nil
                sharpVideoHostView.layer?.cornerRadius = 0
                sharpVideoHostView.layer?.masksToBounds = true
            }
        } else if forceMaskUpdate || maskSignature != lastMaskSignature {
            lastMaskSignature = maskSignature
            rebuildMasksAndBorders(videoRect: videoRect, scale: scale)
        } else if borderLayer.frame != videoRect {
            borderLayer.frame = videoRect
        }

        CATransaction.commit()
    }

    private func rebuildMasksAndBorders(videoRect: CGRect, scale: CGFloat) {
        let localBounds = CGRect(origin: .zero, size: videoRect.size)
        let minDim = min(localBounds.width, localBounds.height)
        let hostLayer = sharpVideoHostView.layer

        if isFullScreen {
            featheredMaskLayer.contents = nil
            hostLayer?.mask = nil
            hostLayer?.cornerRadius = 0
            hostLayer?.masksToBounds = true
            hoverBlurView.layer?.mask = nil
            borderLayer.path = nil
            borderLayer.borderWidth = 0
            borderLayer.isHidden = true
            return
        }

        let outerPath = shapePath(in: localBounds, cornerRadius: profile.cornerRadius)

        // Hover blur always matches the outer video silhouette using a reused CAShapeLayer.
        hoverMaskLayer.frame = localBounds
        hoverMaskLayer.path = outerPath
        if hoverBlurView.layer?.mask !== hoverMaskLayer {
            hoverBlurView.layer?.mask = hoverMaskLayer
        }

        switch profile.edgeStyle {
        case .feathered:
            hostLayer?.cornerRadius = 0
            hostLayer?.masksToBounds = false
            let featherRadius = max(4, minDim * CGFloat(profile.edgeFeatherAmount) * 0.55)
            let inset = featherRadius * 0.65
            let maskLayer = updatedFeatheredMaskLayer(
                bounds: localBounds,
                inset: inset,
                blurRadius: featherRadius,
                scale: scale
            )
            if hostLayer?.mask !== maskLayer {
                hostLayer?.mask = maskLayer
            }
            borderLayer.path = nil
            borderLayer.borderWidth = 0
            borderLayer.isHidden = true

        case .clean:
            featheredMaskLayer.contents = nil
            let showBorder = (profile.borderWidth > 0.1)
            let isNonSquareCircle = (profile.shape == .circle && abs(localBounds.width - localBounds.height) > 0.5)

            if isNonSquareCircle {
                hostLayer?.cornerRadius = 0
                hostLayer?.masksToBounds = false
                sharpMaskLayer.frame = localBounds
                sharpMaskLayer.path = outerPath
                if hostLayer?.mask !== sharpMaskLayer {
                    hostLayer?.mask = sharpMaskLayer
                }

                borderLayer.cornerRadius = 0
                borderLayer.borderWidth = 0
                if showBorder {
                    borderLayer.frame = videoRect
                    let half = profile.borderWidth * 0.5
                    borderLayer.path = shapePath(
                        in: localBounds.insetBy(dx: half, dy: half),
                        cornerRadius: max(0, profile.cornerRadius - half)
                    )
                    borderLayer.lineWidth = profile.borderWidth
                    borderLayer.strokeColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85).cgColor
                } else {
                    borderLayer.path = nil
                }
            } else {
                let (radius, curve) = nativeCornerStyle(for: localBounds)
                hostLayer?.mask = nil
                hostLayer?.cornerRadius = radius
                hostLayer?.cornerCurve = curve
                hostLayer?.masksToBounds = true

                borderLayer.path = nil
                borderLayer.frame = videoRect
                borderLayer.cornerRadius = radius
                borderLayer.cornerCurve = curve
                if showBorder {
                    borderLayer.borderWidth = profile.borderWidth
                    borderLayer.borderColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85).cgColor
                } else {
                    borderLayer.borderWidth = 0
                }
            }
            borderLayer.isHidden = (tuckedEdge != nil) || !showBorder
        }
    }

    private func nativeCornerStyle(for rect: CGRect) -> (radius: CGFloat, curve: CALayerCornerCurve) {
        let minDim = min(rect.width, rect.height)
        switch profile.shape {
        case .circle:
            return (minDim * 0.5, .circular)
        case .squircle:
            return (minDim * 0.28, .continuous)
        case .roundedRect:
            let clamped = min(max(profile.cornerRadius, 0), minDim * 0.5)
            return (clamped, .circular)
        }
    }

    private func shapePath(in rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        Self.shapePath(in: rect, shape: profile.shape, cornerRadius: cornerRadius)
    }

    nonisolated static func shapePath(in rect: CGRect, shape: CameraShape, cornerRadius: CGFloat) -> CGPath {
        switch shape {
        case .circle:
            return CGPath(ellipseIn: rect, transform: nil)
        case .squircle:
            let radius = min(rect.width, rect.height) * 0.28
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case .roundedRect:
            let maxRadius = min(rect.width, rect.height) * 0.5
            let clamped = min(max(cornerRadius, 0), maxRadius)
            return CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil)
        }
    }

    /// Pre-renders a smooth 8-bit grayscale alpha-feathered silhouette mask at full Retina `scale`
    /// as a cached 1-byte/pixel `CGImage` mask on GPU via `CIContext`, reusing `featheredMaskLayer`.
    private func updatedFeatheredMaskLayer(bounds: CGRect, inset: CGFloat, blurRadius: CGFloat, scale: CGFloat) -> CALayer {
        let maskLayer = featheredMaskLayer
        maskLayer.frame = bounds
        maskLayer.contentsScale = scale

        if let maskImage = Self.makeFeatheredMaskCGImage(
            size: bounds.size,
            inset: inset,
            blurRadius: blurRadius,
            scale: scale,
            shape: profile.shape,
            cornerRadius: profile.cornerRadius
        ) {
            maskLayer.contents = maskImage
            featheredMaskRebuildCountForTesting += 1
        }
        return maskLayer
    }

    static func makeFeatheredMaskCGImage(
        size: CGSize,
        inset: CGFloat,
        blurRadius: CGFloat,
        scale: CGFloat,
        shape: CameraShape,
        cornerRadius: CGFloat
    ) -> CGImage? {
        let pixelW = max(2, Int(ceil(size.width * scale)))
        let pixelH = max(2, Int(ceil(size.height * scale)))

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))

        let clampedInset = min(inset, min(size.width, size.height) * 0.42)
        let innerRect = CGRect(origin: .zero, size: size).insetBy(dx: clampedInset, dy: clampedInset)
        let innerRadius = max(0, cornerRadius - clampedInset)
        let path = shapePath(in: innerRect, shape: shape, cornerRadius: innerRadius)

        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.addPath(path)
        ctx.fillPath()

        guard let sharpCGImage = ctx.makeImage() else {
            return nil
        }

        let inputImage = CIImage(cgImage: sharpCGImage)
        let extent = CGRect(x: 0, y: 0, width: pixelW, height: pixelH)
        let blurredImage = inputImage
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(blurRadius * scale * 0.5))
            .cropped(to: extent)

        let maskSourceImage = Self.ciContext.createCGImage(
            blurredImage,
            from: extent,
            format: .L8,
            colorSpace: colorSpace
        ) ?? sharpCGImage

        guard let provider = maskSourceImage.dataProvider else {
            return nil
        }
        return CGImage(
            maskWidth: maskSourceImage.width,
            height: maskSourceImage.height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: maskSourceImage.bytesPerRow,
            provider: provider,
            decode: Self.featheredMaskDecode,
            shouldInterpolate: true
        )
    }

    // MARK: - Free Drag, PiP Edge Tuck, Option + Double-Click Full Screen & Magnetic Corner Snap

    nonisolated static func shouldTuckOnShiftOptionClick(
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags,
        isTucked: Bool,
        featureEnabled: Bool
    ) -> Bool {
        guard featureEnabled, !isTucked, clickCount == 1 else { return false }
        return modifierFlags.contains(.option) && modifierFlags.contains(.shift)
    }

    nonisolated static func shouldToggleFullScreen(
        clickCount: Int,
        optionHeld: Bool,
        shiftHeld: Bool = false,
        isTucked: Bool,
        isFullScreen: Bool,
        featureEnabled: Bool
    ) -> Bool {
        guard optionHeld, !shiftHeld, clickCount == 2, !isTucked else { return false }
        return featureEnabled || isFullScreen
    }

    private func scheduleZOrderSync() {
        guard onNeedsZOrderSync != nil else { return }
        onNeedsZOrderSync?()
        DispatchQueue.main.async { [weak self] in
            self?.onNeedsZOrderSync?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        defer { scheduleZOrderSync() }
        activeLatchedPosition = nil
        if tuckedEdge != nil {
            let localPoint = convert(event.locationInWindow, from: nil)
            guard isPointInTuckHandle(localPoint) else { return }
            dragStartedWhileTucked = true
            dragStartMouseScreen = NSEvent.mouseLocation
            dragStartWindowOrigin = window.frame.origin
            return
        }
        guard event.modifierFlags.contains(.option) else { return }

        if Self.shouldTuckOnShiftOptionClick(
            clickCount: event.clickCount,
            modifierFlags: event.modifierFlags,
            isTucked: false,
            featureEnabled: profile.shiftOptionClickToTuck
        ) {
            dragStartMouseScreen = nil
            dragStartWindowOrigin = nil
            dragStartedWhileTucked = false
            onShiftOptionClickTuck?()
            return
        }

        if Self.shouldToggleFullScreen(
            clickCount: event.clickCount,
            optionHeld: true,
            shiftHeld: event.modifierFlags.contains(.shift),
            isTucked: false,
            isFullScreen: isFullScreen,
            featureEnabled: profile.optionDoubleClickFullScreen
        ) {
            dragStartMouseScreen = nil
            dragStartWindowOrigin = nil
            dragStartedWhileTucked = false
            onToggleFullScreen?()
            return
        }

        guard !isFullScreen else { return }
        dragStartedWhileTucked = false
        dragStartMouseScreen = NSEvent.mouseLocation
        dragStartWindowOrigin = window.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isFullScreen,
              let window,
              let startMouse = dragStartMouseScreen,
              let startOrigin = dragStartWindowOrigin else { return }

        let currentMouse = NSEvent.mouseLocation
        let dx = currentMouse.x - startMouse.x
        let dy = currentMouse.y - startMouse.y

        // If user starts dragging a tucked handle back onto screen, reveal the live video immediately
        if dragStartedWhileTucked, tuckedEdge != nil, hypot(dx, dy) > 6 {
            if let panel = window as? CameraOverlayPanel {
                panel.clearTuckState()
            }
        }

        let rawOrigin = NSPoint(x: round(startOrigin.x + dx), y: round(startOrigin.y + dy))
        let proposedRect = NSRect(origin: rawOrigin, size: window.frame.size)
        let center = NSPoint(x: proposedRect.midX, y: proposedRect.midY)
        if let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(center, $0.frame, false) }) ?? window.screen {
            let latched = CameraSmartPosition.latchedDragOrigin(
                rawOrigin: rawOrigin,
                size: window.frame.size,
                in: targetScreen.visibleFrame,
                currentLatchedPosition: activeLatchedPosition
            )
            if latched.latchedPosition != activeLatchedPosition, latched.latchedPosition != nil {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            activeLatchedPosition = latched.latchedPosition
            window.setFrameOrigin(latched.origin)
        } else {
            activeLatchedPosition = nil
            window.setFrameOrigin(rawOrigin)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let window else { return }
        defer { onNeedsZOrderSync?() }
        guard let startMouse = dragStartMouseScreen else {
            if let panel = window as? CameraOverlayPanel, !panel.isTucked {
                let shouldIgnore = !event.modifierFlags.contains(.option)
                if panel.ignoresMouseEvents != shouldIgnore {
                    panel.ignoresMouseEvents = shouldIgnore
                }
            }
            return
        }
        let wasStartedWhileTucked = dragStartedWhileTucked
        dragStartMouseScreen = nil
        dragStartWindowOrigin = nil
        dragStartedWhileTucked = false
        activeLatchedPosition = nil

        let currentMouse = NSEvent.mouseLocation
        let dragDistance = hypot(currentMouse.x - startMouse.x, currentMouse.y - startMouse.y)

        // Simple click on a tucked PiP handle smoothly slides the camera back on-screen
        if wasStartedWhileTucked && dragDistance <= 6, let panel = window as? CameraOverlayPanel {
            panel.untuck(animated: true)
            return
        }

        // Ignore stationary Option-clicks (e.g. click 1 of an Option + double-click) so the overlay doesn't jump.
        if !wasStartedWhileTucked && dragDistance <= 3 {
            if let panel = window as? CameraOverlayPanel, !panel.isTucked {
                let shouldIgnore = !event.modifierFlags.contains(.option)
                if panel.ignoresMouseEvents != shouldIgnore {
                    panel.ignoresMouseEvents = shouldIgnore
                }
            }
            return
        }

        let currentFrame = window.frame
        let center = NSPoint(x: currentFrame.midX, y: currentFrame.midY)
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(center, $0.frame, false) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(currentFrame) })
            ?? window.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let targetScreen else {
            if let panel = window as? CameraOverlayPanel, !panel.isTucked {
                let shouldIgnore = !event.modifierFlags.contains(.option)
                if panel.ignoresMouseEvents != shouldIgnore {
                    panel.ignoresMouseEvents = shouldIgnore
                }
            }
            return
        }

        // Check if the camera was dragged past an outer left/right edge to tuck (macOS PiP style)
        let allScreenFrames = NSScreen.screens.map(\.frame)
        if let tuckEdge = CameraTuckEdge.detectedTuckEdge(
            for: currentFrame,
            in: targetScreen.visibleFrame,
            allScreenFrames: allScreenFrames,
            screenFrame: targetScreen.frame
        ), let panel = window as? CameraOverlayPanel {
            panel.tuck(to: tuckEdge, in: targetScreen.visibleFrame, animated: true)
            return
        }

        let result = CameraSmartPosition.snappedFrame(
            from: currentFrame.origin,
            size: currentFrame.size,
            in: targetScreen.visibleFrame
        )

        if let panel = window as? CameraOverlayPanel {
            panel.updateFrame(result.frame, animated: true)
            if !panel.isTucked {
                let shouldIgnore = !event.modifierFlags.contains(.option)
                if panel.ignoresMouseEvents != shouldIgnore {
                    panel.ignoresMouseEvents = shouldIgnore
                }
            }
        } else {
            window.setFrame(result.frame, display: true, animate: true)
        }

        onPositionCommitted?(result.frame.origin, result.snappedPosition)
        if wasStartedWhileTucked, let panel = window as? CameraOverlayPanel, !panel.isTucked {
            panel.onTuckStateChanged?(nil)
        }
    }

    // MARK: - Right-Click Context Menu

    override func menu(for event: NSEvent) -> NSMenu? {
        if tuckedEdge != nil {
            let localPoint = convert(event.locationInWindow, from: nil)
            guard isPointInTuckHandle(localPoint) else { return nil }
        }
        if onNeedsZOrderSync != nil {
            DispatchQueue.main.async { [weak self] in
                self?.onNeedsZOrderSync?()
            }
        }
        let menu = NSMenu(title: cameraName)

        let header = NSMenuItem(title: cameraName, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let cycleItem = NSMenuItem(title: "Cycle Corner", action: #selector(handleCycleCorner), keyEquivalent: "")
        cycleItem.target = self
        menu.addItem(cycleItem)

        let snapMenu = NSMenu(title: "Snap To")
        for pos in CameraSmartPosition.allCases {
            let item = NSMenuItem(title: pos.title, action: #selector(handleSnapTo(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pos.rawValue
            item.state = (profile.customOrigin == nil && profile.position == pos) ? .on : .off
            snapMenu.addItem(item)
        }
        let snapRoot = NSMenuItem(title: "Snap To", action: nil, keyEquivalent: "")
        snapRoot.submenu = snapMenu
        menu.addItem(snapRoot)

        let layerMenu = NSMenu(title: "Layer Order")
        let lowerBound = CameraDeviceProfile.layerIndexRange.lowerBound
        let upperBound = CameraDeviceProfile.layerIndexRange.upperBound
        let canBringForward = profile.layerIndex > lowerBound
        let bringForwardItem = NSMenuItem(
            title: canBringForward ? "Bring Forward (#\(profile.layerIndex - 1))" : "Bring Forward",
            action: canBringForward ? #selector(handleSetLayerIndex(_:)) : nil,
            keyEquivalent: ""
        )
        bringForwardItem.target = self
        bringForwardItem.representedObject = profile.layerIndex - 1
        bringForwardItem.isEnabled = canBringForward
        layerMenu.addItem(bringForwardItem)

        let canSendBackward = profile.layerIndex < upperBound
        let sendBackwardItem = NSMenuItem(
            title: canSendBackward ? "Send Backward (#\(profile.layerIndex + 1))" : "Send Backward",
            action: canSendBackward ? #selector(handleSetLayerIndex(_:)) : nil,
            keyEquivalent: ""
        )
        sendBackwardItem.target = self
        sendBackwardItem.representedObject = profile.layerIndex + 1
        sendBackwardItem.isEnabled = canSendBackward
        layerMenu.addItem(sendBackwardItem)

        layerMenu.addItem(.separator())
        for index in 0...5 {
            let itemTitle = (index == 0) ? "#0 (Top)" : "#\(index)"
            let item = NSMenuItem(title: itemTitle, action: #selector(handleSetLayerIndex(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = index
            item.state = (profile.layerIndex == index) ? .on : .off
            layerMenu.addItem(item)
        }
        let layerRoot = NSMenuItem(title: "Layer Order (#\(profile.layerIndex))", action: nil, keyEquivalent: "")
        layerRoot.submenu = layerMenu
        menu.addItem(layerRoot)

        if isFullScreen || profile.optionDoubleClickFullScreen {
            let fullScreenItem = NSMenuItem(
                title: isFullScreen ? "Exit Full Screen" : "Enter Full Screen",
                action: #selector(handleToggleFullScreen),
                keyEquivalent: ""
            )
            fullScreenItem.target = self
            menu.addItem(fullScreenItem)
        }

        if tuckedEdge != nil {
            let untuckItem = NSMenuItem(title: "Untuck Camera", action: #selector(handleUntuck), keyEquivalent: "")
            untuckItem.target = self
            menu.addItem(untuckItem)
        } else {
            let tuckLeftItem = NSMenuItem(title: "Tuck to Left Edge", action: #selector(handleTuckLeft), keyEquivalent: "")
            tuckLeftItem.target = self
            menu.addItem(tuckLeftItem)

            let tuckRightItem = NSMenuItem(title: "Tuck to Right Edge", action: #selector(handleTuckRight), keyEquivalent: "")
            tuckRightItem.target = self
            menu.addItem(tuckRightItem)
        }

        menu.addItem(.separator())

        let edgeMenu = NSMenu(title: "Edge Style")
        for style in CameraEdgeStyle.allCases {
            let item = NSMenuItem(title: style.title, action: #selector(handleSetEdgeStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = (profile.edgeStyle == style) ? .on : .off
            edgeMenu.addItem(item)
        }
        let edgeRoot = NSMenuItem(title: "Edge Style", action: nil, keyEquivalent: "")
        edgeRoot.submenu = edgeMenu
        menu.addItem(edgeRoot)

        let shapeMenu = NSMenu(title: "Shape")
        for shape in CameraShape.allCases {
            let item = NSMenuItem(title: shape.title, action: #selector(handleSetShape(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = shape.rawValue
            item.state = (profile.shape == shape) ? .on : .off
            shapeMenu.addItem(item)
        }
        let shapeRoot = NSMenuItem(title: "Shape", action: nil, keyEquivalent: "")
        shapeRoot.submenu = shapeMenu
        menu.addItem(shapeRoot)

        let aspectMenu = NSMenu(title: "Aspect Ratio")
        for ratio in CameraAspectRatio.allCases {
            let item = NSMenuItem(title: ratio.title, action: #selector(handleSetAspectRatio(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ratio.rawValue
            item.state = (profile.aspectRatio == ratio) ? .on : .off
            aspectMenu.addItem(item)
        }
        let aspectRoot = NSMenuItem(title: "Aspect Ratio", action: nil, keyEquivalent: "")
        aspectRoot.submenu = aspectMenu
        menu.addItem(aspectRoot)

        let hoverMenu = NSMenu(title: "Cursor Hover")
        for behavior in CameraHoverBehavior.allCases {
            let item = NSMenuItem(title: behavior.title, action: #selector(handleSetHoverBehavior(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = behavior.rawValue
            item.state = (profile.hoverBehavior == behavior) ? .on : .off
            hoverMenu.addItem(item)
        }
        let hoverRoot = NSMenuItem(title: "Cursor Hover", action: nil, keyEquivalent: "")
        hoverRoot.submenu = hoverMenu
        menu.addItem(hoverRoot)

        let mirrorItem = NSMenuItem(title: "Mirror Horizontally", action: #selector(handleToggleMirror), keyEquivalent: "")
        mirrorItem.target = self
        mirrorItem.state = profile.isMirrored ? .on : .off
        menu.addItem(mirrorItem)

        menu.addItem(.separator())

        let hideThisItem = NSMenuItem(title: "Hide This Camera", action: #selector(handleHideThisCamera), keyEquivalent: "")
        hideThisItem.target = self
        menu.addItem(hideThisItem)

        let hideAllItem = NSMenuItem(title: "Hide All Cameras", action: #selector(handleHideAllCameras), keyEquivalent: "")
        hideAllItem.target = self
        menu.addItem(hideAllItem)

        return menu
    }

    @objc private func handleCycleCorner() {
        onContextMenuAction?(.cycleCorner)
    }

    @objc private func handleSnapTo(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let pos = CameraSmartPosition(rawValue: raw) else { return }
        onContextMenuAction?(.snapTo(pos))
    }

    @objc private func handleSetLayerIndex(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int else { return }
        onContextMenuAction?(.setLayerIndex(index))
    }

    @objc private func handleTuckLeft() {
        onContextMenuAction?(.tuck(.left))
    }

    @objc private func handleTuckRight() {
        onContextMenuAction?(.tuck(.right))
    }

    @objc private func handleUntuck() {
        onContextMenuAction?(.untuck)
    }

    @objc private func handleToggleFullScreen() {
        onContextMenuAction?(.toggleFullScreen)
    }

    @objc private func handleSetEdgeStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = CameraEdgeStyle(rawValue: raw) else { return }
        onContextMenuAction?(.setEdgeStyle(style))
    }

    @objc private func handleSetShape(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let shape = CameraShape(rawValue: raw) else { return }
        onContextMenuAction?(.setShape(shape))
    }

    @objc private func handleSetAspectRatio(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let ratio = CameraAspectRatio(rawValue: raw) else { return }
        onContextMenuAction?(.setAspectRatio(ratio))
    }

    @objc private func handleSetHoverBehavior(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let behavior = CameraHoverBehavior(rawValue: raw) else { return }
        onContextMenuAction?(.setHoverBehavior(behavior))
    }

    @objc private func handleToggleMirror() {
        onContextMenuAction?(.toggleMirror)
    }

    @objc private func handleHideThisCamera() {
        onContextMenuAction?(.hideThisCamera)
    }

    @objc private func handleHideAllCameras() {
        onContextMenuAction?(.hideAllCameras)
    }
}
