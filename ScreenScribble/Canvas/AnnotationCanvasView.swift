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
        case addStroke(StrokeSnapshot)
        case addFill(FillSnapshot)
        case replaceFills(removed: [(fill: FillSnapshot, index: Int)], added: FillSnapshot)
        case eraseStrokes([(stroke: StrokeSnapshot, index: Int)])
        case eraseFills([(fill: FillSnapshot, index: Int)])
        case eraseElements(strokes: [(stroke: StrokeSnapshot, index: Int)], fills: [(fill: FillSnapshot, index: Int)])
        case moveElements(strokeIDs: Set<UUID>, fillIDs: Set<UUID>, delta: CGPoint)
        case clearAll(strokes: [StrokeSnapshot], fills: [FillSnapshot])
    }

    /// One live Sharpie glow tier. Baked 128-point chunks are consolidated into a SINGLE `bakedLayer` whose path is
    /// shared by all 4 tiers, so each `allowsGroupOpacity` tier composites a constant 2 sublayers (baked + tail)
    /// into its offscreen pass no matter how long the stroke grows (instead of N full-bounds chunk layers per tier).
    private final class SharpieLiveTier {
        let groupLayer = CALayer()
        let bakedLayer = CAShapeLayer()
        let tailLayer = CAShapeLayer()
        var bakedChunkCount: Int = 0
        let baseOpacity: Float
        let widthMultiplier: CGFloat
        let minWidth: CGFloat
        let isCore: Bool
        var strokeColor: CGColor?
        var lineWidth: CGFloat = 0

        init(opacity: Float, widthMultiplier: CGFloat, minWidth: CGFloat = 0, isCore: Bool = false) {
            self.baseOpacity = opacity
            self.widthMultiplier = widthMultiplier
            self.minWidth = minWidth
            self.isCore = isCore
        }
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
    /// Accumulated baked Sharpie chunks (shared immutable copy assigned to every tier's `bakedLayer`).
    private var activeSharpieBakedPath = CGMutablePath()

    private let state: SessionState
    let displayPersistentID: String

    // Core Animation stack
    private let boardLayer = CALayer()
    private let boardGridLayer = CALayer()
    private let boardWorldLayer = CALayer()
    private let screenSurface = SurfaceStorage()
    private let boardSurface = SurfaceStorage()
    private let activePenLayer = CALayer()
    private let activePenChunkContainer = CALayer()
    private let activePenTailLayer = CAShapeLayer()
    private let activeSharpieLayer = CALayer()
    private let activeSharpieTiers: [SharpieLiveTier] = [
        SharpieLiveTier(opacity: 0.14, widthMultiplier: 3.8),
        SharpieLiveTier(opacity: 0.34, widthMultiplier: 2.3),
        SharpieLiveTier(opacity: 0.92, widthMultiplier: 1.0),
        SharpieLiveTier(opacity: 0.94, widthMultiplier: 0.40, minWidth: 1.8, isCore: true)
    ]
    private let selectionOverlayLayer = CAShapeLayer()
    private let selectionMarqueeLayer = CAShapeLayer()
    private let focusSpotlightLayer = FocusSpotlightLayer()

    private static let maxUndoDepth: Int = 200
    private static let activeStrokeChunkPointLimit: Int = 128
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
    /// Last board-surface activation applied by `syncBoardMode()` (`nil` until the first sync), so selection and
    /// board panning are only reset when the active surface genuinely changes (not on tool/pattern/theme refreshes).
    private var lastSyncedBoardSurfaceActive: Bool?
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
    private var activePenChunkStrokeColor: CGColor?
    private var activePenChunkLineWidth: CGFloat = 0
    private var activeChunkPath = CGMutablePath()
    private var activeChunkPointCount: Int = 0
    private var isDrawingPen: Bool = false
    private var isDrawingSharpie: Bool = false
    private var isErasing: Bool = false
    private var isTrackingFocus: Bool = false
    private var lastEraserPoint: CGPoint?
    private var pendingErasedBatch: [(stroke: StrokeSnapshot, index: Int)] = []
    private var pendingErasedFills: [(fill: FillSnapshot, index: Int)] = []
    private var activeGestureSurface: SurfaceStorage?
    private var activeGestureTool: AnnotationTool?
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
    private var isCoalescingFocusScroll: Bool = false
    private static let focusMinUpdateInterval: CFTimeInterval = 1.0 / 60.0

    private var isDisplayPencilOnly: Bool {
        state.isPencilOnly(for: displayPersistentID)
    }

    var isStickyPencilLockEngaged: Bool { isStickyPencilLocked }

    var isDrawingActive: Bool {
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
    var shouldYieldCursorToFloatingChrome: ((NSPoint) -> Bool)?
    private var lastAppliedCursorID: ObjectIdentifier?
    private var lastCursorForceTime: CFTimeInterval = 0

    /// [v2 contract] Monotonic counter bumped on EVERY `boardSurface` content mutation (commit, async fill,
    /// erase, move, delete, undo, redo, clear). `OverlayWindowManager` compares it against the last persisted
    /// generation to decide whether `.wb` auto-save is dirty, independent of the current `state.boardMode`.
    private(set) var boardContentGeneration: UInt64 = 0

    /// [v2 contract] `true` when EITHER surface (screen or board) still holds strokes, fills, fading Sharpies,
    /// or undo/redo history. Panels must never be retired while this is `true`.
    var hasAnyRetainedContent: Bool {
        !screenSurface.strokes.isEmpty || !screenSurface.fills.isEmpty || !screenSurface.fadingSharpies.isEmpty
            || !screenSurface.undoStack.isEmpty || !screenSurface.redoStack.isEmpty
            || !boardSurface.strokes.isEmpty || !boardSurface.fills.isEmpty || !boardSurface.fadingSharpies.isEmpty
            || !boardSurface.undoStack.isEmpty || !boardSurface.redoStack.isEmpty
    }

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
    var activePenChunkCountForTesting: Int { activePenChunkLayers.count }
    var activePenAllowsGroupOpacityForTesting: Bool { activePenLayer.allowsGroupOpacity }
    var activePenOpacityForTesting: Float { activePenLayer.opacity }
    var activeSharpieChunkCountsForTesting: [Int] { activeSharpieTiers.map { $0.bakedChunkCount } }
    var activeSharpieTierSublayerCountsForTesting: [Int] { activeSharpieTiers.map { $0.groupLayer.sublayers?.count ?? 0 } }
    var isMovingSelectionForTesting: Bool { isMovingSelection }
    var isMarqueeSelectingForTesting: Bool { isMarqueeSelecting }
    var selectionOverlayPathBoundsForTesting: CGRect? { selectionOverlayLayer.path?.boundingBoxOfPath }
    var selectionOverlayTransformForTesting: CATransform3D { selectionOverlayLayer.transform }
    var screenFadingSharpieCountForTesting: Int { screenSurface.fadingSharpies.count }
    var isPanningBoardForTesting: Bool { isPanningBoard }
    var isDroppedMouseUpWatchdogArmedForTesting: Bool { droppedMouseUpWatchdogWork != nil }
    func beginBoardPanForTesting() { isPanningBoard = isBoardSurfaceActive }
    var activeSharpieTierOpacitiesForTesting: [Float] { activeSharpieTiers.map { $0.groupLayer.opacity } }
    var activeSharpieAllowsGroupOpacityForTesting: [Bool] { activeSharpieTiers.map { $0.groupLayer.allowsGroupOpacity } }
    var activeSharpieShouldRasterizeForTesting: Bool { activeSharpieLayer.shouldRasterize }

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

        // 4. Active drawing layers (O(1) incremental quadratic smoothing + 128-pt chunking)
        activePenLayer.actions = noLayerActions
        activePenLayer.masksToBounds = false
        activePenLayer.allowsGroupOpacity = false
        activePenLayer.opacity = 1.0
        activePenLayer.contentsScale = initialScale
        activePenChunkContainer.actions = noLayerActions
        activePenChunkContainer.masksToBounds = false
        activePenChunkContainer.contentsScale = initialScale
        activePenTailLayer.actions = Self.penChunkLayerActions
        activePenTailLayer.contentsScale = initialScale
        activePenTailLayer.fillColor = nil
        activePenTailLayer.lineCap = .round
        activePenTailLayer.lineJoin = .round
        activePenLayer.addSublayer(activePenChunkContainer)
        activePenLayer.addSublayer(activePenTailLayer)
        root.addSublayer(activePenLayer)

        activeSharpieLayer.actions = noLayerActions
        activeSharpieLayer.masksToBounds = false
        activeSharpieLayer.shouldRasterize = false
        activeSharpieLayer.isHidden = true
        activeSharpieLayer.contentsScale = initialScale
        for tier in activeSharpieTiers {
            tier.groupLayer.actions = noLayerActions
            tier.groupLayer.masksToBounds = false
            tier.groupLayer.allowsGroupOpacity = true
            tier.groupLayer.opacity = tier.baseOpacity
            tier.groupLayer.contentsScale = initialScale
            tier.bakedLayer.actions = Self.penChunkLayerActions
            tier.bakedLayer.contentsScale = initialScale
            tier.bakedLayer.fillColor = nil
            tier.bakedLayer.lineCap = .round
            tier.bakedLayer.lineJoin = .round
            tier.tailLayer.actions = Self.penChunkLayerActions
            tier.tailLayer.contentsScale = initialScale
            tier.tailLayer.fillColor = nil
            tier.tailLayer.lineCap = .round
            tier.tailLayer.lineJoin = .round
            tier.groupLayer.addSublayer(tier.bakedLayer)
            tier.groupLayer.addSublayer(tier.tailLayer)
            activeSharpieLayer.addSublayer(tier.groupLayer)
        }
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
        activePenChunkContainer.contentsScale = scale
        activePenTailLayer.contentsScale = scale
        for chunk in activePenChunkLayers {
            chunk.contentsScale = scale
        }
        activeSharpieLayer.contentsScale = scale
        for tier in activeSharpieTiers {
            tier.groupLayer.contentsScale = scale
            tier.bakedLayer.contentsScale = scale
            tier.tailLayer.contentsScale = scale
        }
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
        if isBoardSurfaceActive, !usesExternalBoardBackdrop, state.boardPattern != .none {
            // Re-render the grid tile at the new backing scale (signature includes `contentsScale`).
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updateBoardGridPatternIfNeeded()
            CATransaction.commit()
        }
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
        activePenChunkContainer.frame = activePenLayer.bounds
        activePenTailLayer.frame = activePenLayer.bounds
        for chunk in activePenChunkLayers {
            chunk.frame = activePenChunkContainer.bounds
        }
        activeSharpieLayer.bounds = bounds
        activeSharpieLayer.position = center
        for tier in activeSharpieTiers {
            tier.groupLayer.frame = activeSharpieLayer.bounds
            tier.bakedLayer.frame = tier.groupLayer.bounds
            tier.tailLayer.frame = tier.groupLayer.bounds
        }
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
        let isBoard = isBoardSurfaceActive
        let surfaceChanged = lastSyncedBoardSurfaceActive != isBoard
        lastSyncedBoardSurfaceActive = isBoard
        if isDrawingActive, surfaceChanged || (activeGestureTool != nil && activeGestureTool != state.activeTool) {
            // Tool switches mid-gesture must still commit the in-flight stroke/move with its originating tool.
            finishActiveGestureIfNeeded()
        }
        if surfaceChanged {
            // Only a genuine Screen <-> Board surface switch commits in-flight gestures, drops the selection
            // (which belongs to the old surface) and aborts a board pan. Tool switches, `B` grid-pattern cycling
            // and live Light/Dark theme refreshes keep the current selection and pan intact.
            clearSelection()
            isPanningBoard = false
            lastPanViewPoint = nil
        }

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
        let scale = window?.backingScaleFactor ?? 2.0
        let signature = "\(state.boardMode.rawValue)_\(pattern.rawValue)_\(scale)"
        guard lastGridSignature != signature else { return }
        lastGridSignature = signature
        boardGridLayer.contentsScale = scale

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
        guard !isCoalescingFocusScroll else { return }
        guard state.isOverlayVisible, state.activeTool == .focus, !focusSpotlightLayer.isHidden else { return }
        scheduleCoalescedFocusAppearanceUpdate()
    }

    func syncVisualConfig() {
        if isDrawingActive {
            finishActiveGestureIfNeeded()
        }
        if !isCoalescingFocusScroll, state.isOverlayVisible, state.activeTool == .focus, !focusSpotlightLayer.isHidden {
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
        // Discard in-flight flood fills: they were computed for a session the user just dismissed and must never
        // commit later onto a hidden (or since-edited) surface.
        pendingFloodFillTask?.cancel()
        pendingFloodFillTask = nil
        screenSurface.fillGeneration &+= 1
        boardSurface.fillGeneration &+= 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearActivePenLayers()
        clearActiveSharpieLayers()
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

    /// Records a committed content mutation on `surface`.
    /// - Bumps `surface.fillGeneration` so any in-flight async flood fill computed against the old barriers is
    ///   discarded (except for flood-fill commits themselves, which never change barrier geometry, so consecutive
    ///   fill clicks keep chaining in FIFO order).
    /// - Bumps `boardContentGeneration` for every `boardSurface` mutation so `.wb` auto-save dirty tracking works
    ///   regardless of the currently displayed board mode.
    private func noteSurfaceContentMutation(_ surface: SurfaceStorage, invalidatesPendingFills: Bool = true) {
        if invalidatesPendingFills {
            surface.fillGeneration &+= 1
        }
        if surface === boardSurface {
            boardContentGeneration &+= 1
        }
    }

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
        if surface === boardSurface, !surface.strokes.isEmpty || !surface.fills.isEmpty {
            boardContentGeneration &+= 1
        }
        if recordUndo && (!surface.strokes.isEmpty || !surface.fills.isEmpty) {
            pushUndo(
                .clearAll(
                    strokes: surface.strokes.map(\.snapshot),
                    fills: surface.fills.map(\.snapshot)
                ),
                in: surface
            )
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
        clearActivePenLayers()
        clearActiveSharpieLayers()
        if surface === activeSurface {
            clearSelection()
        }
        CATransaction.commit()

        onHistoryStateChanged?()
    }

    func clearSelection() {
        // Escape / tool switch DURING a selection drag: the selected layers were shifted visually while their
        // geometry stays put until mouseUp. Snap the layers back onto their geometry and cancel the gesture so
        // nothing is left visually stranded away from its hit-test/eraser/export coordinates ("ghost strokes").
        if isMovingSelection {
            let surface = activeGestureSurface ?? activeSurface
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for stroke in surface.strokes where selectedStrokeIDs.contains(stroke.id) {
                stroke.layer.frame = stroke.boundingBox
            }
            for fill in surface.fills where selectedFillIDs.contains(fill.id) {
                fill.layer.frame = fill.boundingBox
            }
            CATransaction.commit()
            isMovingSelection = false
            lastMoveWorldPoint = nil
            cumulativeMoveDelta = .zero
        }
        if isMarqueeSelecting {
            isMarqueeSelecting = false
            marqueeStartWorldPoint = nil
        }
        selectedStrokeIDs.removeAll()
        selectedFillIDs.removeAll()
        lastSelectionOverlayBox = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionOverlayLayer.path = nil
        selectionOverlayLayer.transform = isBoardSurfaceActive
            ? CATransform3DMakeTranslation(boardPanOffset.x, boardPanOffset.y, 0)
            : CATransform3DIdentity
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
        var removedStrokes: [(stroke: StrokeSnapshot, index: Int)] = []
        var removedFills: [(fill: FillSnapshot, index: Int)] = []

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in surface.strokes.indices.reversed() {
            let stroke = surface.strokes[idx]
            if selectedStrokeIDs.contains(stroke.id) {
                surface.strokes.remove(at: idx)
                stroke.layer.removeFromSuperlayer()
                removedStrokes.append((stroke: stroke.snapshot, index: idx))
            }
        }
        for idx in surface.fills.indices.reversed() {
            let fill = surface.fills[idx]
            if selectedFillIDs.contains(fill.id) {
                surface.fills.remove(at: idx)
                fill.layer.removeFromSuperlayer()
                removedFills.append((fill: fill.snapshot, index: idx))
            }
        }
        CATransaction.commit()

        clearSelection()
        guard !removedStrokes.isEmpty || !removedFills.isEmpty else { return false }
        noteSurfaceContentMutation(surface)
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
        guard let action = surface.undoStack.popLast() else { return }
        noteSurfaceContentMutation(surface)
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch action {
        case .addStroke(let strokeSnap):
            if let idx = surface.strokes.lastIndex(where: { $0.id == strokeSnap.id }) {
                let removed = surface.strokes.remove(at: idx)
                removed.layer.removeFromSuperlayer()
            }
            selectedStrokeIDs.remove(strokeSnap.id)
        case .addFill(let fillSnap):
            if let idx = surface.fills.lastIndex(where: { $0.id == fillSnap.id }) {
                let removed = surface.fills.remove(at: idx)
                removed.layer.removeFromSuperlayer()
            }
            selectedFillIDs.remove(fillSnap.id)
        case .replaceFills(let removed, let addedSnap):
            if let idx = surface.fills.lastIndex(where: { $0.id == addedSnap.id }) {
                let removedFill = surface.fills.remove(at: idx)
                removedFill.layer.removeFromSuperlayer()
            }
            selectedFillIDs.remove(addedSnap.id)
            for item in removed.reversed() {
                let fill = CommittedFill(snapshot: item.fill, contentsScale: scale)
                resolveBoardColorIfNeeded(for: fill, in: surface)
                let insertIdx = min(item.index, surface.fills.count)
                surface.fills.insert(fill, at: insertIdx)
                surface.committedFillsLayer.insertSublayer(fill.layer, at: UInt32(insertIdx))
            }
        case .eraseStrokes(let items):
            for item in items.reversed() {
                let stroke = CommittedStroke(snapshot: item.stroke, contentsScale: scale)
                resolveBoardColorIfNeeded(for: stroke, in: surface, contentsScale: scale)
                let insertIdx = min(item.index, surface.strokes.count)
                surface.strokes.insert(stroke, at: insertIdx)
                surface.committedStrokesLayer.insertSublayer(stroke.layer, at: UInt32(insertIdx))
            }
        case .eraseFills(let items):
            for item in items.reversed() {
                let fill = CommittedFill(snapshot: item.fill, contentsScale: scale)
                resolveBoardColorIfNeeded(for: fill, in: surface)
                let insertIdx = min(item.index, surface.fills.count)
                surface.fills.insert(fill, at: insertIdx)
                surface.committedFillsLayer.insertSublayer(fill.layer, at: UInt32(insertIdx))
            }
        case .eraseElements(let strokes, let fills):
            for item in fills.reversed() {
                let fill = CommittedFill(snapshot: item.fill, contentsScale: scale)
                resolveBoardColorIfNeeded(for: fill, in: surface)
                let insertIdx = min(item.index, surface.fills.count)
                surface.fills.insert(fill, at: insertIdx)
                surface.committedFillsLayer.insertSublayer(fill.layer, at: UInt32(insertIdx))
            }
            for item in strokes.reversed() {
                let stroke = CommittedStroke(snapshot: item.stroke, contentsScale: scale)
                resolveBoardColorIfNeeded(for: stroke, in: surface, contentsScale: scale)
                let insertIdx = min(item.index, surface.strokes.count)
                surface.strokes.insert(stroke, at: insertIdx)
                surface.committedStrokesLayer.insertSublayer(stroke.layer, at: UInt32(insertIdx))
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
            for fillSnap in previousFills {
                let fill = CommittedFill(snapshot: fillSnap, contentsScale: scale)
                resolveBoardColorIfNeeded(for: fill, in: surface)
                surface.fills.append(fill)
                surface.committedFillsLayer.addSublayer(fill.layer)
            }
            for strokeSnap in previousStrokes {
                let stroke = CommittedStroke(snapshot: strokeSnap, contentsScale: scale)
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
        guard let action = surface.redoStack.popLast() else { return }
        noteSurfaceContentMutation(surface)
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch action {
        case .addStroke(let strokeSnap):
            let stroke = CommittedStroke(snapshot: strokeSnap, contentsScale: scale)
            resolveBoardColorIfNeeded(for: stroke, in: surface, contentsScale: scale)
            surface.strokes.append(stroke)
            surface.committedStrokesLayer.addSublayer(stroke.layer)
        case .addFill(let fillSnap):
            let fill = CommittedFill(snapshot: fillSnap, contentsScale: scale)
            resolveBoardColorIfNeeded(for: fill, in: surface)
            surface.fills.append(fill)
            surface.committedFillsLayer.addSublayer(fill.layer)
        case .replaceFills(let removed, let addedSnap):
            for item in removed {
                selectedFillIDs.remove(item.fill.id)
                if surface.fills.indices.contains(item.index), surface.fills[item.index].id == item.fill.id {
                    let removedFill = surface.fills.remove(at: item.index)
                    removedFill.layer.removeFromSuperlayer()
                } else if let idx = surface.fills.firstIndex(where: { $0.id == item.fill.id }) {
                    let removedFill = surface.fills.remove(at: idx)
                    removedFill.layer.removeFromSuperlayer()
                }
            }
            let added = CommittedFill(snapshot: addedSnap, contentsScale: scale)
            resolveBoardColorIfNeeded(for: added, in: surface)
            surface.fills.append(added)
            surface.committedFillsLayer.addSublayer(added.layer)
        case .eraseStrokes(let items):
            for item in items {
                selectedStrokeIDs.remove(item.stroke.id)
                if surface.strokes.indices.contains(item.index), surface.strokes[item.index].id == item.stroke.id {
                    let removed = surface.strokes.remove(at: item.index)
                    removed.layer.removeFromSuperlayer()
                } else if let idx = surface.strokes.firstIndex(where: { $0.id == item.stroke.id }) {
                    let removed = surface.strokes.remove(at: idx)
                    removed.layer.removeFromSuperlayer()
                }
            }
        case .eraseFills(let items):
            for item in items {
                selectedFillIDs.remove(item.fill.id)
                if surface.fills.indices.contains(item.index), surface.fills[item.index].id == item.fill.id {
                    let removed = surface.fills.remove(at: item.index)
                    removed.layer.removeFromSuperlayer()
                } else if let idx = surface.fills.firstIndex(where: { $0.id == item.fill.id }) {
                    let removed = surface.fills.remove(at: idx)
                    removed.layer.removeFromSuperlayer()
                }
            }
        case .eraseElements(let strokes, let fills):
            for item in strokes {
                selectedStrokeIDs.remove(item.stroke.id)
                if surface.strokes.indices.contains(item.index), surface.strokes[item.index].id == item.stroke.id {
                    let removed = surface.strokes.remove(at: item.index)
                    removed.layer.removeFromSuperlayer()
                } else if let idx = surface.strokes.firstIndex(where: { $0.id == item.stroke.id }) {
                    let removed = surface.strokes.remove(at: idx)
                    removed.layer.removeFromSuperlayer()
                }
            }
            for item in fills {
                selectedFillIDs.remove(item.fill.id)
                if surface.fills.indices.contains(item.index), surface.fills[item.index].id == item.fill.id {
                    let removed = surface.fills.remove(at: item.index)
                    removed.layer.removeFromSuperlayer()
                } else if let idx = surface.fills.firstIndex(where: { $0.id == item.fill.id }) {
                    let removed = surface.fills.remove(at: idx)
                    removed.layer.removeFromSuperlayer()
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
        guard !(shouldYieldCursorToFloatingChrome?(NSEvent.mouseLocation) ?? false) else { return }
        let cursor = activeCursor()
        lastAppliedCursorID = ObjectIdentifier(cursor)
        lastCursorForceTime = CACurrentMediaTime()
        ToolCursorFactory.forceApply(cursor)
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
            activeGestureTool = nil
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
                clearActivePenLayers()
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
            clearActivePenLayers()
            CATransaction.commit()
            noteSurfaceContentMutation(surface)
            pushUndo(.addStroke(committed.snapshot), in: surface)
            surface.redoStack.removeAll()
            onHistoryStateChanged?()
        } else if isDrawingSharpie {
            isDrawingSharpie = false
            strokeBuilder.finish()
            guard !strokeBuilder.points.isEmpty else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                clearActiveSharpieLayers()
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
                clearActiveSharpieLayers()
                CATransaction.commit()
                noteSurfaceContentMutation(surface)
                pushUndo(.addStroke(committed.snapshot), in: surface)
                surface.redoStack.removeAll()
                onHistoryStateChanged?()
            } else {
                // Pure GPU Core Animation fade (0% CPU, no timer/displayLink loop)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                surface.fadingSharpies.append(committed)
                surface.fadingSharpiesLayer.addSublayer(committed.layer)
                clearActiveSharpieLayers()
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
                noteSurfaceContentMutation(surface)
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

    /// Disarms the dropped-mouseUp watchdog once the gesture has fully recovered (palm lifted AND the stylus
    /// owns the gesture again). Otherwise 120Hz Pencil drags would stop extending the deadline and the stale
    /// watchdog would chop the still-active stroke in half.
    private func cancelDroppedMouseUpWatchdogIfRecovered() {
        guard !ignoredNonStylusTouchDuringStylusGesture, !activeGestureHandedOffFromStylus else { return }
        guard droppedMouseUpWatchdogWork != nil || droppedMouseUpWatchdogDeadline != 0 else { return }
        cancelDroppedMouseUpWatchdog()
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
            guard self.isDrawingPen || self.isDrawingSharpie,
                  self.ignoredNonStylusTouchDuringStylusGesture || self.activeGestureHandedOffFromStylus else {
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
                cancelDroppedMouseUpWatchdogIfRecovered()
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

    static func isStylusEvent(_ event: NSEvent) -> Bool {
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
        applyCursorIfPointerInside(force: true)
        let pt = convert(event.locationInWindow, from: nil)
        handlePointerDown(at: pt, isStylus: Self.isStylusEvent(event), timestamp: event.timestamp)
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        handlePointerDragged(at: pt, isStylus: Self.isStylusEvent(event), timestamp: event.timestamp)
    }

    override func mouseUp(with event: NSEvent) {
        handlePointerUp(isStylus: Self.isStylusEvent(event), timestamp: event.timestamp)
        applyCursorIfPointerInside(force: true)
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
                    cancelDroppedMouseUpWatchdogIfRecovered()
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
            appendPointToActiveChunks(
                worldPt,
                bakeChunk: { bakeCurrentActivePenChunk(path: $0) },
                setTailPath: { activePenTailLayer.path = $0 }
            )
            armDroppedMouseUpWatchdogIfNeeded()

        case .sharpie:
            if !isDrawingSharpie {
                beginStroke(at: pt, isStylus: isStylus, timestamp: timestamp)
                return
            }
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            appendPointToActiveChunks(
                worldPt,
                bakeChunk: { bakeCurrentActiveSharpieChunk(path: $0) },
                setTailPath: { tailPath in
                    for tier in activeSharpieTiers {
                        tier.tailLayer.path = tailPath
                    }
                }
            )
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
                cancelDroppedMouseUpWatchdogIfRecovered()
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
        cancelDroppedMouseUpWatchdog()
        activeGestureTool = state.activeTool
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
            let alpha = color.alpha
            let isTranslucent = alpha < 0.999
            let chunkStrokeColor = isTranslucent ? (color.copy(alpha: 1.0) ?? color) : color
            activeGestureSurface = surface
            activeGestureColor = color
            activeGestureLineWidth = lineWidth
            activeGesturePresetIndex = presetIndex
            isDrawingPen = true
            strokeBuilder.begin(at: worldPt)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clearActivePenLayers()
            activePenChunkStrokeColor = chunkStrokeColor
            activePenChunkLineWidth = lineWidth
            activePenLayer.contentsScale = scale
            activePenChunkContainer.contentsScale = scale
            activePenTailLayer.contentsScale = scale
            activePenTailLayer.strokeColor = chunkStrokeColor
            activePenTailLayer.lineWidth = lineWidth
            if isTranslucent {
                activePenLayer.allowsGroupOpacity = true
                activePenLayer.opacity = Float(max(0, min(1, alpha)))
            } else {
                activePenLayer.allowsGroupOpacity = false
                activePenLayer.opacity = 1.0
            }
            activeChunkPath = CGMutablePath()
            activeChunkPath.move(to: worldPt)
            activeChunkPath.addLine(to: worldPt)
            activeChunkPointCount = 1
            activePenTailLayer.path = activeChunkPath
            CATransaction.commit()

        case .sharpie:
            let worldPt = canvasPoint(from: pt)
            guard worldPt.x.isFinite, worldPt.y.isFinite else { return }
            let surface = activeSurface
            let color = state.activeSharpieCGColor
            let lineWidth = SharpieStrokeLayer.baseLineWidth
            let presetIndex = isBoardSurfaceActive ? state.selectedBoardPaletteIndex : -1
            let opaqueColor = color.copy(alpha: 1.0) ?? color
            let opaqueWhite = CGColor(red: 1, green: 1, blue: 1, alpha: 1.0)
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
            clearActiveSharpieLayers()
            activeSharpieLayer.isHidden = false
            activeSharpieLayer.contentsScale = scale
            activeChunkPath = CGMutablePath()
            activeChunkPath.move(to: worldPt)
            activeChunkPath.addLine(to: worldPt)
            activeChunkPointCount = 1
            for tier in activeSharpieTiers {
                let tierColor = tier.isCore ? opaqueWhite : opaqueColor
                let tierWidth = max(tier.minWidth, lineWidth * tier.widthMultiplier)
                tier.strokeColor = tierColor
                tier.lineWidth = tierWidth
                tier.groupLayer.contentsScale = scale
                tier.bakedLayer.contentsScale = scale
                tier.bakedLayer.strokeColor = tierColor
                tier.bakedLayer.lineWidth = tierWidth
                tier.tailLayer.contentsScale = scale
                tier.tailLayer.strokeColor = tierColor
                tier.tailLayer.lineWidth = tierWidth
                tier.tailLayer.path = activeChunkPath
            }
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
        if !isDrawingActive {
            refreshCursorOnHoverMove(screenPoint: NSEvent.mouseLocation)
        }
        let pt = convert(event.locationInWindow, from: nil)
        handlePointerMoved(at: pt, isStylus: Self.isStylusEvent(event), timestamp: event.timestamp)
    }

    override func mouseEntered(with event: NSEvent) {
        guard state.isOverlayVisible else { return }
        applyCursorIfPointerInside(force: true)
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
        if state.activeTool == .focus, state.boardMode == .transparent {
            let pt = convert(event.locationInWindow, from: nil)
            // Trackpad momentum keeps flowing to this window after the cursor moved to another display:
            // never resize/redraw Focus here for an off-display point (it would black out this display).
            guard bounds.contains(pt) else { return }
            guard shouldAcceptFocusHoverOrScroll(isStylus: false, at: event.timestamp) else { return }
            let delta = event.scrollingDeltaY
            guard abs(delta) > 0.01 else { return }
            let step = event.hasPreciseScrollingDeltas ? delta * 0.65 : delta * 8.0
            isCoalescingFocusScroll = true
            state.adjustFocusRadius(by: step)
            isCoalescingFocusScroll = false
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

    private func clearActivePenLayers() {
        for chunk in activePenChunkLayers {
            chunk.removeFromSuperlayer()
        }
        activePenChunkLayers.removeAll(keepingCapacity: true)
        activePenTailLayer.path = nil
        activePenLayer.allowsGroupOpacity = false
        activePenLayer.opacity = 1.0
        activePenChunkStrokeColor = nil
        activePenChunkLineWidth = 0
        activeChunkPath = CGMutablePath()
        activeChunkPointCount = 0
    }

    private func clearActiveSharpieLayers() {
        for tier in activeSharpieTiers {
            tier.bakedLayer.path = nil
            tier.bakedChunkCount = 0
            tier.tailLayer.path = nil
            tier.strokeColor = nil
            tier.lineWidth = 0
        }
        if !activeSharpieBakedPath.isEmpty {
            activeSharpieBakedPath = CGMutablePath()
        }
        activeSharpieLayer.isHidden = true
        activeChunkPath = CGMutablePath()
        activeChunkPointCount = 0
    }

    private func appendPointToActiveChunks(
        _ worldPt: CGPoint,
        bakeChunk: (CGPath) -> Void,
        setTailPath: (CGPath) -> Void
    ) {
        let prevCount = strokeBuilder.points.count
        let prevLast = strokeBuilder.points.last
        guard strokeBuilder.append(worldPt) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let prev = prevLast {
            if prevCount == 1 {
                let mid = StrokeGeometry.midpoint(prev, worldPt)
                activeChunkPath = CGMutablePath()
                activeChunkPath.move(to: prev)
                activeChunkPath.addLine(to: mid)
                activeChunkPointCount = 2
            } else {
                let mid = StrokeGeometry.midpoint(prev, worldPt)
                activeChunkPath.addQuadCurve(to: mid, control: prev)
                activeChunkPointCount += 1
                if activeChunkPointCount >= Self.activeStrokeChunkPointLimit {
                    bakeChunk(activeChunkPath)
                    let nextPath = CGMutablePath()
                    nextPath.move(to: mid)
                    activeChunkPath = nextPath
                    activeChunkPointCount = 1
                }
            }
            setTailPath(activeChunkPath)
        }
        CATransaction.commit()
    }

    private func makeChunkShapeLayer(
        path: CGPath,
        frame: CGRect,
        contentsScale: CGFloat,
        strokeColor: CGColor?,
        lineWidth: CGFloat
    ) -> CAShapeLayer {
        let chunk = CAShapeLayer()
        chunk.actions = Self.penChunkLayerActions
        chunk.frame = frame
        chunk.contentsScale = contentsScale
        chunk.fillColor = nil
        chunk.strokeColor = strokeColor
        chunk.lineWidth = lineWidth
        chunk.lineCap = .round
        chunk.lineJoin = .round
        chunk.path = path
        return chunk
    }

    private func bakeCurrentActivePenChunk(path: CGPath) {
        let frozenPath = path.copy() ?? path
        let chunk = makeChunkShapeLayer(
            path: frozenPath,
            frame: activePenChunkContainer.bounds,
            contentsScale: activePenTailLayer.contentsScale,
            strokeColor: activePenChunkStrokeColor,
            lineWidth: activePenChunkLineWidth
        )
        activePenChunkContainer.addSublayer(chunk)
        activePenChunkLayers.append(chunk)
    }

    private func bakeCurrentActiveSharpieChunk(path: CGPath) {
        // Append into ONE accumulated path shared by all 4 tiers (tier colors are opaque and the tier group applies
        // opacity, so overlapping chunk joins inside a single shape layer render identically to separate chunks).
        // Runs once per 128 decimated points, never per drag event.
        activeSharpieBakedPath.addPath(path)
        let frozenPath = activeSharpieBakedPath.copy() ?? activeSharpieBakedPath
        for tier in activeSharpieTiers {
            tier.bakedLayer.path = frozenPath
            tier.bakedChunkCount += 1
        }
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
        // Capture the board theme BEFORE `await`: the user may toggle Blackboard -> Transparent -> ... mid-fill.
        let targetBoardMode = state.boardMode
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
            if isBoard, presetIndex >= 0 {
                // Resolve against the board theme the board surface is (or was last) displayed with, never the
                // Light palette that `state.boardPalette` returns while Transparent mode is active.
                let currentMode = self.state.boardMode
                let resolveMode: BoardMode = currentMode != .transparent ? currentMode : targetBoardMode
                let palette = self.state.palette(for: resolveMode)
                resolvedColor = palette.indices.contains(presetIndex) ? palette[presetIndex].cgColor : fillColor
                if currentMode == .transparent {
                    // Force the next board activation to re-resolve every preset element against its live theme.
                    self.lastAppliedBoardPaletteSignature = nil
                }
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

            var replacedFills: [(fill: FillSnapshot, index: Int)] = []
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
                        replacedFills.append((fill: existing.snapshot, index: idx))
                    }
                }
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            var removedSelectedFill = false
            for item in replacedFills {
                let removed = surface.fills.remove(at: item.index)
                removed.layer.removeFromSuperlayer()
                if self.selectedFillIDs.remove(item.fill.id) != nil {
                    removedSelectedFill = true
                }
            }
            surface.fills.append(fill)
            surface.committedFillsLayer.addSublayer(fill.layer)
            CATransaction.commit()
            if removedSelectedFill {
                self.updateSelectionOverlayPath()
            }
            self.noteSurfaceContentMutation(surface, invalidatesPendingFills: false)

            if replacedFills.isEmpty {
                self.pushUndo(.addFill(fill.snapshot), in: surface)
            } else {
                self.pushUndo(.replaceFills(removed: replacedFills, added: fill.snapshot), in: surface)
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
        let isSegment = hypot(end.x - start.x, end.y - start.y) > 0.0001

        for idx in fills.indices.reversed() {
            let fill = fills[idx]
            guard fill.boundingBox.intersects(segRect) else { continue }
            if fill.contains(worldPoint: end) {
                return idx
            }
            if isSegment {
                if fill.contains(worldPoint: start) || fill.intersectsContourEdge(from: start, to: end) {
                    return idx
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
                let wasSelected = selectedFillIDs.remove(removedFill.id) != nil
                CATransaction.commit()
                pendingErasedFills.append((fill: removedFill.snapshot, index: fillIdx))
                noteSurfaceContentMutation(surface)
                if wasSelected {
                    updateSelectionOverlayPath()
                }
                onPassiveStateChanged?()
            }
            return
        }

        var removedSelectedStroke = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in hitIndices.reversed() {
            let removed = surface.strokes.remove(at: idx)
            removed.layer.removeFromSuperlayer()
            if selectedStrokeIDs.remove(removed.id) != nil {
                removedSelectedStroke = true
            }
            pendingErasedBatch.append((stroke: removed.snapshot, index: idx))
        }
        for idx in fadingHitIndices.reversed() {
            let removed = surface.fadingSharpies.remove(at: idx)
            removed.layer.removeAllAnimations()
            removed.layer.removeFromSuperlayer()
        }
        CATransaction.commit()
        if !hitIndices.isEmpty {
            noteSurfaceContentMutation(surface)
        }
        if removedSelectedStroke {
            updateSelectionOverlayPath()
        }
        onPassiveStateChanged?()
    }

    private func refreshCursorOnHoverMove(screenPoint: NSPoint) {
        let cursorID = ObjectIdentifier(activeCursor())
        let now = CACurrentMediaTime()
        if cursorID != lastAppliedCursorID || (now - lastCursorForceTime) >= 0.08 {
            applyCursorIfPointerInside(cursorScreenPoint: screenPoint, force: true)
        }
    }

    func applyCursorIfPointerInside(cursorScreenPoint: NSPoint = NSEvent.mouseLocation, force: Bool = true) {
        guard state.isOverlayVisible else { return }
        guard window?.ignoresMouseEvents != true else { return }
        let cursor = activeCursor()
        let cursorID = ObjectIdentifier(cursor)
        // Use AppKit's coalesced cursor-rect invalidation only; never invoke
        // `NSWindow.resetCursorRects()` directly because doing so leaks duplicate
        // internal cursor tracking areas on every call.
        if force || cursorID != lastAppliedCursorID {
            window?.invalidateCursorRects(for: self)
        }
        let localPoint = localPointFromScreen(cursorScreenPoint)
        guard bounds.contains(localPoint) else { return }
        guard !(shouldYieldCursorToFloatingChrome?(cursorScreenPoint) ?? false) else { return }
        lastAppliedCursorID = cursorID
        lastCursorForceTime = CACurrentMediaTime()
        if force {
            ToolCursorFactory.forceApply(cursor)
        } else {
            cursor.set()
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
    func handleGlobalFocusMouseMoved(screenPoint: NSPoint, timestamp: TimeInterval, isStylus: Bool = false) {
        guard state.activeTool == .focus, state.isOverlayVisible else { return }
        if timestamp > 0 && timestamp == lastFocusEventTimestamp {
            return
        }
        guard shouldAcceptFocusHoverOrScroll(isStylus: isStylus, at: timestamp) else { return }

        let localPoint = localPointFromScreen(screenPoint)
        if bounds.contains(localPoint) {
            if isStylus {
                // Apple Pencil hover (Sidecar `.tabletPoint` mouseMoved) re-arms sticky Pencil Lock and must
                // never be counted as a Mac mouse glide (which would falsely unlock palm rejection).
                isStylusInProximity = true
                isStickyPencilLocked = true
                lastStylusPoint = localPoint
                resetNonStylusGlideTracker()
            } else {
                let allowHover = recordNonStylusHoverGlide(at: localPoint, timestamp: timestamp)
                guard allowHover else { return }
            }
            // Only an ACCEPTED event claims its timestamp, so a rejected/off-display delivery never swallows
            // the same-timestamp local `mouseMoved` (or stylus hover) that this display should render.
            if timestamp > 0 {
                lastFocusEventTimestamp = timestamp
            }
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
