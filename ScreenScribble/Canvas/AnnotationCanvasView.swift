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
        case eraseStrokes([(stroke: CommittedStroke, index: Int)])
        case clearAll([CommittedStroke])
    }

    private let state: SessionState
    let displayPersistentID: String

    // Core Animation stack
    private let boardLayer = CALayer()
    private let committedStrokesLayer = CALayer()
    private let fadingSharpiesLayer = CALayer()
    private let activePenLayer = CAShapeLayer()
    private let activeSharpieLayer = SharpieStrokeLayer()
    private let focusSpotlightLayer = FocusSpotlightLayer()

    // Persistent stroke storage + Undo/Redo stacks (Pen & persistent Sharpie)
    private var strokes: [CommittedStroke] = []
    private var fadingSharpies: [CommittedStroke] = []
    private var undoStack: [UndoAction] = []
    private var redoStack: [UndoAction] = []

    // Active drag state
    private var strokeBuilder = IncrementalStrokeBuilder()
    private var isDrawingPen: Bool = false
    private var isDrawingSharpie: Bool = false
    private var isErasing: Bool = false
    private var isTrackingFocus: Bool = false
    private var lastEraserPoint: CGPoint?
    private var pendingErasedBatch: [(stroke: CommittedStroke, index: Int)] = []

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
    private var nonStylusGlideCount: Int = 0
    private var nonStylusGlideStartPoint: CGPoint?
    private var lastNonStylusGlideTimestamp: TimeInterval?
    private var lastNonStylusGlidePoint: CGPoint?
    private var lastFocusEventTimestamp: TimeInterval = -1
    private var lastFocusRenderTime: CFTimeInterval = 0
    private var pendingFocusPoint: CGPoint?
    private var pendingFocusFlushWork: DispatchWorkItem?
    private static let focusMinUpdateInterval: CFTimeInterval = 1.0 / 60.0

    private var isDisplayPencilOnly: Bool {
        state.isPencilOnly(for: displayPersistentID)
    }

    var isStickyPencilLockEngaged: Bool { isStickyPencilLocked }

    private var isDrawingActive: Bool {
        isDrawingPen || isDrawingSharpie || isErasing
    }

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

    var hasStrokes: Bool { !strokes.isEmpty || !fadingSharpies.isEmpty }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var isFocusSpotlightVisible: Bool { !focusSpotlightLayer.isHidden }
    var currentFocusTileFrame: CGRect { focusSpotlightLayer.currentTileFrame }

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

    private func setupLayerStack() {
        guard let root = layer else { return }
        root.actions = ["bounds": NSNull(), "frame": NSNull()]

        // 1. Board backdrop layer
        boardLayer.actions = ["backgroundColor": NSNull(), "opacity": NSNull(), "frame": NSNull()]
        boardLayer.opacity = 0
        root.addSublayer(boardLayer)

        // 2. Committed strokes container (Pen + persistent Sharpie)
        committedStrokesLayer.actions = ["sublayers": NSNull(), "frame": NSNull()]
        root.addSublayer(committedStrokesLayer)

        // 3. Auto-fading Sharpie container (Timeout mode)
        fadingSharpiesLayer.actions = ["sublayers": NSNull(), "frame": NSNull()]
        root.addSublayer(fadingSharpiesLayer)

        // 4. Active drawing layers (O(1) incremental quadratic smoothing)
        activePenLayer.actions = ["path": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(), "frame": NSNull()]
        activePenLayer.fillColor = nil
        activePenLayer.lineCap = .round
        activePenLayer.lineJoin = .round
        root.addSublayer(activePenLayer)

        root.addSublayer(activeSharpieLayer)

        // 5. Focus spotlight layer (5-layer GPU cutout)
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
        activePenLayer.contentsScale = scale
        activeSharpieLayer.contentsScale = scale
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
        committedStrokesLayer.frame = bounds
        fadingSharpiesLayer.frame = bounds
        activePenLayer.frame = bounds
        activeSharpieLayer.frame = bounds
        focusSpotlightLayer.frame = bounds
        focusSpotlightLayer.relayoutIfActive()
        CATransaction.commit()
    }

    // MARK: - Synchronization with SessionState

    func syncBoardMode() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch state.boardMode {
        case .transparent:
            boardLayer.opacity = 0
        case .whiteboard, .blackboard:
            boardLayer.backgroundColor = state.boardMode.cgColor
            boardLayer.opacity = 1
        }
        CATransaction.commit()
    }

    func syncVisualConfig() {
        if isDrawingActive {
            finishActiveGestureIfNeeded()
        }
        let scale = window?.backingScaleFactor ?? 2.0
        focusSpotlightLayer.updateAppearance(
            radius: state.focusRadius,
            dimOpacity: state.focusDimOpacity,
            scale: scale
        )
        applyCursorIfPointerInside()
    }

    func syncToolAndFocusState(cursorScreenPoint: NSPoint) {
        let isInteractive = state.isOverlayVisible
        let shouldShowFocus = isInteractive && state.activeTool == .focus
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
        isDrawingPen = false
        isDrawingSharpie = false
        isErasing = false
        isTrackingFocus = false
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

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activePenLayer.path = nil
        activeSharpieLayer.setPath(nil)
        removeAllFadingSharpies()
        CATransaction.commit()

        updateCursorTrackingArea(enabled: false)
        updateFocusTrackingArea(enabled: false)
        focusSpotlightLayer.setActive(false, center: .zero, radius: state.focusRadius, dimOpacity: state.focusDimOpacity, scale: 2.0)

        if autoClear {
            clearAll(recordUndo: false)
        }
    }

    // MARK: - Clear / Undo / Redo

    func clearAll(recordUndo: Bool = true) {
        guard !strokes.isEmpty || !fadingSharpies.isEmpty else { return }
        if recordUndo && !strokes.isEmpty {
            undoStack.append(.clearAll(strokes))
            redoStack.removeAll()
        } else if !recordUndo {
            undoStack.removeAll()
            redoStack.removeAll()
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for stroke in strokes {
            stroke.layer.removeFromSuperlayer()
        }
        strokes.removeAll(keepingCapacity: true)
        removeAllFadingSharpies()
        activePenLayer.path = nil
        activeSharpieLayer.setPath(nil)
        CATransaction.commit()

        onHistoryStateChanged?()
    }

    func undo() {
        guard let action = undoStack.popLast() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch action {
        case .addStroke(let stroke):
            stroke.layer.removeFromSuperlayer()
            if let idx = strokes.lastIndex(where: { $0.id == stroke.id }) {
                strokes.remove(at: idx)
            }
        case .eraseStrokes(let items):
            for item in items.sorted(by: { $0.index < $1.index }) {
                let insertIdx = min(item.index, strokes.count)
                strokes.insert(item.stroke, at: insertIdx)
                committedStrokesLayer.insertSublayer(item.stroke.layer, at: UInt32(insertIdx))
            }
        case .clearAll(let previous):
            for stroke in previous {
                strokes.append(stroke)
                committedStrokesLayer.addSublayer(stroke.layer)
            }
        }
        CATransaction.commit()

        redoStack.append(action)
        onHistoryStateChanged?()
    }

    func redo() {
        guard let action = redoStack.popLast() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch action {
        case .addStroke(let stroke):
            strokes.append(stroke)
            committedStrokesLayer.addSublayer(stroke.layer)
        case .eraseStrokes(let items):
            let ids = Set(items.map(\.stroke.id))
            for item in items {
                item.stroke.layer.removeFromSuperlayer()
            }
            strokes.removeAll { ids.contains($0.id) }
        case .clearAll:
            for stroke in strokes {
                stroke.layer.removeFromSuperlayer()
            }
            strokes.removeAll(keepingCapacity: true)
        }
        CATransaction.commit()

        undoStack.append(action)
        onHistoryStateChanged?()
    }

    // MARK: - Pointer & Scroll Events

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: ToolCursorFactory.cursor(for: state))
    }

    override func cursorUpdate(with event: NSEvent) {
        guard state.isOverlayVisible else {
            super.cursorUpdate(with: event)
            return
        }
        ToolCursorFactory.cursor(for: state).set()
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
        }

        if isDrawingPen {
            isDrawingPen = false
            strokeBuilder.finish()
            guard !strokeBuilder.points.isEmpty else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                activePenLayer.path = nil
                CATransaction.commit()
                return
            }

            let committed = CommittedStroke(
                kind: .pen,
                points: strokeBuilder.points,
                lineWidth: state.penWidth.points,
                color: state.penColor.cgColor,
                contentsScale: scale
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            strokes.append(committed)
            committedStrokesLayer.addSublayer(committed.layer)
            activePenLayer.path = nil
            CATransaction.commit()
            undoStack.append(.addStroke(committed))
            redoStack.removeAll()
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

            let committed = CommittedStroke(
                kind: .sharpie,
                points: strokeBuilder.points,
                lineWidth: SharpieStrokeLayer.baseLineWidth,
                color: state.sharpieColor.cgColor,
                contentsScale: scale
            )
            if state.sharpiePersistent {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                strokes.append(committed)
                committedStrokesLayer.addSublayer(committed.layer)
                activeSharpieLayer.setPath(nil)
                CATransaction.commit()
                undoStack.append(.addStroke(committed))
                redoStack.removeAll()
                onHistoryStateChanged?()
            } else {
                // Pure GPU Core Animation fade (0% CPU, no timer/displayLink loop)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                fadingSharpies.append(committed)
                fadingSharpiesLayer.addSublayer(committed.layer)
                activeSharpieLayer.setPath(nil)
                CATransaction.commit()
                animateAndExpireFadingSharpie(committed, duration: state.sharpieFadeDuration)
                onHistoryStateChanged?()
            }
        } else if isErasing {
            isErasing = false
            lastEraserPoint = nil
            if !pendingErasedBatch.isEmpty {
                undoStack.append(.eraseStrokes(pendingErasedBatch))
                redoStack.removeAll()
                pendingErasedBatch.removeAll(keepingCapacity: true)
                onHistoryStateChanged?()
            }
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
        if elapsed >= Self.pencilLockGraceInterval {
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
    }

    /// Arms a one-shot watchdog ONLY while an active Pen/Sharpie stroke has hit a Sidecar palm
    /// collision or `mouse(0)` downgrade. If Sidecar drops `leftMouseUp` while the user's palm stays
    /// resting on the iPad, this commits the stroke cleanly after `droppedMouseUpWatchdogInterval`
    /// instead of stalling 3–5 seconds. Zero timers run when idle.
    private func armDroppedMouseUpWatchdogIfNeeded() {
        guard isDrawingPen || isDrawingSharpie else { return }
        guard ignoredNonStylusTouchDuringStylusGesture || activeGestureHandedOffFromStylus else { return }

        droppedMouseUpWatchdogWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.droppedMouseUpWatchdogWork = nil
            guard self.isDrawingPen || self.isDrawingSharpie else { return }
            DiagnosticLogger.shared.log(
                "canvas",
                "commitDroppedMouseUpWatchdog",
                details: "pen=\(self.isDrawingPen) sharpie=\(self.isDrawingSharpie) handedOff=\(self.activeGestureHandedOffFromStylus) pts=\(self.strokeBuilder.points.count)"
            )
            self.finishActiveGestureIfNeeded()
        }
        droppedMouseUpWatchdogWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + droppedMouseUpWatchdogInterval, execute: work)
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
        event.subtype == .tabletPoint || event.subtype == .tabletProximity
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

        switch state.activeTool {
        case .pen:
            // Auto-recover if Sidecar delivers mouseDragged without a preceding mouseDown
            // (e.g., after iPadOS palm-rejection reset or secondary-display focus handoff).
            if !isDrawingPen {
                beginStroke(at: pt, isStylus: isStylus, timestamp: timestamp)
                return
            }
            if strokeBuilder.append(pt) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                activePenLayer.path = strokeBuilder.path
                CATransaction.commit()
            }
            armDroppedMouseUpWatchdogIfNeeded()

        case .sharpie:
            if !isDrawingSharpie {
                beginStroke(at: pt, isStylus: isStylus, timestamp: timestamp)
                return
            }
            if strokeBuilder.append(pt) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                activeSharpieLayer.setPath(strokeBuilder.path)
                CATransaction.commit()
            }
            armDroppedMouseUpWatchdogIfNeeded()

        case .eraser:
            if !isErasing {
                beginStroke(at: pt, isStylus: isStylus, timestamp: timestamp)
                return
            }
            let start = lastEraserPoint ?? pt
            eraseStrokes(from: start, to: pt)
            lastEraserPoint = pt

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
            isDrawingPen = true
            strokeBuilder.begin(at: pt)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            activePenLayer.contentsScale = scale
            activePenLayer.strokeColor = state.penColor.cgColor
            activePenLayer.lineWidth = state.penWidth.points
            activePenLayer.path = strokeBuilder.path
            CATransaction.commit()

        case .sharpie:
            isDrawingSharpie = true
            strokeBuilder.begin(at: pt)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            activeSharpieLayer.configure(
                color: state.sharpieColor.cgColor,
                lineWidth: SharpieStrokeLayer.baseLineWidth,
                contentsScale: scale
            )
            activeSharpieLayer.setPath(strokeBuilder.path)
            CATransaction.commit()

        case .eraser:
            isErasing = true
            lastEraserPoint = pt
            pendingErasedBatch.removeAll(keepingCapacity: true)
            eraseStrokes(from: pt, to: pt)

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
        DiagnosticLogger.shared.log("canvas", "absorb.otherMouseDown", details: "btn=\(event.buttonNumber)")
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
        DiagnosticLogger.shared.log("focus", "mouseEntered", details: String(format: "local=(%.1f,%.1f) sub=%d", pt.x, pt.y, event.subtype.rawValue))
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
            focusSpotlightLayer.setActive(false, center: .zero, radius: state.focusRadius, dimOpacity: state.focusDimOpacity, scale: 2.0)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard state.activeTool == .focus else {
            // Absorb accidental 2-finger / palm scroll events on Sidecar while drawing.
            DiagnosticLogger.shared.log("canvas", "absorb.scrollWheel", details: String(format: "dy=%.2f precise=%@", event.scrollingDeltaY, "\(event.hasPreciseScrollingDeltas)"))
            return
        }
        guard shouldAcceptFocusHoverOrScroll(isStylus: false, at: event.timestamp) else { return }
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }
        let step = event.hasPreciseScrollingDeltas ? delta * 0.65 : delta * 8.0
        state.adjustFocusRadius(by: step)
        let pt = convert(event.locationInWindow, from: nil)
        updateFocus(at: pt)
    }

    // MARK: - Helpers

    private func animateAndExpireFadingSharpie(_ stroke: CommittedStroke, duration: Double) {
        let strokeID = stroke.id
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let idx = self.fadingSharpies.firstIndex(where: { $0.id == strokeID }) {
                    let removed = self.fadingSharpies.remove(at: idx)
                    removed.layer.removeFromSuperlayer()
                    self.onHistoryStateChanged?()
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

    private func removeAllFadingSharpies() {
        for stroke in fadingSharpies {
            stroke.layer.removeAllAnimations()
            stroke.layer.removeFromSuperlayer()
        }
        fadingSharpies.removeAll(keepingCapacity: true)
    }

    private func cancelPendingFocusFlush() {
        pendingFocusFlushWork?.cancel()
        pendingFocusFlushWork = nil
        pendingFocusPoint = nil
        lastFocusRenderTime = 0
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
        guard pendingFocusFlushWork == nil else { return }
        let delay = Self.focusMinUpdateInterval - elapsed
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingFocusFlushWork = nil
            guard self.state.activeTool == .focus, self.state.isOverlayVisible,
                  let target = self.pendingFocusPoint else { return }
            self.pendingFocusPoint = nil
            self.lastFocusRenderTime = CACurrentMediaTime()
            let currentScale = self.window?.backingScaleFactor ?? 2.0
            self.focusSpotlightLayer.updateCursor(
                to: target,
                radius: self.state.focusRadius,
                dimOpacity: self.state.focusDimOpacity,
                scale: currentScale
            )
        }
        pendingFocusFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Eraser selectively removes only Pen and Sharpie strokes (never Board or Focus overlays).
    private func eraseStrokes(from start: CGPoint, to end: CGPoint) {
        let eraserRadius: CGFloat = 14.0
        var hitIndices: [Int] = []

        for idx in strokes.indices {
            let stroke = strokes[idx]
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
        for idx in fadingSharpies.indices {
            let stroke = fadingSharpies[idx]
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

        guard !hitIndices.isEmpty || !fadingHitIndices.isEmpty else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in hitIndices.reversed() {
            let removed = strokes.remove(at: idx)
            removed.layer.removeFromSuperlayer()
            pendingErasedBatch.append((stroke: removed, index: idx))
        }
        for idx in fadingHitIndices.reversed() {
            let removed = fadingSharpies.remove(at: idx)
            removed.layer.removeAllAnimations()
            removed.layer.removeFromSuperlayer()
        }
        CATransaction.commit()
        onHistoryStateChanged?()
    }

    func applyCursorIfPointerInside(cursorScreenPoint: NSPoint = NSEvent.mouseLocation) {
        if let window {
            window.invalidateCursorRects(for: self)
            window.resetCursorRects()
        }
        guard state.isOverlayVisible else { return }
        let localPoint = localPointFromScreen(cursorScreenPoint)
        if bounds.contains(localPoint) {
            ToolCursorFactory.cursor(for: state).set()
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
            focusSpotlightLayer.setActive(false, center: .zero, radius: state.focusRadius, dimOpacity: state.focusDimOpacity, scale: 2.0)
        }
    }

    private func updateCursorTrackingArea(enabled: Bool) {
        if let existing = cursorTrackingArea {
            removeTrackingArea(existing)
            cursorTrackingArea = nil
        }
        window?.acceptsMouseMovedEvents = enabled

        guard enabled else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.cursorUpdate, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }

    private func updateFocusTrackingArea(enabled: Bool) {
        if let existing = focusTrackingArea {
            removeTrackingArea(existing)
            focusTrackingArea = nil
        }

        guard enabled else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        focusTrackingArea = area
    }

    private func localPointFromScreen(_ screenPoint: NSPoint) -> CGPoint {
        guard let window else { return .zero }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        return convert(windowPoint, from: nil)
    }
}
