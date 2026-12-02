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

        // Sit above regular & full-screen apps and above CanvasPanel (.mainMenu), so annotations draw underneath.
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = (profile.edgeStyle == .clean || profile.edgeStyle == .liquidGlass)
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        ignoresMouseEvents = false

        overlayContentView.autoresizingMask = [.width, .height]
        contentView = overlayContentView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func apply(profile: CameraDeviceProfile, animated: Bool = false) {
        let wantsShadow = (profile.edgeStyle == .clean || profile.edgeStyle == .liquidGlass)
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
        let shouldIgnoreMouse = (behavior == .fadeClickThrough) && !optionKeyHeld
        if ignoresMouseEvents != shouldIgnoreMouse {
            ignoresMouseEvents = shouldIgnoreMouse
        }

        let effectiveHovered = hovered && behavior != .off && !(behavior == .fadeClickThrough && optionKeyHeld)
        let targetAlpha: CGFloat = effectiveHovered ? CGFloat(min(max(hoverOpacity, 0.05), 0.85)) : 1.0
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

    func resetHoverState() {
        isCurrentlyHovered = false
        lastOptionHeld = false
        ignoresMouseEvents = false
        alphaValue = 1.0
        overlayContentView.setHoverBlurVisible(false, animated: false)
    }
}

enum CameraContextMenuAction: Sendable {
    case cycleCorner
    case snapTo(CameraSmartPosition)
    case setEdgeStyle(CameraEdgeStyle)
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

    // Frosted glass backdrop for Liquid Glass Rim style
    private let glassRimView: NSVisualEffectView

    // Blurred outer video host for Blurred Edge style
    private let blurredVideoHostView: NSView
    private let blurredPreviewLayer: AVCaptureVideoPreviewLayer

    // Primary sharp video host
    private let sharpVideoHostView: NSView
    private let sharpPreviewLayer: AVCaptureVideoPreviewLayer

    // Optional crisp border overlay (Clean & Liquid Glass styles)
    private let borderLayer = CAShapeLayer()

    // Hover blur overlay (for Fade & Blur cursor hover behavior)
    private let hoverBlurView: NSVisualEffectView

    // Drag tracking state
    private var dragStartMouseScreen: NSPoint?
    private var dragStartWindowOrigin: NSPoint?

    // Cached mask signature to avoid redundant CGImage regeneration
    private var lastMaskSignature: String = ""

    var onPositionCommitted: ((NSPoint, CameraSmartPosition?) -> Void)?
    var onContextMenuAction: ((CameraContextMenuAction) -> Void)?

    init(frame: NSRect, cameraName: String, session: AVCaptureSession, profile: CameraDeviceProfile) {
        self.cameraName = cameraName
        self.session = session
        self.profile = profile

        self.glassRimView = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        self.glassRimView.material = .hudWindow
        self.glassRimView.blendingMode = .behindWindow
        self.glassRimView.state = .active
        self.glassRimView.wantsLayer = true
        self.glassRimView.isHidden = true

        self.blurredVideoHostView = NSView(frame: NSRect(origin: .zero, size: frame.size))
        self.blurredVideoHostView.wantsLayer = true
        self.blurredVideoHostView.layerUsesCoreImageFilters = true
        self.blurredVideoHostView.isHidden = true

        self.blurredPreviewLayer = AVCaptureVideoPreviewLayer(session: session)
        self.blurredPreviewLayer.videoGravity = .resizeAspectFill

        self.sharpVideoHostView = NSView(frame: NSRect(origin: .zero, size: frame.size))
        self.sharpVideoHostView.wantsLayer = true

        self.sharpPreviewLayer = AVCaptureVideoPreviewLayer(session: session)
        self.sharpPreviewLayer.videoGravity = .resizeAspectFill

        self.hoverBlurView = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        self.hoverBlurView.material = .hudWindow
        self.hoverBlurView.blendingMode = .withinWindow
        self.hoverBlurView.state = .active
        self.hoverBlurView.wantsLayer = true
        self.hoverBlurView.alphaValue = 0
        self.hoverBlurView.isHidden = true

        super.init(frame: frame)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        addSubview(glassRimView)
        addSubview(blurredVideoHostView)
        addSubview(sharpVideoHostView)
        addSubview(hoverBlurView)

        blurredVideoHostView.layer?.addSublayer(blurredPreviewLayer)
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
    }

    func apply(profile: CameraDeviceProfile) {
        self.profile = profile.clamped()
        layoutLayersAndMasks(forceMaskUpdate: true)
    }

    func updateSession(_ newSession: AVCaptureSession) {
        guard session !== newSession else { return }
        session = newSession
        blurredPreviewLayer.session = newSession
        sharpPreviewLayer.session = newSession
    }

    func setHoverBlurVisible(_ visible: Bool, animated: Bool) {
        if visible {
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
                }
            })
        } else {
            hoverBlurView.alphaValue = visible ? 0.72 : 0.0
            hoverBlurView.isHidden = !visible
        }
    }

    // MARK: - Layer Layout & Edge Style Composition

    private func layoutLayersAndMasks(forceMaskUpdate: Bool) {
        let bounds = self.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let rimInset: CGFloat = (profile.edgeStyle == .liquidGlass) ? max(5, profile.borderWidth + 4) : 0
        let sharpRect = bounds.insetBy(dx: rimInset, dy: rimInset)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        glassRimView.frame = bounds
        blurredVideoHostView.frame = bounds
        sharpVideoHostView.frame = sharpRect
        hoverBlurView.frame = bounds

        blurredPreviewLayer.frame = blurredVideoHostView.bounds
        sharpPreviewLayer.frame = sharpVideoHostView.bounds

        // Apply horizontal mirroring and digital zoom via GPU layer transform.
        let z = CGFloat(profile.zoom)
        let xScale: CGFloat = profile.isMirrored ? -z : z
        let transform = CATransform3DMakeScale(xScale, z, 1.0)
        sharpPreviewLayer.transform = transform
        blurredPreviewLayer.transform = transform

        // Configure visibility per edge style
        glassRimView.isHidden = (profile.edgeStyle != .liquidGlass)
        blurredVideoHostView.isHidden = (profile.edgeStyle != .blurredEdge)

        let maskSignature = "\(Int(bounds.width))x\(Int(bounds.height))@\(Int(scale))_\(profile.shape.rawValue)_\(profile.edgeStyle.rawValue)_\(Int(profile.cornerRadius))_\(Int(profile.edgeFeatherAmount * 1000))_\(Int(profile.borderWidth * 10))"

        if forceMaskUpdate || maskSignature != lastMaskSignature {
            lastMaskSignature = maskSignature
            rebuildMasksAndBorders(in: bounds, sharpRect: sharpRect, scale: scale)
        }

        CATransaction.commit()
    }

    private func rebuildMasksAndBorders(in bounds: CGRect, sharpRect: CGRect, scale: CGFloat) {
        let minDim = min(bounds.width, bounds.height)
        let outerPath = shapePath(in: bounds, cornerRadius: profile.cornerRadius)
        let sharpPath = shapePath(in: CGRect(origin: .zero, size: sharpRect.size), cornerRadius: max(0, profile.cornerRadius - (bounds.width - sharpRect.width) * 0.5))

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
            blurredVideoHostView.layer?.filters = nil
            blurredVideoHostView.layer?.mask = nil
            borderLayer.path = nil

        case .blurredEdge:
            let featherPx = max(6, minDim * CGFloat(profile.edgeFeatherAmount))
            // Outer video layer: blurred + soft feathered outer edge
            if let blurFilter = CIFilter(name: "CIGaussianBlur") {
                blurFilter.setDefaults()
                blurFilter.setValue(max(8, featherPx * 0.42), forKey: kCIInputRadiusKey)
                blurredVideoHostView.layer?.filters = [blurFilter]
            }
            blurredVideoHostView.layer?.mask = makeFeatheredMaskLayer(
                bounds: blurredVideoHostView.bounds,
                inset: featherPx * 0.35,
                blurRadius: featherPx * 0.32,
                scale: scale
            )
            // Inner sharp video layer: inset further with soft feather transition into the blurred outer rim
            sharpVideoHostView.layer?.mask = makeFeatheredMaskLayer(
                bounds: sharpVideoHostView.bounds,
                inset: featherPx * 0.85,
                blurRadius: featherPx * 0.45,
                scale: scale
            )
            borderLayer.path = nil

        case .liquidGlass:
            let glassMask = CAShapeLayer()
            glassMask.frame = bounds
            glassMask.path = outerPath
            glassRimView.layer?.mask = glassMask

            let innerMask = CAShapeLayer()
            innerMask.frame = sharpVideoHostView.bounds
            innerMask.path = sharpPath
            sharpVideoHostView.layer?.mask = innerMask

            blurredVideoHostView.layer?.filters = nil
            blurredVideoHostView.layer?.mask = nil

            borderLayer.frame = bounds
            let strokeInset: CGFloat = 0.75
            borderLayer.path = shapePath(in: bounds.insetBy(dx: strokeInset, dy: strokeInset), cornerRadius: max(0, profile.cornerRadius - strokeInset))
            borderLayer.lineWidth = 1.25
            borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.36).cgColor

        case .clean:
            let sharpMask = CAShapeLayer()
            sharpMask.frame = sharpVideoHostView.bounds
            sharpMask.path = sharpPath
            sharpVideoHostView.layer?.mask = sharpMask

            blurredVideoHostView.layer?.filters = nil
            blurredVideoHostView.layer?.mask = nil

            if profile.borderWidth > 0.1 {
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

    // MARK: - Free Drag + Magnetic Corner Snap

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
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
        window.setFrameOrigin(NSPoint(x: round(startOrigin.x + dx), y: round(startOrigin.y + dy)))
    }

    override func mouseUp(with event: NSEvent) {
        guard let window, dragStartMouseScreen != nil else { return }
        dragStartMouseScreen = nil
        dragStartWindowOrigin = nil

        let currentFrame = window.frame
        let center = NSPoint(x: currentFrame.midX, y: currentFrame.midY)
        let targetScreen = NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) }
            ?? window.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let targetScreen else { return }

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
