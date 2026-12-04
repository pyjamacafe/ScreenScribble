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

    var onTuckStateChanged: ((CameraTuckEdge?) -> Void)?
    private(set) var tuckedEdge: CameraTuckEdge? = nil
    var isTucked: Bool { tuckedEdge != nil }

    private var isCurrentlyHovered = false
    private var lastHoverBehavior: CameraHoverBehavior = .fade
    private var lastHoverOpacity: Double = 0.18
    private var lastOptionHeld = false

    init(cameraID: String, cameraName: String, session: AVCaptureSession, profile: CameraDeviceProfile) {
        self.cameraID = cameraID
        let initialSize = profile.overlaySize
        self.overlayContentView = CameraOverlayContentView(
            frame: NSRect(origin: .zero, size: initialSize),
            cameraName: cameraName,
            session: session,
            profile: profile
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
        hasShadow = (profile.edgeStyle == .clean && profile.backgroundMode != .transparentCutout)
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        // Always click-through unless ⌥ Option is held so users can draw or click behind the overlay.
        ignoresMouseEvents = true

        overlayContentView.autoresizingMask = [.width, .height]
        contentView = overlayContentView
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
        isTucked: Bool = false
    ) -> NSWindow.Level {
        if isTucked || optionKeyHeld || hoverBehavior != .off || !isOverlayVisible {
            return CanvasPanel.floatingOverlayLevel
        }
        return (boardMode == .transparent)
            ? CanvasPanel.transparentCameraUnderStrokesLevel
            : CanvasPanel.boardCameraUnderStrokesLevel
    }

    func updateWindowLevel(
        hoverBehavior: CameraHoverBehavior,
        isOverlayVisible: Bool,
        boardMode: BoardMode,
        optionKeyHeld: Bool
    ) {
        let target = Self.targetWindowLevel(
            hoverBehavior: hoverBehavior,
            isOverlayVisible: isOverlayVisible,
            boardMode: boardMode,
            optionKeyHeld: optionKeyHeld,
            isTucked: isTucked
        )
        if level != target {
            level = target
            orderFrontRegardless()
        }
    }

    func tuck(to edge: CameraTuckEdge, in visibleFrame: NSRect, animated: Bool) {
        tuckedEdge = edge
        ignoresMouseEvents = false
        alphaValue = 1.0
        isCurrentlyHovered = false
        hasShadow = false
        level = CanvasPanel.floatingOverlayLevel
        overlayContentView.setHoverBlurVisible(false, animated: false)
        overlayContentView.setTuckedEdge(edge, animated: animated)

        let target = edge.tuckedFrame(for: frame.size, currentY: frame.origin.y, in: visibleFrame)
        updateFrame(target, animated: animated)
        orderFrontRegardless()
        onTuckStateChanged?(edge)
    }

    func untuck(in visibleFrame: NSRect? = nil, animated: Bool) {
        guard let edge = tuckedEdge else { return }
        tuckedEdge = nil
        overlayContentView.setTuckedEdge(nil, animated: animated)
        hasShadow = overlayContentView.wantsWindowShadow

        let screenFrame = visibleFrame
            ?? screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
        if let screenFrame {
            let target = edge.untuckedFrame(for: frame.size, currentY: frame.origin.y, in: screenFrame)
            updateFrame(target, animated: animated)
            onPositionCommitted?(target.origin, nil)
        }
        onTuckStateChanged?(nil)
    }

    func clearTuckState() {
        guard tuckedEdge != nil else { return }
        tuckedEdge = nil
        overlayContentView.setTuckedEdge(nil, animated: false)
        hasShadow = overlayContentView.wantsWindowShadow
    }

    func apply(profile: CameraDeviceProfile, animated: Bool = false) {
        let wantsShadow = (profile.edgeStyle == .clean && profile.backgroundMode != .transparentCutout)
        if hasShadow != wantsShadow {
            hasShadow = wantsShadow
        }
        overlayContentView.apply(profile: profile)
        if wantsShadow {
            invalidateShadow()
        }
    }

    func updateSession(_ session: AVCaptureSession) {
        overlayContentView.updateSession(session)
    }

    func detachSession() {
        overlayContentView.detachSession()
    }

    func updateSegmentedFrame(_ image: CGImage?) {
        overlayContentView.updateSegmentedFrame(image)
    }

    func updateFrame(_ targetFrame: NSRect, animated: Bool) {
        guard frame != targetFrame else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().setFrame(targetFrame, display: true)
            }
        } else {
            setFrame(targetFrame, display: true)
        }
        if hasShadow {
            invalidateShadow()
        }
    }

    func updateHoverState(
        hovered: Bool,
        behavior: CameraHoverBehavior,
        hoverOpacity: Double,
        optionKeyHeld: Bool
    ) {
        if isTucked {
            ignoresMouseEvents = false
            alphaValue = 1.0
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
        ignoresMouseEvents = isTucked ? false : !optionKeyHeld
        alphaValue = 1.0
        overlayContentView.setHoverBlurVisible(false, animated: false)
    }
}

enum CameraContextMenuAction: Sendable {
    case cycleCorner
    case snapTo(CameraSmartPosition)
    case tuck(CameraTuckEdge)
    case untuck
    case setEdgeStyle(CameraEdgeStyle)
    case setBackgroundMode(CameraBackgroundMode)
    case setShape(CameraShape)
    case setAspectRatio(CameraAspectRatio)
    case setHoverBehavior(CameraHoverBehavior)
    case toggleMirror
    case hideThisCamera
    case hideAllCameras
}

// MARK: - GPU-Composited Camera Overlay Content View

final class CameraOverlayContentView: NSView {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private let cameraName: String
    private var session: AVCaptureSession
    private var profile: CameraDeviceProfile

    // Primary sharp video host (hosts both live preview layer and optional segmented output layer)
    private let sharpVideoHostView: NSView
    private let sharpPreviewLayer: AVCaptureVideoPreviewLayer
    private let segmentedLayer = CALayer()

    // Optional crisp border overlay (Clean style)
    private let borderLayer = CAShapeLayer()

    // Hover blur overlay (for Fade & Blur cursor hover behavior)
    private let hoverBlurView: NSVisualEffectView

    // PiP-style edge tuck handle (shown when tucked to the left or right screen edge)
    private let tuckHandleView: NSVisualEffectView
    private let tuckChevronView: NSImageView
    private var tuckedEdge: CameraTuckEdge? = nil

    // Drag tracking state
    private var dragStartMouseScreen: NSPoint?
    private var dragStartWindowOrigin: NSPoint?
    private var dragStartedWhileTucked: Bool = false
    private var activeLatchedPosition: CameraSmartPosition? = nil

    // Cached mask signature to avoid redundant CGImage regeneration
    private var lastMaskSignature: String = ""

    var wantsWindowShadow: Bool {
        profile.edgeStyle == .clean && profile.backgroundMode != .transparentCutout
    }

    var onPositionCommitted: ((NSPoint, CameraSmartPosition?) -> Void)?
    var onContextMenuAction: ((CameraContextMenuAction) -> Void)?

    init(frame: NSRect, cameraName: String, session: AVCaptureSession, profile: CameraDeviceProfile) {
        self.cameraName = cameraName
        self.session = session
        self.profile = profile

        self.sharpVideoHostView = NSView(frame: NSRect(origin: .zero, size: frame.size))
        self.sharpVideoHostView.wantsLayer = true

        self.sharpPreviewLayer = AVCaptureVideoPreviewLayer()
        self.sharpPreviewLayer.videoGravity = .resizeAspectFill
        if profile.backgroundMode == .off {
            self.sharpPreviewLayer.session = session
        }

        self.segmentedLayer.contentsGravity = .resizeAspectFill
        self.segmentedLayer.masksToBounds = true
        self.segmentedLayer.isHidden = true

        self.hoverBlurView = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        self.hoverBlurView.material = .hudWindow
        self.hoverBlurView.blendingMode = .withinWindow
        self.hoverBlurView.state = .inactive
        self.hoverBlurView.wantsLayer = true
        self.hoverBlurView.alphaValue = 0
        self.hoverBlurView.isHidden = true

        self.tuckHandleView = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: CameraTuckEdge.handlePeekWidth, height: 64))
        self.tuckHandleView.material = .hudWindow
        self.tuckHandleView.blendingMode = .behindWindow
        self.tuckHandleView.state = .active
        self.tuckHandleView.wantsLayer = true
        self.tuckHandleView.layer?.cornerRadius = 11
        self.tuckHandleView.layer?.borderWidth = 1.0
        self.tuckHandleView.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        self.tuckHandleView.isHidden = true
        self.tuckHandleView.alphaValue = 0

        self.tuckChevronView = NSImageView(frame: NSRect(x: 0, y: 0, width: CameraTuckEdge.handlePeekWidth, height: 64))
        self.tuckChevronView.imageScaling = .scaleNone
        self.tuckChevronView.contentTintColor = .white
        self.tuckHandleView.addSubview(self.tuckChevronView)

        super.init(frame: frame)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        addSubview(sharpVideoHostView)
        addSubview(hoverBlurView)
        addSubview(tuckHandleView)

        sharpVideoHostView.layer?.addSublayer(sharpPreviewLayer)
        sharpVideoHostView.layer?.addSublayer(segmentedLayer)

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

    func setTuckedEdge(_ edge: CameraTuckEdge?, animated: Bool) {
        tuckedEdge = edge
        let isTucked = (edge != nil)
        if let edge {
            let symbolName = (edge == .left) ? "chevron.right" : "chevron.left"
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .bold)
            tuckChevronView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Show Camera")?
                .withSymbolConfiguration(config)
            tuckHandleView.isHidden = false
            layoutTuckHandle()
        }

        let targetVideoAlpha: CGFloat = isTucked ? 0.0 : 1.0
        let targetHandleAlpha: CGFloat = isTucked ? 1.0 : 0.0
        borderLayer.isHidden = isTucked || !(profile.edgeStyle == .clean && profile.borderWidth > 0.1 && profile.backgroundMode != .transparentCutout)

        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.sharpVideoHostView.animator().alphaValue = targetVideoAlpha
                self.tuckHandleView.animator().alphaValue = targetHandleAlpha
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.tuckedEdge == nil else { return }
                    self.tuckHandleView.isHidden = true
                }
            })
        } else {
            sharpVideoHostView.alphaValue = targetVideoAlpha
            tuckHandleView.alphaValue = targetHandleAlpha
            tuckHandleView.isHidden = !isTucked
        }
    }

    private func layoutTuckHandle() {
        guard let edge = tuckedEdge else { return }
        let handleW = CameraTuckEdge.handlePeekWidth
        let handleH = min(64, max(44, bounds.height * 0.36))
        let y = round((bounds.height - handleH) * 0.5)
        let x: CGFloat = (edge == .left) ? (bounds.width - handleW) : 0
        tuckHandleView.frame = NSRect(x: x, y: y, width: handleW, height: handleH)
        tuckChevronView.frame = tuckHandleView.bounds
        tuckHandleView.layer?.maskedCorners = (edge == .left)
            ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner]
    }

    func apply(profile: CameraDeviceProfile) {
        self.profile = profile.clamped()
        if self.profile.backgroundMode == .off {
            segmentedLayer.contents = nil
        }
        layoutLayersAndMasks(forceMaskUpdate: true)
    }

    func updateSession(_ newSession: AVCaptureSession) {
        guard session !== newSession else { return }
        session = newSession
        if profile.backgroundMode == .off {
            sharpPreviewLayer.session = newSession
        }
    }

    func detachSession() {
        sharpPreviewLayer.session = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        segmentedLayer.contents = nil
        CATransaction.commit()
    }

    func updateSegmentedFrame(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        segmentedLayer.contents = image
        CATransaction.commit()
    }

    func setHoverBlurVisible(_ visible: Bool, animated: Bool) {
        if visible {
            hoverBlurView.state = .active
            hoverBlurView.isHidden = false
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                self.hoverBlurView.animator().alphaValue = visible ? 0.72 : 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, !visible else { return }
                    self.hoverBlurView.isHidden = true
                    self.hoverBlurView.state = .inactive
                }
            })
        } else {
            hoverBlurView.alphaValue = visible ? 0.72 : 0.0
            hoverBlurView.isHidden = !visible
            hoverBlurView.state = visible ? .active : .inactive
        }
    }

    // MARK: - Layer Layout & Edge Style Composition

    private func layoutLayersAndMasks(forceMaskUpdate: Bool) {
        let bounds = self.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let usesSegmentation = (profile.backgroundMode != .off)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        sharpVideoHostView.frame = bounds
        hoverBlurView.frame = bounds

        sharpPreviewLayer.frame = sharpVideoHostView.bounds
        segmentedLayer.frame = sharpVideoHostView.bounds

        // Apply horizontal mirroring and digital zoom via GPU layer transform.
        let z = CGFloat(profile.zoom)
        let xScale: CGFloat = profile.isMirrored ? -z : z
        let transform = CATransform3DMakeScale(xScale, z, 1.0)
        sharpPreviewLayer.transform = transform
        segmentedLayer.transform = transform

        // Toggle live preview layer vs. segmented output layer, detaching preview session
        // when segmentation is active so AVFoundation doesn't run a duplicate hidden stream.
        let desiredPreviewSession: AVCaptureSession? = usesSegmentation ? nil : session
        if sharpPreviewLayer.session !== desiredPreviewSession {
            sharpPreviewLayer.session = desiredPreviewSession
        }
        sharpPreviewLayer.isHidden = usesSegmentation
        segmentedLayer.isHidden = !usesSegmentation

        let maskSignature = "\(Int(bounds.width))x\(Int(bounds.height))@\(Int(scale))_\(profile.shape.rawValue)_\(profile.edgeStyle.rawValue)_\(profile.backgroundMode.rawValue)_\(Int(profile.cornerRadius))_\(Int(profile.edgeFeatherAmount * 1000))_\(Int(profile.borderWidth * 10))"

        if forceMaskUpdate || maskSignature != lastMaskSignature {
            lastMaskSignature = maskSignature
            rebuildMasksAndBorders(in: bounds, scale: scale)
        }

        CATransaction.commit()
    }

    private func rebuildMasksAndBorders(in bounds: CGRect, scale: CGFloat) {
        let minDim = min(bounds.width, bounds.height)
        let outerPath = shapePath(in: bounds, cornerRadius: profile.cornerRadius)

        // Hover blur always matches the outer silhouette
        let hoverMask = CAShapeLayer()
        hoverMask.frame = bounds
        hoverMask.path = outerPath
        hoverBlurView.layer?.mask = hoverMask

        switch profile.edgeStyle {
        case .feathered:
            let featherRadius = max(4, minDim * CGFloat(profile.edgeFeatherAmount) * 0.55)
            let inset = featherRadius * 0.65
            sharpVideoHostView.layer?.mask = makeFeatheredMaskLayer(
                bounds: sharpVideoHostView.bounds,
                inset: inset,
                blurRadius: featherRadius,
                scale: scale
            )
            borderLayer.path = nil

        case .clean:
            let sharpMask = CAShapeLayer()
            sharpMask.frame = sharpVideoHostView.bounds
            sharpMask.path = outerPath
            sharpVideoHostView.layer?.mask = sharpMask

            if profile.borderWidth > 0.1 && profile.backgroundMode != .transparentCutout {
                borderLayer.frame = bounds
                let half = profile.borderWidth * 0.5
                borderLayer.path = shapePath(
                    in: bounds.insetBy(dx: half, dy: half),
                    cornerRadius: max(0, profile.cornerRadius - half)
                )
                borderLayer.lineWidth = profile.borderWidth
                borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.85).cgColor
            } else {
                borderLayer.path = nil
            }
        }
    }

    private func shapePath(in rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        switch profile.shape {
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

    /// Pre-renders a smooth alpha-feathered silhouette mask as a cached `CGImage` on GPU via `CIContext`,
    /// mirroring `FocusSpotlightLayer`'s zero-per-frame-rasterization approach.
    private func makeFeatheredMaskLayer(bounds: CGRect, inset: CGFloat, blurRadius: CGFloat, scale: CGFloat) -> CALayer {
        let maskLayer = CALayer()
        maskLayer.frame = bounds
        maskLayer.contentsScale = scale

        let pixelW = max(2, Int(ceil(bounds.width * scale)))
        let pixelH = max(2, Int(ceil(bounds.height * scale)))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return maskLayer
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.clear(CGRect(origin: .zero, size: bounds.size))

        let clampedInset = min(inset, min(bounds.width, bounds.height) * 0.42)
        let innerRect = CGRect(origin: .zero, size: bounds.size).insetBy(dx: clampedInset, dy: clampedInset)
        let innerRadius = max(0, profile.cornerRadius - clampedInset)
        let path = shapePath(in: innerRect, cornerRadius: innerRadius)

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.addPath(path)
        ctx.fillPath()

        guard let sharpCGImage = ctx.makeImage() else {
            return maskLayer
        }

        let inputImage = CIImage(cgImage: sharpCGImage)
        let extent = CGRect(x: 0, y: 0, width: pixelW, height: pixelH)
        let blurredImage = inputImage
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(blurRadius * scale * 0.5))
            .cropped(to: extent)

        if let featheredCGImage = Self.ciContext.createCGImage(blurredImage, from: extent) {
            maskLayer.contents = featheredCGImage
        } else {
            maskLayer.contents = sharpCGImage
        }

        return maskLayer
    }

    // MARK: - Free Drag, PiP Edge Tuck & Magnetic Corner Snap

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        activeLatchedPosition = nil
        if tuckedEdge != nil {
            dragStartedWhileTucked = true
            dragStartMouseScreen = NSEvent.mouseLocation
            dragStartWindowOrigin = window.frame.origin
            return
        }
        guard event.modifierFlags.contains(.option) else { return }
        dragStartedWhileTucked = false
        dragStartMouseScreen = NSEvent.mouseLocation
        dragStartWindowOrigin = window.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window,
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
        guard let window, let startMouse = dragStartMouseScreen else { return }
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

        let currentFrame = window.frame
        let targetScreen = NSScreen.screens.first { $0.frame.intersects(currentFrame) }
            ?? window.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let targetScreen else { return }

        // Check if the camera was dragged past an outer left/right edge to tuck (macOS PiP style)
        let allScreenFrames = NSScreen.screens.map(\.frame)
        if let tuckEdge = CameraTuckEdge.detectedTuckEdge(
            for: currentFrame,
            in: targetScreen.visibleFrame,
            allScreenFrames: allScreenFrames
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
        } else {
            window.setFrame(result.frame, display: true, animate: true)
        }

        onPositionCommitted?(result.frame.origin, result.snappedPosition)
    }

    // MARK: - Right-Click Context Menu

    override func menu(for event: NSEvent) -> NSMenu? {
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

        let bgMenu = NSMenu(title: "Background")
        for mode in CameraBackgroundMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(handleSetBackgroundMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (profile.backgroundMode == mode) ? .on : .off
            bgMenu.addItem(item)
        }
        let bgRoot = NSMenuItem(title: "Background", action: nil, keyEquivalent: "")
        bgRoot.submenu = bgMenu
        menu.addItem(bgRoot)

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

    @objc private func handleTuckLeft() {
        onContextMenuAction?(.tuck(.left))
    }

    @objc private func handleTuckRight() {
        onContextMenuAction?(.tuck(.right))
    }

    @objc private func handleUntuck() {
        onContextMenuAction?(.untuck)
    }

    @objc private func handleSetEdgeStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = CameraEdgeStyle(rawValue: raw) else { return }
        onContextMenuAction?(.setEdgeStyle(style))
    }

    @objc private func handleSetBackgroundMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = CameraBackgroundMode(rawValue: raw) else { return }
        onContextMenuAction?(.setBackgroundMode(mode))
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
