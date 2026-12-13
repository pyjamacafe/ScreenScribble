import AppKit
import QuartzCore

/// Layer-backed AppKit canvas hosting the Core Animation stack:
/// 1. BoardLayer (Transparent / Whiteboard / Blackboard)
/// 2. CommittedStrokesLayer (Tight-framed immutable Pen & persistent Sharpie layers)
/// 3. FadingSharpiesLayer (GPU-animated auto-fading Sharpie layers when timeout mode is active)
/// 4. ActiveStrokeLayer & ActiveSharpieLayer (O(1) incremental quadratic CGMutablePath)
/// 5. FocusSpotlightLayer (5-layer GPU-only borderless cutout)
@MainActor
final class AnnotationCanvasView: NSView {
    private enum UndoAction {
        case addStroke(CommittedStroke)
        case addFill(CommittedFill)
        case replaceFills(removed: [(fill: CommittedFill, index: Int)], added: CommittedFill)
        case eraseStrokes([(stroke: CommittedStroke, index: Int)])
        case eraseFills([(fill: CommittedFill, index: Int)])
        case eraseElements(strokes: [(stroke: CommittedStroke, index: Int)], fills: [(fill: CommittedFill, index: Int)])
        case moveElements(strokeIDs: Set<UUID>, fillIDs: Set<UUID>, delta: CGPoint)
        case clearAll(strokes: [CommittedStroke], fills: [CommittedFill])
    }

    private final class SurfaceStorage {
        let committedFillsLayer = CALayer()
        let committedStrokesLayer = CALayer()
        let fadingSharpiesLayer = CALayer()
        var fills: [CommittedFill] = []
        var strokes: [CommittedStroke] = []
        var fadingSharpies: [CommittedStroke] = []
        var undoStack: [UndoAction] = []
        var redoStack: [UndoAction] = []
        var fillGeneration: UInt64 = 0
    }

    private var pendingFloodFillTask: Task<Void, Never>?
    private var pendingFloodFillTaskID: UInt64 = 0

    private let state: SessionState
    let displayPersistentID: String

    // Core Animation stack
    private let boardLayer = CALayer()
    private let boardGridLayer = CALayer()
    private let boardWorldLayer = CALayer()
    private let screenSurface = SurfaceStorage()
    private let boardSurface = SurfaceStorage()
    private let activePenLayer = CAShapeLayer()
    private let activeSharpieLayer = SharpieStrokeLayer()
    private let selectionOverlayLayer = CAShapeLayer()
    private let selectionMarqueeLayer = CAShapeLayer()
    private let focusSpotlightLayer = FocusSpotlightLayer()

    private static let maxUndoDepth: Int = 200
    private static let activePenChunkPointLimit: Int = 128
    private static let penChunkLayerActions: [String: CAAction] = [
        "path": NSNull(),
        "strokeColor": NSNull(),
        "lineWidth": NSNull(),
        "frame": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "transform": NSNull()
    ]

    // Infinite whiteboard pan state
    /// Grid spacing chosen as an exact multiple of the `[3, 6]` dash period (9 pt) so Tissue Box dashed grid lines tile seamlessly.
    static let boardGridSpacing: CGFloat = 27.0
    private(set) var boardPanOffset: CGPoint = .zero
    private var lastGridSignature: String = ""
    private var lastAppliedBoardPaletteSignature: String?
    private var isPanningBoard: Bool = false
    private var lastPanViewPoint: CGPoint?
    /// When `true`, an external `BoardBackdropPanel` renders the opaque whiteboard/blackboard backdrop
    /// underneath `CanvasPanel` so cameras with `hoverBehavior == .off` can sit between the board and strokes.
    var usesExternalBoardBackdrop: Bool = false
    var onBoardBackdropChanged: ((CGPoint) -> Void)?

    // Selection tool state (world-space coordinates on active surface — selects pen, sharpie, and fill)
    private(set) var selectedStrokeIDs: Set<UUID> = []
    private(set) var selectedFillIDs: Set<UUID> = []
    private var lastSelectionOverlayBox: CGRect?
    private var isMarqueeSelecting: Bool = false
    private var marqueeStartWorldPoint: CGPoint?
    private var isMovingSelection: Bool = false
    private var lastMoveWorldPoint: CGPoint?
    private var cumulativeMoveDelta: CGPoint = .zero

    private var isBoardSurfaceActive: Bool {
        state.boardMode != .transparent
    }

    private var activeSurface: SurfaceStorage {
        isBoardSurfaceActive ? boardSurface : screenSurface
    }

    private var currentPanOffset: CGPoint {
        isBoardSurfaceActive ? boardPanOffset : .zero
    }

    // Active drag state
    private var strokeBuilder = IncrementalStrokeBuilder()
    private var activePenChunkLayers: [CAShapeLayer] = []
    private var activePenChunkPath = CGMutablePath()
    private var activePenChunkPointCount: Int = 0
    private var activePenCanChunk: Bool = false
    private var isDrawingPen: Bool = false
    private var isDrawingSharpie: Bool = false
    private var isErasing: Bool = false
    private var isTrackingFocus: Bool = false
    private var lastEraserPoint: CGPoint?
    private var pendingErasedBatch: [(stroke: CommittedStroke, index: Int)] = []
    private var pendingErasedFills: [(fill: CommittedFill, index: Int)] = []
    private var activeGestureSurface: SurfaceStorage?
    private var activeGestureColor: CGColor?
    private var activeGestureLineWidth: CGFloat = 0
    private var activeGesturePresetIndex: Int = -1
    private var activeGestureSharpiePersistent: Bool = false
    private var activeGestureSharpieFadeDuration: Double = 2.0

    // Apple Pencil / stylus lock state (auto-ignores non-stylus input while Pencil is active/nearby)
    static let pencilLockGraceInterval: TimeInterval = 1.5
    static let focusStylusLockInterval: TimeInterval = 0.35
    static let staleStylusGestureInterval: TimeInterval = 1.0
    static let sidecarDowngradeTimeTolerance: TimeInterval = 0.10
    static let sidecarDowngradeDistanceTolerance: CGFloat = 15.0
    static let mouseGlideUnlockMinMoves: Int = 4
    static let focusMouseGlideMinMoves: Int = 3
    static let mouseGlideUnlockMinDistance: CGFloat = 40.0
    static let mouseGlideResetGap: TimeInterval = 0.25
    static let mouseGlideMaxSingleStep: CGFloat = 120.0
    /// One-shot watchdog timeout after a Sidecar palm collision or stylus->mouse downgrade
    /// to auto-commit a Pen/Sharpie stroke if Sidecar drops `leftMouseUp` while a palm stays resting.
    var droppedMouseUpWatchdogInterval: TimeInterval = 0.45

    private var isStylusInProximity: Bool = false
    private var isStickyPencilLocked: Bool = false
    private var lastStylusEventTimestamp: TimeInterval?
    private var lastStylusPoint: CGPoint?
    private var activeGestureIsStylus: Bool = false
    private var activeStylusStartTimestamp: TimeInterval?
    private var activeStylusStartPoint: CGPoint?
    private var activeGestureHandedOffFromStylus: Bool = false
    private var ignoredNonStylusTouchDuringStylusGesture: Bool = false
    private var droppedMouseUpWatchdogWork: DispatchWorkItem?
    private var droppedMouseUpWatchdogDeadline: CFTimeInterval = 0
    private var nonStylusGlideCount: Int = 0
    private var nonStylusGlideStartPoint: CGPoint?
    private var lastNonStylusGlideTimestamp: TimeInterval?
    private var lastNonStylusGlidePoint: CGPoint?
    private var lastFocusEventTimestamp: TimeInterval = -1
    private var lastFocusRenderTime: CFTimeInterval = 0
    private var pendingFocusPoint: CGPoint?
    private var pendingFocusAppearanceUpdate: Bool = false
    private var pendingFocusFlushWork: DispatchWorkItem?
    private static let focusMinUpdateInterval: CFTimeInterval = 1.0 / 60.0

    private var isDisplayPencilOnly: Bool {
        state.isPencilOnly(for: displayPersistentID)
    }

    var isStickyPencilLockEngaged: Bool { isStickyPencilLocked }

    private var isDrawingActive: Bool {
        isDrawingPen || isDrawingSharpie || isErasing || isMarqueeSelecting || isMovingSelection
    }

    var hasSelection: Bool { !selectedStrokeIDs.isEmpty || !selectedFillIDs.isEmpty }

    private var isGestureActive: Bool {
        isDrawingActive || isTrackingFocus
    }

    // Tracking areas:
    // - focusTrackingArea enabled ONLY when Focus tool is active and visible (0 idle events otherwise)
    // - cursorTrackingArea enabled ONLY while overlay is visible and interactive so custom Pen/Sharpie
    //   cursors apply reliably even on a `.nonactivatingPanel` when ScreenScribble isn't the active app.
    private var focusTrackingArea: NSTrackingArea?
    private var cursorTrackingArea: NSTrackingArea?

    var onHistoryStateChanged: (() -> Void)?
    var onPassiveStateChanged: (() -> Void)?

    var hasStrokes: Bool { !activeSurface.strokes.isEmpty || !activeSurface.fills.isEmpty || !activeSurface.fadingSharpies.isEmpty }
    var hasBoardStrokes: Bool { !boardSurface.strokes.isEmpty || !boardSurface.fills.isEmpty }
    var boardStrokes: [CommittedStroke] { boardSurface.strokes }
    var boardFills: [CommittedFill] { boardSurface.fills }
    var boardFillCount: Int { boardSurface.fills.count }
    var canUndo: Bool { !activeSurface.undoStack.isEmpty }
    var canRedo: Bool { !activeSurface.redoStack.isEmpty }
    var screenStrokeCount: Int { screenSurface.strokes.count }
    var boardStrokeCount: Int { boardSurface.strokes.count }
    var isFocusSpotlightVisible: Bool { !focusSpotlightLayer.isHidden }
    var currentFocusTileFrame: CGRect { focusSpotlightLayer.currentTileFrame }
    var currentActivePenLayerFrame: CGRect { activePenLayer.frame }

    init(frame: NSRect, state: SessionState, displayPersistentID: String = "") {
        self.state = state
        self.displayPersistentID = displayPersistentID
        super.init(frame: frame)
        wantsLayer = true
        setupLayerStack()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        pendingFloodFillTask?.cancel()
        cancelPendingFocusFlush()
        cancelDroppedMouseUpWatchdog()
    }

    /// Awaits completion of any queued background flood-fill computations (useful in deterministic tests).
    func flushPendingFloodFills() async {
        while let task = pendingFloodFillTask {
            await task.value
            if pendingFloodFillTask == nil {
                break
            }
        }
    }

    private func setupLayerStack() {
        guard let root = layer else { return }
        root.actions = ["bounds": NSNull(), "frame": NSNull()]
        root.masksToBounds = true

        let noLayerActions: [String: CAAction] = [
            "sublayers": NSNull(),
            "frame": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull(),
            "transform": NSNull(),
            "sublayerTransform": NSNull(),
            "backgroundColor": NSNull()
        ]

        let initialScale = window?.backingScaleFactor ?? 2.0

        // 1. Board backdrop + infinite panning dot grid
        boardLayer.actions = noLayerActions
        boardLayer.opacity = 0
        root.addSublayer(boardLayer)

        boardGridLayer.actions = noLayerActions
        boardGridLayer.contentsScale = initialScale
        boardGridLayer.isHidden = true
        root.addSublayer(boardGridLayer)

        // 2. Screen surface (Transparent overlay strokes — completely separate from Whiteboard/Blackboard)
        screenSurface.committedFillsLayer.actions = noLayerActions
        screenSurface.committedStrokesLayer.actions = noLayerActions
        screenSurface.fadingSharpiesLayer.actions = noLayerActions
        root.addSublayer(screenSurface.committedFillsLayer)
        root.addSublayer(screenSurface.committedStrokesLayer)
        root.addSublayer(screenSurface.fadingSharpiesLayer)

        // 3. Board surface inside infinite pannable world container (fills behind strokes)
        boardWorldLayer.actions = noLayerActions
        boardWorldLayer.isHidden = true
        boardSurface.committedFillsLayer.actions = noLayerActions
        boardSurface.committedStrokesLayer.actions = noLayerActions
        boardSurface.fadingSharpiesLayer.actions = noLayerActions
        boardWorldLayer.addSublayer(boardSurface.committedFillsLayer)
        boardWorldLayer.addSublayer(boardSurface.committedStrokesLayer)
        boardWorldLayer.addSublayer(boardSurface.fadingSharpiesLayer)
        root.addSublayer(boardWorldLayer)

        // 4. Active drawing layers (O(1) incremental quadratic smoothing)
        activePenLayer.actions = [
            "path": NSNull(),
            "strokeColor": NSNull(),
            "lineWidth": NSNull(),
            "frame": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "sublayers": NSNull(),
            "transform": NSNull()
        ]
        activePenLayer.contentsScale = initialScale
        activePenLayer.fillColor = nil
        activePenLayer.lineCap = .round
        activePenLayer.lineJoin = .round
        root.addSublayer(activePenLayer)

        activeSharpieLayer.actions = noLayerActions
        activeSharpieLayer.updateContentsScale(initialScale)
        root.addSublayer(activeSharpieLayer)

        // 4b. Selection bounding box & marquee layers (transformed with active surface)
        selectionOverlayLayer.actions = noLayerActions
        selectionOverlayLayer.contentsScale = initialScale
        selectionOverlayLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.06).cgColor
        selectionOverlayLayer.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        selectionOverlayLayer.lineWidth = 1.5
        selectionOverlayLayer.lineDashPattern = [6, 4]
        root.addSublayer(selectionOverlayLayer)

        selectionMarqueeLayer.actions = noLayerActions
        selectionMarqueeLayer.contentsScale = initialScale
        selectionMarqueeLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor
        selectionMarqueeLayer.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        selectionMarqueeLayer.lineWidth = 1.25
        selectionMarqueeLayer.lineDashPattern = [4, 3]
        root.addSublayer(selectionMarqueeLayer)

        // 5. Focus spotlight layer (5-layer GPU cutout, always in view coordinates)
        root.addSublayer(focusSpotlightLayer)

        layoutLayers()
    }

    override func layout() {
        super.layout()
        layoutLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activePenLayer.contentsScale = scale
        for chunk in activePenChunkLayers {
            chunk.contentsScale = scale
        }
        activeSharpieLayer.updateContentsScale(scale)
        selectionOverlayLayer.contentsScale = scale
        selectionMarqueeLayer.contentsScale = scale
        boardGridLayer.contentsScale = scale
        for surface in [screenSurface, boardSurface] {
            for stroke in surface.strokes {
                stroke.updateContentsScale(scale)
            }
            for stroke in surface.fadingSharpies {
                stroke.updateContentsScale(scale)
            }
            for fill in surface.fills {
                fill.layer.contentsScale = scale
            }
        }
        CATransaction.commit()
        if state.activeTool == .focus && state.isOverlayVisible {
            focusSpotlightLayer.updateAppearance(
                radius: state.focusRadius,
                dimOpacity: state.focusDimOpacity,
                scale: scale
            )
        }
    }

    private func layoutLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        boardLayer.frame = bounds
        screenSurface.committedFillsLayer.frame = bounds
        screenSurface.committedStrokesLayer.frame = bounds
        screenSurface.fadingSharpiesLayer.frame = bounds
        boardWorldLayer.frame = bounds
        boardSurface.committedFillsLayer.frame = bounds
        boardSurface.committedStrokesLayer.frame = bounds
        boardSurface.fadingSharpiesLayer.frame = bounds
        // NEVER assign `.frame` to layers that carry a non-identity `transform` (`applyBoardPanTransform()`),
        // because CALayer recalculates `position` to cancel the transform — causing live strokes & marquees
        // to render at an offset from the cursor after panning or relayout. Always set `bounds` + `position`.
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        activePenLayer.bounds = bounds
        activePenLayer.position = center
        for chunk in activePenChunkLayers {
            chunk.frame = activePenLayer.bounds
        }
        activeSharpieLayer.bounds = bounds
        activeSharpieLayer.position = center
        selectionOverlayLayer.bounds = bounds
        selectionOverlayLayer.position = center
        selectionMarqueeLayer.bounds = bounds
        selectionMarqueeLayer.position = center
        focusSpotlightLayer.frame = bounds
        focusSpotlightLayer.relayoutIfActive()
        applyBoardPanTransform()
        CATransaction.commit()
    }

    // MARK: - Synchronization with SessionState

    func syncBoardMode() {
        if isDrawingActive {
            finishActiveGestureIfNeeded()
        }
        clearSelection()
        isPanningBoard = false
        lastPanViewPoint = nil

        let isBoard = isBoardSurfaceActive
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if usesExternalBoardBackdrop || !isBoard {
            boardLayer.opacity = 0
            boardGridLayer.isHidden = true
        } else {
            boardLayer.backgroundColor = state.boardMode.cgColor
            boardLayer.opacity = 1
            boardGridLayer.isHidden = (state.boardPattern == .none)
            updateBoardGridPatternIfNeeded()
        }
        screenSurface.committedFillsLayer.isHidden = isBoard
        screenSurface.committedStrokesLayer.isHidden = isBoard
        screenSurface.fadingSharpiesLayer.isHidden = isBoard
        boardWorldLayer.isHidden = !isBoard
        if isBoard {
            refreshBoardElementColors()
        }
        applyBoardPanTransform()
        CATransaction.commit()
        onBoardBackdropChanged?(boardPanOffset)
        onPassiveStateChanged?()
    }

    /// Re-resolves committed board strokes & fills with `presetIndex >= 0` against the active Light/Dark board palette
    /// so drawing in Chalk White on Blackboard automatically renders as Ink Black on Whiteboard (and vice versa).
    private func refreshBoardElementColors() {
        let palette = state.boardPalette
        let scale = window?.backingScaleFactor ?? 2.0
        let signature = "\(state.boardMode.rawValue)|\(scale)|" + palette.map(\.cacheKey).joined(separator: "|")
        guard lastAppliedBoardPaletteSignature != signature else { return }
        lastAppliedBoardPaletteSignature = signature
        for stroke in boardSurface.strokes where stroke.presetIndex >= 0 && palette.indices.contains(stroke.presetIndex) {
            stroke.updateColor(palette[stroke.presetIndex].cgColor, contentsScale: scale)
        }
        for stroke in boardSurface.fadingSharpies where stroke.presetIndex >= 0 && palette.indices.contains(stroke.presetIndex) {
            stroke.updateColor(palette[stroke.presetIndex].cgColor, contentsScale: scale)
        }
        for fill in boardSurface.fills where fill.presetIndex >= 0 && palette.indices.contains(fill.presetIndex) {
            fill.updateColor(palette[fill.presetIndex].cgColor)
        }
    }

    private func updateBoardGridPatternIfNeeded() {
        let pattern = state.boardPattern
        let signature = "\(state.boardMode.rawValue)_\(pattern.rawValue)"
        guard lastGridSignature != signature else { return }
        lastGridSignature = signature

        guard pattern != .none else {
            boardGridLayer.backgroundColor = NSColor.clear.cgColor
            return
        }

        let spacing = Self.boardGridSpacing
        let isDark = (state.boardMode == .blackboard)
        let inkColor: NSColor
        switch pattern {
        case .grid:
            inkColor = isDark
                ? NSColor(white: 1.0, alpha: 0.18)
                : NSColor(white: 0.0, alpha: 0.15)
        case .dots:
            inkColor = isDark
                ? NSColor(white: 1.0, alpha: 0.13)
                : NSColor(white: 0.0, alpha: 0.11)
        case .ruled, .none:
            inkColor = isDark
                ? NSColor(white: 1.0, alpha: 0.08)
                : NSColor(white: 0.0, alpha: 0.07)
        }

        let tile = NSImage(size: NSSize(width: spacing, height: spacing), flipped: false) { rect in
            switch pattern {
            case .dots:
                inkColor.setFill()
                let dotSize: CGFloat = 2.0
                let dotRect = NSRect(
                    x: (rect.width - dotSize) * 0.5,
                    y: (rect.height - dotSize) * 0.5,
                    width: dotSize,
                    height: dotSize
                )
                NSBezierPath(ovalIn: dotRect).fill()

            case .grid:
                inkColor.setStroke()
                let path = NSBezierPath()
                path.lineWidth = 0.65
                let dash: [CGFloat] = [3.0, 6.0]
                path.setLineDash(dash, count: dash.count, phase: 0)
                path.move(to: NSPoint(x: 0.325, y: 0))
                path.line(to: NSPoint(x: 0.325, y: rect.height))
                path.move(to: NSPoint(x: 0, y: 0.325))
                path.line(to: NSPoint(x: rect.width, y: 0.325))
                path.stroke()

            case .ruled:
                inkColor.setStroke()
                let path = NSBezierPath()
                path.lineWidth = 0.75
                path.move(to: NSPoint(x: 0, y: 0.375))
                path.line(to: NSPoint(x: rect.width, y: 0.375))
                path.stroke()

            case .none:
                break
            }
            return true
        }
        boardGridLayer.backgroundColor = NSColor(patternImage: tile).cgColor
    }

    private func applyBoardPanTransform() {
        let boardTransform = CATransform3DMakeTranslation(boardPanOffset.x, boardPanOffset.y, 0)
        boardWorldLayer.sublayerTransform = boardTransform

        let activeTransform = isBoardSurfaceActive ? boardTransform : CATransform3DIdentity
        activePenLayer.transform = activeTransform
        activeSharpieLayer.transform = activeTransform
        if isMovingSelection {
            let baseOffset = isBoardSurfaceActive ? boardPanOffset : .zero
            selectionOverlayLayer.transform = CATransform3DMakeTranslation(
                baseOffset.x + cumulativeMoveDelta.x,
                baseOffset.y + cumulativeMoveDelta.y,
                0
            )
        } else {
            selectionOverlayLayer.transform = activeTransform
        }
        selectionMarqueeLayer.transform = activeTransform

        // Wrap the subtle dot grid modulo `boardGridSpacing` so it pans infinitely with zero memory growth.
        if !boardGridLayer.isHidden {
            let spacing = Self.boardGridSpacing
            let wrappedX = boardPanOffset.x.truncatingRemainder(dividingBy: spacing)
            let wrappedY = boardPanOffset.y.truncatingRemainder(dividingBy: spacing)
            boardGridLayer.frame = bounds
                .insetBy(dx: -spacing, dy: -spacing)
                .offsetBy(dx: wrappedX, dy: wrappedY)
        }
    }

    func panBoard(by delta: CGPoint) {
        guard isBoardSurfaceActive else { return }
        guard delta.x.isFinite, delta.y.isFinite else { return }
        guard abs(delta.x) > 0.01 || abs(delta.y) > 0.01 else { return }
        let nextX = boardPanOffset.x + delta.x
        let nextY = boardPanOffset.y + delta.y
        guard nextX.isFinite, nextY.isFinite else { return }
        boardPanOffset = CGPoint(x: nextX, y: nextY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyBoardPanTransform()
        CATransaction.commit()
        onBoardBackdropChanged?(boardPanOffset)
    }

    func resetBoardPan() {
        guard boardPanOffset != .zero else { return }
        boardPanOffset = .zero
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyBoardPanTransform()
        CATransaction.commit()
        onBoardBackdropChanged?(boardPanOffset)
    }

    /// World-space center of the current viewport on the infinite whiteboard.
    var currentBoardWorldCenter: CGPoint {
        CGPoint(
            x: bounds.midX - boardPanOffset.x,
            y: bounds.midY - boardPanOffset.y
        )
    }

    /// Smoothly pans the whiteboard so `worldCenter` sits at the center of this display.
    func centerBoard(on worldCenter: CGPoint) {
        guard worldCenter.x.isFinite, worldCenter.y.isFinite,
              bounds.midX.isFinite, bounds.midY.isFinite else { return }
        let nextX = round(bounds.midX - worldCenter.x)
        let nextY = round(bounds.midY - worldCenter.y)
        guard nextX.isFinite, nextY.isFinite else { return }
        boardPanOffset = CGPoint(x: nextX, y: nextY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyBoardPanTransform()
        CATransaction.commit()
        onBoardBackdropChanged?(boardPanOffset)
    }

    private func canvasPoint(from viewPoint: CGPoint) -> CGPoint {
        let offset = currentPanOffset
        return CGPoint(x: viewPoint.x - offset.x, y: viewPoint.y - offset.y)
    }

    /// Lightweight 60Hz-coalesced Focus radius/opacity update path that avoids cursor invalidation
    /// and board palette re-evaluation during rapid 120Hz scroll adjustments.
    func syncFocusAppearanceOnly() {
        guard state.isOverlayVisible, state.activeTool == .focus, !focusSpotlightLayer.isHidden else { return }
        scheduleCoalescedFocusAppearanceUpdate()
    }

    func syncVisualConfig() {
        if isDrawingActive {
            finishActiveGestureIfNeeded()
        }
        if state.isOverlayVisible, state.activeTool == .focus, !focusSpotlightLayer.isHidden {
            scheduleCoalescedFocusAppearanceUpdate()
        }
        if isBoardSurfaceActive {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            refreshBoardElementColors()
            CATransaction.commit()
        }
        applyCursorIfPointerInside()
    }

    func syncToolAndFocusState(cursorScreenPoint: NSPoint) {
        if state.activeTool != .select && hasSelection {
            clearSelection()
        }
        let isInteractive = state.isOverlayVisible
        let shouldShowFocus = isInteractive && state.activeTool == .focus && state.boardMode == .transparent
        updateCursorTrackingArea(enabled: isInteractive)
        updateFocusTrackingArea(enabled: shouldShowFocus)

        if shouldShowFocus {
            let localPoint = localPointFromScreen(cursorScreenPoint)
            let isCursorOnThisDisplay = bounds.contains(localPoint)
            let scale = window?.backingScaleFactor ?? 2.0
            DiagnosticLogger.shared.log(
                "focus",
                "syncToolAndFocusState",
                details: "active=\(isCursorOnThisDisplay) scr=(\(String(format: "%.1f,%.1f", cursorScreenPoint.x, cursorScreenPoint.y))) local=(\(String(format: "%.1f,%.1f", localPoint.x, localPoint.y))) bounds=(\(Int(self.bounds.width))x\(Int(self.bounds.height)))"
            )
            focusSpotlightLayer.setActive(
                isCursorOnThisDisplay,
                center: localPoint,
                radius: state.focusRadius,
                dimOpacity: state.focusDimOpacity,
                scale: scale
            )
        } else {
            cancelPendingFocusFlush()
            if !focusSpotlightLayer.isHidden {
                DiagnosticLogger.shared.log(
                    "focus",
                    "syncToolAndFocusState.hide",
                    details: "overlay=\(self.state.isOverlayVisible) tool=\(self.state.activeTool.rawValue)"
                )
            }
            focusSpotlightLayer.setActive(false, center: .zero, radius: state.focusRadius, dimOpacity: state.focusDimOpacity, scale: 2.0)
        }

        applyCursorIfPointerInside(cursorScreenPoint: cursorScreenPoint)
    }

    func prepareForHide(autoClear: Bool) {
        finishActiveGestureIfNeeded()
        isDrawingPen = false
        isDrawingSharpie = false
        isErasing = false
        isTrackingFocus = false
        isMarqueeSelecting = false
        isMovingSelection = false
        marqueeStartWorldPoint = nil
        lastMoveWorldPoint = nil
        cumulativeMoveDelta = .zero
        clearSelection()
        isPanningBoard = false
        lastPanViewPoint = nil
        activeGestureIsStylus = false
        activeStylusStartTimestamp = nil
        activeStylusStartPoint = nil
        activeGestureHandedOffFromStylus = false
        ignoredNonStylusTouchDuringStylusGesture = false
        isStylusInProximity = false
        isStickyPencilLocked = false
        lastStylusEventTimestamp = nil
        lastStylusPoint = nil
        lastFocusEventTimestamp = -1
        cancelPendingFocusFlush()
        cancelDroppedMouseUpWatchdog()
        resetNonStylusGlideTracker()
        lastEraserPoint = nil
        pendingErasedBatch.removeAll()
        pendingErasedFills.removeAll()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearActivePenChunkLayers()
        activePenLayer.path = nil
        activeSharpieLayer.setPath(nil)
        removeAllFadingSharpies(in: screenSurface)
        removeAllFadingSharpies(in: boardSurface)
        CATransaction.commit()

        updateCursorTrackingArea(enabled: false)
        updateFocusTrackingArea(enabled: false)
        window?.invalidateCursorRects(for: self)
        focusSpotlightLayer.setActive(false, center: .zero, radius: state.focusRadius, dimOpacity: state.focusDimOpacity, scale: 2.0)
        focusSpotlightLayer.releaseCachedCutoutImage()

        if autoClear {
            // Only auto-clear transient screen annotations on hide; Whiteboard/Blackboard drawings
            // are always remembered while ScreenScribble is enabled until explicitly cleared.
            clearSurface(screenSurface, recordUndo: false)
        }
    }

    // MARK: - Clear / Undo / Redo

    private func pushUndo(_ action: UndoAction, in surface: SurfaceStorage) {
        surface.undoStack.append(action)
        let overflow = surface.undoStack.count - Self.maxUndoDepth
        if overflow > 0 {
            surface.undoStack.removeFirst(overflow)
        }
    }

    private func resolveBoardColorIfNeeded(for stroke: CommittedStroke, in surface: SurfaceStorage, contentsScale: CGFloat) {
        guard surface === boardSurface, stroke.presetIndex >= 0 else { return }
        let palette = state.boardPalette
        guard palette.indices.contains(stroke.presetIndex) else { return }
        stroke.updateColor(palette[stroke.presetIndex].cgColor, contentsScale: contentsScale)
    }

    private func resolveBoardColorIfNeeded(for fill: CommittedFill, in surface: SurfaceStorage) {
        guard surface === boardSurface, fill.presetIndex >= 0 else { return }
        let palette = state.boardPalette
        guard palette.indices.contains(fill.presetIndex) else { return }
        fill.updateColor(palette[fill.presetIndex].cgColor)
    }

    func clearAll(recordUndo: Bool = true) {
        clearSurface(activeSurface, recordUndo: recordUndo)
    }

    func clearBoard(recordUndo: Bool = true) {
        clearSurface(boardSurface, recordUndo: recordUndo)
        if !recordUndo {
            resetBoardPan()
        }
    }

    private func clearSurface(_ surface: SurfaceStorage, recordUndo: Bool) {
        finishActiveGestureIfNeeded()
        surface.fillGeneration &+= 1
        isDrawingPen = false
        isDrawingSharpie = false
        isErasing = false
        isMarqueeSelecting = false
        isMovingSelection = false
        marqueeStartWorldPoint = nil
        lastMoveWorldPoint = nil
        cumulativeMoveDelta = .zero
        lastEraserPoint = nil
        pendingErasedBatch.removeAll(keepingCapacity: true)
        pendingErasedFills.removeAll(keepingCapacity: true)
        isPanningBoard = false
        lastPanViewPoint = nil

        let hasContent = !surface.strokes.isEmpty || !surface.fills.isEmpty || !surface.fadingSharpies.isEmpty
        let hasHistory = !surface.undoStack.isEmpty || !surface.redoStack.isEmpty
        guard hasContent || (!recordUndo && hasHistory) else { return }
        if recordUndo && (!surface.strokes.isEmpty || !surface.fills.isEmpty) {
            pushUndo(.clearAll(strokes: surface.strokes, fills: surface.fills), in: surface)
            surface.redoStack.removeAll()
        } else if !recordUndo {
            surface.undoStack.removeAll()
            surface.redoStack.removeAll()
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for fill in surface.fills {
            fill.layer.removeFromSuperlayer()
        }
        surface.fills.removeAll(keepingCapacity: true)
        for stroke in surface.strokes {
            stroke.layer.removeFromSuperlayer()
        }
        surface.strokes.removeAll(keepingCapacity: true)
        removeAllFadingSharpies(in: surface)
        clearActivePenChunkLayers()
        activePenLayer.path = nil
        activeSharpieLayer.setPath(nil)
        if surface === activeSurface {
            clearSelection()
        }
        CATransaction.commit()

        onHistoryStateChanged?()
    }

    func clearSelection() {
        selectedStrokeIDs.removeAll()
        selectedFillIDs.removeAll()
        lastSelectionOverlayBox = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionOverlayLayer.path = nil
        selectionMarqueeLayer.path = nil
        CATransaction.commit()
    }

    @discardableResult
    func deleteSelectedStrokes() -> Bool {
        if isMovingSelection || isMarqueeSelecting {
            finishActiveGestureIfNeeded()
        }
        guard hasSelection else { return false }
        let surface = activeSurface
        var removedStrokes: [(stroke: CommittedStroke, index: Int)] = []
        var removedFills: [(fill: CommittedFill, index: Int)] = []

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in surface.strokes.indices.reversed() {
            let stroke = surface.strokes[idx]
            if selectedStrokeIDs.contains(stroke.id) {
                surface.strokes.remove(at: idx)
                stroke.layer.removeFromSuperlayer()
                removedStrokes.append((stroke: stroke, index: idx))
            }
        }
        for idx in surface.fills.indices.reversed() {
            let fill = surface.fills[idx]
            if selectedFillIDs.contains(fill.id) {
                surface.fills.remove(at: idx)
                fill.layer.removeFromSuperlayer()
                removedFills.append((fill: fill, index: idx))
            }
        }
        CATransaction.commit()

        clearSelection()
        guard !removedStrokes.isEmpty || !removedFills.isEmpty else { return false }
        pushUndo(.eraseElements(strokes: removedStrokes, fills: removedFills), in: surface)
        surface.redoStack.removeAll()
        onHistoryStateChanged?()
        return true
    }

    private func selectionBoundingBox(in surface: SurfaceStorage) -> CGRect? {
        var unionRect = CGRect.null
        for stroke in surface.strokes where selectedStrokeIDs.contains(stroke.id) {
            let box = stroke.boundingBox
            guard !box.isNull, !box.isInfinite,
                  box.origin.x.isFinite, box.origin.y.isFinite,
                  box.width.isFinite, box.height.isFinite else { continue }
            unionRect = unionRect.isNull ? box : unionRect.union(box)
        }
        for fill in surface.fills where selectedFillIDs.contains(fill.id) {
            let box = fill.boundingBox
            guard !box.isNull, !box.isInfinite,
                  box.origin.x.isFinite, box.origin.y.isFinite,
                  box.width.isFinite, box.height.isFinite else { continue }
            unionRect = unionRect.isNull ? box : unionRect.union(box)
        }
        return unionRect.isNull ? nil : unionRect
    }

    private func applySelectionOverlayBoxIfChanged(_ box: CGRect?) {
        guard lastSelectionOverlayBox != box else { return }
        lastSelectionOverlayBox = box
        guard let box,
              !box.isNull,
              !box.isInfinite,
              box.origin.x.isFinite,
              box.origin.y.isFinite,
              box.width.isFinite,
              box.height.isFinite else {
            selectionOverlayLayer.path = nil
            return
        }
        let padded = box.insetBy(dx: -6, dy: -6)
        guard padded.origin.x.isFinite, padded.origin.y.isFinite,
              padded.width.isFinite, padded.height.isFinite,
              padded.width > 0, padded.height > 0 else {
            selectionOverlayLayer.path = nil
            return
        }
        let corner: CGFloat = 6
        if padded.width >= 2 * corner && padded.height >= 2 * corner {
            selectionOverlayLayer.path = CGPath(roundedRect: padded, cornerWidth: corner, cornerHeight: corner, transform: nil)
        } else {
            selectionOverlayLayer.path = CGPath(rect: padded, transform: nil)
        }
    }

    private func updateSelectionOverlayPath() {
        let box = selectionBoundingBox(in: activeSurface)
        guard lastSelectionOverlayBox != box else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applySelectionOverlayBoxIfChanged(box)
        CATransaction.commit()
    }

    func undo() {
        finishActiveGestureIfNeeded()
        let surface = activeSurface
        surface.fillGeneration &+= 1
        guard let action = surface.undoStack.popLast() else { return }
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch action {
        case .addStroke(let stroke):
            stroke.layer.removeFromSuperlayer()
            if let idx = surface.strokes.lastIndex(where: { $0.id == stroke.id }) {
                surface.strokes.remove(at: idx)
            }
            selectedStrokeIDs.remove(stroke.id)
        case .addFill(let fill):
            fill.layer.removeFromSuperlayer()
            if let idx = surface.fills.lastIndex(where: { $0.id == fill.id }) {
                surface.fills.remove(at: idx)
            }
            selectedFillIDs.remove(fill.id)
        case .replaceFills(let removed, let added):
            added.layer.removeFromSuperlayer()
            if let idx = surface.fills.lastIndex(where: { $0.id == added.id }) {
                surface.fills.remove(at: idx)
            }
            selectedFillIDs.remove(added.id)
            for item in removed.reversed() {
                resolveBoardColorIfNeeded(for: item.fill, in: surface)
                let insertIdx = min(item.index, surface.fills.count)
                surface.fills.insert(item.fill, at: insertIdx)
                surface.committedFillsLayer.insertSublayer(item.fill.layer, at: UInt32(insertIdx))
            }
        case .eraseStrokes(let items):
            for item in items.reversed() {
                resolveBoardColorIfNeeded(for: item.stroke, in: surface, contentsScale: scale)
                let insertIdx = min(item.index, surface.strokes.count)
                surface.strokes.insert(item.stroke, at: insertIdx)
                surface.committedStrokesLayer.insertSublayer(item.stroke.layer, at: UInt32(insertIdx))
            }
        case .eraseFills(let items):
            for item in items.reversed() {
                resolveBoardColorIfNeeded(for: item.fill, in: surface)
                let insertIdx = min(item.index, surface.fills.count)
                surface.fills.insert(item.fill, at: insertIdx)
                surface.committedFillsLayer.insertSublayer(item.fill.layer, at: UInt32(insertIdx))
            }
        case .eraseElements(let strokes, let fills):
            for item in fills.reversed() {
                resolveBoardColorIfNeeded(for: item.fill, in: surface)
                let insertIdx = min(item.index, surface.fills.count)
                surface.fills.insert(item.fill, at: insertIdx)
                surface.committedFillsLayer.insertSublayer(item.fill.layer, at: UInt32(insertIdx))
            }
            for item in strokes.reversed() {
                resolveBoardColorIfNeeded(for: item.stroke, in: surface, contentsScale: scale)
                let insertIdx = min(item.index, surface.strokes.count)
                surface.strokes.insert(item.stroke, at: insertIdx)
                surface.committedStrokesLayer.insertSublayer(item.stroke.layer, at: UInt32(insertIdx))
            }
        case .moveElements(let strokeIDs, let fillIDs, let delta):
            let reverse = CGPoint(x: -delta.x, y: -delta.y)
            for stroke in surface.strokes where strokeIDs.contains(stroke.id) {
                stroke.translate(by: reverse)
            }
            for fill in surface.fills where fillIDs.contains(fill.id) {
                fill.translate(by: reverse)
            }
        case .clearAll(let previousStrokes, let previousFills):
            for fill in previousFills {
                resolveBoardColorIfNeeded(for: fill, in: surface)
                surface.fills.append(fill)
                surface.committedFillsLayer.addSublayer(fill.layer)
            }
            for stroke in previousStrokes {
                resolveBoardColorIfNeeded(for: stroke, in: surface, contentsScale: scale)
                surface.strokes.append(stroke)
                surface.committedStrokesLayer.addSublayer(stroke.layer)
            }
        }
        CATransaction.commit()

        updateSelectionOverlayPath()
        surface.redoStack.append(action)
        onHistoryStateChanged?()
    }

    func redo() {
        finishActiveGestureIfNeeded()
        let surface = activeSurface
        surface.fillGeneration &+= 1
        guard let action = surface.redoStack.popLast() else { return }
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch action {
        case .addStroke(let stroke):
            resolveBoardColorIfNeeded(for: stroke, in: surface, contentsScale: scale)
            surface.strokes.append(stroke)
            surface.committedStrokesLayer.addSublayer(stroke.layer)
        case .addFill(let fill):
            resolveBoardColorIfNeeded(for: fill, in: surface)
            surface.fills.append(fill)
            surface.committedFillsLayer.addSublayer(fill.layer)
        case .replaceFills(let removed, let added):
            for item in removed {
                item.fill.layer.removeFromSuperlayer()
                selectedFillIDs.remove(item.fill.id)
                if surface.fills.indices.contains(item.index), surface.fills[item.index].id == item.fill.id {
                    surface.fills.remove(at: item.index)
                } else if let idx = surface.fills.firstIndex(where: { $0.id == item.fill.id }) {
                    surface.fills.remove(at: idx)
                }
            }
            resolveBoardColorIfNeeded(for: added, in: surface)
            surface.fills.append(added)
            surface.committedFillsLayer.addSublayer(added.layer)
        case .eraseStrokes(let items):
            for item in items {
                item.stroke.layer.removeFromSuperlayer()
                selectedStrokeIDs.remove(item.stroke.id)
                if surface.strokes.indices.contains(item.index), surface.strokes[item.index].id == item.stroke.id {
                    surface.strokes.remove(at: item.index)
                } else if let idx = surface.strokes.firstIndex(where: { $0.id == item.stroke.id }) {
                    surface.strokes.remove(at: idx)
                }
            }
        case .eraseFills(let items):
            for item in items {
                item.fill.layer.removeFromSuperlayer()
                selectedFillIDs.remove(item.fill.id)
                if surface.fills.indices.contains(item.index), surface.fills[item.index].id == item.fill.id {
                    surface.fills.remove(at: item.index)
                } else if let idx = surface.fills.firstIndex(where: { $0.id == item.fill.id }) {
                    surface.fills.remove(at: idx)
                }
            }
        case .eraseElements(let strokes, let fills):
            for item in strokes {
                item.stroke.layer.removeFromSuperlayer()
                selectedStrokeIDs.remove(item.stroke.id)
                if surface.strokes.indices.contains(item.index), surface.strokes[item.index].id == item.stroke.id {
                    surface.strokes.remove(at: item.index)
                } else if let idx = surface.strokes.firstIndex(where: { $0.id == item.stroke.id }) {
                    surface.strokes.remove(at: idx)
                }
            }
            for item in fills {
                item.fill.layer.removeFromSuperlayer()
                selectedFillIDs.remove(item.fill.id)
                if surface.fills.indices.contains(item.index), surface.fills[item.index].id == item.fill.id {
                    surface.fills.remove(at: item.index)
                } else if let idx = surface.fills.firstIndex(where: { $0.id == item.fill.id }) {
                    surface.fills.remove(at: idx)
                }
            }
        case .moveElements(let strokeIDs, let fillIDs, let delta):
            for stroke in surface.strokes where strokeIDs.contains(stroke.id) {
                stroke.translate(by: delta)
            }
            for fill in surface.fills where fillIDs.contains(fill.id) {
                fill.translate(by: delta)
            }
        case .clearAll:
            for fill in surface.fills {
                fill.layer.removeFromSuperlayer()
            }
            surface.fills.removeAll(keepingCapacity: true)
            for stroke in surface.strokes {
                stroke.layer.removeFromSuperlayer()
            }
            surface.strokes.removeAll(keepingCapacity: true)
            clearSelection()
        }
        CATransaction.commit()

        updateSelectionOverlayPath()
        pushUndo(action, in: surface)
        onHistoryStateChanged?()
    }

    // MARK: - Pointer & Scroll Events

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        guard state.isOverlayVisible else { return }
        addCursorRect(bounds, cursor: activeCursor())
    }

    override func cursorUpdate(with event: NSEvent) {
        guard state.isOverlayVisible else {
            super.cursorUpdate(with: event)
            return
        }
        activeCursor().set()
    }

    private func activeCursor() -> NSCursor {
        if isPanningBoard {
            return .closedHand
        }
        return ToolCursorFactory.cursor(for: state)
    }

    /// Commits any in-flight Pen/Sharpie/Eraser gesture cleanly (e.g., on mouseUp, entering pass-through,
    /// or recovering from a dropped mouseUp over Sidecar).
    func finishActiveGestureIfNeeded() {
        let scale = window?.backingScaleFactor ?? 2.0
        if isDrawingPen || isDrawingSharpie || isErasing {
            DiagnosticLogger.shared.log(
                "canvas",
                "finishGesture",
                details: "pen=\(self.isDrawingPen) sharpie=\(self.isDrawingSharpie) eraser=\(self.isErasing) wasStylus=\(self.activeGestureIsStylus) pts=\(self.strokeBuilder.points.count)"
            )
        }
        defer {
            cancelDroppedMouseUpWatchdog()
            isTrackingFocus = false
            activeGestureIsStylus = false
            activeStylusStartTimestamp = nil
            activeStylusStartPoint = nil
            activeGestureHandedOffFromStylus = false
            ignoredNonStylusTouchDuringStylusGesture = false
            activeGestureSurface = nil
            activeGestureColor = nil
            activeGestureLineWidth = 0
            activeGesturePresetIndex = -1
        }

        if isDrawingPen {
            isDrawingPen = false
            strokeBuilder.finish()
            guard !strokeBuilder.points.isEmpty else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                clearActivePenChunkLayers()
                activePenLayer.path = nil
                CATransaction.commit()
                return
            }

            let surface = activeGestureSurface ?? activeSurface
            let lineWidth = activeGestureLineWidth > 0 ? activeGestureLineWidth : state.penWidth.points
            let color = activeGestureColor ?? state.activePenCGColor
            let presetIndex = activeGestureSurface != nil
                ? activeGesturePresetIndex
                : (isBoardSurfaceActive ? state.selectedBoardPaletteIndex : -1)
            let committed = CommittedStroke(
                kind: .pen,
                points: strokeBuilder.points,
                lineWidth: lineWidth,
                color: color,
                presetIndex: presetIndex,
                contentsScale: scale
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surface.strokes.append(committed)
            surface.committedStrokesLayer.addSublayer(committed.layer)
            clearActivePenChunkLayers()
            activePenLayer.path = nil
            CATransaction.commit()
            pushUndo(.addStroke(committed), in: surface)
            surface.redoStack.removeAll()
            onHistoryStateChanged?()
        } else if isDrawingSharpie {
            isDrawingSharpie = false
            strokeBuilder.finish()
            guard !strokeBuilder.points.isEmpty else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                activeSharpieLayer.setPath(nil)
                CATransaction.commit()
                return
            }

            let surface = activeGestureSurface ?? activeSurface
            let lineWidth = activeGestureLineWidth > 0 ? activeGestureLineWidth : SharpieStrokeLayer.baseLineWidth
            let color = activeGestureColor ?? state.activeSharpieCGColor
            let presetIndex = activeGestureSurface != nil
                ? activeGesturePresetIndex
                : (isBoardSurfaceActive ? state.selectedBoardPaletteIndex : -1)
            let isPersistent = activeGestureSurface != nil ? activeGestureSharpiePersistent : state.sharpiePersistent
            let fadeDuration = activeGestureSurface != nil ? activeGestureSharpieFadeDuration : state.sharpieFadeDuration
            let committed = CommittedStroke(
                kind: .sharpie,
                points: strokeBuilder.points,
                lineWidth: lineWidth,
                color: color,
                presetIndex: presetIndex,
                contentsScale: scale
            )
            if isPersistent {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                surface.strokes.append(committed)
                surface.committedStrokesLayer.addSublayer(committed.layer)
                activeSharpieLayer.setPath(nil)
                CATransaction.commit()
                pushUndo(.addStroke(committed), in: surface)
                surface.redoStack.removeAll()
                onHistoryStateChanged?()
            } else {
                // Pure GPU Core Animation fade (0% CPU, no timer/displayLink loop)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                surface.fadingSharpies.append(committed)
                surface.fadingSharpiesLayer.addSublayer(committed.layer)
                activeSharpieLayer.setPath(nil)
                CATransaction.commit()
                animateAndExpireFadingSharpie(committed, in: surface, duration: fadeDuration)
                onHistoryStateChanged?()
            }
        } else if isErasing {
            isErasing = false
            lastEraserPoint = nil
            let erasedStrokes = pendingErasedBatch
            let erasedFills = pendingErasedFills
            pendingErasedBatch.removeAll(keepingCapacity: true)
            pendingErasedFills.removeAll(keepingCapacity: true)
            let surface = activeGestureSurface ?? activeSurface
            if !erasedStrokes.isEmpty && !erasedFills.isEmpty {
                pushUndo(.eraseElements(strokes: erasedStrokes, fills: erasedFills), in: surface)
                surface.redoStack.removeAll()
                onHistoryStateChanged?()
            } else if !erasedStrokes.isEmpty {
                pushUndo(.eraseStrokes(erasedStrokes), in: surface)
                surface.redoStack.removeAll()
                onHistoryStateChanged?()
            } else if !erasedFills.isEmpty {
                pushUndo(.eraseFills(erasedFills), in: surface)
                surface.redoStack.removeAll()
                onHistoryStateChanged?()
            }
        } else if isMovingSelection {
            isMovingSelection = false
            lastMoveWorldPoint = nil
            let delta = cumulativeMoveDelta
            cumulativeMoveDelta = .zero
            let surface = activeGestureSurface ?? activeSurface
            let didMove = hasSelection && delta.x.isFinite && delta.y.isFinite && hypot(delta.x, delta.y) > 0.5
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if didMove {
                for stroke in surface.strokes where selectedStrokeIDs.contains(stroke.id) {
                    stroke.translate(by: delta)
                }
                for fill in surface.fills where selectedFillIDs.contains(fill.id) {
                    fill.translate(by: delta)
                }
            } else {
                for stroke in surface.strokes where selectedStrokeIDs.contains(stroke.id) {
                    stroke.layer.frame = stroke.boundingBox
                }
                for fill in surface.fills where selectedFillIDs.contains(fill.id) {
                    fill.layer.frame = fill.boundingBox
                }
            }
            selectionOverlayLayer.transform = isBoardSurfaceActive
                ? CATransform3DMakeTranslation(boardPanOffset.x, boardPanOffset.y, 0)
                : CATransform3DIdentity
            CATransaction.commit()
            lastSelectionOverlayBox = nil
            updateSelectionOverlayPath()
            if didMove {
                pushUndo(.moveElements(strokeIDs: selectedStrokeIDs, fillIDs: selectedFillIDs, delta: delta), in: surface)
                surface.redoStack.removeAll()
                onHistoryStateChanged?()
            }
        } else if isMarqueeSelecting {
            isMarqueeSelecting = false
            marqueeStartWorldPoint = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            selectionMarqueeLayer.path = nil
            CATransaction.commit()
            updateSelectionOverlayPath()
        }
    }

    func isPencilLockActive(at timestamp: TimeInterval) -> Bool {
        if isStickyPencilLocked {
            return true
        }
        guard let last = lastStylusEventTimestamp else {
            isStylusInProximity = false
            return false
        }
        let elapsed = timestamp - last
        if elapsed < 0 || elapsed >= Self.pencilLockGraceInterval {
            // Auto-expire proximity in case Sidecar dropped the leaving-proximity packet.
            isStylusInProximity = false
            return false
        }
        return isStylusInProximity || elapsed < Self.pencilLockGraceInterval
    }

    private func resetNonStylusGlideTracker() {
        nonStylusGlideCount = 0
        nonStylusGlideStartPoint = nil
        lastNonStylusGlideTimestamp = nil
        lastNonStylusGlidePoint = nil
    }

    /// Tracks smooth non-stylus mouse/trackpad hover glides.
    /// - Returns `true` once 3+ continuous smooth steps (≤120 pt, ≤0.25s apart) confirm a real Mac
    ///   mouse/trackpad glide rather than a single teleporting Sidecar palm-tap `mouseMoved`.
    /// - Also unlocks sticky per-display Pencil Lock (when display is not explicitly Pencil Only)
    ///   after 4+ smooth moves covering ≥40 pt past `pencilLockGraceInterval`.
    @discardableResult
    private func recordNonStylusHoverGlide(at pt: CGPoint, timestamp: TimeInterval) -> Bool {
        guard isStickyPencilLocked || isDisplayPencilOnly else { return true }

        let graceElapsed: Bool
        if let lastStylus = lastStylusEventTimestamp {
            graceElapsed = (timestamp - lastStylus) >= Self.pencilLockGraceInterval
        } else {
            graceElapsed = true
        }

        if let prevTS = lastNonStylusGlideTimestamp,
           let prevPt = lastNonStylusGlidePoint {
            let dt = timestamp - prevTS
            let stepDist = hypot(pt.x - prevPt.x, pt.y - prevPt.y)
            if dt < 0 || dt > Self.mouseGlideResetGap || stepDist > Self.mouseGlideMaxSingleStep {
                nonStylusGlideCount = 1
                nonStylusGlideStartPoint = pt
            } else if stepDist >= 1.5 {
                nonStylusGlideCount += 1
            }
        } else {
            nonStylusGlideCount = 1
            nonStylusGlideStartPoint = pt
        }

        lastNonStylusGlideTimestamp = timestamp
        lastNonStylusGlidePoint = pt

        if isStickyPencilLocked, !isDisplayPencilOnly, graceElapsed,
           nonStylusGlideCount >= Self.mouseGlideUnlockMinMoves,
           let startPt = nonStylusGlideStartPoint,
           hypot(pt.x - startPt.x, pt.y - startPt.y) >= Self.mouseGlideUnlockMinDistance {
            isStickyPencilLocked = false
            isStylusInProximity = false
            resetNonStylusGlideTracker()
            DiagnosticLogger.shared.log(
                "canvas",
                "stickyPencilLock.unlockedByMouseGlide",
                details: String(format: "ts=%.3f pt=(%.1f,%.1f)", timestamp, pt.x, pt.y)
            )
            return true
        }

        return nonStylusGlideCount >= Self.focusMouseGlideMinMoves
    }

    private func cancelDroppedMouseUpWatchdog() {
        droppedMouseUpWatchdogWork?.cancel()
        droppedMouseUpWatchdogWork = nil
        droppedMouseUpWatchdogDeadline = 0
    }

    /// Arms a one-shot watchdog ONLY while an active Pen/Sharpie stroke has hit a Sidecar palm
    /// collision or `mouse(0)` downgrade. If Sidecar drops `leftMouseUp` while the user's palm stays
    /// resting on the iPad, this commits the stroke cleanly after `droppedMouseUpWatchdogInterval`
    /// instead of stalling 3–5 seconds. Zero timers run when idle; 120Hz drags bump a deadline without re-allocating work items.
    private func armDroppedMouseUpWatchdogIfNeeded() {
        guard isDrawingPen || isDrawingSharpie else { return }
        guard ignoredNonStylusTouchDuringStylusGesture || activeGestureHandedOffFromStylus else { return }

        let interval = max(0.01, droppedMouseUpWatchdogInterval)
        droppedMouseUpWatchdogDeadline = CACurrentMediaTime() + interval
        guard droppedMouseUpWatchdogWork == nil else { return }
        scheduleDroppedMouseUpWatchdogCheck(after: interval)
    }

    private func scheduleDroppedMouseUpWatchdogCheck(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.droppedMouseUpWatchdogWork = nil
            guard self.isDrawingPen || self.isDrawingSharpie else {
                self.droppedMouseUpWatchdogDeadline = 0
                return
            }
            let remaining = self.droppedMouseUpWatchdogDeadline - CACurrentMediaTime()
            if remaining > 0.005 {
                self.scheduleDroppedMouseUpWatchdogCheck(after: remaining)
                return
            }
            self.droppedMouseUpWatchdogDeadline = 0
            DiagnosticLogger.shared.log(
                "canvas",
                "commitDroppedMouseUpWatchdog",
                details: "pen=\(self.isDrawingPen) sharpie=\(self.isDrawingSharpie) handedOff=\(self.activeGestureHandedOffFromStylus) pts=\(self.strokeBuilder.points.count)"
            )
            self.finishActiveGestureIfNeeded()
        }
        droppedMouseUpWatchdogWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func isSidecarStylusDowngrade(at pt: CGPoint, timestamp: TimeInterval) -> Bool {
        guard activeGestureIsStylus, isGestureActive else { return false }

        if let startTS = activeStylusStartTimestamp,
           let startPt = activeStylusStartPoint,
           abs(timestamp - startTS) <= Self.sidecarDowngradeTimeTolerance,
           hypot(pt.x - startPt.x, pt.y - startPt.y) <= Self.sidecarDowngradeDistanceTolerance {
            return true
        }

        if let lastTS = lastStylusEventTimestamp,
           let lastPt = lastStylusPoint,
           abs(timestamp - lastTS) <= Self.sidecarDowngradeTimeTolerance,
           hypot(pt.x - lastPt.x, pt.y - lastPt.y) <= Self.sidecarDowngradeDistanceTolerance {
            return true
        }

        return false
    }

    func shouldAcceptDrawingPointer(isStylus: Bool, at timestamp: TimeInterval) -> Bool {
        if isStylus {
            isStickyPencilLocked = true
            lastStylusEventTimestamp = timestamp
            resetNonStylusGlideTracker()
            if activeGestureHandedOffFromStylus && isGestureActive {
                activeGestureIsStylus = true
                activeGestureHandedOffFromStylus = false
            }
            return true
        }
        if activeGestureHandedOffFromStylus && isGestureActive {
            return true
        }
        if activeGestureIsStylus && isGestureActive {
            ignoredNonStylusTouchDuringStylusGesture = true
            armDroppedMouseUpWatchdogIfNeeded()
            DiagnosticLogger.shared.log("canvas", "rejectPointer", details: "reason=activeStylusGesture ts=\(String(format: "%.3f", timestamp))")
            return false
        }
        if isDisplayPencilOnly {
            DiagnosticLogger.shared.log("canvas", "rejectPointer", details: "reason=pencilOnlyMode ts=\(String(format: "%.3f", timestamp))")
            return false
        }
        let locked = isPencilLockActive(at: timestamp)
        if locked {
            let elapsed = lastStylusEventTimestamp.map { timestamp - $0 } ?? -1
            DiagnosticLogger.shared.log(
                "canvas",
                "rejectPointer",
                details: "reason=pencilLock ts=\(String(format: "%.3f", timestamp)) elapsed=\(String(format: "%.3f", elapsed)) inProx=\(self.isStylusInProximity) sticky=\(self.isStickyPencilLocked)"
            )
        }
        return !locked
    }

    func shouldAcceptFocusHoverOrScroll(isStylus: Bool, at timestamp: TimeInterval) -> Bool {
        if isStylus {
            lastStylusEventTimestamp = timestamp
            return true
        }
        // Focus is a hover/pointer spotlight: never freeze it on `pencilOnlyMode` or stale `isTrackingFocus`.
        // Only suppress stray palm/finger events during a brief window while Apple Pencil is actively moving Focus.
        guard let last = lastStylusEventTimestamp else {
            return true
        }
        let elapsed = timestamp - last
        if elapsed < 0 || elapsed >= Self.focusStylusLockInterval {
            return true
        }
        return false
    }

    private static func isStylusEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .tabletPoint, .tabletProximity:
            return true
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged,
             .mouseMoved:
            return event.subtype == .tabletPoint || event.subtype == .tabletProximity
        default:
            return false
        }
    }

    override func tabletProximity(with event: NSEvent) {
        handleTabletProximity(isEntering: event.isEnteringProximity, at: event.timestamp)
    }

    override func tabletPoint(with event: NSEvent) {
        lastStylusEventTimestamp = event.timestamp
    }

    func handleTabletProximity(isEntering: Bool, at timestamp: TimeInterval) {
        isStylusInProximity = isEntering
        if isEntering {
            isStickyPencilLocked = true
            lastStylusEventTimestamp = timestamp
            resetNonStylusGlideTracker()
        }
        DiagnosticLogger.shared.log("canvas", "tabletProximity", details: "entering=\(isEntering) ts=\(String(format: "%.3f", timestamp))")
    }

    /// Updates stylus hover/proximity lock from `.mouseMoved` events (even in Pen/Sharpie/Eraser modes)
    /// because Sidecar delivers Apple Pencil hover as `mouseMoved` with `.tabletProximity`/`.tabletPoint`.
    func handlePointerMoved(at pt: CGPoint, isStylus: Bool, timestamp: TimeInterval) {
        var allowNonStylusFocusHover = true
        if isStylus {
            isStylusInProximity = true
            isStickyPencilLocked = true
            lastStylusEventTimestamp = timestamp
            lastStylusPoint = pt
            resetNonStylusGlideTracker()
        } else {
            allowNonStylusFocusHover = recordNonStylusHoverGlide(at: pt, timestamp: timestamp)
        }
        guard state.activeTool == .focus, state.isOverlayVisible else { return }
        if timestamp > 0 && timestamp == lastFocusEventTimestamp {
            return
        }
        guard shouldAcceptFocusHoverOrScroll(isStylus: isStylus, at: timestamp) else { return }
        if !isStylus && !allowNonStylusFocusHover {
            return
        }
        if timestamp > 0 {
            lastFocusEventTimestamp = timestamp
        }
        updateFocus(at: pt)
    }

    override func mouseDown(with event: NSEvent) {
        if let window, !window.isKeyWindow {
            window.makeKey()
        }
        let pt = convert(event.locationInWindow, from: nil)
        handlePointerDown(at: pt, isStylus: Self.isStylusEvent(event), timestamp: event.timestamp)
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        handlePointerDragged(at: pt, isStylus: Self.isStylusEvent(event), timestamp: event.timestamp)
    }

    override func mouseUp(with event: NSEvent) {
        handlePointerUp(isStylus: Self.isStylusEvent(event), timestamp: event.timestamp)
    }

    func handlePointerDown(at pt: CGPoint, isStylus: Bool = false, timestamp: TimeInterval = 0) {
        // Sidecar occasionally re-emits the active Apple Pencil touch as a mouse(0) event at the
        // same timestamp & location (either at stroke start or mid-stroke) and continues as mouse(0).
        // Hand off cleanly instead of rejecting the rest of the stroke or focus drag.
        if !isStylus && isSidecarStylusDowngrade(at: pt, timestamp: timestamp) {
            activeGestureIsStylus = false
            activeGestureHandedOffFromStylus = true
            ignoredNonStylusTouchDuringStylusGesture = false
            armDroppedMouseUpWatchdogIfNeeded()
            DiagnosticLogger.shared.log(
                "canvas",
                "stylusDowngradeHandoff",
                details: String(format: "phase=down tool=%@ ts=%.3f pt=(%.1f,%.1f)", state.activeTool.rawValue, timestamp, pt.x, pt.y)
            )
            if state.activeTool == .focus {
                updateFocus(at: pt)
            }
            return
        }

        if state.activeTool == .focus {
            if !isStylus && (isDisplayPencilOnly || isStickyPencilLocked) {
                DiagnosticLogger.shared.log("focus", "rejectTouch", details: String(format: "phase=down reason=pencilLock ts=%.3f", timestamp))
                return
            }
            guard shouldAcceptFocusHoverOrScroll(isStylus: isStylus, at: timestamp) else {
                if activeGestureIsStylus && isTrackingFocus {
                    ignoredNonStylusTouchDuringStylusGesture = true
                }
                return
            }
        } else {
            guard shouldAcceptDrawingPointer(isStylus: isStylus, at: timestamp) else { return }
        }
        if isStylus {
            lastStylusPoint = pt
        }

        // If Sidecar dropped a prior mouseUp during palm-rejection recovery, commit the
        // previous in-flight stroke instead of silently discarding it.
        if isDrawingActive {
            finishActiveGestureIfNeeded()
        }
        beginStroke(at: pt, isStylus: isStylus, timestamp: timestamp)
    }

    func handlePointerDragged(at pt: CGPoint, isStylus: Bool = false, timestamp: TimeInterval = 0) {
        if !isStylus && isSidecarStylusDowngrade(at: pt, timestamp: timestamp) {
            activeGestureIsStylus = false
            activeGestureHandedOffFromStylus = true
            ignoredNonStylusTouchDuringStylusGesture = false
            armDroppedMouseUpWatchdogIfNeeded()
            DiagnosticLogger.shared.log(
                "canvas",
                "stylusDowngradeHandoff",
                details: String(format: "phase=drag tool=%@ ts=%.3f pt=(%.1f,%.1f)", state.activeTool.rawValue, timestamp, pt.x, pt.y)
            )
        }

        if state.activeTool == .focus {
            if isStylus {
                lastStylusEventTimestamp = timestamp
                if activeGestureHandedOffFromStylus && isGestureActive {
                    activeGestureIsStylus = true
                    activeGestureHandedOffFromStylus = false
                }
            } else if !activeGestureHandedOffFromStylus {
                if isDisplayPencilOnly || isStickyPencilLocked {
                    DiagnosticLogger.shared.log("focus", "rejectTouch", details: String(format: "phase=drag reason=pencilLock ts=%.3f", timestamp))
                    return
                }
                guard shouldAcceptFocusHoverOrScroll(isStylus: false, at: timestamp) else {
                    if activeGestureIsStylus && isTrackingFocus {
                        ignoredNonStylusTouchDuringStylusGesture = true
                    }
                    return
                }
            }
        } else {
            guard shouldAcceptDrawingPointer(isStylus: isStylus, at: timestamp) else { return }
        }
        if isStylus {
            lastStylusPoint = pt
        }

        switch state.activeTool {
        case .pen:
            // Auto-recover if Sidecar delivers mouseDragged without a preceding mouseDown
            // (e.g., after iPadOS palm-rejection reset or secondary-display focus handoff).
            if !isDrawingPen {
                beginStroke(at: pt, isStylus: isStylus, timestamp: timestamp)
                return
            }
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            let prevCount = strokeBuilder.points.count
            let prevLast = strokeBuilder.points.last
            if strokeBuilder.append(worldPt) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if activePenCanChunk, let prev = prevLast {
                    if prevCount == 1 {
                        let mid = StrokeGeometry.midpoint(prev, worldPt)
                        activePenChunkPath = CGMutablePath()
                        activePenChunkPath.move(to: prev)
                        activePenChunkPath.addLine(to: mid)
                        activePenChunkPointCount = 2
                    } else {
                        let mid = StrokeGeometry.midpoint(prev, worldPt)
                        activePenChunkPath.addQuadCurve(to: mid, control: prev)
                        activePenChunkPointCount += 1
                        if activePenChunkPointCount >= Self.activePenChunkPointLimit {
                            bakeCurrentActivePenChunk(continuingFrom: mid)
                        }
                    }
                    activePenLayer.path = activePenChunkPath
                } else {
                    activePenLayer.path = strokeBuilder.path
                }
                CATransaction.commit()
            }
            armDroppedMouseUpWatchdogIfNeeded()

        case .sharpie:
            if !isDrawingSharpie {
                beginStroke(at: pt, isStylus: isStylus, timestamp: timestamp)
                return
            }
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            if strokeBuilder.append(worldPt) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                activeSharpieLayer.setPath(strokeBuilder.path)
                CATransaction.commit()
            }
            armDroppedMouseUpWatchdogIfNeeded()

        case .fill:
            break

        case .eraser:
            if !isErasing {
                beginStroke(at: pt, isStylus: isStylus, timestamp: timestamp)
                return
            }
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            let start = lastEraserPoint ?? worldPt
            eraseStrokes(from: start, to: worldPt)
            lastEraserPoint = worldPt

        case .select:
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            let surface = activeGestureSurface ?? activeSurface
            if isMovingSelection {
                if let last = lastMoveWorldPoint {
                    let delta = CGPoint(x: worldPt.x - last.x, y: worldPt.y - last.y)
                    if delta.x.isFinite, delta.y.isFinite, abs(delta.x) > 0.01 || abs(delta.y) > 0.01 {
                        cumulativeMoveDelta = CGPoint(x: cumulativeMoveDelta.x + delta.x, y: cumulativeMoveDelta.y + delta.y)
                        let baseOffset = (surface === boardSurface) ? boardPanOffset : .zero
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        for stroke in surface.strokes where selectedStrokeIDs.contains(stroke.id) {
                            let pos = stroke.layer.position
                            stroke.layer.position = CGPoint(x: pos.x + delta.x, y: pos.y + delta.y)
                        }
                        for fill in surface.fills where selectedFillIDs.contains(fill.id) {
                            let pos = fill.layer.position
                            fill.layer.position = CGPoint(x: pos.x + delta.x, y: pos.y + delta.y)
                        }
                        selectionOverlayLayer.transform = CATransform3DMakeTranslation(
                            baseOffset.x + cumulativeMoveDelta.x,
                            baseOffset.y + cumulativeMoveDelta.y,
                            0
                        )
                        CATransaction.commit()
                    }
                }
                lastMoveWorldPoint = worldPt
            } else if isMarqueeSelecting, let start = marqueeStartWorldPoint {
                let marqueeRect = CGRect(
                    x: min(start.x, worldPt.x),
                    y: min(start.y, worldPt.y),
                    width: abs(worldPt.x - start.x),
                    height: abs(worldPt.y - start.y)
                )
                selectedStrokeIDs.removeAll(keepingCapacity: true)
                selectedFillIDs.removeAll(keepingCapacity: true)
                var unionRect = CGRect.null
                for stroke in surface.strokes where stroke.boundingBox.intersects(marqueeRect) {
                    selectedStrokeIDs.insert(stroke.id)
                    let box = stroke.boundingBox
                    if !box.isNull, !box.isInfinite,
                       box.origin.x.isFinite, box.origin.y.isFinite,
                       box.width.isFinite, box.height.isFinite {
                        unionRect = unionRect.isNull ? box : unionRect.union(box)
                    }
                }
                for fill in surface.fills where fill.boundingBox.intersects(marqueeRect) {
                    selectedFillIDs.insert(fill.id)
                    let box = fill.boundingBox
                    if !box.isNull, !box.isInfinite,
                       box.origin.x.isFinite, box.origin.y.isFinite,
                       box.width.isFinite, box.height.isFinite {
                        unionRect = unionRect.isNull ? box : unionRect.union(box)
                    }
                }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                selectionMarqueeLayer.path = CGPath(rect: marqueeRect, transform: nil)
                applySelectionOverlayBoxIfChanged(unionRect.isNull ? nil : unionRect)
                CATransaction.commit()
            }

        case .focus:
            if !isTrackingFocus {
                beginStroke(at: pt, isStylus: isStylus, timestamp: timestamp)
                return
            }
            updateFocus(at: pt)
        }
    }

    func handlePointerUp(isStylus: Bool = false, timestamp: TimeInterval = 0) {
        if isStylus {
            lastStylusEventTimestamp = timestamp
        }

        // If a stray palm/finger touch was rejected during an active Apple Pencil gesture,
        // ignore its matching non-stylus mouseUp so the Pencil stroke/focus stays uninterrupted —
        // unless the stylus has been silent for > 1.0s (dropped tabletPoint mouseUp), in which
        // case commit the stale gesture cleanly.
        if !isStylus && activeGestureIsStylus && isGestureActive && ignoredNonStylusTouchDuringStylusGesture {
            let stylusElapsed = lastStylusEventTimestamp.map { timestamp - $0 } ?? 0
            if stylusElapsed < Self.staleStylusGestureInterval {
                ignoredNonStylusTouchDuringStylusGesture = false
                DiagnosticLogger.shared.log("canvas", "ignorePalmMouseUp", details: String(format: "ts=%.3f", timestamp))
                return
            }
            DiagnosticLogger.shared.log("canvas", "commitStaleStylusOnMouseUp", details: String(format: "ts=%.3f elapsed=%.3f", timestamp, stylusElapsed))
        }

        if state.activeTool == .focus {
            isTrackingFocus = false
            activeGestureIsStylus = false
            activeStylusStartTimestamp = nil
            activeStylusStartPoint = nil
            activeGestureHandedOffFromStylus = false
            ignoredNonStylusTouchDuringStylusGesture = false
            return
        }

        finishActiveGestureIfNeeded()
    }

    private func beginStroke(at pt: CGPoint, isStylus: Bool, timestamp: TimeInterval) {
        let scale = window?.backingScaleFactor ?? 2.0
        activeGestureIsStylus = isStylus
        activeGestureHandedOffFromStylus = false
        ignoredNonStylusTouchDuringStylusGesture = false
        if isStylus {
            activeStylusStartTimestamp = timestamp
            activeStylusStartPoint = pt
        } else {
            activeStylusStartTimestamp = nil
            activeStylusStartPoint = nil
        }
        DiagnosticLogger.shared.log(
            "canvas",
            "beginStroke",
            details: "tool=\(self.state.activeTool.rawValue) isStylus=\(isStylus) pt=(\(String(format: "%.1f,%.1f", pt.x, pt.y)))"
        )

        switch state.activeTool {
        case .pen:
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            let surface = activeSurface
            let color = state.activePenCGColor
            let lineWidth = state.penWidth.points
            let presetIndex = isBoardSurfaceActive ? state.selectedBoardPaletteIndex : -1
            activeGestureSurface = surface
            activeGestureColor = color
            activeGestureLineWidth = lineWidth
            activeGesturePresetIndex = presetIndex
            activePenCanChunk = color.alpha >= 0.999
            isDrawingPen = true
            strokeBuilder.begin(at: worldPt)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clearActivePenChunkLayers()
            activePenLayer.contentsScale = scale
            activePenLayer.strokeColor = color
            activePenLayer.lineWidth = lineWidth
            if activePenCanChunk {
                activePenChunkPath = CGMutablePath()
                activePenChunkPath.move(to: worldPt)
                activePenChunkPath.addLine(to: worldPt)
                activePenChunkPointCount = 1
                activePenLayer.path = activePenChunkPath
            } else {
                activePenLayer.path = strokeBuilder.path
            }
            CATransaction.commit()

        case .sharpie:
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            let surface = activeSurface
            let color = state.activeSharpieCGColor
            let lineWidth = SharpieStrokeLayer.baseLineWidth
            let presetIndex = isBoardSurfaceActive ? state.selectedBoardPaletteIndex : -1
            activeGestureSurface = surface
            activeGestureColor = color
            activeGestureLineWidth = lineWidth
            activeGesturePresetIndex = presetIndex
            activeGestureSharpiePersistent = state.sharpiePersistent
            activeGestureSharpieFadeDuration = state.sharpieFadeDuration
            isDrawingSharpie = true
            strokeBuilder.begin(at: worldPt)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            activeSharpieLayer.configure(
                color: color,
                lineWidth: lineWidth,
                contentsScale: scale
            )
            activeSharpieLayer.setPath(strokeBuilder.path)
            CATransaction.commit()

        case .fill:
            performFloodFill(at: canvasPoint(from: pt), contentsScale: scale)

        case .eraser:
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            activeGestureSurface = activeSurface
            isErasing = true
            lastEraserPoint = worldPt
            pendingErasedBatch.removeAll(keepingCapacity: true)
            pendingErasedFills.removeAll(keepingCapacity: true)
            eraseStrokes(from: worldPt, to: worldPt)

        case .select:
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            let surface = activeSurface
            activeGestureSurface = surface
            if hasSelection,
               let box = selectionBoundingBox(in: surface)?.insetBy(dx: -8, dy: -8),
               box.contains(worldPt) {
                isMovingSelection = true
                lastMoveWorldPoint = worldPt
                cumulativeMoveDelta = .zero
            } else if let hitStroke = surface.strokes.last(where: { stroke in
                StrokeGeometry.hitsPolylineAlongSegment(
                    points: stroke.points,
                    boundingBox: stroke.boundingBox,
                    strokeWidth: stroke.lineWidth,
                    from: worldPt,
                    to: worldPt,
                    eraserRadius: 10.0
                )
            }) {
                selectedStrokeIDs = [hitStroke.id]
                selectedFillIDs = []
                updateSelectionOverlayPath()
                isMovingSelection = true
                lastMoveWorldPoint = worldPt
                cumulativeMoveDelta = .zero
            } else if let hitFill = surface.fills.last(where: { $0.contains(worldPoint: worldPt) }) {
                selectedStrokeIDs = []
                selectedFillIDs = [hitFill.id]
                updateSelectionOverlayPath()
                isMovingSelection = true
                lastMoveWorldPoint = worldPt
                cumulativeMoveDelta = .zero
            } else {
                clearSelection()
                isMarqueeSelecting = true
                marqueeStartWorldPoint = worldPt
            }

        case .focus:
            isTrackingFocus = true
            updateFocus(at: pt)
        }
    }

    // Absorb stray secondary clicks, palm multi-touch gestures, and Apple Pencil mode-change events
    // while actively annotating so Sidecar palm contacts or accidental squeezes don't disrupt strokes.
    override func rightMouseDown(with event: NSEvent) {
        handleSecondaryMouseDown()
    }

    func handleSecondaryMouseDown() {
        DiagnosticLogger.shared.log(
            "canvas",
            "absorb.rightMouseDown",
            details: "drawing=\(self.isDrawingActive) activeStylus=\(self.activeGestureIsStylus)"
        )
        // Keep active Apple Pencil strokes uninterrupted when a 2-finger/palm contact triggers
        // a stray Sidecar right-click.
        if isDrawingActive && !activeGestureIsStylus {
            finishActiveGestureIfNeeded()
        }
    }

    override func rightMouseDragged(with event: NSEvent) {}

    override func rightMouseUp(with event: NSEvent) {}

    override func otherMouseDown(with event: NSEvent) {
        if isBoardSurfaceActive && event.buttonNumber == 2 {
            if isDrawingActive {
                finishActiveGestureIfNeeded()
            }
            isPanningBoard = true
            lastPanViewPoint = convert(event.locationInWindow, from: nil)
            applyCursorIfPointerInside()
            return
        }
        DiagnosticLogger.shared.log("canvas", "absorb.otherMouseDown", details: "btn=\(event.buttonNumber)")
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard isPanningBoard else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if let last = lastPanViewPoint {
            panBoard(by: CGPoint(x: pt.x - last.x, y: pt.y - last.y))
        }
        lastPanViewPoint = pt
    }

    override func otherMouseUp(with event: NSEvent) {
        guard isPanningBoard else { return }
        isPanningBoard = false
        lastPanViewPoint = nil
        applyCursorIfPointerInside()
    }

    override func magnify(with event: NSEvent) {
        DiagnosticLogger.shared.log("canvas", "absorb.magnify", details: String(format: "mag=%.3f", event.magnification))
    }

    override func smartMagnify(with event: NSEvent) {
        DiagnosticLogger.shared.log("canvas", "absorb.smartMagnify", details: "")
    }

    override func rotate(with event: NSEvent) {
        DiagnosticLogger.shared.log("canvas", "absorb.rotate", details: String(format: "rot=%.3f", event.rotation))
    }

    override func swipe(with event: NSEvent) {
        DiagnosticLogger.shared.log("canvas", "absorb.swipe", details: "")
    }

    override func changeMode(with event: NSEvent) {
        DiagnosticLogger.shared.log("canvas", "absorb.changeMode", details: "")
    }

    override func mouseMoved(with event: NSEvent) {
        guard state.isOverlayVisible else { return }
        let pt = convert(event.locationInWindow, from: nil)
        handlePointerMoved(at: pt, isStylus: Self.isStylusEvent(event), timestamp: event.timestamp)
    }

    override func mouseEntered(with event: NSEvent) {
        guard state.isOverlayVisible else { return }
        let isStylus = Self.isStylusEvent(event)
        let pt = convert(event.locationInWindow, from: nil)
        if isStylus {
            isStylusInProximity = true
            lastStylusEventTimestamp = event.timestamp
            lastStylusPoint = pt
        }
        guard state.activeTool == .focus else { return }
        guard shouldAcceptFocusHoverOrScroll(isStylus: isStylus, at: event.timestamp) else { return }
        DiagnosticLogger.shared.log("focus", "mouseEntered", details: String(format: "local=(%.1f,%.1f)", pt.x, pt.y))
        updateFocus(at: pt)
    }

    override func mouseExited(with event: NSEvent) {
        guard state.activeTool == .focus else { return }
        handlePointerExited(cursorScreenPoint: NSEvent.mouseLocation, timestamp: event.timestamp, screenCount: NSScreen.screens.count)
    }

    /// Only hides the Focus spotlight when the pointer genuinely moved to another display
    /// outside the brief Apple Pencil hover lock window. Prevents Sidecar palm/skin touches
    /// (which synthesize transient `mouseExited` events) from toggling Focus off.
    func handlePointerExited(cursorScreenPoint: NSPoint, timestamp: TimeInterval = 0, screenCount: Int = NSScreen.screens.count) {
        guard state.activeTool == .focus else { return }
        guard shouldAcceptFocusHoverOrScroll(isStylus: false, at: timestamp) else {
            DiagnosticLogger.shared.log("focus", "mouseExited.ignoredStylusLock", details: String(format: "ts=%.3f", timestamp))
            return
        }
        let localCursor = localPointFromScreen(cursorScreenPoint)
        let movedToAnotherDisplay = screenCount > 1 && !bounds.contains(localCursor)
        DiagnosticLogger.shared.log(
            "focus",
            "mouseExited",
            details: String(format: "scr=(%.1f,%.1f) local=(%.1f,%.1f) screens=%d hidingSpotlight=%@", cursorScreenPoint.x, cursorScreenPoint.y, localCursor.x, localCursor.y, screenCount, "\(movedToAnotherDisplay)")
        )
        if movedToAnotherDisplay {
            cancelPendingFocusFlush()
            focusSpotlightLayer.setActive(false, center: .zero, radius: state.focusRadius, dimOpacity: state.focusDimOpacity, scale: 2.0)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if state.activeTool == .focus {
            guard shouldAcceptFocusHoverOrScroll(isStylus: false, at: event.timestamp) else { return }
            let delta = event.scrollingDeltaY
            guard abs(delta) > 0.01 else { return }
            let step = event.hasPreciseScrollingDeltas ? delta * 0.65 : delta * 8.0
            state.adjustFocusRadius(by: step)
            let pt = convert(event.locationInWindow, from: nil)
            updateFocus(at: pt)
            return
        }

        // Infinite pannable Whiteboard / Blackboard via 2-finger trackpad/Sidecar scroll or mouse wheel.
        // Never block on sticky Pencil Lock or Pencil-Only mode (users draw with Apple Pencil and pan with 2 fingers);
        // only suppress stray palm scroll while actively mid-stroke or within the brief post-stylus grace window.
        if handleBoardScroll(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            timestamp: event.timestamp
        ) {
            return
        }

        // Absorb accidental 2-finger / palm scroll events on Sidecar while drawing.
        DiagnosticLogger.shared.log("canvas", "absorb.scrollWheel", details: String(format: "dy=%.2f precise=%@", event.scrollingDeltaY, "\(event.hasPreciseScrollingDeltas)"))
    }

    @discardableResult
    func handleBoardScroll(deltaX: CGFloat, deltaY: CGFloat, hasPreciseDeltas: Bool, timestamp: TimeInterval = 0) -> Bool {
        guard isBoardSurfaceActive, !isDrawingActive else { return false }
        guard shouldAcceptFocusHoverOrScroll(isStylus: false, at: timestamp) else { return false }
        let scale: CGFloat = hasPreciseDeltas ? 1.0 : 10.0
        let dx = deltaX * scale
        let dy = -deltaY * scale
        panBoard(by: CGPoint(x: dx, y: dy))
        return true
    }

    // MARK: - Helpers

    private func animateAndExpireFadingSharpie(_ stroke: CommittedStroke, in surface: SurfaceStorage, duration: Double) {
        let strokeID = stroke.id
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let idx = surface.fadingSharpies.firstIndex(where: { $0.id == strokeID }) {
                    let removed = surface.fadingSharpies.remove(at: idx)
                    removed.layer.removeFromSuperlayer()
                    self.onPassiveStateChanged?()
                }
            }
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        fade.duration = max(0.35, duration)
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        stroke.layer.add(fade, forKey: "sharpieFadeOut")
        CATransaction.commit()
    }

    private func removeAllFadingSharpies(in surface: SurfaceStorage) {
        for stroke in surface.fadingSharpies {
            stroke.layer.removeAllAnimations()
            stroke.layer.removeFromSuperlayer()
        }
        surface.fadingSharpies.removeAll(keepingCapacity: true)
    }

    private func clearActivePenChunkLayers() {
        for chunk in activePenChunkLayers {
            chunk.removeFromSuperlayer()
        }
        activePenChunkLayers.removeAll(keepingCapacity: true)
        activePenChunkPath = CGMutablePath()
        activePenChunkPointCount = 0
    }

    private func bakeCurrentActivePenChunk(continuingFrom midpoint: CGPoint) {
        let chunk = CAShapeLayer()
        chunk.actions = Self.penChunkLayerActions
        chunk.frame = activePenLayer.bounds
        chunk.contentsScale = activePenLayer.contentsScale
        chunk.fillColor = nil
        chunk.strokeColor = activePenLayer.strokeColor
        chunk.lineWidth = activePenLayer.lineWidth
        chunk.lineCap = .round
        chunk.lineJoin = .round
        chunk.path = activePenChunkPath
        activePenLayer.addSublayer(chunk)
        activePenChunkLayers.append(chunk)

        let nextPath = CGMutablePath()
        nextPath.move(to: midpoint)
        activePenChunkPath = nextPath
        activePenChunkPointCount = 1
    }

    private func cancelPendingFocusFlush() {
        pendingFocusFlushWork?.cancel()
        pendingFocusFlushWork = nil
        pendingFocusPoint = nil
        pendingFocusAppearanceUpdate = false
        lastFocusRenderTime = 0
    }

    private func schedulePendingFocusFlushIfNeeded(delay: CFTimeInterval) {
        guard pendingFocusFlushWork == nil else { return }
        let clampedDelay = max(0, delay)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingFocusFlushWork = nil
            let target = self.pendingFocusPoint
            let needsAppearance = self.pendingFocusAppearanceUpdate
            self.pendingFocusPoint = nil
            self.pendingFocusAppearanceUpdate = false
            guard self.state.activeTool == .focus, self.state.isOverlayVisible else { return }
            let currentScale = self.window?.backingScaleFactor ?? 2.0
            if let target {
                self.lastFocusRenderTime = CACurrentMediaTime()
                self.focusSpotlightLayer.updateCursor(
                    to: target,
                    radius: self.state.focusRadius,
                    dimOpacity: self.state.focusDimOpacity,
                    scale: currentScale
                )
            } else if needsAppearance, !self.focusSpotlightLayer.isHidden {
                self.lastFocusRenderTime = CACurrentMediaTime()
                self.focusSpotlightLayer.updateAppearance(
                    radius: self.state.focusRadius,
                    dimOpacity: self.state.focusDimOpacity,
                    scale: currentScale
                )
            }
        }
        pendingFocusFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + clampedDelay, execute: work)
    }

    private func scheduleCoalescedFocusAppearanceUpdate() {
        let now = CACurrentMediaTime()
        let elapsed = now - lastFocusRenderTime
        if elapsed >= Self.focusMinUpdateInterval {
            pendingFocusFlushWork?.cancel()
            pendingFocusFlushWork = nil
            pendingFocusAppearanceUpdate = false
            let pendingTarget = pendingFocusPoint
            pendingFocusPoint = nil
            lastFocusRenderTime = now
            let scale = window?.backingScaleFactor ?? 2.0
            if let pendingTarget {
                focusSpotlightLayer.updateCursor(
                    to: pendingTarget,
                    radius: state.focusRadius,
                    dimOpacity: state.focusDimOpacity,
                    scale: scale
                )
            } else {
                focusSpotlightLayer.updateAppearance(
                    radius: state.focusRadius,
                    dimOpacity: state.focusDimOpacity,
                    scale: scale
                )
            }
            return
        }

        pendingFocusAppearanceUpdate = true
        schedulePendingFocusFlushIfNeeded(delay: Self.focusMinUpdateInterval - elapsed)
    }

    private func updateFocus(at localPoint: CGPoint) {
        let scale = window?.backingScaleFactor ?? 2.0
        if focusSpotlightLayer.isHidden {
            cancelPendingFocusFlush()
            lastFocusRenderTime = CACurrentMediaTime()
            DiagnosticLogger.shared.log("focus", "updateFocus.show", details: String(format: "local=(%.1f,%.1f) radius=%.0f", localPoint.x, localPoint.y, state.focusRadius))
            focusSpotlightLayer.setActive(
                true,
                center: localPoint,
                radius: state.focusRadius,
                dimOpacity: state.focusDimOpacity,
                scale: scale
            )
            return
        }

        // Coalesce high-frequency pointer streams to 60Hz (matching Sidecar & OBS) with zero leading lag
        // and a trailing snap so stopping always lands on the exact final pixel.
        let now = CACurrentMediaTime()
        let elapsed = now - lastFocusRenderTime
        if elapsed >= Self.focusMinUpdateInterval {
            pendingFocusFlushWork?.cancel()
            pendingFocusFlushWork = nil
            pendingFocusPoint = nil
            pendingFocusAppearanceUpdate = false
            lastFocusRenderTime = now
            focusSpotlightLayer.updateCursor(
                to: localPoint,
                radius: state.focusRadius,
                dimOpacity: state.focusDimOpacity,
                scale: scale
            )
            return
        }

        pendingFocusPoint = localPoint
        schedulePendingFocusFlushIfNeeded(delay: Self.focusMinUpdateInterval - elapsed)
    }

    /// Flood-fills an enclosed region at `worldPoint` behind existing strokes using `FloodFillEngine`.
    /// Runs pixel rasterization, scanline fill, contour tracing, and RDP simplification off `@MainActor`
    /// while chaining consecutive clicks in strict FIFO order and discarding stale results after clear/undo/redo.
    private func performFloodFill(at worldPoint: CGPoint, contentsScale: CGFloat) {
        guard worldPoint.x.isFinite, worldPoint.y.isFinite else { return }
        let surface = activeSurface
        let isBoard = (surface === boardSurface)
        let expectedGeneration = surface.fillGeneration
        let gapTolerance = state.fillGapTolerance
        let fillOpacity = state.fillOpacity
        let fillColor = state.activePenCGColor
        let presetIndex = isBoard ? state.selectedBoardPaletteIndex : -1
        let overlapMode = state.fillOverlapMode
        let barriers = surface.strokes.map {
            FloodFillEngine.BarrierStroke(
                points: $0.points,
                boundingBox: $0.boundingBox,
                lineWidth: $0.lineWidth
            )
        }
        let previousTask = pendingFloodFillTask
        pendingFloodFillTaskID &+= 1
        let taskID = pendingFloodFillTaskID
        let task = Task { @MainActor [weak self] in
            if let previousTask {
                await previousTask.value
            }
            defer {
                if let self, self.pendingFloodFillTaskID == taskID {
                    self.pendingFloodFillTask = nil
                }
            }
            guard let self, !Task.isCancelled, surface.fillGeneration == expectedGeneration else {
                return
            }
            let contours = await Task.detached(priority: .userInitiated) {
                FloodFillEngine.computeContours(
                    at: worldPoint,
                    strokes: barriers,
                    gapTolerance: gapTolerance
                )
            }.value
            guard !Task.isCancelled,
                  surface.fillGeneration == expectedGeneration,
                  let contours else {
                return
            }
            let resolvedColor: CGColor
            if isBoard, presetIndex >= 0, presetIndex < self.state.boardPalette.count {
                resolvedColor = self.state.boardPalette[presetIndex].cgColor
            } else {
                resolvedColor = fillColor
            }
            let fill = CommittedFill(
                contours: contours,
                color: resolvedColor,
                opacity: fillOpacity,
                presetIndex: presetIndex,
                contentsScale: self.window?.backingScaleFactor ?? contentsScale
            )

            var replacedFills: [(fill: CommittedFill, index: Int)] = []
            if overlapMode == .replace {
                let newBox = fill.boundingBox
                let expandedNewBox = newBox.insetBy(dx: -8, dy: -8)
                for idx in surface.fills.indices.reversed() {
                    let existing = surface.fills[idx]
                    let oldBox = existing.boundingBox
                    guard !oldBox.isNull, oldBox.intersects(newBox) else { continue }
                    guard existing.contains(worldPoint: worldPoint) else { continue }
                    let shouldReplace: Bool
                    if expandedNewBox.contains(oldBox) {
                        shouldReplace = true
                    } else {
                        let inter = oldBox.intersection(newBox)
                        let interArea = max(0, inter.width) * max(0, inter.height)
                        let unionArea = oldBox.width * oldBox.height + newBox.width * newBox.height - interArea
                        shouldReplace = unionArea > 0 && (interArea / unionArea) > 0.7
                    }
                    if shouldReplace {
                        replacedFills.append((fill: existing, index: idx))
                    }
                }
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for item in replacedFills {
                surface.fills.remove(at: item.index)
                item.fill.layer.removeFromSuperlayer()
                self.selectedFillIDs.remove(item.fill.id)
            }
            surface.fills.append(fill)
            surface.committedFillsLayer.addSublayer(fill.layer)
            CATransaction.commit()

            if replacedFills.isEmpty {
                self.pushUndo(.addFill(fill), in: surface)
            } else {
                self.pushUndo(.replaceFills(removed: replacedFills, added: fill), in: surface)
            }
            surface.redoStack.removeAll()
            self.onHistoryStateChanged?()
        }
        pendingFloodFillTask = task
    }

    private func topHitFillIndex(in fills: [CommittedFill], from start: CGPoint, to end: CGPoint) -> Int? {
        guard !fills.isEmpty, start.x.isFinite, start.y.isFinite, end.x.isFinite, end.y.isFinite else { return nil }
        let segRect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: max(abs(end.x - start.x), 0.001),
            height: max(abs(end.y - start.y), 0.001)
        )
        let dist = hypot(end.x - start.x, end.y - start.y)
        let steps = (dist.isFinite && dist > 0.01) ? min(32, max(2, Int(ceil(dist / 8.0)))) : 0

        for idx in fills.indices.reversed() {
            let fill = fills[idx]
            guard fill.boundingBox.intersects(segRect) else { continue }
            if fill.contains(worldPoint: end) {
                return idx
            }
            if steps > 0 {
                if fill.contains(worldPoint: start) {
                    return idx
                }
                for s in 1..<steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let sample = CGPoint(
                        x: start.x + (end.x - start.x) * t,
                        y: start.y + (end.y - start.y) * t
                    )
                    if fill.contains(worldPoint: sample) {
                        return idx
                    }
                }
            }
        }
        return nil
    }

    /// Eraser selectively removes Pen/Sharpie strokes, or a flood fill when tapping/sweeping directly over one.
    private func eraseStrokes(from start: CGPoint, to end: CGPoint) {
        guard start.x.isFinite, start.y.isFinite, end.x.isFinite, end.y.isFinite else { return }
        let surface = activeGestureSurface ?? activeSurface
        let eraserRadius: CGFloat = 14.0
        var hitIndices: [Int] = []

        for idx in surface.strokes.indices {
            let stroke = surface.strokes[idx]
            guard stroke.kind.isErasable else { continue }
            if StrokeGeometry.hitsPolylineAlongSegment(
                points: stroke.points,
                boundingBox: stroke.boundingBox,
                strokeWidth: stroke.lineWidth,
                from: start,
                to: end,
                eraserRadius: eraserRadius
            ) {
                hitIndices.append(idx)
            }
        }

        var fadingHitIndices: [Int] = []
        for idx in surface.fadingSharpies.indices {
            let stroke = surface.fadingSharpies[idx]
            guard stroke.kind.isErasable else { continue }
            if StrokeGeometry.hitsPolylineAlongSegment(
                points: stroke.points,
                boundingBox: stroke.boundingBox,
                strokeWidth: stroke.lineWidth,
                from: start,
                to: end,
                eraserRadius: eraserRadius
            ) {
                fadingHitIndices.append(idx)
            }
        }

        if hitIndices.isEmpty && fadingHitIndices.isEmpty {
            // If no stroke was hit, check if the eraser clicked/swept directly over a flood fill
            if let fillIdx = topHitFillIndex(in: surface.fills, from: start, to: end) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let removedFill = surface.fills.remove(at: fillIdx)
                removedFill.layer.removeFromSuperlayer()
                selectedFillIDs.remove(removedFill.id)
                CATransaction.commit()
                pendingErasedFills.append((fill: removedFill, index: fillIdx))
                onPassiveStateChanged?()
            }
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in hitIndices.reversed() {
            let removed = surface.strokes.remove(at: idx)
            removed.layer.removeFromSuperlayer()
            selectedStrokeIDs.remove(removed.id)
            pendingErasedBatch.append((stroke: removed, index: idx))
        }
        for idx in fadingHitIndices.reversed() {
            let removed = surface.fadingSharpies.remove(at: idx)
            removed.layer.removeAllAnimations()
            removed.layer.removeFromSuperlayer()
        }
        CATransaction.commit()
        onPassiveStateChanged?()
    }

    func applyCursorIfPointerInside(cursorScreenPoint: NSPoint = NSEvent.mouseLocation) {
        guard state.isOverlayVisible else { return }
        // Use AppKit's coalesced cursor-rect invalidation only; never invoke
        // `NSWindow.resetCursorRects()` directly because doing so leaks duplicate
        // internal cursor tracking areas on every call.
        window?.invalidateCursorRects(for: self)
        let localPoint = localPointFromScreen(cursorScreenPoint)
        if bounds.contains(localPoint) {
            activeCursor().set()
        }
    }

    /// Suspends/resumes mouse & cursor tracking areas while a macOS menu is open so AppKit menu
    /// navigation isn't slowed down or fought by the full-screen canvas underneath.
    func setMenuTrackingPaused(_ paused: Bool) {
        if paused {
            finishActiveGestureIfNeeded()
            isPanningBoard = false
            lastPanViewPoint = nil
            updateCursorTrackingArea(enabled: false)
            updateFocusTrackingArea(enabled: false)
            cancelPendingFocusFlush()
        } else {
            let isInteractive = state.isOverlayVisible
            let shouldShowFocus = isInteractive && state.activeTool == .focus && state.boardMode == .transparent
            updateCursorTrackingArea(enabled: isInteractive)
            updateFocusTrackingArea(enabled: shouldShowFocus)
        }
    }

    /// Updates Focus spotlight from the global `.mouseMoved` monitor when ScreenScribble is a
    /// non-activating overlay (so Focus follows the natural cursor without needing to click).
    func handleGlobalFocusMouseMoved(screenPoint: NSPoint, timestamp: TimeInterval) {
        guard state.activeTool == .focus, state.isOverlayVisible else { return }
        if timestamp > 0 && timestamp == lastFocusEventTimestamp {
            return
        }
        guard shouldAcceptFocusHoverOrScroll(isStylus: false, at: timestamp) else { return }
        if timestamp > 0 {
            lastFocusEventTimestamp = timestamp
        }

        let localPoint = localPointFromScreen(screenPoint)
        if bounds.contains(localPoint) {
            let allowHover = recordNonStylusHoverGlide(at: localPoint, timestamp: timestamp)
            guard allowHover else { return }
            updateFocus(at: localPoint)
        } else if NSScreen.screens.count > 1, !focusSpotlightLayer.isHidden {
            cancelPendingFocusFlush()
            focusSpotlightLayer.setActive(false, center: .zero, radius: state.focusRadius, dimOpacity: state.focusDimOpacity, scale: 2.0)
        }
    }

    private func updateCursorTrackingArea(enabled: Bool) {
        window?.acceptsMouseMovedEvents = enabled

        if enabled {
            guard cursorTrackingArea == nil else { return }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.cursorUpdate, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            cursorTrackingArea = area
        } else if let existing = cursorTrackingArea {
            removeTrackingArea(existing)
            cursorTrackingArea = nil
        }
    }

    private func updateFocusTrackingArea(enabled: Bool) {
        if enabled {
            guard focusTrackingArea == nil else { return }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            focusTrackingArea = area
        } else if let existing = focusTrackingArea {
            removeTrackingArea(existing)
            focusTrackingArea = nil
        }
    }

    private func localPointFromScreen(_ screenPoint: NSPoint) -> CGPoint {
        guard let window else { return .zero }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        return convert(windowPoint, from: nil)
    }
}
