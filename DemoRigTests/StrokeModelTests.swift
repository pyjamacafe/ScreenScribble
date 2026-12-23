import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI
import XCTest
@testable import DemoRig

final class StrokeModelTests: XCTestCase {
    func testIncrementalBuilderDecimatesTinyJitter() {
        var builder = IncrementalStrokeBuilder(minimumDistance: 2.0)
        builder.begin(at: CGPoint(x: 10, y: 10))
        XCTAssertEqual(builder.points.count, 1)

        XCTAssertFalse(builder.append(CGPoint(x: 10.5, y: 10.5)))
        XCTAssertFalse(builder.append(CGPoint(x: 11.2, y: 10.8)))
        XCTAssertEqual(builder.points.count, 1)

        XCTAssertTrue(builder.append(CGPoint(x: 13.0, y: 10.0)))
        XCTAssertEqual(builder.points.count, 2)
    }

    func testSinglePointStrokeBuildsNonEmptyPathAndTightBounds() {
        let pt = CGPoint(x: 50, y: 80)
        let path = StrokeGeometry.buildSmoothedPath(from: [pt])
        XCTAssertFalse(path.isEmpty)

        let bounds = StrokeGeometry.boundingBox(for: [pt], lineWidth: 6.0)
        XCTAssertTrue(bounds.contains(pt))
        XCTAssertEqual(bounds.width, 10.0, accuracy: 0.01)
        XCTAssertEqual(bounds.height, 10.0, accuracy: 0.01)
    }

    func testSmoothedPathRespectsOffsetTranslation() {
        let points = [
            CGPoint(x: 100, y: 200),
            CGPoint(x: 120, y: 210),
            CGPoint(x: 150, y: 250)
        ]
        let bounds = StrokeGeometry.boundingBox(for: points, lineWidth: 4.0)
        let localPath = StrokeGeometry.buildSmoothedPath(from: points, offset: bounds.origin)
        let pathBox = localPath.boundingBoxOfPath

        XCTAssertGreaterThanOrEqual(pathBox.minX, 0)
        XCTAssertGreaterThanOrEqual(pathBox.minY, 0)
        XCTAssertLessThanOrEqual(pathBox.maxX, bounds.width)
        XCTAssertLessThanOrEqual(pathBox.maxY, bounds.height)
    }

    func testSharpieGlowBoundsIncludeExtraPadding() {
        let points = [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100)]
        let penBounds = StrokeGeometry.boundingBox(for: points, lineWidth: 6.0, extraPadding: 0)
        let sharpieBounds = StrokeGeometry.boundingBox(
            for: points,
            lineWidth: 6.0,
            extraPadding: SharpieStrokeLayer.glowPadding
        )
        XCTAssertGreaterThan(sharpieBounds.width, penBounds.width)
        XCTAssertGreaterThan(sharpieBounds.height, penBounds.height)
        XCTAssertTrue(StrokeKind.pen.isErasable)
        XCTAssertTrue(StrokeKind.sharpie.isErasable)
    }

    @MainActor
    func testSessionStateMenuBarIconAndToolbarDefaults() {
        let suiteName = "com.demorig.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)

        // Hidden overlay uses neutral scribble icon; toolbar starts hidden
        XCTAssertFalse(state.isToolbarVisible)
        XCTAssertEqual(state.menuBarSymbolName, "scribble")

        // Active overlay reflects active tool icon
        state.isOverlayVisible = true
        state.activeTool = .pen
        XCTAssertEqual(state.menuBarSymbolName, AnnotationTool.pen.symbolName)

        state.activeTool = .sharpie
        XCTAssertEqual(state.menuBarSymbolName, AnnotationTool.sharpie.symbolName)

        state.activeTool = .eraser
        XCTAssertEqual(state.menuBarSymbolName, AnnotationTool.eraser.symbolName)

        state.activeTool = .focus
        XCTAssertEqual(state.menuBarSymbolName, AnnotationTool.focus.symbolName)

        // Hiding reverts to neutral scribble icon
        state.isOverlayVisible = false
        XCTAssertEqual(state.menuBarSymbolName, "scribble")

        // Focus radius clamps cleanly to expanded 40...500 range
        state.focusRadius = 10
        XCTAssertEqual(state.focusRadius, 40)
        state.focusRadius = 900
        XCTAssertEqual(state.focusRadius, 500)

        // Whiteboard shortcut toggles between transparent and preferred board without cycling, preserving `.system`
        XCTAssertEqual(state.boardThemePreference, .system)
        XCTAssertEqual(state.boardMode, .transparent)
        let expectedSystemBoard = state.preferredBoardStyle
        state.toggleBoardMode()
        XCTAssertEqual(state.boardMode, expectedSystemBoard)
        XCTAssertEqual(state.boardThemePreference, .system)
        state.toggleBoardMode()
        XCTAssertEqual(state.boardMode, .transparent)
        XCTAssertEqual(state.boardThemePreference, .system)
    }

    @MainActor
    func testCustomToolCursorsAreCachedWithExpectedHotSpots() {
        let pen1 = ToolCursorFactory.penCursor(color: .red, width: .medium)
        let pen2 = ToolCursorFactory.penCursor(color: .red, width: .medium)
        let penBlue = ToolCursorFactory.penCursor(color: .blue, width: .medium)
        XCTAssertTrue(pen1 === pen2)
        XCTAssertFalse(pen1 === penBlue)
        XCTAssertEqual(pen1.hotSpot, NSCursor.arrow.hotSpot)
        XCTAssertNotNil(pen1.image.tiffRepresentation)
        XCTAssertNotEqual(pen1.image.tiffRepresentation, penBlue.image.tiffRepresentation)

        let sharpie1 = ToolCursorFactory.sharpieCursor(color: .cyan)
        let sharpie2 = ToolCursorFactory.sharpieCursor(color: .cyan)
        XCTAssertTrue(sharpie1 === sharpie2)
        XCTAssertEqual(sharpie1.hotSpot.x, sharpie1.image.size.width * 0.5, accuracy: 0.01)
        XCTAssertEqual(sharpie1.hotSpot.y, sharpie1.image.size.height * 0.5, accuracy: 0.01)
    }

    @MainActor
    func testToolCursorFactoryForceApplyAlternatesTwinAndReflectsAllSelectedColors() {
        let suiteName = "com.demorig.tests.cursor.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.activeTool = .pen
        state.boardMode = .transparent

        state.penColor = .red
        let redCursor = ToolCursorFactory.cursor(for: state)
        state.penColor = .blue
        let blueCursor = ToolCursorFactory.cursor(for: state)
        state.penColor = .green
        let greenCursor = ToolCursorFactory.cursor(for: state)
        XCTAssertFalse(redCursor === blueCursor)
        XCTAssertFalse(blueCursor === greenCursor)
        XCTAssertNotEqual(redCursor.image.tiffRepresentation, blueCursor.image.tiffRepresentation)
        XCTAssertNotEqual(blueCursor.image.tiffRepresentation, greenCursor.image.tiffRepresentation)

        // Primary cache identity stays stable.
        XCTAssertTrue(ToolCursorFactory.penCursor(color: .red, width: .medium) === redCursor)

        // Sharpie cursor tracks selected SharpieColor.
        state.activeTool = .sharpie
        state.sharpieColor = .red
        let redSharpie = ToolCursorFactory.cursor(for: state)
        state.sharpieColor = .lime
        let limeSharpie = ToolCursorFactory.cursor(for: state)
        XCTAssertFalse(redSharpie === limeSharpie)
        XCTAssertNotEqual(redSharpie.image.tiffRepresentation, limeSharpie.image.tiffRepresentation)

        // Translucent board swatch produces the same opaque hue cursor (no invisible cursor).
        let translucentRed = BoardPaletteColor(name: "Clear Red", red: 1.0, green: 0.1, blue: 0.1, alpha: 0.35)
        let opaqueRed = BoardPaletteColor(name: "Solid Red", red: 1.0, green: 0.1, blue: 0.1, alpha: 1.0)
        XCTAssertTrue(
            ToolCursorFactory.penCursor(nsColor: translucentRed.nsColor)
                === ToolCursorFactory.penCursor(nsColor: opaqueRed.nsColor)
        )

        // Bright board swatches (Chalk White) get a distinct dark-bordered cursor instead of white-on-white.
        state.activeTool = .pen
        state.boardMode = .blackboard
        state.selectedBoardPaletteIndex = 0 // Chalk White
        let chalkWhiteCursor = ToolCursorFactory.cursor(for: state)
        XCTAssertNotNil(chalkWhiteCursor.image.tiffRepresentation)
        XCTAssertFalse(chalkWhiteCursor === NSCursor.arrow)

        // `forceApply` alternates between primary and twin cursors so AppKit never short-circuits re-application.
        let twin = ToolCursorFactory.twinCursor(for: redCursor)
        XCTAssertFalse(twin === redCursor)
        XCTAssertEqual(twin.hotSpot, redCursor.hotSpot)
        XCTAssertEqual(twin.image.size, redCursor.image.size)

        ToolCursorFactory.forceApply(redCursor)
        let firstCurrent = NSCursor.current
        ToolCursorFactory.forceApply(redCursor)
        let secondCurrent = NSCursor.current
        XCTAssertNotNil(firstCurrent)
        XCTAssertNotNil(secondCurrent)
        XCTAssertFalse(firstCurrent === secondCurrent, "Consecutive forceApply calls must alternate NSCursor instances")
    }

    @MainActor
    func testConfigurableShortcutsPersistAndReset() {
        let suiteName = "com.demorig.tests.shortcuts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        XCTAssertFalse(state.hasCustomShortcuts)
        XCTAssertEqual(state.shortcut(for: .pen).displayString, "P")
        XCTAssertEqual(state.shortcut(for: .openSettings).displayString, "⌘,")
        XCTAssertEqual(state.shortcut(for: .quit).displayString, "⌘Q")

        // Customize Pen and Clear shortcuts
        let customPen = KeyShortcut(keyCode: 11, carbonModifiers: 0) // kVK_ANSI_B -> "B"
        state.setShortcut(customPen, for: .pen)
        XCTAssertTrue(state.hasCustomShortcuts)
        XCTAssertEqual(state.shortcut(for: .pen).displayString, "B")

        // Reload from persisted UserDefaults
        let reloaded = SessionState(defaults: defaults)
        XCTAssertEqual(reloaded.shortcut(for: .pen), customPen)

        // Reset restores defaults
        reloaded.resetAllShortcuts()
        XCTAssertFalse(reloaded.hasCustomShortcuts)
        XCTAssertEqual(reloaded.shortcut(for: .pen), ShortcutAction.pen.defaultShortcut)
    }

    @MainActor
    func testNumberKeyColorSelectionAndWidthStepping() {
        let suiteName = "com.demorig.tests.pencontrols.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.activeTool = .pen

        // 1–5 select PenColor cases (white & black removed); 6 is out of bounds
        XCTAssertEqual(PenColor.allCases.count, 5)
        XCTAssertTrue(state.selectColor(numberKey: 1))
        XCTAssertEqual(state.penColor, PenColor.allCases[0])
        XCTAssertTrue(state.selectColor(numberKey: 3))
        XCTAssertEqual(state.penColor, PenColor.allCases[2])
        XCTAssertTrue(state.selectColor(numberKey: 5))
        XCTAssertEqual(state.penColor, PenColor.allCases[4])
        XCTAssertFalse(state.selectColor(numberKey: 6))

        // Sharpie uses 1–4 for SharpieColor
        state.activeTool = .sharpie
        XCTAssertTrue(state.selectColor(numberKey: 2))
        XCTAssertEqual(state.sharpieColor, SharpieColor.allCases[1])
        XCTAssertFalse(state.selectColor(numberKey: 5))

        // Width stepping clamps at thin and thick
        state.penWidth = .thin
        state.decreasePenWidth()
        XCTAssertEqual(state.penWidth, .thin)
        state.increasePenWidth()
        XCTAssertEqual(state.penWidth, .medium)
        state.increasePenWidth()
        XCTAssertEqual(state.penWidth, .thick)
        state.increasePenWidth()
        XCTAssertEqual(state.penWidth, .thick)
        state.decreasePenWidth()
        XCTAssertEqual(state.penWidth, .medium)
    }

    @MainActor
    func testFocusShortcutTogglesBackToPreviousTool() {
        let suiteName = "com.demorig.tests.focus.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true

        // Pen -> Focus -> Pen
        XCTAssertEqual(state.activeTool, .pen)
        state.toggleFocus()
        XCTAssertEqual(state.activeTool, .focus)
        state.toggleFocus()
        XCTAssertEqual(state.activeTool, .pen)

        // Sharpie -> Focus -> Sharpie
        state.selectTool(.sharpie)
        state.toggleFocus()
        XCTAssertEqual(state.activeTool, .focus)
        state.toggleFocus()
        XCTAssertEqual(state.activeTool, .sharpie)

        // Eraser -> Focus -> Eraser
        state.selectTool(.eraser)
        state.toggleFocus()
        XCTAssertEqual(state.activeTool, .focus)
        state.toggleFocus()
        XCTAssertEqual(state.activeTool, .eraser)

        // When overlay is hidden and activeTool is already .focus, ensureVisible shows Focus instead of toggling it off
        state.selectTool(.focus)
        state.isOverlayVisible = false
        var showedOverlay = false
        state.onShowOverlay = { showedOverlay = true }
        state.toggleFocus(ensureVisible: true)
        XCTAssertEqual(state.activeTool, .focus)
        XCTAssertTrue(showedOverlay)
    }

    @MainActor
    func testSidecarCanvasRecoversFromMissedMouseDownAndMissedMouseUp() {
        let suiteName = "com.demorig.tests.sidecar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.activeTool = .pen
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state)

        // 1. Missed mouseDown (Sidecar palm-rejection recovery sends mouseDragged directly)
        canvas.handlePointerDragged(at: CGPoint(x: 20, y: 20))
        canvas.handlePointerDragged(at: CGPoint(x: 60, y: 40))
        canvas.handlePointerUp()
        XCTAssertTrue(canvas.hasStrokes)
        XCTAssertTrue(canvas.canUndo)

        // 2. Missed mouseUp before next mouseDown commits the first in-flight stroke instead of discarding it
        canvas.clearAll(recordUndo: false)
        XCTAssertFalse(canvas.hasStrokes)
        canvas.handlePointerDown(at: CGPoint(x: 10, y: 10))
        canvas.handlePointerDragged(at: CGPoint(x: 50, y: 10))
        // Next stroke begins without an intervening mouseUp
        canvas.handlePointerDown(at: CGPoint(x: 10, y: 100))
        canvas.handlePointerDragged(at: CGPoint(x: 50, y: 100))
        canvas.handlePointerUp()

        // Undo removes stroke #2 while stroke #1 remains intact; second undo removes stroke #1
        canvas.undo()
        XCTAssertTrue(canvas.hasStrokes)
        canvas.undo()
        XCTAssertFalse(canvas.hasStrokes)

        // 3. Sharpie & Eraser also auto-recover when mouseDown is missed
        state.activeTool = .sharpie
        state.sharpiePersistent = true
        canvas.handlePointerDragged(at: CGPoint(x: 100, y: 100))
        canvas.handlePointerDragged(at: CGPoint(x: 180, y: 100))
        canvas.handlePointerUp()
        XCTAssertTrue(canvas.hasStrokes)

        state.activeTool = .eraser
        canvas.handlePointerDragged(at: CGPoint(x: 140, y: 100))
        canvas.handlePointerUp()
        XCTAssertFalse(canvas.hasStrokes)
    }

    @MainActor
    func testAutomaticPencilLockAndPencilOnlyMode() {
        let suiteName = "com.demorig.tests.pencillock.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.activeTool = .pen
        XCTAssertFalse(state.pencilOnlyMode)

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state)

        // 1. Stylus enters proximity -> non-stylus pointer events are ignored
        canvas.handleTabletProximity(isEntering: true, at: 10.0)
        XCTAssertTrue(canvas.isPencilLockActive(at: 10.1))
        canvas.handlePointerDown(at: CGPoint(x: 50, y: 50), isStylus: false, timestamp: 10.1)
        canvas.handlePointerDragged(at: CGPoint(x: 100, y: 50), isStylus: false, timestamp: 10.2)
        canvas.handlePointerUp(isStylus: false, timestamp: 10.3)
        XCTAssertFalse(canvas.hasStrokes)

        // 2. Stylus draws cleanly while in proximity; mid-stroke stray palm/finger touch (down+drag+up)
        //    is completely ignored — including its non-stylus mouseUp — so the active Pencil stroke stays
        //    uninterrupted until the real stylus mouseUp arrives.
        canvas.handlePointerDown(at: CGPoint(x: 20, y: 20), isStylus: true, timestamp: 10.5)
        canvas.handlePointerDragged(at: CGPoint(x: 60, y: 20), isStylus: true, timestamp: 10.6)
        canvas.handlePointerDown(at: CGPoint(x: 400, y: 400), isStylus: false, timestamp: 10.65)
        canvas.handlePointerDragged(at: CGPoint(x: 450, y: 400), isStylus: false, timestamp: 10.68)
        canvas.handlePointerUp(isStylus: false, timestamp: 10.7)
        // Stroke should still be in-flight (not prematurely committed on palm mouseUp)
        XCTAssertFalse(canvas.hasStrokes)
        canvas.handlePointerDragged(at: CGPoint(x: 110, y: 20), isStylus: true, timestamp: 10.8)
        canvas.handlePointerUp(isStylus: true, timestamp: 10.9)
        XCTAssertTrue(canvas.hasStrokes)
        // Single undo removes the entire uninterrupted stroke
        canvas.undo()
        XCTAssertFalse(canvas.hasStrokes)

        // 3. After leaving proximity, sticky Pencil Lock stays engaged past the grace window
        //    so resting/shifting palms stay rejected even when the Pencil is lifted outside hover.
        canvas.handleTabletProximity(isEntering: false, at: 11.0)
        XCTAssertTrue(canvas.isPencilLockActive(at: 11.5))
        canvas.handlePointerDown(at: CGPoint(x: 30, y: 30), isStylus: false, timestamp: 11.5)
        canvas.handlePointerDragged(at: CGPoint(x: 80, y: 30), isStylus: false, timestamp: 11.6)
        canvas.handlePointerUp(isStylus: false, timestamp: 11.7)
        XCTAssertFalse(canvas.hasStrokes)

        // Still locked at t=13.0 (past 1.5s grace) until a smooth Mac mouse/trackpad glide unlocks it
        XCTAssertTrue(canvas.isPencilLockActive(at: 13.0))
        canvas.handlePointerMoved(at: CGPoint(x: 20, y: 20), isStylus: false, timestamp: 13.00)
        canvas.handlePointerMoved(at: CGPoint(x: 36, y: 24), isStylus: false, timestamp: 13.02)
        canvas.handlePointerMoved(at: CGPoint(x: 52, y: 28), isStylus: false, timestamp: 13.04)
        canvas.handlePointerMoved(at: CGPoint(x: 70, y: 32), isStylus: false, timestamp: 13.06)
        XCTAssertFalse(canvas.isPencilLockActive(at: 13.1))
        canvas.handlePointerDown(at: CGPoint(x: 30, y: 30), isStylus: false, timestamp: 13.1)
        canvas.handlePointerDragged(at: CGPoint(x: 80, y: 30), isStylus: false, timestamp: 13.2)
        canvas.handlePointerUp(isStylus: false, timestamp: 13.3)
        XCTAssertTrue(canvas.hasStrokes)

        // 3b. Hiding the overlay (prepareForHide) also clears sticky Pencil Lock for fresh sessions
        canvas.clearAll(recordUndo: false)
        canvas.handleTabletProximity(isEntering: true, at: 20.0)
        XCTAssertTrue(canvas.isPencilLockActive(at: 25.0))
        canvas.prepareForHide(autoClear: false)
        XCTAssertFalse(canvas.isPencilLockActive(at: 25.1))
        canvas.handlePointerDown(at: CGPoint(x: 40, y: 40), isStylus: false, timestamp: 25.1)
        canvas.handlePointerDragged(at: CGPoint(x: 90, y: 40), isStylus: false, timestamp: 25.2)
        canvas.handlePointerUp(isStylus: false, timestamp: 25.3)
        XCTAssertTrue(canvas.hasStrokes)

        // 4. Strict Pencil / Stylus Only mode persists and ignores non-stylus input unconditionally
        canvas.clearAll(recordUndo: false)
        state.pencilOnlyMode = true
        let reloaded = SessionState(defaults: defaults)
        XCTAssertTrue(reloaded.pencilOnlyMode)

        canvas.handlePointerDown(at: CGPoint(x: 30, y: 30), isStylus: false, timestamp: 50.0)
        canvas.handlePointerDragged(at: CGPoint(x: 90, y: 30), isStylus: false, timestamp: 50.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 50.2)
        XCTAssertFalse(canvas.hasStrokes)

        canvas.handlePointerDown(at: CGPoint(x: 30, y: 30), isStylus: true, timestamp: 51.0)
        canvas.handlePointerDragged(at: CGPoint(x: 90, y: 30), isStylus: true, timestamp: 51.1)
        canvas.handlePointerUp(isStylus: true, timestamp: 51.2)
        XCTAssertTrue(canvas.hasStrokes)
    }

    @MainActor
    func testSidecarStylusToMouseDowngradeHandsOffActiveStrokeCleanly() {
        let suiteName = "com.demorig.tests.sidecar.downgrade.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.activeTool = .pen
        state.pencilOnlyMode = true // Even in strict Pencil Only mode, an already-started Pencil stroke should survive downgrade.

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900), state: state)

        // Reproduce exact Sidecar log sequence (lines 535-543):
        // Pencil starts stroke -> Sidecar mirrors same timestamp & ~0.2pt position as mouse(0) -> drags as mouse(0).
        canvas.handlePointerDown(at: CGPoint(x: 249.0, y: 506.8), isStylus: true, timestamp: 4446.677)
        canvas.handlePointerDragged(at: CGPoint(x: 246.0, y: 509.1), isStylus: true, timestamp: 4446.681)
        canvas.handlePointerDown(at: CGPoint(x: 249.0, y: 507.0), isStylus: false, timestamp: 4446.677)
        canvas.handlePointerDragged(at: CGPoint(x: 198.5, y: 546.0), isStylus: false, timestamp: 4446.769)
        canvas.handlePointerDragged(at: CGPoint(x: 320.0, y: 610.0), isStylus: false, timestamp: 4446.827)
        canvas.handlePointerUp(isStylus: false, timestamp: 4446.900)

        XCTAssertTrue(canvas.hasStrokes)
        XCTAssertTrue(canvas.canUndo)

        // After the handed-off stroke finishes, fresh non-stylus touches remain blocked by pencilOnlyMode.
        canvas.clearAll(recordUndo: false)
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 4450.0)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 100), isStylus: false, timestamp: 4450.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 4450.2)
        XCTAssertFalse(canvas.hasStrokes)

        // Mid-stroke Sidecar downgrade (lines 3517-3527): Pencil draws for ~0.9s, then Sidecar
        // switches to mouse(0) right at lastStylusPoint (0.5 pt away, 7 ms later).
        canvas.handlePointerDown(at: CGPoint(x: 414.4, y: 491.8), isStylus: true, timestamp: 5231.680)
        canvas.handlePointerDragged(at: CGPoint(x: 850.1, y: 438.6), isStylus: true, timestamp: 5232.563)
        canvas.handlePointerDragged(at: CGPoint(x: 850.5, y: 439.0), isStylus: false, timestamp: 5232.570)
        canvas.handlePointerDown(at: CGPoint(x: 846.0, y: 433.5), isStylus: false, timestamp: 5232.519)
        canvas.handlePointerDragged(at: CGPoint(x: 886.0, y: 566.5), isStylus: false, timestamp: 5232.854)
        canvas.handlePointerUp(isStylus: false, timestamp: 5233.000)
        XCTAssertTrue(canvas.hasStrokes)

        // Stray rightMouseDown during an active stylus stroke does not cut the stroke.
        canvas.clearAll(recordUndo: false)
        canvas.handlePointerDown(at: CGPoint(x: 300, y: 300), isStylus: true, timestamp: 6000.0)
        canvas.handlePointerDragged(at: CGPoint(x: 400, y: 300), isStylus: true, timestamp: 6000.1)
        canvas.handleSecondaryMouseDown()
        XCTAssertFalse(canvas.hasStrokes) // Still in-flight, not prematurely committed
        canvas.handlePointerDragged(at: CGPoint(x: 500, y: 300), isStylus: true, timestamp: 6000.2)
        canvas.handlePointerUp(isStylus: true, timestamp: 6000.3)
        XCTAssertTrue(canvas.hasStrokes)

        // Stale stylus stroke (Sidecar dropped tabletPoint mouseUp) auto-commits when non-stylus
        // mouseUp arrives after > 1.0s of stylus silence.
        canvas.clearAll(recordUndo: false)
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 200), isStylus: true, timestamp: 7000.0)
        canvas.handlePointerDragged(at: CGPoint(x: 260, y: 200), isStylus: true, timestamp: 7000.1)
        canvas.handlePointerDown(at: CGPoint(x: 800, y: 800), isStylus: false, timestamp: 7000.2)
        canvas.handlePointerUp(isStylus: false, timestamp: 7002.0) // 1.9s after last stylus event
        XCTAssertTrue(canvas.hasStrokes)
    }

    @MainActor
    func testFocusToolRespectsShortStylusLockWithoutFreezingMouseCursor() {
        let suiteName = "com.demorig.tests.focus.pencillock.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.activeTool = .focus
        state.isOverlayVisible = true

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900), state: state)

        // Normal mouse/trackpad hover works immediately (even when Pencil Only Mode is enabled for drawing)
        state.pencilOnlyMode = true
        XCTAssertTrue(canvas.shouldAcceptFocusHoverOrScroll(isStylus: false, at: 5260.000))

        // Stylus moves Focus -> brief stylus lock (0.35s) blocks stray palm/finger hover/scroll/touches
        canvas.handlePointerDown(at: CGPoint(x: 844.1, y: 520.7), isStylus: true, timestamp: 5263.270)
        canvas.handlePointerDragged(at: CGPoint(x: 990.4, y: 711.3), isStylus: true, timestamp: 5265.495)
        XCTAssertFalse(canvas.shouldAcceptFocusHoverOrScroll(isStylus: false, at: 5265.511))

        // Palm mouseUp during active Focus stylus drag is ignored cleanly
        canvas.handlePointerUp(isStylus: false, timestamp: 5265.553)
        XCTAssertFalse(canvas.shouldAcceptFocusHoverOrScroll(isStylus: false, at: 5265.600))

        // Once 0.35s elapses without stylus events, mouse/trackpad immediately moves Focus again
        // (even if Sidecar dropped the stylus mouseUp and even with Pencil Only Mode enabled).
        XCTAssertTrue(canvas.shouldAcceptFocusHoverOrScroll(isStylus: false, at: 5265.900))
    }

    @MainActor
    func testDiagnosticLoggingTogglePersistsAndWritesStructuredLogsOnlyWhenEnabled() throws {
        let suiteName = "com.demorig.tests.diag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        XCTAssertFalse(state.diagnosticLoggingEnabled)

        state.diagnosticLoggingEnabled = true
        let reloaded = SessionState(defaults: defaults)
        XCTAssertTrue(reloaded.diagnosticLoggingEnabled)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DemoRigDiagTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logger = DiagnosticLogger(logDirectoryURL: tempDir)

        // When disabled, log() does not evaluate autoclosure or create a file.
        var evaluatedWhileDisabled = false
        logger.log("test", "ignored", details: {
            evaluatedWhileDisabled = true
            return "should-not-write"
        }())
        logger.flush()
        XCTAssertFalse(evaluatedWhileDisabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logger.logFileURL.path))

        // Enabling writes session header + subsequent log entries.
        logger.setEnabled(true, state: state, installEventMonitors: false)
        logger.log("canvas", "rejectPointer", details: "reason=pencilLock")
        logger.setEnabled(false, state: state, installEventMonitors: false)
        logger.flush()

        let contents = try String(contentsOf: logger.logFileURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("[session] start"))
        XCTAssertTrue(contents.contains("[canvas] rejectPointer reason=pencilLock"))
        XCTAssertTrue(contents.contains("[session] stop"))

        // Clear removes the log file cleanly.
        logger.clearLog()
        logger.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: logger.logFileURL.path))
    }

    @MainActor
    func testDiagnosticLoggerSafelyFormatsMouseAndKeyNSEvents() {
        if let mouseEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 120, y: 240),
            modifierFlags: [.shift],
            timestamp: 42.5,
            windowNumber: 7,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 0.75
        ) {
            let formatted = DiagnosticLogger.formatNSEvent(mouseEvent)
            XCTAssertTrue(formatted.contains("ts=42.500"))
            XCTAssertTrue(formatted.contains("clicks=1"))
            XCTAssertTrue(formatted.contains("p=0.75"))
            XCTAssertTrue(formatted.contains("mods=S"))
        }

        if let keyEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 43.0,
            windowNumber: 7,
            context: nil,
            characters: "f",
            charactersIgnoringModifiers: "f",
            isARepeat: false,
            keyCode: 3
        ) {
            let formatted = DiagnosticLogger.formatNSEvent(keyEvent)
            XCTAssertTrue(formatted.contains("keyCode=3"))
            XCTAssertTrue(formatted.contains("mods=M"))
            XCTAssertFalse(formatted.contains("sub="))
        }
    }

    @MainActor
    func testStylusHoverInPenModeArmsPencilLockAndRejectsPalmStroke() {
        let suiteName = "com.demorig.tests.hoverlock.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.selectTool(.pen)
        state.pencilOnlyMode = false

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state)

        // Apple Pencil hovers over iPad (Sidecar delivers mouseMoved with tabletProximity/tabletPoint)
        canvas.handlePointerMoved(at: CGPoint(x: 300, y: 300), isStylus: true, timestamp: 100.0)
        XCTAssertTrue(canvas.isPencilLockActive(at: 100.05))

        // Palm/skin lands 50ms later as a non-stylus mouseDown/mouseDragged -> must be rejected
        canvas.handlePointerDown(at: CGPoint(x: 520, y: 200), isStylus: false, timestamp: 100.05)
        canvas.handlePointerDragged(at: CGPoint(x: 540, y: 210), isStylus: false, timestamp: 100.08)
        canvas.handlePointerUp(isStylus: false, timestamp: 100.10)
        XCTAssertFalse(canvas.hasStrokes, "Palm touch right after Apple Pencil hover should not draw")

        // Apple Pencil tip touches down -> must draw normally
        canvas.handlePointerDown(at: CGPoint(x: 300, y: 300), isStylus: true, timestamp: 100.12)
        canvas.handlePointerDragged(at: CGPoint(x: 340, y: 320), isStylus: true, timestamp: 100.15)
        canvas.handlePointerUp(isStylus: true, timestamp: 100.18)
        XCTAssertTrue(canvas.hasStrokes)
    }

    @MainActor
    func testFocusSpotlightSurvivesTransientSidecarMouseExited() {
        let suiteName = "com.demorig.tests.focusexit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.selectTool(.focus)

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state)

        // Apple Pencil hovers in Focus mode -> spotlight turns on
        canvas.handlePointerMoved(at: CGPoint(x: 250, y: 250), isStylus: true, timestamp: 200.0)
        XCTAssertTrue(canvas.isFocusSpotlightVisible)

        // Transient Sidecar skin-touch mouseExited on single display -> must NOT disable Focus
        canvas.handlePointerExited(cursorScreenPoint: NSPoint(x: 0, y: 500), timestamp: 201.0, screenCount: 1)
        XCTAssertTrue(canvas.isFocusSpotlightVisible, "Single-display transient mouseExited should never disable Focus")

        // Multi-display Sidecar skin-touch mouseExited right after Pencil hover -> ignored by stylus lock
        canvas.handlePointerMoved(at: CGPoint(x: 260, y: 250), isStylus: true, timestamp: 202.0)
        canvas.handlePointerExited(cursorScreenPoint: NSPoint(x: -50, y: 500), timestamp: 202.1, screenCount: 2)
        XCTAssertTrue(canvas.isFocusSpotlightVisible, "Palm-induced mouseExited during Pencil hover lock should not disable Focus")
    }

    @MainActor
    func testPerDisplayPencilOnlyIsolatesSidecarFromMacDisplay() {
        let suiteName = "com.demorig.tests.perdisplaypencil.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.selectTool(.pen)
        state.setPencilOnly(true, for: "ipad-sidecar-uuid")

        let ipadCanvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state, displayPersistentID: "ipad-sidecar-uuid")
        let macCanvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state, displayPersistentID: "macbook-uuid")

        // Non-stylus touch on iPad is rejected forever
        ipadCanvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 10.0)
        ipadCanvas.handlePointerDragged(at: CGPoint(x: 140, y: 120), isStylus: false, timestamp: 10.05)
        ipadCanvas.handlePointerUp(isStylus: false, timestamp: 10.10)
        XCTAssertFalse(ipadCanvas.hasStrokes)

        // MacBook trackpad still draws normally on the Mac display
        macCanvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 10.0)
        macCanvas.handlePointerDragged(at: CGPoint(x: 140, y: 120), isStylus: false, timestamp: 10.05)
        macCanvas.handlePointerUp(isStylus: false, timestamp: 10.10)
        XCTAssertTrue(macCanvas.hasStrokes)

        // Persistence check
        let reloaded = SessionState(defaults: defaults)
        XCTAssertTrue(reloaded.isPencilOnly(for: "ipad-sidecar-uuid"))
        XCTAssertFalse(reloaded.isPencilOnly(for: "macbook-uuid"))
    }

    @MainActor
    func testStickyPencilLockSurvivesLongLiftOutsideHoverAndUnlocksOnSmoothMouseGlide() {
        let suiteName = "com.demorig.tests.stickylock.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.selectTool(.pen)
        state.pencilOnlyMode = false

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state, displayPersistentID: "ipad-sidecar-uuid")

        // User writes/hovers with Apple Pencil at t=100
        canvas.handlePointerMoved(at: CGPoint(x: 200, y: 200), isStylus: true, timestamp: 100.0)
        XCTAssertTrue(canvas.isStickyPencilLockEngaged)

        // User lifts Pencil far outside hover for 15 seconds while palm rests & shifts on iPad
        XCTAssertTrue(canvas.isPencilLockActive(at: 115.0))
        canvas.handlePointerDown(at: CGPoint(x: 500, y: 180), isStylus: false, timestamp: 115.0)
        canvas.handlePointerDragged(at: CGPoint(x: 520, y: 185), isStylus: false, timestamp: 115.05)
        canvas.handlePointerUp(isStylus: false, timestamp: 115.10)
        XCTAssertFalse(canvas.hasStrokes, "Resting/shifting palm after long Pencil lift must stay rejected")

        // User intentionally glides Mac trackpad/mouse smoothly across the canvas -> unlocks sticky lock
        canvas.handlePointerMoved(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 116.00)
        canvas.handlePointerMoved(at: CGPoint(x: 118, y: 105), isStylus: false, timestamp: 116.02)
        canvas.handlePointerMoved(at: CGPoint(x: 136, y: 110), isStylus: false, timestamp: 116.04)
        canvas.handlePointerMoved(at: CGPoint(x: 156, y: 115), isStylus: false, timestamp: 116.06)
        XCTAssertFalse(canvas.isStickyPencilLockEngaged)
        XCTAssertFalse(canvas.isPencilLockActive(at: 116.10))

        // Now Mac mouse drawing works normally
        canvas.handlePointerDown(at: CGPoint(x: 156, y: 115), isStylus: false, timestamp: 116.10)
        canvas.handlePointerDragged(at: CGPoint(x: 190, y: 130), isStylus: false, timestamp: 116.15)
        canvas.handlePointerUp(isStylus: false, timestamp: 116.20)
        XCTAssertTrue(canvas.hasStrokes)
    }

    @MainActor
    func testFocusIgnoresSidecarPalmTapMouseMovedTeleports() async throws {
        let suiteName = "com.demorig.tests.focus.palmteleport.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.selectTool(.focus)

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720), state: state, displayPersistentID: "ipad-sidecar")
        canvas.layoutSubtreeIfNeeded()

        // Apple Pencil places Focus at (620, 290)
        canvas.handlePointerMoved(at: CGPoint(x: 620, y: 290), isStylus: true, timestamp: 100.0)
        let originalFrame = canvas.currentFocusTileFrame
        XCTAssertEqual(originalFrame.midX, 620, accuracy: 1.0)
        XCTAssertEqual(originalFrame.midY, 290, accuracy: 1.0)

        // 10s later, Sidecar palm tap sends mouseMoved(527, 191) -> leftMouseDown -> leftMouseUp -> mouseMoved(562, 406)
        canvas.handlePointerMoved(at: CGPoint(x: 527.5, y: 191.5), isStylus: false, timestamp: 110.0)
        canvas.handlePointerDown(at: CGPoint(x: 527.5, y: 191.5), isStylus: false, timestamp: 110.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 110.0)
        canvas.handlePointerMoved(at: CGPoint(x: 562.0, y: 406.0), isStylus: false, timestamp: 110.001)
        try await Task.sleep(for: .milliseconds(30))

        // Focus must NOT jump/flicker to the palm touch
        XCTAssertEqual(canvas.currentFocusTileFrame.midX, 620, accuracy: 1.0)
        XCTAssertEqual(canvas.currentFocusTileFrame.midY, 290, accuracy: 1.0)

        // Genuine smooth Mac mouse glide (3+ continuous small steps) DOES move Focus
        canvas.handlePointerMoved(at: CGPoint(x: 300, y: 300), isStylus: false, timestamp: 112.00)
        canvas.handlePointerMoved(at: CGPoint(x: 315, y: 305), isStylus: false, timestamp: 112.02)
        canvas.handlePointerMoved(at: CGPoint(x: 330, y: 310), isStylus: false, timestamp: 112.04)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(canvas.currentFocusTileFrame.midX, 330, accuracy: 1.0)
        XCTAssertEqual(canvas.currentFocusTileFrame.midY, 310, accuracy: 1.0)
    }

    @MainActor
    func testDroppedMouseUpWatchdogAutoCommitsStalledSharpieStroke() async throws {
        let suiteName = "com.demorig.tests.droppedmouseup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.selectTool(.sharpie)
        state.sharpiePersistent = true

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720), state: state)
        canvas.droppedMouseUpWatchdogInterval = 0.05

        // Active Apple Pencil Sharpie stroke hit by Sidecar palm collision, then mouseUp is dropped
        canvas.handlePointerDown(at: CGPoint(x: 564, y: 259), isStylus: true, timestamp: 200.0)
        canvas.handlePointerDragged(at: CGPoint(x: 590, y: 300), isStylus: true, timestamp: 200.05)
        canvas.handlePointerDown(at: CGPoint(x: 595, y: 290), isStylus: false, timestamp: 200.06)
        XCTAssertFalse(canvas.hasStrokes, "Stroke should still be in-flight immediately after palm collision")

        // Watchdog commits automatically after 0.05s without waiting 3-5s for palm lift
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(canvas.hasStrokes, "Watchdog should auto-commit stalled Sharpie stroke when Sidecar drops mouseUp")
    }

    @MainActor
    func testScreenAndWhiteboardSurfacesAreIsolatedAndWhiteboardPansInfinitely() {
        let suiteName = "com.demorig.tests.boardpan.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.selectTool(.pen)
        state.boardMode = .transparent

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        // 1. Draw a stroke on Transparent screen overlay
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 100), isStylus: false, timestamp: 1.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.2)
        XCTAssertEqual(canvas.screenStrokeCount, 1)
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertTrue(canvas.hasStrokes)

        // Panning in transparent screen mode is a no-op
        canvas.panBoard(by: CGPoint(x: 250, y: -150))
        XCTAssertEqual(canvas.boardPanOffset, .zero)

        // 2. Switch to Whiteboard — starts with its own clean canvas
        state.boardMode = .whiteboard
        canvas.syncBoardMode()
        XCTAssertFalse(canvas.hasStrokes)
        XCTAssertFalse(canvas.canUndo)
        XCTAssertEqual(canvas.screenStrokeCount, 1)

        // 3. Pan the infinite whiteboard far away and draw a stroke in panned world space
        canvas.panBoard(by: CGPoint(x: -1500, y: 900))
        XCTAssertEqual(canvas.boardPanOffset, CGPoint(x: -1500, y: 900))

        canvas.handlePointerDown(at: CGPoint(x: 300, y: 300), isStylus: false, timestamp: 2.0)
        canvas.handlePointerDragged(at: CGPoint(x: 420, y: 300), isStylus: false, timestamp: 2.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.2)
        XCTAssertEqual(canvas.boardStrokeCount, 1)
        XCTAssertEqual(canvas.screenStrokeCount, 1)

        // 4. Erase that stroke at the same view coordinates while panned (verifies world-space hit-test)
        state.selectTool(.eraser)
        canvas.handlePointerDown(at: CGPoint(x: 360, y: 300), isStylus: false, timestamp: 3.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.1)
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertEqual(canvas.screenStrokeCount, 1)

        // Undo restores the whiteboard stroke without affecting the screen surface
        canvas.undo()
        XCTAssertEqual(canvas.boardStrokeCount, 1)

        // Clearing the whiteboard does NOT clear screen annotations
        canvas.clearAll(recordUndo: true)
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertEqual(canvas.screenStrokeCount, 1)

        // Reset pan returns to origin
        canvas.resetBoardPan()
        XCTAssertEqual(canvas.boardPanOffset, .zero)

        // 5. Returning to Transparent screen mode restores screen strokes intact
        state.boardMode = .transparent
        canvas.syncBoardMode()
        XCTAssertTrue(canvas.hasStrokes)
        XCTAssertEqual(canvas.screenStrokeCount, 1)
    }

    @MainActor
    func testWhiteboardSurvivesAutoClearOnHideAndExportsValidVectorPDF() {
        let suiteName = "com.demorig.tests.boardpdf.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.autoClearOnHide = true
        state.selectTool(.pen)

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        // Draw on Screen surface
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 180, y: 120), isStylus: false, timestamp: 1.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.2)
        XCTAssertEqual(canvas.screenStrokeCount, 1)

        // Draw on Whiteboard surface (after panning)
        state.boardMode = .whiteboard
        canvas.syncBoardMode()
        canvas.panBoard(by: CGPoint(x: -400, y: 250))
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 200), isStylus: false, timestamp: 2.0)
        canvas.handlePointerDragged(at: CGPoint(x: 340, y: 260), isStylus: false, timestamp: 2.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.2)
        XCTAssertEqual(canvas.boardStrokeCount, 1)

        // Hiding overlay with autoClear=true clears screen strokes ONLY; whiteboard strokes & pan survive
        canvas.prepareForHide(autoClear: true)
        XCTAssertEqual(canvas.screenStrokeCount, 0)
        XCTAssertEqual(canvas.boardStrokeCount, 1)
        XCTAssertEqual(canvas.boardPanOffset, CGPoint(x: -400, y: 250))

        // Export whiteboard strokes to Tissue Box .wb JSON format
        let wbData = WhiteboardWBExporter.exportWBData(strokes: canvas.boardStrokes)
        XCTAssertNotNil(wbData)
        if let wbData {
            let decoded = try? JSONDecoder().decode(WhiteboardWBExporter.WBDocument.self, from: wbData)
            XCTAssertNotNil(decoded)
            XCTAssertEqual(decoded?.strokes.count, 1)
            XCTAssertEqual(decoded?.placedImages.count, 0)
            XCTAssertEqual(decoded?.fills.count, 0)
            XCTAssertEqual(decoded?.scenes.count, 0)
            XCTAssertEqual(decoded?.shapes.count, 0)
            XCTAssertEqual(decoded?.textLabels.count, 0)
            if let firstStroke = decoded?.strokes.first {
                XCTAssertEqual(firstStroke.presetIndex, 0)
                XCTAssertFalse(firstStroke.isEraser)
                XCTAssertFalse(firstStroke.isSharpie)
                // Y-up (200 -> 260) flips to Y-down in Tissue Box coordinates (first point y > last point y)
                XCTAssertGreaterThan(firstStroke.points.first?.y ?? 0, firstStroke.points.last?.y ?? 0)
                // Origin normalized cleanly to margin (100, 100) even after panning to (-400, 250)
                XCTAssertEqual(firstStroke.points.map(\.x).min() ?? 0, WhiteboardWBExporter.originMargin, accuracy: 0.01)
                XCTAssertEqual(firstStroke.points.map(\.y).min() ?? 0, WhiteboardWBExporter.originMargin, accuracy: 0.01)
            }
        }

        // Explicit clearBoard clears whiteboard and resets pan
        canvas.clearBoard(recordUndo: false)
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertEqual(canvas.boardPanOffset, .zero)
    }

    @MainActor
    func testCustomizableBoardPenPalettePersistsIndependentlyFromScreenPenColor() {
        let suiteName = "com.demorig.tests.boardpalette.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        let initialCount = state.lightBoardPalette.count
        XCTAssertEqual(initialCount, BoardPaletteColor.defaultLightPalette.count)
        XCTAssertEqual(state.darkBoardPalette.count, BoardPaletteColor.defaultDarkPalette.count)

        // Light and Dark whiteboard backgrounds have distinct Tissue-Box–inspired default palettes
        state.boardMode = .whiteboard
        let lightFirst = state.activeBoardPenColor
        state.boardMode = .blackboard
        let darkFirst = state.activeBoardPenColor
        XCTAssertNotEqual(lightFirst.name, darkFirst.name)
        XCTAssertLessThan(lightFirst.red, 0.2, "Light board default ink should be dark")
        XCTAssertGreaterThan(darkFirst.red, 0.9, "Dark board default ink should be bright chalk white")

        // Customize light palette and select number keys independently per mode
        state.penColor = .red
        state.boardMode = .whiteboard
        XCTAssertTrue(state.selectColor(numberKey: 2))
        XCTAssertEqual(state.selectedBoardPaletteIndex, 1)
        XCTAssertEqual(state.penColor, .red, "Selecting a whiteboard palette color must not mutate screen penColor")

        // Remove last light swatch, add a custom swatch, verify dark palette stays untouched
        state.removeBoardPaletteColor(at: state.boardPalette.count - 1)
        XCTAssertEqual(state.lightBoardPalette.count, initialCount - 1)
        XCTAssertEqual(state.darkBoardPalette.count, BoardPaletteColor.defaultDarkPalette.count)

        state.addBoardPaletteColor(Color(red: 0.2, green: 0.7, blue: 0.8), name: "Ocean")
        XCTAssertEqual(state.lightBoardPalette.count, initialCount)
        XCTAssertEqual(state.activeBoardPenColor.name, "Ocean")

        let reloaded = SessionState(defaults: defaults)
        reloaded.boardMode = .whiteboard
        XCTAssertEqual(reloaded.lightBoardPalette.count, initialCount)
        XCTAssertEqual(reloaded.activeBoardPenColor.name, "Ocean")

        reloaded.resetBoardPalette(for: .whiteboard)
        XCTAssertEqual(reloaded.selectedBoardPaletteIndex, 0)
        XCTAssertEqual(reloaded.activeBoardPenColor.name, BoardPaletteColor.defaultLightPalette[0].name)
    }

    @MainActor
    func testSelectionToolMovesDeletesWithUndoAndAutoSavesWBToDirectory() {
        let suiteName = "com.demorig.tests.selectandautosave.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DemoRigWB-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard
        state.boardPattern = .ruled
        state.whiteboardAutoSaveEnabled = true
        state.whiteboardSaveDirectoryPath = tempDir.path

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        // Draw a stroke on Whiteboard
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 100), isStylus: false, timestamp: 1.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.2)
        XCTAssertEqual(canvas.boardStrokeCount, 1)
        let originalMinX = canvas.boardStrokes[0].boundingBox.minX

        // Marquee-select the stroke
        state.selectTool(.select)
        canvas.handlePointerDown(at: CGPoint(x: 80, y: 80), isStylus: false, timestamp: 2.0)
        canvas.handlePointerDragged(at: CGPoint(x: 220, y: 120), isStylus: false, timestamp: 2.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.2)
        XCTAssertTrue(canvas.hasSelection)
        XCTAssertEqual(canvas.selectedStrokeIDs.count, 1)

        // Drag inside selection box to move stroke by (+150, +60)
        canvas.handlePointerDown(at: CGPoint(x: 150, y: 100), isStylus: false, timestamp: 3.0)
        canvas.handlePointerDragged(at: CGPoint(x: 300, y: 160), isStylus: false, timestamp: 3.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.2)
        XCTAssertEqual(canvas.boardStrokes[0].boundingBox.minX, originalMinX + 150, accuracy: 0.5)

        // Undo reverses the move cleanly
        canvas.undo()
        XCTAssertEqual(canvas.boardStrokes[0].boundingBox.minX, originalMinX, accuracy: 0.5)

        // Write .wb file into configured directory
        let outURL = tempDir.appendingPathComponent("session-test.wb")
        XCTAssertTrue(WhiteboardWBExporter.writeWBFile(strokes: canvas.boardStrokes, to: outURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))

        // Delete selected strokes removes only selected strokes and supports Undo
        XCTAssertTrue(canvas.deleteSelectedStrokes())
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertFalse(canvas.hasSelection)

        canvas.undo()
        XCTAssertEqual(canvas.boardStrokeCount, 1)

        // Reload SessionState verifies boardPattern and save directory persist
        let reloaded = SessionState(defaults: defaults)
        XCTAssertEqual(reloaded.boardPattern, .ruled)
        XCTAssertEqual(reloaded.resolvedWhiteboardSaveDirectoryURL.path, tempDir.path)

        // Default whiteboard directory is ~/Movies/DemoRig/whiteboards and default filename is <yyyy-MM-dd-HHmmss>.wb
        let expectedDefaultDir = (FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true))
            .appendingPathComponent("DemoRig/whiteboards", isDirectory: true)
        XCTAssertEqual(SessionState.defaultWhiteboardSaveDirectoryURL.path, expectedDefaultDir.path)
        XCTAssertTrue(SessionState.defaultWhiteboardSaveDirectoryURL.path.hasSuffix("/Movies/DemoRig/whiteboards"))

        let sampleFileName = WhiteboardWBExporter.defaultFileName()
        XCTAssertTrue(sampleFileName.hasSuffix(".wb"))
        XCTAssertEqual(sampleFileName.count, "yyyy-MM-dd-HHmmss.wb".count)
    }

    @MainActor
    func testFloodFillFillsClosedShapeRejectsOpenShapeAndSupportsUndoAndEraser() async {
        let suiteName = "com.demorig.tests.floodfill.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        // Draw a closed square from (200, 200) to (360, 360)
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 200), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 360, y: 200), isStylus: false, timestamp: 1.05)
        canvas.handlePointerDragged(at: CGPoint(x: 360, y: 360), isStylus: false, timestamp: 1.10)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 360), isStylus: false, timestamp: 1.15)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 200), isStylus: false, timestamp: 1.20)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.25)
        XCTAssertEqual(canvas.boardStrokeCount, 1)

        // Tap inside the closed square with Fill tool using custom opacity
        state.fillOpacity = 0.40
        state.selectTool(.fill)
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.05)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 1, "Flood fill should fill a closed shape")
        XCTAssertFalse(canvas.boardFills[0].contours.isEmpty)
        XCTAssertEqual(canvas.boardFills[0].opacity, 0.40, accuracy: 0.001)

        // Tap outside the square (open space) — bleed guard should reject
        canvas.handlePointerDown(at: CGPoint(x: 50, y: 50), isStylus: false, timestamp: 3.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.05)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 1, "Flood fill must reject unbounded open regions")

        // Undo & Redo for fill
        canvas.undo()
        XCTAssertEqual(canvas.boardFillCount, 0)
        canvas.redo()
        XCTAssertEqual(canvas.boardFillCount, 1)

        // Eraser removes fill when tapping inside it (away from border stroke)
        state.selectTool(.eraser)
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 4.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.05)
        XCTAssertEqual(canvas.boardFillCount, 0)
        XCTAssertEqual(canvas.boardStrokeCount, 1, "Erasing interior fill should leave border stroke intact")

        // Undo restores erased fill
        canvas.undo()
        XCTAssertEqual(canvas.boardFillCount, 1)
    }

    @MainActor
    func testScenesCaptureNavigateAndExportFillsAndScenesToWB() async {
        let suiteName = "com.demorig.tests.sceneswb.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        // Draw a closed triangle and flood-fill it
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 400, y: 300), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 540, y: 300), isStylus: false, timestamp: 1.05)
        canvas.handlePointerDragged(at: CGPoint(x: 470, y: 440), isStylus: false, timestamp: 1.10)
        canvas.handlePointerDragged(at: CGPoint(x: 400, y: 300), isStylus: false, timestamp: 1.15)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.20)

        state.selectTool(.fill)
        canvas.handlePointerDown(at: CGPoint(x: 470, y: 350), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.05)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 1)

        // Pan whiteboard and capture scene
        canvas.panBoard(by: CGPoint(x: -300, y: 180))
        let capturedCenter = canvas.currentBoardWorldCenter
        let scene = BoardScene(name: "Scene 1", centerX: capturedCenter.x, centerY: capturedCenter.y)

        // Pan elsewhere and navigate back to captured scene
        canvas.panBoard(by: CGPoint(x: 900, y: -600))
        XCTAssertNotEqual(canvas.currentBoardWorldCenter.x, capturedCenter.x)
        canvas.centerBoard(on: CGPoint(x: scene.centerX, y: scene.centerY))
        XCTAssertEqual(canvas.currentBoardWorldCenter.x, capturedCenter.x, accuracy: 0.5)
        XCTAssertEqual(canvas.currentBoardWorldCenter.y, capturedCenter.y, accuracy: 0.5)

        // Export strokes + fills + scenes to Tissue Box .wb format
        let wbData = WhiteboardWBExporter.exportWBData(
            strokes: canvas.boardStrokes,
            fills: canvas.boardFills,
            scenes: [scene]
        )
        XCTAssertNotNil(wbData)
        if let wbData {
            let decoded = try? JSONDecoder().decode(WhiteboardWBExporter.WBDocument.self, from: wbData)
            XCTAssertNotNil(decoded)
            XCTAssertEqual(decoded?.strokes.count, 1)
            XCTAssertEqual(decoded?.fills.count, 1)
            XCTAssertEqual(decoded?.fills.first?.presetIndex, 0)
            XCTAssertFalse(decoded?.fills.first?.contours.isEmpty ?? true)
            XCTAssertEqual(decoded?.scenes.count, 1)
            XCTAssertEqual(decoded?.scenes.first?.name, "Scene 1")
            XCTAssertEqual(decoded?.scenes.first?.scale, 1.0)
        }
    }

    @MainActor
    func testPenWidthsTissueBoxShortcutsAndFocusDisabledOnWhiteboard() {
        let suiteName = "com.demorig.tests.widthsAndShortcuts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(PenWidth.thin.points, 1.5)
        XCTAssertEqual(PenWidth.medium.points, 2.0)
        XCTAssertEqual(PenWidth.thick.points, 3.0)

        let state = SessionState(defaults: defaults)
        XCTAssertEqual(state.shortcut(for: .fill).displayString, "F")
        XCTAssertEqual(state.shortcut(for: .focus).displayString, "⇧F")
        XCTAssertEqual(state.shortcut(for: .select).displayString, "⇧S")
        XCTAssertEqual(state.shortcut(for: .cycleBoardPattern).displayString, "B")
        XCTAssertEqual(state.shortcut(for: .captureScene).displayString, "⇧X")

        // Focus works in transparent mode, exits when switching to whiteboard, and cannot be enabled on whiteboard
        state.selectTool(.focus)
        XCTAssertEqual(state.activeTool, .focus)
        state.setBoardMode(.whiteboard)
        XCTAssertNotEqual(state.activeTool, .focus)
        state.toggleFocus()
        XCTAssertNotEqual(state.activeTool, .focus)
        state.selectTool(.focus)
        XCTAssertNotEqual(state.activeTool, .focus)
    }

    @MainActor
    func testSelectionToolSelectsMovesAndDeletesPenSharpieAndFillTogether() async {
        let suiteName = "com.demorig.tests.selectallelements.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard
        state.sharpiePersistent = true

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        // 1. Draw a closed pen square from (200, 200) to (340, 340)
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 200), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 340, y: 200), isStylus: false, timestamp: 1.05)
        canvas.handlePointerDragged(at: CGPoint(x: 340, y: 340), isStylus: false, timestamp: 1.10)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 340), isStylus: false, timestamp: 1.15)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 200), isStylus: false, timestamp: 1.20)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.25)

        // 2. Flood-fill inside the pen square
        state.selectTool(.fill)
        canvas.handlePointerDown(at: CGPoint(x: 270, y: 270), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.05)
        await canvas.flushPendingFloodFills()

        // 3. Draw a persistent sharpie stroke across the square
        state.selectTool(.sharpie)
        canvas.handlePointerDown(at: CGPoint(x: 220, y: 270), isStylus: false, timestamp: 3.0)
        canvas.handlePointerDragged(at: CGPoint(x: 320, y: 270), isStylus: false, timestamp: 3.05)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.10)

        XCTAssertEqual(canvas.boardStrokeCount, 2, "Expected 1 pen stroke + 1 sharpie stroke")
        XCTAssertEqual(canvas.boardFillCount, 1, "Expected 1 flood fill")

        let origPenMinX = canvas.boardStrokes[0].boundingBox.minX
        let origSharpieMinX = canvas.boardStrokes[1].boundingBox.minX
        let origFillMinX = canvas.boardFills[0].boundingBox.minX

        // 4. Marquee-select the entire region covering pen, sharpie, and fill
        state.selectTool(.select)
        canvas.handlePointerDown(at: CGPoint(x: 180, y: 180), isStylus: false, timestamp: 4.0)
        canvas.handlePointerDragged(at: CGPoint(x: 360, y: 360), isStylus: false, timestamp: 4.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.2)

        XCTAssertTrue(canvas.hasSelection)
        XCTAssertEqual(canvas.selectedStrokeIDs.count, 2, "Both pen and sharpie strokes should be selected")
        XCTAssertEqual(canvas.selectedFillIDs.count, 1, "Fill inside the selection region should also be selected")

        // 5. Drag selection by (+120, +80) — pen, sharpie, AND fill must all move together
        canvas.handlePointerDown(at: CGPoint(x: 270, y: 270), isStylus: false, timestamp: 5.0)
        canvas.handlePointerDragged(at: CGPoint(x: 390, y: 350), isStylus: false, timestamp: 5.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 5.2)

        XCTAssertEqual(canvas.boardStrokes[0].boundingBox.minX, origPenMinX + 120, accuracy: 0.5)
        XCTAssertEqual(canvas.boardStrokes[1].boundingBox.minX, origSharpieMinX + 120, accuracy: 0.5)
        XCTAssertEqual(canvas.boardFills[0].boundingBox.minX, origFillMinX + 120, accuracy: 0.5)

        // 6. Single Undo moves pen, sharpie, AND fill back together
        canvas.undo()
        XCTAssertEqual(canvas.boardStrokes[0].boundingBox.minX, origPenMinX, accuracy: 0.5)
        XCTAssertEqual(canvas.boardStrokes[1].boundingBox.minX, origSharpieMinX, accuracy: 0.5)
        XCTAssertEqual(canvas.boardFills[0].boundingBox.minX, origFillMinX, accuracy: 0.5)

        // 7. Delete removes pen, sharpie, AND fill together, and Undo restores all three
        XCTAssertTrue(canvas.deleteSelectedStrokes())
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertEqual(canvas.boardFillCount, 0)
        XCTAssertFalse(canvas.hasSelection)

        canvas.undo()
        XCTAssertEqual(canvas.boardStrokeCount, 2)
        XCTAssertEqual(canvas.boardFillCount, 1)
    }

    @MainActor
    func testFillSubToolbarCyclesOpacityGapClosingAndReplaceVsBlendModes() async {
        let suiteName = "com.demorig.tests.filloptions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard

        // Opacity cycles 25% -> 50% -> 75% -> 100% -> 25%
        XCTAssertEqual(state.fillOpacity, 0.25, accuracy: 0.001)
        state.cycleFillOpacity()
        XCTAssertEqual(state.fillOpacity, 0.50, accuracy: 0.001)
        state.cycleFillOpacity()
        XCTAssertEqual(state.fillOpacity, 0.75, accuracy: 0.001)
        state.cycleFillOpacity()
        XCTAssertEqual(state.fillOpacity, 1.0, accuracy: 0.001)
        state.cycleFillOpacity()
        XCTAssertEqual(state.fillOpacity, 0.25, accuracy: 0.001)

        // Gap closing cycles Auto (2.5) -> Wide (5.0) -> Strict (0.0) -> Auto (2.5)
        XCTAssertEqual(state.fillGapTolerance, 2.5, accuracy: 0.01)
        state.cycleFillGapTolerance()
        XCTAssertEqual(state.fillGapTolerance, 5.0, accuracy: 0.01)
        state.cycleFillGapTolerance()
        XCTAssertEqual(state.fillGapTolerance, 0.0, accuracy: 0.01)
        state.cycleFillGapTolerance()
        XCTAssertEqual(state.fillGapTolerance, 2.5, accuracy: 0.01)

        // Replace vs Blend mode behavior on canvas
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 200), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 360, y: 200), isStylus: false, timestamp: 1.05)
        canvas.handlePointerDragged(at: CGPoint(x: 360, y: 360), isStylus: false, timestamp: 1.10)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 360), isStylus: false, timestamp: 1.15)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 200), isStylus: false, timestamp: 1.20)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.25)

        // Fill twice in Replace mode -> still 1 fill (replaced cleanly), Undo restores original fill
        state.fillOverlapMode = .replace
        state.selectTool(.fill)
        state.fillOpacity = 0.25
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.05)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 1)

        state.fillOpacity = 0.75
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 2.5)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.55)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 1, "Replace mode must replace existing overlapping fill")
        XCTAssertEqual(canvas.boardFills[0].opacity, 0.75, accuracy: 0.001)

        canvas.undo()
        XCTAssertEqual(canvas.boardFillCount, 1)
        XCTAssertEqual(canvas.boardFills[0].opacity, 0.25, accuracy: 0.001, "Undo must restore replaced fill")

        // Fill again in Blend mode -> stacks to 2 fills
        state.fillOverlapMode = .blend
        state.fillOpacity = 0.50
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 3.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.05)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 2, "Blend mode must layer new fill on top of existing fill")
    }

    @MainActor
    func testTwoFingerBoardPanningWorksAfterApplePencilDrawingAndInPencilOnlyMode() {
        let suiteName = "com.demorig.tests.boardpan.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard
        state.pencilOnlyMode = true

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        // Draw a stroke with Apple Pencil (engages sticky Pencil Lock)
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 200), isStylus: true, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 280, y: 240), isStylus: true, timestamp: 1.05)

        // While actively mid-stroke, stray palm scroll is rejected
        XCTAssertFalse(canvas.handleBoardScroll(deltaX: 30, deltaY: -20, hasPreciseDeltas: true, timestamp: 1.06))
        XCTAssertEqual(canvas.boardPanOffset, .zero)

        canvas.handlePointerUp(isStylus: true, timestamp: 1.10)
        XCTAssertTrue(canvas.isStickyPencilLockEngaged)

        // Two-finger pan shortly after lifting Pencil (> 0.35s) must work even with sticky Pencil Lock & Pencil-Only mode
        XCTAssertTrue(canvas.handleBoardScroll(deltaX: 45, deltaY: -25, hasPreciseDeltas: true, timestamp: 1.60))
        XCTAssertEqual(canvas.boardPanOffset, CGPoint(x: 45, y: 25))
    }

    @MainActor
    func testActivePenLayerStaysAlignedWithCursorAfterPanningAndRelayout() {
        let suiteName = "com.demorig.tests.panrelayout.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        // Pan the whiteboard and trigger relayout (previously setting `.frame` on transformed layers
        // corrupted `position`, offsetting live strokes from the cursor).
        canvas.panBoard(by: CGPoint(x: -320, y: 180))
        canvas.layout()
        XCTAssertEqual(canvas.currentActivePenLayerFrame.origin.x, -320, accuracy: 0.5)
        XCTAssertEqual(canvas.currentActivePenLayerFrame.origin.y, 180, accuracy: 0.5)

        // Switching back to transparent screen mode must restore zero offset cleanly.
        state.boardMode = .transparent
        canvas.syncBoardMode()
        canvas.layout()
        XCTAssertEqual(canvas.currentActivePenLayerFrame.origin.x, 0, accuracy: 0.5)
        XCTAssertEqual(canvas.currentActivePenLayerFrame.origin.y, 0, accuracy: 0.5)
    }

    @MainActor
    func testDarkBoardWhitePenExportsAsTissueBoxPresetZeroWithBlackLightFallback() {
        let suiteName = "com.demorig.tests.darkwbexport.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .blackboard
        state.selectedBoardPaletteIndex = 0 // Chalk White on dark theme (Tissue Box preset 0)
        state.activeTool = .pen

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700), state: state)
        canvas.syncBoardMode()

        // 1. Draw in Chalk White on Blackboard (Dark)
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 240, y: 160), isStylus: false, timestamp: 1.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.2)

        // 2. Also draw a Sharpie stroke on Blackboard using preset 5 (Sky Blue / Cobalt)
        state.activeTool = .sharpie
        state.sharpiePersistent = true
        XCTAssertTrue(state.selectColor(numberKey: 6)) // index 5
        canvas.handlePointerDown(at: CGPoint(x: 120, y: 260), isStylus: false, timestamp: 2.0)
        canvas.handlePointerDragged(at: CGPoint(x: 280, y: 260), isStylus: false, timestamp: 2.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.2)

        // 3. Customize slot 8 to a non-Tissue-Box custom color and draw a stroke
        state.activeTool = .pen
        state.updateBoardPaletteColor(at: 8, color: Color(.sRGB, red: 0.42, green: 0.13, blue: 0.57, opacity: 1.0), for: .blackboard)
        state.selectedBoardPaletteIndex = 8
        canvas.handlePointerDown(at: CGPoint(x: 140, y: 360), isStylus: false, timestamp: 3.0)
        canvas.handlePointerDragged(at: CGPoint(x: 260, y: 360), isStylus: false, timestamp: 3.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.2)

        XCTAssertEqual(canvas.boardStrokeCount, 3)

        // Verify .wb export maps default Dark preset 0 (Chalk White) -> presetIndex 0 with Light Ink Black fallback
        let wbData = WhiteboardWBExporter.exportWBData(strokes: canvas.boardStrokes)
        XCTAssertNotNil(wbData)
        if let wbData, let decoded = try? JSONDecoder().decode(WhiteboardWBExporter.WBDocument.self, from: wbData) {
            XCTAssertEqual(decoded.strokes.count, 3)

            // Stroke 0: Chalk White -> Tissue Box presetIndex 0, light fallback Ink Black (0.05, 0.05, 0.05)
            let whitePen = decoded.strokes[0]
            XCTAssertEqual(whitePen.presetIndex, 0)
            XCTAssertFalse(whitePen.isSharpie)
            XCTAssertEqual(whitePen.color.r, 0.05, accuracy: 0.005)
            XCTAssertEqual(whitePen.color.g, 0.05, accuracy: 0.005)
            XCTAssertEqual(whitePen.color.b, 0.05, accuracy: 0.005)

            // Stroke 1: Sharpie preset 5 -> Tissue Box presetIndex 5, light fallback Cobalt
            let sharpie = decoded.strokes[1]
            XCTAssertEqual(sharpie.presetIndex, 5)
            XCTAssertTrue(sharpie.isSharpie)
            XCTAssertEqual(sharpie.color.r, 0.2547, accuracy: 0.005)
            XCTAssertEqual(sharpie.color.g, 0.5019, accuracy: 0.005)
            XCTAssertEqual(sharpie.color.b, 1.0, accuracy: 0.005)

            // Stroke 2: Custom non-default color -> presetIndex -1 with exact custom RGB preserved
            let custom = decoded.strokes[2]
            XCTAssertEqual(custom.presetIndex, -1)
            XCTAssertEqual(custom.color.r, 0.42, accuracy: 0.02)
            XCTAssertEqual(custom.color.g, 0.13, accuracy: 0.02)
            XCTAssertEqual(custom.color.b, 0.57, accuracy: 0.02)
        } else {
            XCTFail("Failed to decode exported .wb document")
        }

        // Switching from Blackboard (Dark) to Whiteboard (Light) live-adapts preset 0 stroke to Ink Black
        state.boardMode = .whiteboard
        canvas.syncBoardMode()
        let adaptedNS = (NSColor(cgColor: canvas.boardStrokes[0].color) ?? .clear).usingColorSpace(.sRGB)!
        XCTAssertEqual(adaptedNS.redComponent, 0.05, accuracy: 0.01)
        XCTAssertEqual(adaptedNS.greenComponent, 0.05, accuracy: 0.01)
        XCTAssertEqual(adaptedNS.blueComponent, 0.05, accuracy: 0.01)
    }

    @MainActor
    func testNSEventSubtypeSafetyOnEnterExitAndTabletEvents() {
        let suiteName = "com.demorig.tests.subtype.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.selectTool(.focus)
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state)

        if let entered = NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: NSPoint(x: 100, y: 100),
            modifierFlags: [],
            timestamp: 1.0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            trackingNumber: 1,
            userData: nil
        ) {
            XCTAssertFalse(DiagnosticLogger.supportsSubtype(entered.type))
            XCTAssertFalse(DiagnosticLogger.formatNSEvent(entered).isEmpty)
            canvas.mouseEntered(with: entered)
        } else {
            XCTFail("Expected enterExitEvent(.mouseEntered)")
        }

        if let exited = NSEvent.enterExitEvent(
            with: .mouseExited,
            location: NSPoint(x: 100, y: 100),
            modifierFlags: [],
            timestamp: 1.1,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            trackingNumber: 1,
            userData: nil
        ) {
            XCTAssertFalse(DiagnosticLogger.supportsSubtype(exited.type))
            XCTAssertFalse(DiagnosticLogger.formatNSEvent(exited).isEmpty)
        }

        if let cgTab = CGEvent(source: nil) {
            cgTab.type = .tabletPointer
            if let ev = NSEvent(cgEvent: cgTab) {
                XCTAssertFalse(DiagnosticLogger.supportsSubtype(ev.type))
                XCTAssertFalse(DiagnosticLogger.formatNSEvent(ev).isEmpty)
            }
            cgTab.type = .tabletProximity
            if let ev = NSEvent(cgEvent: cgTab) {
                XCTAssertFalse(DiagnosticLogger.supportsSubtype(ev.type))
                XCTAssertFalse(DiagnosticLogger.formatNSEvent(ev).isEmpty)
            }
        }
    }

    @MainActor
    func testSessionStateClampsNaNAndPreventsCameraEnableReentrancyDuplication() {
        let suiteName = "com.demorig.tests.nan.reentrancy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.fillOpacity = .nan
        state.fillGapTolerance = .nan
        state.sharpieFadeDuration = .nan
        state.focusRadius = .nan
        state.focusDimOpacity = .nan
        state.keystrokeDuration = .nan
        state.adjustFocusRadius(by: .nan)
        state.adjustFocusRadius(by: .infinity)

        XCTAssertTrue(state.fillOpacity.isFinite)
        XCTAssertTrue(state.fillGapTolerance.isFinite)
        XCTAssertTrue(state.sharpieFadeDuration.isFinite)
        XCTAssertTrue(state.focusRadius.isFinite)
        XCTAssertTrue(state.focusDimOpacity.isFinite)
        XCTAssertTrue(state.keystrokeDuration.isFinite)

        var configCallbackCount = 0
        state.onCameraConfigChanged = { [weak state] in
            configCallbackCount += 1
            if let state, state.enabledCameraIDs.isEmpty {
                state.setCameraEnabled(true, for: "cam-alpha")
            }
        }
        state.setCameraEnabled(true, for: "cam-alpha")
        XCTAssertEqual(state.enabledCameraIDs, ["cam-alpha"])
        XCTAssertEqual(configCallbackCount, 1)

        // Reload with duplicate persisted entries -> deduplicated cleanly
        defaults.set(["cam-alpha", "cam-alpha", "cam-beta", "cam-alpha"], forKey: "selectedCameraIDs")
        defaults.set(["cam-alpha", "cam-alpha", "cam-beta", "cam-alpha"], forKey: "enabledCameraIDs")
        let reloaded = SessionState(defaults: defaults)
        XCTAssertEqual(reloaded.selectedCameraIDs, ["cam-alpha", "cam-beta"])
        XCTAssertEqual(reloaded.enabledCameraIDs, ["cam-alpha", "cam-beta"])
    }

    @MainActor
    func testMultiEventEraserSweepUndoPreservesExactZOrder() {
        let suiteName = "com.demorig.tests.eraserzorder.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state)
        canvas.syncBoardMode()

        state.selectTool(.pen)
        for i in 0..<4 {
            let x = CGFloat(100 + i * 80)
            canvas.handlePointerDown(at: CGPoint(x: x, y: 200), isStylus: false, timestamp: Double(i))
            canvas.handlePointerDragged(at: CGPoint(x: x, y: 300), isStylus: false, timestamp: Double(i) + 0.1)
            canvas.handlePointerUp(isStylus: false, timestamp: Double(i) + 0.2)
        }
        let originalIDs = canvas.boardStrokes.map(\.id)
        XCTAssertEqual(originalIDs.count, 4)

        // Sweep across A (100), B (180), C (260) in separate drag events, leaving D (340)
        state.selectTool(.eraser)
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 250), isStylus: false, timestamp: 10.0)
        canvas.handlePointerDragged(at: CGPoint(x: 180, y: 250), isStylus: false, timestamp: 10.1)
        canvas.handlePointerDragged(at: CGPoint(x: 260, y: 250), isStylus: false, timestamp: 10.2)
        canvas.handlePointerUp(isStylus: false, timestamp: 10.3)
        XCTAssertEqual(canvas.boardStrokes.map(\.id), [originalIDs[3]])

        canvas.undo()
        XCTAssertEqual(canvas.boardStrokes.map(\.id), originalIDs, "Undo must restore exact original Z-order")

        canvas.redo()
        XCTAssertEqual(canvas.boardStrokes.map(\.id), [originalIDs[3]])
    }

    @MainActor
    func testMidStrokeBoardSwitchCommitsToOriginatingSurfaceAndClearDropsUndo() {
        let suiteName = "com.demorig.tests.midstroke.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .transparent
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), state: state)
        state.onToolOrBoardChanged = { canvas.syncBoardMode() }

        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 120, y: 120), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 220, y: 220), isStylus: false, timestamp: 1.1)
        // Switch board mode mid-stroke before mouseUp
        state.setBoardMode(.whiteboard)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.2)

        XCTAssertEqual(canvas.screenStrokeCount, 1, "Mid-stroke board switch must commit stroke to originating screen surface")
        XCTAssertEqual(canvas.boardStrokeCount, 0, "Board surface must remain untouched")

        // Verify non-undoable clear still wipes history after an undoable clear
        state.setBoardMode(.transparent)
        canvas.clearAll(recordUndo: true)
        XCTAssertTrue(canvas.canUndo)
        canvas.clearAll(recordUndo: false)
        XCTAssertFalse(canvas.canUndo, "Non-undoable clear must clear undoStack even when visible surface is empty")
    }

    @MainActor
    func testScenesOnlyWBExportProducesFiniteCoordinates() throws {
        let scene = BoardScene(name: "S1", centerX: -250, centerY: 180, scale: 1.0)
        let data = WhiteboardWBExporter.exportWBData(
            strokes: [],
            fills: [],
            scenes: [scene]
        )
        let exported = try XCTUnwrap(data, "Scenes-only .wb export should succeed with finite coordinates")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        let scenes = try XCTUnwrap(json["scenes"] as? [[String: Any]])
        XCTAssertEqual(scenes.count, 1)
        let cx = try XCTUnwrap(scenes[0]["centerX"] as? Double)
        let cy = try XCTUnwrap(scenes[0]["centerY"] as? Double)
        XCTAssertTrue(cx.isFinite && abs(cx) < 10_000, "Expected finite margin-aligned centerX, got \(cx)")
        XCTAssertTrue(cy.isFinite && abs(cy) < 10_000, "Expected finite margin-aligned centerY, got \(cy)")
    }

    @MainActor
    func testRepeatedCursorAppliesAndShowHideDoNotLeakTrackingEvents() {
        let suiteName = "com.demorig.tests.cursorleak.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        let mouse = NSEvent.mouseLocation
        let frame = NSScreen.main?.frame ?? NSRect(x: mouse.x - 400, y: mouse.y - 300, width: 800, height: 600)
        let panel = CanvasPanel(screenFrame: frame)
        let canvas = AnnotationCanvasView(frame: NSRect(origin: .zero, size: frame.size), state: state)
        panel.contentView = canvas

        var enteredCount = 0
        var exitedCount = 0
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseEntered, .mouseExited]) { event in
            if event.window === panel {
                if event.type == .mouseEntered {
                    enteredCount += 1
                } else if event.type == .mouseExited {
                    exitedCount += 1
                }
            }
            return event
        }
        defer {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            state.isOverlayVisible = false
            canvas.prepareForHide(autoClear: false)
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }

        func pumpEvents(_ duration: TimeInterval = 0.08) {
            let until = Date().addingTimeInterval(duration)
            while let event = NSApplication.shared.nextEvent(
                matching: .any,
                until: until,
                inMode: .default,
                dequeue: true
            ) {
                NSApplication.shared.sendEvent(event)
            }
        }

        var showEnteredCounts: [Int] = []
        var hideExitedCounts: [Int] = []

        for _ in 0..<8 {
            enteredCount = 0
            exitedCount = 0
            state.isOverlayVisible = true
            state.activeTool = .pen
            panel.makeKeyAndOrderFront(nil)
            canvas.syncToolAndFocusState(cursorScreenPoint: mouse)

            // Repeatedly switch tools & reapply cursor (previously leaked +1 internal tracking area per call;
            // 8 cycles × 5 applies = 40 calls would explode to 40+ events per show/hide).
            for tool: AnnotationTool in [.sharpie, .eraser, .pen, .sharpie, .pen] {
                state.activeTool = tool
                canvas.syncToolAndFocusState(cursorScreenPoint: mouse)
                canvas.applyCursorIfPointerInside(cursorScreenPoint: mouse)
            }
            XCTAssertEqual(canvas.trackingAreas.count, 1, "Non-focus interactive canvas should hold exactly 1 cursor tracking area")

            // Switching to Focus adds 1 focus tracking area without duplicating existing ones.
            state.activeTool = .focus
            canvas.syncToolAndFocusState(cursorScreenPoint: mouse)
            canvas.syncToolAndFocusState(cursorScreenPoint: mouse)
            XCTAssertEqual(canvas.trackingAreas.count, 2, "Focus mode should hold cursor + focus tracking areas without churn")

            state.activeTool = .pen
            canvas.syncToolAndFocusState(cursorScreenPoint: mouse)
            XCTAssertEqual(canvas.trackingAreas.count, 1)

            pumpEvents()
            showEnteredCounts.append(enteredCount)

            enteredCount = 0
            exitedCount = 0
            state.isOverlayVisible = false
            canvas.prepareForHide(autoClear: false)
            panel.orderOut(nil)
            XCTAssertEqual(canvas.trackingAreas.count, 0, "Hidden canvas should release all tracking areas")

            pumpEvents()
            hideExitedCounts.append(exitedCount)
        }

        XCTAssertEqual(showEnteredCounts.count, 8)
        XCTAssertEqual(hideExitedCounts.count, 8)
        XCTAssertLessThanOrEqual(
            showEnteredCounts.max() ?? 0,
            6,
            "No runaway mouseEntered storm on CanvasPanel across 40 cursor updates: \(showEnteredCounts)"
        )
        XCTAssertLessThanOrEqual(
            hideExitedCounts.max() ?? 0,
            6,
            "No runaway mouseExited storm on CanvasPanel across 40 cursor updates: \(hideExitedCounts)"
        )
    }

    @MainActor
    func testSharpieVectorGlowSublayersAndCommittedRasterization() {
        let baseColor = CGColor(srgbRed: 1.0, green: 0.15, blue: 0.22, alpha: 1.0)
        let points = [CGPoint(x: 50, y: 50), CGPoint(x: 150, y: 80)]
        let lineWidth: CGFloat = 6.0

        let sharpie = CommittedStroke(
            kind: .sharpie,
            points: points,
            lineWidth: lineWidth,
            color: baseColor,
            presetIndex: 1,
            contentsScale: 2.0
        )
        let sharpieLayer = sharpie.layer as? SharpieStrokeLayer
        XCTAssertNotNil(sharpieLayer)
        XCTAssertTrue(sharpie.layer.shouldRasterize)
        XCTAssertEqual(sharpie.layer.rasterizationScale, 2.0, accuracy: 0.001)

        let sublayers = (sharpieLayer?.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
        XCTAssertEqual(sublayers.count, 4)
        for sub in sublayers {
            XCTAssertEqual(sub.shadowOpacity, 0, accuracy: 0.0001)
        }
        XCTAssertEqual(sublayers[0].lineWidth, lineWidth * 1.34, accuracy: 0.01)
        XCTAssertEqual(sublayers[0].strokeColor?.alpha ?? 0, 0.10, accuracy: 0.01)
        XCTAssertEqual(sublayers[1].lineWidth, lineWidth * 1.17, accuracy: 0.01)
        XCTAssertEqual(sublayers[1].strokeColor?.alpha ?? 0, 0.18, accuracy: 0.01)
        XCTAssertEqual(sublayers[2].lineWidth, lineWidth, accuracy: 0.01)
        XCTAssertEqual(sublayers[2].strokeColor?.alpha ?? 0, 0.95, accuracy: 0.01)
        XCTAssertEqual(sublayers[3].lineWidth, max(1.6, lineWidth * 0.36), accuracy: 0.01)
        XCTAssertEqual(sublayers[3].strokeColor?.alpha ?? 0, 0.88, accuracy: 0.01)
        let outerEdgeSpreadPt = (sublayers[0].lineWidth - lineWidth) * 0.5
        XCTAssertLessThanOrEqual(outerEdgeSpreadPt, 1.1)

        sharpie.updateContentsScale(3.0)
        XCTAssertEqual(sharpie.layer.contentsScale, 3.0, accuracy: 0.001)
        XCTAssertEqual(sharpie.layer.rasterizationScale, 3.0, accuracy: 0.001)

        let pen = CommittedStroke(
            kind: .pen,
            points: points,
            lineWidth: 2.0,
            color: baseColor,
            contentsScale: 2.0
        )
        XCTAssertFalse(pen.layer.shouldRasterize)
    }

    @MainActor
    func testSharpieAndTranslucentPen128PointChunkingAndCommit() {
        let suiteName = "com.demorig.tests.chunking.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard
        state.sharpiePersistent = true
        state.updateBoardPaletteColor(at: 0, color: Color(.sRGB, red: 0.2, green: 0.5, blue: 0.9, opacity: 0.45), for: .whiteboard)
        state.selectedBoardPaletteIndex = 0

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1400, height: 800), state: state)
        canvas.syncBoardMode()

        // 1. Translucent Pen (> 260 points -> 2 baked chunks + live tail, group opacity = 0.45)
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 20, y: 100), isStylus: false, timestamp: 1.0)
        for i in 1...270 {
            canvas.handlePointerDragged(at: CGPoint(x: 20 + CGFloat(i) * 4, y: 100 + CGFloat(i % 7)), isStylus: false, timestamp: 1.0 + Double(i) * 0.008)
        }
        XCTAssertEqual(canvas.activePenChunkCountForTesting, 2)
        XCTAssertTrue(canvas.activePenAllowsGroupOpacityForTesting)
        XCTAssertEqual(canvas.activePenOpacityForTesting, Float(0.45), accuracy: 0.02)

        canvas.handlePointerUp(isStylus: false, timestamp: 4.0)
        XCTAssertEqual(canvas.activePenChunkCountForTesting, 0)
        XCTAssertFalse(canvas.activePenAllowsGroupOpacityForTesting)
        XCTAssertEqual(canvas.activePenOpacityForTesting, 1.0, accuracy: 0.001)
        XCTAssertEqual(canvas.boardStrokeCount, 1)
        XCTAssertEqual(canvas.boardStrokes[0].points.count, 271)

        // 2. Opaque Pen (> 260 points -> 2 baked chunks, allowsGroupOpacity = false, opacity = 1.0)
        state.selectedBoardPaletteIndex = 1
        canvas.handlePointerDown(at: CGPoint(x: 20, y: 220), isStylus: false, timestamp: 5.0)
        for i in 1...270 {
            canvas.handlePointerDragged(at: CGPoint(x: 20 + CGFloat(i) * 4, y: 220), isStylus: false, timestamp: 5.0 + Double(i) * 0.008)
        }
        XCTAssertEqual(canvas.activePenChunkCountForTesting, 2)
        XCTAssertFalse(canvas.activePenAllowsGroupOpacityForTesting)
        XCTAssertEqual(canvas.activePenOpacityForTesting, 1.0, accuracy: 0.001)
        canvas.handlePointerUp(isStylus: false, timestamp: 8.0)
        XCTAssertEqual(canvas.activePenChunkCountForTesting, 0)
        XCTAssertEqual(canvas.boardStrokeCount, 2)

        // 3. Sharpie (> 260 points -> 4 tier groups with group opacity, NOT rasterized while live, rasterized on commit)
        state.selectTool(.sharpie)
        canvas.handlePointerDown(at: CGPoint(x: 20, y: 340), isStylus: false, timestamp: 9.0)
        for i in 1...270 {
            canvas.handlePointerDragged(at: CGPoint(x: 20 + CGFloat(i) * 4, y: 340), isStylus: false, timestamp: 9.0 + Double(i) * 0.008)
        }
        XCTAssertFalse(canvas.activeSharpieShouldRasterizeForTesting)
        XCTAssertEqual(canvas.activeSharpieAllowsGroupOpacityForTesting, [true, true, true, true])
        XCTAssertEqual(canvas.activeSharpieChunkCountsForTesting, [2, 2, 2, 2])
        // L2: baked chunks are consolidated into ONE shape layer per tier, so each group-opacity tier composites a
        // constant 2 sublayers (baked + live tail) regardless of stroke length.
        XCTAssertEqual(canvas.activeSharpieTierSublayerCountsForTesting, [2, 2, 2, 2])
        let tierOpacities = canvas.activeSharpieTierOpacitiesForTesting
        XCTAssertEqual(tierOpacities.count, 4)
        XCTAssertEqual(tierOpacities[0], 0.10, accuracy: 0.001)
        XCTAssertEqual(tierOpacities[1], 0.18, accuracy: 0.001)
        XCTAssertEqual(tierOpacities[2], 0.95, accuracy: 0.001)
        XCTAssertEqual(tierOpacities[3], 0.88, accuracy: 0.001)

        canvas.handlePointerUp(isStylus: false, timestamp: 12.0)
        XCTAssertEqual(canvas.activeSharpieChunkCountsForTesting, [0, 0, 0, 0])
        XCTAssertEqual(canvas.boardStrokeCount, 3)
        XCTAssertTrue(canvas.boardStrokes[2].layer.shouldRasterize)

        // 4. prepareForHide cleanly discards any in-flight chunks after committing
        canvas.handlePointerDown(at: CGPoint(x: 20, y: 460), isStylus: false, timestamp: 13.0)
        for i in 1...140 {
            canvas.handlePointerDragged(at: CGPoint(x: 20 + CGFloat(i) * 4, y: 460), isStylus: false, timestamp: 13.0 + Double(i) * 0.008)
        }
        XCTAssertEqual(canvas.activeSharpieChunkCountsForTesting, [1, 1, 1, 1])
        canvas.prepareForHide(autoClear: false)
        XCTAssertEqual(canvas.activeSharpieChunkCountsForTesting, [0, 0, 0, 0])
        XCTAssertEqual(canvas.boardStrokeCount, 4)
    }

    @MainActor
    func testUndoRedoPreservesStrokeAndFillIDsPresetIndicesAndZOrderAfterEraseAndClear() async {
        let suiteName = "com.demorig.tests.snapshotundo.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard
        state.sharpiePersistent = true

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        // Stroke 0: closed square Pen (preset 0)
        state.selectTool(.pen)
        state.selectedBoardPaletteIndex = 0
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 200), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 340, y: 200), isStylus: false, timestamp: 1.05)
        canvas.handlePointerDragged(at: CGPoint(x: 340, y: 340), isStylus: false, timestamp: 1.10)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 340), isStylus: false, timestamp: 1.15)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 200), isStylus: false, timestamp: 1.20)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.25)

        // Fill 0 inside square (preset 2)
        state.selectTool(.fill)
        state.selectedBoardPaletteIndex = 2
        canvas.handlePointerDown(at: CGPoint(x: 270, y: 270), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.05)
        await canvas.flushPendingFloodFills()

        // Stroke 1: Sharpie (preset 3)
        state.selectTool(.sharpie)
        state.selectedBoardPaletteIndex = 3
        canvas.handlePointerDown(at: CGPoint(x: 500, y: 200), isStylus: false, timestamp: 3.0)
        canvas.handlePointerDragged(at: CGPoint(x: 500, y: 340), isStylus: false, timestamp: 3.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.2)

        // Stroke 2: Pen (preset 4)
        state.selectTool(.pen)
        state.selectedBoardPaletteIndex = 4
        canvas.handlePointerDown(at: CGPoint(x: 700, y: 200), isStylus: false, timestamp: 4.0)
        canvas.handlePointerDragged(at: CGPoint(x: 700, y: 340), isStylus: false, timestamp: 4.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.2)

        let originalStrokeIDs = canvas.boardStrokes.map(\.id)
        let originalStrokePresets = canvas.boardStrokes.map(\.presetIndex)
        let originalFillIDs = canvas.boardFills.map(\.id)
        let originalFillPresets = canvas.boardFills.map(\.presetIndex)
        XCTAssertEqual(originalStrokeIDs.count, 3)
        XCTAssertEqual(originalStrokePresets, [0, 3, 4])
        XCTAssertEqual(originalFillIDs.count, 1)
        XCTAssertEqual(originalFillPresets, [2])

        // Erase Stroke 0 and Stroke 2 (leaving Stroke 1)
        state.selectTool(.eraser)
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 270), isStylus: false, timestamp: 5.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 5.1)
        canvas.handlePointerDown(at: CGPoint(x: 700, y: 270), isStylus: false, timestamp: 5.2)
        canvas.handlePointerUp(isStylus: false, timestamp: 5.3)
        XCTAssertEqual(canvas.boardStrokes.map(\.id), [originalStrokeIDs[1]])

        // Undo both erasures -> exact IDs, presetIndex, and Z-order restored
        canvas.undo()
        canvas.undo()
        XCTAssertEqual(canvas.boardStrokes.map(\.id), originalStrokeIDs)
        XCTAssertEqual(canvas.boardStrokes.map(\.presetIndex), originalStrokePresets)

        // Redo + Undo again preserves reconstructed IDs
        canvas.redo()
        XCTAssertEqual(canvas.boardStrokes.map(\.id), [originalStrokeIDs[1], originalStrokeIDs[2]])
        canvas.undo()
        XCTAssertEqual(canvas.boardStrokes.map(\.id), originalStrokeIDs)

        // Clear All + Undo -> reconstructs all strokes and fills with exact IDs, presets, and Z-order
        canvas.clearAll(recordUndo: true)
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertEqual(canvas.boardFillCount, 0)

        canvas.undo()
        XCTAssertEqual(canvas.boardStrokes.map(\.id), originalStrokeIDs)
        XCTAssertEqual(canvas.boardStrokes.map(\.presetIndex), originalStrokePresets)
        XCTAssertEqual(canvas.boardFills.map(\.id), originalFillIDs)
        XCTAssertEqual(canvas.boardFills.map(\.presetIndex), originalFillPresets)

        canvas.redo()
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertEqual(canvas.boardFillCount, 0)
        canvas.undo()
        XCTAssertEqual(canvas.boardStrokes.map(\.id), originalStrokeIDs)
        XCTAssertEqual(canvas.boardFills.map(\.id), originalFillIDs)
    }

    @MainActor
    func testFastEraserSweepRemovesFillOnInteriorSegmentCrossings() async {
        let suiteName = "com.demorig.tests.fastfillerase.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .whiteboard

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1600, height: 800), state: state)
        canvas.syncBoardMode()

        // Draw a narrow closed rectangle (24pt wide: x=300...324, y=200...360)
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 300, y: 200), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 324, y: 200), isStylus: false, timestamp: 1.05)
        canvas.handlePointerDragged(at: CGPoint(x: 324, y: 360), isStylus: false, timestamp: 1.10)
        canvas.handlePointerDragged(at: CGPoint(x: 300, y: 360), isStylus: false, timestamp: 1.15)
        canvas.handlePointerDragged(at: CGPoint(x: 300, y: 200), isStylus: false, timestamp: 1.20)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.25)

        state.selectTool(.fill)
        canvas.handlePointerDown(at: CGPoint(x: 312, y: 280), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.05)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 1)

        // Remove border stroke first so the fill stands alone
        state.selectTool(.eraser)
        canvas.handlePointerDown(at: CGPoint(x: 300, y: 200), isStylus: false, timestamp: 3.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.05)
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertEqual(canvas.boardFillCount, 1)

        // Single huge eraser sweep from x=100 to x=1400 (both endpoints far outside the 24pt fill)
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 280), isStylus: false, timestamp: 4.0)
        canvas.handlePointerDragged(at: CGPoint(x: 1400, y: 280), isStylus: false, timestamp: 4.05)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.10)
        XCTAssertEqual(canvas.boardFillCount, 0, "Segment-vs-contour intersection must erase narrow fills on fast sweeps")

        canvas.undo()
        XCTAssertEqual(canvas.boardFillCount, 1)
    }

    func testSettingsColorPanelOriginCentersOverHostAndClampsToVisibleScreen() {
        let screen = NSRect(x: 0, y: 40, width: 1440, height: 835)
        let settingsFrame = NSRect(x: 330, y: 150, width: 780, height: 620)
        let panelSize = NSSize(width: 240, height: 380)

        let centered = SettingsColorPanelCoordinator.centeredPanelOrigin(
            panelSize: panelSize,
            over: settingsFrame,
            visibleScreenFrame: screen
        )
        XCTAssertEqual(centered.x, round(settingsFrame.midX - panelSize.width * 0.5))
        XCTAssertEqual(centered.y, round(settingsFrame.midY - panelSize.height * 0.5))

        // Near bottom-left edge of the visible screen, origin clamps cleanly inside visible bounds + inset.
        let edgeHost = NSRect(x: -40, y: 0, width: 200, height: 200)
        let clamped = SettingsColorPanelCoordinator.centeredPanelOrigin(
            panelSize: panelSize,
            over: edgeHost,
            visibleScreenFrame: screen,
            inset: 8
        )
        XCTAssertGreaterThanOrEqual(clamped.x, screen.minX + 8)
        XCTAssertGreaterThanOrEqual(clamped.y, screen.minY + 8)
    }

    @MainActor
    func testBoardThemeFollowsSystemAppearanceLiveAndPreservesExplicitOverrides() {
        let suiteName = "com.demorig.tests.boardTheme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        @MainActor final class MockAppearance {
            var isDark = false
        }
        let appearance = MockAppearance()
        let state = SessionState(
            defaults: defaults,
            debouncePersistence: false,
            systemDarkModeProvider: { appearance.isDark }
        )

        // Default preference is `.system`, resolving to Light (.whiteboard) when macOS is light.
        XCTAssertEqual(state.boardThemePreference, .system)
        XCTAssertFalse(state.isSystemDarkMode)
        XCTAssertEqual(state.preferredBoardStyle, .whiteboard)

        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 640, height: 400), state: state)
        var toolOrBoardUpdates = 0
        state.onToolOrBoardChanged = {
            toolOrBoardUpdates += 1
            canvas.syncBoardMode()
        }

        // Toggle Board ON via shortcut -> opens .whiteboard while preserving `.system`.
        state.toggleBoardMode()
        XCTAssertEqual(state.boardMode, .whiteboard)
        XCTAssertEqual(state.boardThemePreference, .system)

        // Draw a stroke using preset index 0 (Ink Black in Light, Chalk White in Dark).
        state.selectedBoardPaletteIndex = 0
        canvas.handlePointerDown(at: CGPoint(x: 80, y: 80), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 160, y: 120), isStylus: false, timestamp: 1.02)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.04)
        XCTAssertEqual(canvas.boardStrokeCount, 1)
        let lightStrokeColor = state.boardPalette[0].cgColor

        // System switches to Dark Mode while board is open -> live switches to Blackboard + Dark palette.
        let updatesBeforeSwitch = toolOrBoardUpdates
        appearance.isDark = true
        state.refreshSystemAppearance()
        XCTAssertTrue(state.isSystemDarkMode)
        XCTAssertEqual(state.boardMode, .blackboard)
        XCTAssertEqual(state.preferredBoardStyle, .blackboard)
        XCTAssertEqual(state.boardThemePreference, .system)
        XCTAssertEqual(toolOrBoardUpdates, updatesBeforeSwitch + 1)
        XCTAssertNotEqual(state.boardPalette[0].cgColor.components ?? [], lightStrokeColor.components ?? [])

        // Explicit choice of Whiteboard (Light) switches boardThemePreference to `.light` and ignores system dark mode.
        state.setBoardMode(.whiteboard, updatePreference: true)
        XCTAssertEqual(state.boardThemePreference, .light)
        XCTAssertEqual(state.boardMode, .whiteboard)
        XCTAssertEqual(state.preferredBoardStyle, .whiteboard)

        appearance.isDark = false
        state.refreshSystemAppearance()
        XCTAssertEqual(state.boardThemePreference, .light)
        XCTAssertEqual(state.boardMode, .whiteboard)

        // Re-selecting Match System with dark appearance activates Blackboard cleanly.
        appearance.isDark = true
        state.setBoardThemePreference(.system, activateBoard: true)
        XCTAssertEqual(state.boardThemePreference, .system)
        XCTAssertEqual(state.boardMode, .blackboard)

        // Reloading from UserDefaults preserves `.system`.
        let reloaded = SessionState(
            defaults: defaults,
            debouncePersistence: false,
            systemDarkModeProvider: { appearance.isDark }
        )
        XCTAssertEqual(reloaded.boardThemePreference, .system)
        XCTAssertEqual(reloaded.preferredBoardStyle, .blackboard)

        // Legacy persisted values `"whiteboard"` and `"blackboard"` continue loading cleanly.
        defaults.set("whiteboard", forKey: "defaultBoardStyle")
        let legacyLight = SessionState(defaults: defaults, debouncePersistence: false, systemDarkModeProvider: { true })
        XCTAssertEqual(legacyLight.boardThemePreference, .light)
        XCTAssertEqual(legacyLight.preferredBoardStyle, .whiteboard)

        defaults.set("blackboard", forKey: "defaultBoardStyle")
        let legacyDark = SessionState(defaults: defaults, debouncePersistence: false, systemDarkModeProvider: { false })
        XCTAssertEqual(legacyDark.boardThemePreference, .dark)
        XCTAssertEqual(legacyDark.preferredBoardStyle, .blackboard)
    }

    // MARK: - v2.0.0 canvas regression tests (H9, H10, H11, H12, M12, M13, L2, L3, boardContentGeneration, PDF)

    @MainActor
    private func makeCanvasTestState(_ name: String, boardMode: BoardMode = .whiteboard) -> (SessionState, UserDefaults, String) {
        let suiteName = "com.demorig.tests.v2.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = boardMode
        state.sharpiePersistent = true
        return (state, defaults, suiteName)
    }

    @MainActor
    private func drawPenSquare(on canvas: AnnotationCanvasView, state: SessionState, minX: CGFloat, minY: CGFloat, size: CGFloat, timestamp: TimeInterval) {
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: minX, y: minY), isStylus: false, timestamp: timestamp)
        canvas.handlePointerDragged(at: CGPoint(x: minX + size, y: minY), isStylus: false, timestamp: timestamp + 0.01)
        canvas.handlePointerDragged(at: CGPoint(x: minX + size, y: minY + size), isStylus: false, timestamp: timestamp + 0.02)
        canvas.handlePointerDragged(at: CGPoint(x: minX, y: minY + size), isStylus: false, timestamp: timestamp + 0.03)
        canvas.handlePointerDragged(at: CGPoint(x: minX, y: minY), isStylus: false, timestamp: timestamp + 0.04)
        canvas.handlePointerUp(isStylus: false, timestamp: timestamp + 0.05)
    }

    private func srgbComponents(_ color: CGColor) -> [CGFloat] {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        return color.converted(to: space, intent: .defaultIntent, options: nil)?.components ?? []
    }

    /// H9: a palm that lands and LIFTS during an Apple Pencil stroke must disarm the dropped-mouseUp watchdog,
    /// otherwise the still-drawing stroke is chopped in half ~0.45 s later.
    @MainActor
    func testPalmReleaseDisarmsDroppedMouseUpWatchdogSoActivePencilStrokeIsNotChopped() async throws {
        let (state, defaults, suiteName) = makeCanvasTestState("h9", boardMode: .transparent)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        state.selectTool(.pen)
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720), state: state)
        canvas.droppedMouseUpWatchdogInterval = 0.05

        canvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: true, timestamp: 300.00)
        canvas.handlePointerDragged(at: CGPoint(x: 120, y: 110), isStylus: true, timestamp: 300.02)
        // Stray palm touch lands far away -> rejected, watchdog armed
        canvas.handlePointerDown(at: CGPoint(x: 600, y: 500), isStylus: false, timestamp: 300.03)
        XCTAssertTrue(canvas.isDroppedMouseUpWatchdogArmedForTesting)
        // Palm lifts -> its mouseUp is ignored AND the watchdog must be disarmed
        canvas.handlePointerUp(isStylus: false, timestamp: 300.05)
        XCTAssertFalse(canvas.isDroppedMouseUpWatchdogArmedForTesting, "Watchdog must be cancelled once the palm lifts")

        // Pencil keeps drawing for well over the watchdog interval
        for i in 1...6 {
            canvas.handlePointerDragged(at: CGPoint(x: 120 + CGFloat(i) * 20, y: 110), isStylus: true, timestamp: 300.05 + Double(i) * 0.03)
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(canvas.screenStrokeCount, 0, "Active Pencil stroke must not be committed (chopped) mid-draw")

        canvas.handlePointerUp(isStylus: true, timestamp: 301.0)
        XCTAssertEqual(canvas.screenStrokeCount, 1, "Exactly one uninterrupted stroke should be committed")

        // Stylus recovering from a Sidecar mouse(0) downgrade also disarms the watchdog.
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 300), isStylus: true, timestamp: 310.00)
        canvas.handlePointerDragged(at: CGPoint(x: 100, y: 300), isStylus: false, timestamp: 310.01) // downgrade handoff
        XCTAssertTrue(canvas.isDroppedMouseUpWatchdogArmedForTesting)
        canvas.handlePointerDragged(at: CGPoint(x: 140, y: 300), isStylus: true, timestamp: 310.03) // stylus recovers
        XCTAssertFalse(canvas.isDroppedMouseUpWatchdogArmedForTesting)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(canvas.screenStrokeCount, 1, "Recovered stylus stroke must not be auto-committed by a stale watchdog")
        canvas.handlePointerUp(isStylus: true, timestamp: 310.5)
        XCTAssertEqual(canvas.screenStrokeCount, 2)
    }

    /// H10: Escape (clearSelection) during a selection drag must snap layers back onto their geometry.
    @MainActor
    func testClearSelectionMidDragRestoresLayerFramesAndCancelsMoveAndMarquee() {
        let (state, defaults, suiteName) = makeCanvasTestState("h10")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 100), isStylus: false, timestamp: 1.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.2)
        let stroke = canvas.boardStrokes[0]
        let originalPoints = stroke.points
        let originalBox = stroke.boundingBox
        let undoDepthBefore = canvas.canUndo

        state.selectTool(.select)
        canvas.handlePointerDown(at: CGPoint(x: 150, y: 100), isStylus: false, timestamp: 2.0)
        XCTAssertTrue(canvas.isMovingSelectionForTesting)
        canvas.handlePointerDragged(at: CGPoint(x: 250, y: 200), isStylus: false, timestamp: 2.1)
        XCTAssertEqual(stroke.layer.frame.minX, originalBox.minX + 100, accuracy: 0.5, "Layer visually follows the drag")

        // Escape mid-drag
        canvas.clearSelection()
        XCTAssertFalse(canvas.isMovingSelectionForTesting)
        XCTAssertFalse(canvas.hasSelection)
        XCTAssertEqual(stroke.layer.frame, originalBox, "Layer must snap back onto its unchanged geometry")
        XCTAssertTrue(CATransform3DIsIdentity(canvas.selectionOverlayTransformForTesting), "Selection overlay drag offset must be reset")

        // Further drags + mouseUp neither move nor commit anything
        canvas.handlePointerDragged(at: CGPoint(x: 300, y: 260), isStylus: false, timestamp: 2.2)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.3)
        XCTAssertEqual(stroke.points, originalPoints)
        XCTAssertEqual(stroke.boundingBox, originalBox)
        XCTAssertEqual(stroke.layer.frame, originalBox)
        XCTAssertEqual(canvas.canUndo, undoDepthBefore)
        canvas.undo()
        XCTAssertEqual(canvas.boardStrokeCount, 0, "Only the original stroke-add should be on the undo stack (no ghost move)")
        canvas.redo()

        // Marquee cancelled mid-drag
        canvas.handlePointerDown(at: CGPoint(x: 600, y: 600), isStylus: false, timestamp: 3.0)
        XCTAssertTrue(canvas.isMarqueeSelectingForTesting)
        canvas.handlePointerDragged(at: CGPoint(x: 50, y: 50), isStylus: false, timestamp: 3.1)
        XCTAssertTrue(canvas.hasSelection)
        canvas.clearSelection()
        XCTAssertFalse(canvas.isMarqueeSelectingForTesting)
        canvas.handlePointerDragged(at: CGPoint(x: 40, y: 40), isStylus: false, timestamp: 3.2)
        XCTAssertFalse(canvas.hasSelection, "Cancelled marquee must not keep re-selecting on later drags")
        canvas.handlePointerUp(isStylus: false, timestamp: 3.3)
        XCTAssertNil(canvas.selectionOverlayPathBoundsForTesting)
    }

    /// H11: in-flight async flood fills are discarded after overlay hide or a concurrent barrier edit,
    /// while consecutive fill clicks still chain and commit in FIFO order.
    @MainActor
    func testPendingFloodFillIsDiscardedAfterHideOrConcurrentEditButConsecutiveFillsCommit() async {
        let (state, defaults, suiteName) = makeCanvasTestState("h11gen")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()
        drawPenSquare(on: canvas, state: state, minX: 100, minY: 100, size: 160, timestamp: 1.0)
        drawPenSquare(on: canvas, state: state, minX: 500, minY: 100, size: 160, timestamp: 2.0)

        // 1. Fill then hide immediately -> discarded
        state.selectTool(.fill)
        canvas.handlePointerDown(at: CGPoint(x: 180, y: 180), isStylus: false, timestamp: 3.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.01)
        canvas.prepareForHide(autoClear: false)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 0, "Fill pending across overlay hide must never commit")

        // 2. Fill then a concurrent stroke commit (barrier change) -> discarded
        state.isOverlayVisible = true
        canvas.handlePointerDown(at: CGPoint(x: 180, y: 180), isStylus: false, timestamp: 4.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.01)
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 120, y: 180), isStylus: false, timestamp: 4.02)
        canvas.handlePointerDragged(at: CGPoint(x: 240, y: 180), isStylus: false, timestamp: 4.03)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.04)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 0, "Fill computed against stale barriers must be discarded")

        // 3. Two consecutive fill clicks both commit in FIFO order
        state.selectTool(.fill)
        canvas.handlePointerDown(at: CGPoint(x: 180, y: 140), isStylus: false, timestamp: 5.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 5.01)
        canvas.handlePointerDown(at: CGPoint(x: 580, y: 180), isStylus: false, timestamp: 5.02)
        canvas.handlePointerUp(isStylus: false, timestamp: 5.03)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 2, "A flood-fill commit must not invalidate the next queued fill")
        XCTAssertLessThan(canvas.boardFills[0].boundingBox.midX, canvas.boardFills[1].boundingBox.midX)
    }

    /// H11(b): toggling Blackboard -> Transparent -> Blackboard while a fill computes must not commit Ink Black.
    @MainActor
    func testPendingBoardFillResolvesThemeCapturedBeforeAwaitAcrossTransparentToggle() async {
        let (state, defaults, suiteName) = makeCanvasTestState("h11theme", boardMode: .blackboard)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()
        state.selectedBoardPaletteIndex = 0
        drawPenSquare(on: canvas, state: state, minX: 200, minY: 200, size: 160, timestamp: 1.0)

        state.selectTool(.fill)
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.01)
        state.boardMode = .transparent
        canvas.syncBoardMode()
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 1)

        state.boardMode = .blackboard
        canvas.syncBoardMode()
        let expected = srgbComponents(state.palette(for: .blackboard)[0].cgColor)
        let actual = srgbComponents(canvas.boardFills[0].color)
        XCTAssertEqual(actual.count, 4)
        for i in 0..<3 {
            XCTAssertEqual(actual[i], expected[i], accuracy: 0.01, "Blackboard fill must render Chalk White, not Ink Black")
        }
    }

    /// H11(a): erasing a selected fill/stroke must not leave an orphaned dashed selection box.
    @MainActor
    func testErasingSelectedElementsUpdatesSelectionOverlay() async {
        let (state, defaults, suiteName) = makeCanvasTestState("h11sel")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()
        drawPenSquare(on: canvas, state: state, minX: 200, minY: 200, size: 160, timestamp: 1.0)
        state.selectTool(.fill)
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.01)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 1)

        state.selectTool(.select)
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 3.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.01)
        XCTAssertEqual(canvas.selectedFillIDs.count, 1)
        XCTAssertNotNil(canvas.selectionOverlayPathBoundsForTesting)

        state.selectTool(.eraser)
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 4.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.01)
        XCTAssertEqual(canvas.boardFillCount, 0)
        XCTAssertNil(canvas.selectionOverlayPathBoundsForTesting, "Erased selected fill must not leave an orphaned marquee")

        // Selected stroke erased -> overlay cleared too
        state.selectTool(.select)
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 280), isStylus: false, timestamp: 5.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 5.01)
        XCTAssertEqual(canvas.selectedStrokeIDs.count, 1)
        state.selectTool(.eraser)
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 280), isStylus: false, timestamp: 6.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 6.01)
        XCTAssertEqual(canvas.boardStrokeCount, 0)
        XCTAssertNil(canvas.selectionOverlayPathBoundsForTesting)
    }

    /// H12: committed Sharpies rasterize only when the offscreen bitmap is small; huge strokes stay vector.
    @MainActor
    func testCommittedSharpieRasterizationIsBoundedAndReevaluatedOnScaleChange() {
        let color = CGColor(srgbRed: 1, green: 0.2, blue: 0.2, alpha: 1)
        let small = CommittedStroke(kind: .sharpie, points: [CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 60)], lineWidth: 6, color: color, contentsScale: 2.0)
        XCTAssertTrue(small.layer.shouldRasterize)

        // Full-screen 5K diagonal (~2600 x 1500 pt @ 2x = ~5200 x 3000 px, ~62 MB) -> vector fallback
        let diagonal = CommittedStroke(kind: .sharpie, points: [CGPoint(x: 0, y: 0), CGPoint(x: 2560, y: 1440)], lineWidth: 6, color: color, contentsScale: 2.0)
        XCTAssertFalse(diagonal.layer.shouldRasterize)
        // > 16,384 px Metal limit on the pannable Whiteboard -> vector fallback
        let wide = CommittedStroke(kind: .sharpie, points: [CGPoint(x: 0, y: 0), CGPoint(x: 9000, y: 0)], lineWidth: 6, color: color, contentsScale: 2.0)
        XCTAssertFalse(wide.layer.shouldRasterize)

        // 1546 x 46 pt: 3092 px wide @ 2x (cached) but 4638 px @ 3x (vector)
        let medium = CommittedStroke(kind: .sharpie, points: [CGPoint(x: 0, y: 0), CGPoint(x: 1500, y: 0)], lineWidth: 6, color: color, contentsScale: 2.0)
        XCTAssertTrue(medium.layer.shouldRasterize)
        medium.updateContentsScale(3.0)
        XCTAssertFalse(medium.layer.shouldRasterize)
        medium.updateContentsScale(2.0)
        XCTAssertTrue(medium.layer.shouldRasterize)
        XCTAssertEqual(medium.layer.rasterizationScale, 2.0, accuracy: 0.001)

        // Translating keeps the size-based decision and moves cleanly.
        small.translate(by: CGPoint(x: 5000, y: 5000))
        XCTAssertTrue(small.layer.shouldRasterize)

        XCTAssertTrue(SharpieStrokeLayer.shouldRasterize(size: CGSize(width: 1024, height: 1024), scale: 2.0))
        XCTAssertFalse(SharpieStrokeLayer.shouldRasterize(size: CGSize(width: 1100, height: 1100), scale: 2.0))
        XCTAssertFalse(SharpieStrokeLayer.shouldRasterize(size: CGSize(width: 2100, height: 10), scale: 2.0))
    }

    /// M13: tool switches, grid-pattern cycling and theme refreshes keep the selection and an active board pan;
    /// only a genuine Screen <-> Board surface switch resets them.
    @MainActor
    func testSyncBoardModeOnlyResetsSelectionAndPanWhenActiveSurfaceChanges() {
        let (state, defaults, suiteName) = makeCanvasTestState("m13")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        state.boardPattern = .dots
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 100, y: 100), isStylus: false, timestamp: 1.0)
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: 100), isStylus: false, timestamp: 1.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 1.2)
        state.selectTool(.select)
        canvas.handlePointerDown(at: CGPoint(x: 150, y: 100), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.1)
        XCTAssertTrue(canvas.hasSelection)

        canvas.beginBoardPanForTesting()
        XCTAssertTrue(canvas.isPanningBoardForTesting)

        // `B` cycles the grid pattern -> onToolOrBoardChanged -> syncBoardMode
        state.boardPattern = .grid
        canvas.syncBoardMode()
        XCTAssertTrue(canvas.hasSelection, "Pattern change must keep the selection")
        XCTAssertTrue(canvas.isPanningBoardForTesting, "Pattern change must not abort a board pan")

        // Live Light/Dark theme flip between two board modes keeps the board surface active
        state.boardMode = .blackboard
        canvas.syncBoardMode()
        XCTAssertTrue(canvas.hasSelection, "Board theme refresh must keep the selection")
        XCTAssertTrue(canvas.isPanningBoardForTesting)

        // Mid-stroke pattern change does NOT chop the stroke
        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 300, y: 300), isStylus: false, timestamp: 3.0)
        canvas.handlePointerDragged(at: CGPoint(x: 340, y: 300), isStylus: false, timestamp: 3.1)
        state.boardPattern = .ruled
        canvas.syncBoardMode()
        canvas.handlePointerDragged(at: CGPoint(x: 380, y: 300), isStylus: false, timestamp: 3.2)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.3)
        XCTAssertEqual(canvas.boardStrokeCount, 2, "Pattern change mid-stroke must not split the stroke")
        XCTAssertEqual(canvas.boardStrokes[1].points.count, 3)

        // Mid-stroke TOOL change still commits the in-flight stroke with its originating tool
        canvas.handlePointerDown(at: CGPoint(x: 300, y: 400), isStylus: false, timestamp: 4.0)
        canvas.handlePointerDragged(at: CGPoint(x: 340, y: 400), isStylus: false, timestamp: 4.1)
        state.selectTool(.eraser)
        canvas.syncBoardMode()
        XCTAssertEqual(canvas.boardStrokeCount, 3)

        // Genuine surface switch resets selection and pan
        state.selectTool(.select)
        canvas.handlePointerDown(at: CGPoint(x: 150, y: 100), isStylus: false, timestamp: 5.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 5.1)
        XCTAssertTrue(canvas.hasSelection)
        state.boardMode = .transparent
        canvas.syncBoardMode()
        XCTAssertFalse(canvas.hasSelection)
        XCTAssertFalse(canvas.isPanningBoardForTesting)
    }

    /// [v2 contract] `boardContentGeneration` bumps on every board-surface content mutation and never for
    /// screen-surface edits or no-op operations.
    @MainActor
    func testBoardContentGenerationBumpsOnEveryBoardMutationOnly() async {
        let (state, defaults, suiteName) = makeCanvasTestState("boardgen", boardMode: .transparent)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        var last = canvas.boardContentGeneration
        func assertBumped(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertGreaterThan(canvas.boardContentGeneration, last, message, file: file, line: line)
            last = canvas.boardContentGeneration
        }
        func assertUnchanged(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(canvas.boardContentGeneration, last, message, file: file, line: line)
        }

        // Screen-surface edits never bump
        drawPenSquare(on: canvas, state: state, minX: 50, minY: 50, size: 60, timestamp: 0.5)
        canvas.undo()
        canvas.redo()
        canvas.clearAll(recordUndo: true)
        assertUnchanged("Screen-surface edits must not dirty the board")

        state.boardMode = .whiteboard
        canvas.syncBoardMode()
        assertUnchanged("Switching surfaces is not a content mutation")

        drawPenSquare(on: canvas, state: state, minX: 200, minY: 200, size: 160, timestamp: 1.0)
        assertBumped("Pen commit")

        state.selectTool(.sharpie)
        canvas.handlePointerDown(at: CGPoint(x: 600, y: 600), isStylus: false, timestamp: 2.0)
        canvas.handlePointerDragged(at: CGPoint(x: 700, y: 620), isStylus: false, timestamp: 2.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.2)
        assertBumped("Persistent Sharpie commit")

        state.selectTool(.fill)
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 3.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 3.01)
        await canvas.flushPendingFloodFills()
        XCTAssertEqual(canvas.boardFillCount, 1)
        assertBumped("Async flood-fill commit")

        state.selectTool(.select)
        canvas.handlePointerDown(at: CGPoint(x: 650, y: 610), isStylus: false, timestamp: 4.0)
        canvas.handlePointerDragged(at: CGPoint(x: 750, y: 650), isStylus: false, timestamp: 4.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.2)
        assertBumped("Selection move commit")

        canvas.handlePointerDown(at: CGPoint(x: 900, y: 100), isStylus: false, timestamp: 4.5)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.6)
        assertUnchanged("Empty marquee click is not a mutation")

        canvas.handlePointerDown(at: CGPoint(x: 750, y: 650), isStylus: false, timestamp: 4.7)
        canvas.handlePointerUp(isStylus: false, timestamp: 4.8)
        XCTAssertTrue(canvas.deleteSelectedStrokes())
        assertBumped("Delete")

        canvas.undo()
        assertBumped("Undo")
        canvas.redo()
        assertBumped("Redo")

        state.selectTool(.eraser)
        canvas.handlePointerDown(at: CGPoint(x: 280, y: 280), isStylus: false, timestamp: 5.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 5.01)
        XCTAssertEqual(canvas.boardFillCount, 0)
        assertBumped("Erase fill")
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 280), isStylus: false, timestamp: 6.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 6.01)
        assertBumped("Erase stroke")
        canvas.handlePointerDown(at: CGPoint(x: 1100, y: 50), isStylus: false, timestamp: 6.5)
        canvas.handlePointerUp(isStylus: false, timestamp: 6.51)
        assertUnchanged("Erasing empty space is not a mutation")

        state.selectTool(.pen)
        canvas.handlePointerDown(at: CGPoint(x: 400, y: 500), isStylus: false, timestamp: 7.0)
        canvas.handlePointerDragged(at: CGPoint(x: 480, y: 520), isStylus: false, timestamp: 7.1)
        canvas.handlePointerUp(isStylus: false, timestamp: 7.2)
        assertBumped("Pen commit before clear")
        canvas.clearAll(recordUndo: true)
        assertBumped("Clear")
        canvas.clearAll(recordUndo: true)
        assertUnchanged("Clearing an empty board is not a mutation")
        canvas.undo()
        assertBumped("Undo of clear")

        // Board content survives in hidden/transparent mode and clearBoard still bumps
        state.boardMode = .transparent
        canvas.syncBoardMode()
        canvas.clearBoard(recordUndo: false)
        assertBumped("clearBoard from Transparent mode")
        canvas.undo()
        assertUnchanged("Screen-surface undo is not a board mutation")
    }

    /// Previously untested auto-fading (`sharpiePersistent == false`) Sharpie lifecycle.
    @MainActor
    func testAutoFadingSharpieLifecycleEraseHideAndExpiry() async throws {
        let (state, defaults, suiteName) = makeCanvasTestState("fading", boardMode: .transparent)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        state.sharpiePersistent = false
        state.sharpieFadeDuration = 0.35
        state.selectTool(.sharpie)
        let canvas = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), state: state)
        canvas.syncBoardMode()

        func drawSharpie(y: CGFloat, ts: TimeInterval) {
            canvas.handlePointerDown(at: CGPoint(x: 100, y: y), isStylus: false, timestamp: ts)
            canvas.handlePointerDragged(at: CGPoint(x: 300, y: y), isStylus: false, timestamp: ts + 0.05)
            canvas.handlePointerUp(isStylus: false, timestamp: ts + 0.1)
        }

        drawSharpie(y: 100, ts: 1.0)
        XCTAssertEqual(canvas.screenFadingSharpieCountForTesting, 1)
        XCTAssertEqual(canvas.screenStrokeCount, 0, "Fading Sharpies are never committed strokes")
        XCTAssertFalse(canvas.canUndo, "Fading Sharpies never enter undo history")
        XCTAssertTrue(canvas.hasStrokes)
        XCTAssertTrue(canvas.hasAnyRetainedContent)

        // Eraser removes a still-fading Sharpie immediately without touching history
        state.selectTool(.eraser)
        canvas.handlePointerDown(at: CGPoint(x: 200, y: 100), isStylus: false, timestamp: 2.0)
        canvas.handlePointerUp(isStylus: false, timestamp: 2.01)
        XCTAssertEqual(canvas.screenFadingSharpieCountForTesting, 0)
        XCTAssertFalse(canvas.canUndo)

        // Hiding the overlay drops in-flight fades
        state.selectTool(.sharpie)
        drawSharpie(y: 200, ts: 3.0)
        XCTAssertEqual(canvas.screenFadingSharpieCountForTesting, 1)
        canvas.prepareForHide(autoClear: false)
        XCTAssertEqual(canvas.screenFadingSharpieCountForTesting, 0)
        XCTAssertFalse(canvas.hasAnyRetainedContent)

        // The GPU fade's completion removes the expired Sharpie on its own
        state.isOverlayVisible = true
        drawSharpie(y: 300, ts: 4.0)
        XCTAssertEqual(canvas.screenFadingSharpieCountForTesting, 1)
        let deadline = Date().addingTimeInterval(3.0)
        while canvas.screenFadingSharpieCountForTesting > 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(canvas.screenFadingSharpieCountForTesting, 0, "Expired fading Sharpie must be removed after its fade")
        XCTAssertFalse(canvas.hasStrokes)
    }

    /// `WhiteboardPDFExporter` coverage: valid single-page vector PDF framing pen, all-tier Sharpie and fills.
    @MainActor
    func testWhiteboardPDFExporterProducesValidSinglePagePDFForStrokesAndFills() throws {
        let black = BoardPaletteColor.defaultLightPalette[0].cgColor
        let pen = CommittedStroke(kind: .pen, points: [CGPoint(x: -500, y: 300), CGPoint(x: -300, y: 380), CGPoint(x: -100, y: 300)], lineWidth: 4, color: black, presetIndex: 0, contentsScale: 2)
        let sharpie = CommittedStroke(kind: .sharpie, points: [CGPoint(x: 0, y: 0), CGPoint(x: 400, y: 100)], lineWidth: 6, color: CGColor(srgbRed: 1, green: 0.2, blue: 0.3, alpha: 1), contentsScale: 2)
        let fill = CommittedFill(contours: [[CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100), CGPoint(x: 200, y: 200), CGPoint(x: 100, y: 200)]], color: black, opacity: 0.5, presetIndex: 0, contentsScale: 2)

        XCTAssertNil(WhiteboardPDFExporter.exportPDFData(strokes: [], fills: [], boardMode: .whiteboard))

        for mode in [BoardMode.whiteboard, .blackboard, .transparent] {
            let data = try XCTUnwrap(WhiteboardPDFExporter.exportPDFData(strokes: [pen, sharpie], fills: [fill], boardMode: mode))
            XCTAssertEqual(String(data: data.prefix(5), encoding: .ascii), "%PDF-")
            let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
            let document = try XCTUnwrap(CGPDFDocument(provider))
            XCTAssertEqual(document.numberOfPages, 1)
            let page = try XCTUnwrap(document.page(at: 1))
            let box = page.getBoxRect(.mediaBox)
            // Content spans x -500...400 (+ glow/padding) and y 0...380
            XCTAssertGreaterThanOrEqual(box.width, 900 + 2 * WhiteboardPDFExporter.pagePadding)
            XCTAssertGreaterThanOrEqual(box.height, 380 + 2 * WhiteboardPDFExporter.pagePadding)
            XCTAssertLessThan(box.width, 1300)
        }

        // Huge far-panned content is scaled down within the max page dimension instead of failing
        let far = CommittedStroke(kind: .pen, points: [CGPoint(x: -40_000, y: 0), CGPoint(x: 40_000, y: 10)], lineWidth: 4, color: black, contentsScale: 2)
        let hugeData = try XCTUnwrap(WhiteboardPDFExporter.exportPDFData(strokes: [far], boardMode: .whiteboard))
        let hugeBox = try XCTUnwrap(CGPDFDocument(try XCTUnwrap(CGDataProvider(data: hugeData as CFData)))?.page(at: 1)).getBoxRect(.mediaBox)
        XCTAssertLessThanOrEqual(hugeBox.width, 14_400)

        // L3: PDF Sharpie renders the same 4 tiers as the on-screen layer (tight 1–2 px outer glow)
        XCTAssertEqual(WhiteboardPDFExporter.SharpiePDFTier.all.count, 4)
        XCTAssertEqual(WhiteboardPDFExporter.SharpiePDFTier.all[0].widthMultiplier, 1.34, accuracy: 0.001)
        XCTAssertEqual(WhiteboardPDFExporter.SharpiePDFTier.all[0].alpha, 0.10, accuracy: 0.001)
        let layerTiers = ((sharpie.layer as? SharpieStrokeLayer)?.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
        XCTAssertEqual(layerTiers.count, 4)
        for (tier, layer) in zip(WhiteboardPDFExporter.SharpiePDFTier.all, layerTiers) {
            XCTAssertEqual(max(tier.minWidth, 6 * tier.widthMultiplier), layer.lineWidth, accuracy: 0.01)
            XCTAssertEqual(tier.alpha, layer.strokeColor?.alpha ?? 0, accuracy: 0.01)
        }
    }

    /// L3: translucent custom alpha on a default-RGB board swatch keeps its alpha; P3 colors clamp to 0...1.
    @MainActor
    func testWBAndPDFPresetMatchingRequiresAlphaAndClampsWideGamut() throws {
        let opaqueInk = BoardPaletteColor.defaultLightPalette[0].cgColor
        let translucentInk = try XCTUnwrap(opaqueInk.copy(alpha: 0.5))
        XCTAssertTrue(BoardPaletteColor.matchesDefaultPresetIncludingAlpha(opaqueInk, at: 0))
        XCTAssertFalse(BoardPaletteColor.matchesDefaultPresetIncludingAlpha(translucentInk, at: 0))

        let p3Space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let p3Red = try XCTUnwrap(CGColor(colorSpace: p3Space, components: [1, 0, 0, 1]))
        let strokes = [
            CommittedStroke(kind: .pen, points: [CGPoint(x: 0, y: 0), CGPoint(x: 50, y: 0)], lineWidth: 4, color: opaqueInk, presetIndex: 0, contentsScale: 2),
            CommittedStroke(kind: .pen, points: [CGPoint(x: 0, y: 20), CGPoint(x: 50, y: 20)], lineWidth: 4, color: translucentInk, presetIndex: 0, contentsScale: 2),
            CommittedStroke(kind: .pen, points: [CGPoint(x: 0, y: 40), CGPoint(x: 50, y: 40)], lineWidth: 4, color: p3Red, presetIndex: -1, contentsScale: 2)
        ]
        let snapshot = try XCTUnwrap(WhiteboardWBExporter.makeSnapshot(strokes: strokes))
        XCTAssertEqual(snapshot.strokes[0].presetIndex, 0)
        XCTAssertEqual(snapshot.strokes[0].color.a, 1.0, accuracy: 0.001)
        XCTAssertEqual(snapshot.strokes[1].presetIndex, -1, "Translucent custom swatch must not collapse onto the opaque preset")
        XCTAssertEqual(snapshot.strokes[1].color.a, 0.5, accuracy: 0.01)
        for payload in snapshot.strokes {
            for component in [payload.color.r, payload.color.g, payload.color.b, payload.color.a] {
                XCTAssertTrue((0.0...1.0).contains(component), "Exported color component \(component) must be clamped to 0...1")
            }
        }
        XCTAssertNotNil(WhiteboardPDFExporter.exportPDFData(strokes: strokes, boardMode: .blackboard))
    }

    /// M12: a small closed shape next to one huge Whiteboard line keeps full-resolution fill accuracy, and the
    /// Euclidean dilation never pushes the fill past a 45-degree stroke's centerline.
    @MainActor
    func testFloodFillLocalWindowAccuracyAndIsotropicDiagonalDilation() throws {
        func square(_ minX: CGFloat, _ minY: CGFloat, _ size: CGFloat) -> FloodFillEngine.BarrierStroke {
            let pts = [CGPoint(x: minX, y: minY), CGPoint(x: minX + size, y: minY), CGPoint(x: minX + size, y: minY + size),
                       CGPoint(x: minX, y: minY + size), CGPoint(x: minX, y: minY)]
            return FloodFillEngine.BarrierStroke(points: pts, boundingBox: StrokeGeometry.boundingBox(for: pts, lineWidth: 4), lineWidth: 4)
        }
        let longLinePts = [CGPoint(x: -3000, y: 950), CGPoint(x: 6000, y: 950)]
        let longLine = FloodFillEngine.BarrierStroke(points: longLinePts, boundingBox: StrokeGeometry.boundingBox(for: longLinePts, lineWidth: 4), lineWidth: 4)

        let contours = try XCTUnwrap(FloodFillEngine.computeContours(at: CGPoint(x: 1050, y: 1050), strokes: [square(1000, 1000, 100), longLine], gapTolerance: 2.5))
        let box = CommittedFill.computeBoundingBox(for: contours)
        // Fill should hug the square's centerline (within ~3 pt), not be quantized to ~6 pt grid cells
        XCTAssertEqual(box.minX, 1000, accuracy: 3.0)
        XCTAssertEqual(box.maxX, 1100, accuracy: 3.0)
        XCTAssertEqual(box.minY, 1000, accuracy: 3.0)
        XCTAssertEqual(box.maxY, 1100, accuracy: 3.0)

        // Diamond (45-degree edges) centred at (500, 500) with L1 radius 120
        let c = CGPoint(x: 500, y: 500)
        let r: CGFloat = 120
        let diamondPts = [CGPoint(x: c.x + r, y: c.y), CGPoint(x: c.x, y: c.y + r), CGPoint(x: c.x - r, y: c.y),
                          CGPoint(x: c.x, y: c.y - r), CGPoint(x: c.x + r, y: c.y)]
        let diamond = FloodFillEngine.BarrierStroke(points: diamondPts, boundingBox: StrokeGeometry.boundingBox(for: diamondPts, lineWidth: 3), lineWidth: 3)
        let diamondContours = try XCTUnwrap(FloodFillEngine.computeContours(at: c, strokes: [diamond], gapTolerance: 2.5))
        var maxExcess: CGFloat = -.infinity
        for loop in diamondContours {
            for p in loop {
                // Perpendicular distance beyond the centerline of the nearest 45-degree edge
                let excess = (abs(p.x - c.x) + abs(p.y - c.y) - r) / sqrt(2)
                maxExcess = max(maxExcess, excess)
            }
        }
        XCTAssertLessThan(maxExcess, 0.25, "Fill must not bleed past a diagonal stroke's centerline (max excess \(maxExcess) pt)")
    }

    @MainActor
    func testTissueBoxCoreCanvasSmoothingPatternAndWBParity() throws {
        // 1. Taubin corner-preserving smoothing: endpoints pinned, <4 unchanged, non-finite unchanged,
        //    sharp 90° corner preserved, jitter shrinks monotonically across 0.0 -> 0.5 -> 1.0.
        let shortPts = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 5), CGPoint(x: 20, y: 0)]
        XCTAssertEqual(StrokeGeometry.smoothStrokePoints(shortPts, amount: 1.0), shortPts)
        XCTAssertEqual(StrokeGeometry.smoothStrokePoints(shortPts, amount: .nan), shortPts)

        let cornerPts = [
            CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 20, y: 0),
            CGPoint(x: 20, y: 10), CGPoint(x: 20, y: 20), CGPoint(x: 20, y: 30)
        ]
        let smoothedCorner = StrokeGeometry.smoothStrokePoints(cornerPts, amount: 1.0)
        XCTAssertEqual(smoothedCorner.first, cornerPts.first)
        XCTAssertEqual(smoothedCorner.last, cornerPts.last)
        XCTAssertEqual(smoothedCorner[2].x, 20, accuracy: 0.5)
        XCTAssertEqual(smoothedCorner[2].y, 0, accuracy: 0.5)

        let jitterPts: [CGPoint] = (0..<24).map { i in
            CGPoint(x: CGFloat(i) * 8.0, y: (i % 2 == 0 ? 1.5 : -1.5))
        }
        func jitterEnergy(_ pts: [CGPoint]) -> Double {
            pts.dropFirst().dropLast().reduce(0.0) { $0 + Double(abs($1.y)) }
        }
        let s0 = StrokeGeometry.smoothStrokePoints(jitterPts, amount: 0.0)
        let s5 = StrokeGeometry.smoothStrokePoints(jitterPts, amount: 0.5)
        let s1 = StrokeGeometry.smoothStrokePoints(jitterPts, amount: 1.0)
        XCTAssertEqual(s0.first, jitterPts.first)
        XCTAssertEqual(s0.last, jitterPts.last)
        XCTAssertEqual(s1.first, jitterPts.first)
        XCTAssertEqual(s1.last, jitterPts.last)
        XCTAssertLessThan(jitterEnergy(s0), jitterEnergy(jitterPts))
        XCTAssertLessThan(jitterEnergy(s5), jitterEnergy(s0))
        XCTAssertLessThan(jitterEnergy(s1), jitterEnergy(s5))

        // 2. Pixel-snapped background geometry & tiles + Warm Paper exact RGB.
        XCTAssertEqual(BackgroundLineGeometry.lineThickness(displayScale: 1.0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(BackgroundLineGeometry.lineThickness(displayScale: 2.0), 0.5, accuracy: 0.0001)
        XCTAssertEqual(BackgroundLineGeometry.lineThickness(displayScale: 3.0), 1.0 / 3.0, accuracy: 0.0001)

        for scale in [CGFloat(2.0), CGFloat(3.0)] {
            let origins = BackgroundLineGeometry.snappedLineOrigins(offset: 13.37, span: 150, spacing: 30, displayScale: scale)
            XCTAssertFalse(origins.isEmpty)
            for o in origins {
                XCTAssertEqual(o * scale, (o * scale).rounded(), accuracy: 0.0001)
            }
            let snappedPan = BackgroundLineGeometry.snappedPanOffset(CGPoint(x: 47.37, y: -19.83), spacing: 30, displayScale: scale)
            XCTAssertEqual(snappedPan.x * scale, (snappedPan.x * scale).rounded(), accuracy: 0.0001)
            XCTAssertEqual(snappedPan.y * scale, (snappedPan.y * scale).rounded(), accuracy: 0.0001)
        }

        XCTAssertNil(BoardPatternRenderer.makePatternTile(boardMode: .transparent, pattern: .grid, spacing: 30, isWarmPaper: false, displayScale: 2.0))
        XCTAssertNil(BoardPatternRenderer.makePatternTile(boardMode: .whiteboard, pattern: .none, spacing: 30, isWarmPaper: false, displayScale: 2.0))
        for mode in [BoardMode.whiteboard, BoardMode.blackboard] {
            for pattern in [BoardPattern.dots, .grid, .ruled] {
                for size in [CGFloat(16), CGFloat(30), CGFloat(80)] {
                    for warm in [false, true] {
                        let tile = try XCTUnwrap(BoardPatternRenderer.makePatternTile(
                            boardMode: mode,
                            pattern: pattern,
                            spacing: size,
                            isWarmPaper: warm,
                            displayScale: 2.0
                        ))
                        XCTAssertEqual(tile.image.size.width, tile.snappedSpacing, accuracy: 0.001)
                        XCTAssertEqual(tile.image.size.height, tile.snappedSpacing, accuracy: 0.001)
                    }
                }
            }
        }

        let warmNS = try XCTUnwrap(NSColor(cgColor: BoardMode.whiteboard.cgColor(warmPaper: true))?.usingColorSpace(.sRGB))
        XCTAssertEqual(warmNS.redComponent, 250.0 / 255.0, accuracy: 0.002)
        XCTAssertEqual(warmNS.greenComponent, 245.0 / 255.0, accuracy: 0.002)
        XCTAssertEqual(warmNS.blueComponent, 235.0 / 255.0, accuracy: 0.002)

        // 3. SessionState persistence, clamping (including explicit 0.0 smoothing), descriptors & reset.
        let (state, defaults, suiteName) = makeCanvasTestState("tb-align")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(state.boardPatternSize, 30.0, accuracy: 0.001)
        XCTAssertFalse(state.boardWarmPaper)
        XCTAssertEqual(state.strokeSmoothing, 0.50, accuracy: 0.001)
        XCTAssertEqual(SessionState.strokeSmoothingDescriptor(for: 0.0), "Light")
        XCTAssertEqual(SessionState.strokeSmoothingDescriptor(for: 0.25), "Natural")
        XCTAssertEqual(SessionState.strokeSmoothingDescriptor(for: 0.50), "Smooth")
        XCTAssertEqual(SessionState.strokeSmoothingDescriptor(for: 0.75), "Silky")
        XCTAssertEqual(SessionState.strokeSmoothingDescriptor(for: 1.0), "Ultra")

        state.boardPatternSize = 120.0
        XCTAssertEqual(state.boardPatternSize, 80.0, accuracy: 0.001)
        state.boardPatternSize = 4.0
        XCTAssertEqual(state.boardPatternSize, 16.0, accuracy: 0.001)
        state.boardPatternSize = 44.0
        state.boardWarmPaper = true
        state.strokeSmoothing = 0.0
        state.flushPendingPersistence()

        let reloaded = SessionState(defaults: defaults)
        XCTAssertEqual(reloaded.boardPatternSize, 44.0, accuracy: 0.001)
        XCTAssertTrue(reloaded.boardWarmPaper)
        XCTAssertEqual(reloaded.strokeSmoothing, 0.0, accuracy: 0.001)

        reloaded.resetAllSettingsToDefaults()
        XCTAssertEqual(reloaded.boardPatternSize, 30.0, accuracy: 0.001)
        XCTAssertFalse(reloaded.boardWarmPaper)
        XCTAssertEqual(reloaded.strokeSmoothing, 0.50, accuracy: 0.001)

        // 4. .wb metadata parity (isHighlighter, groupId, sequential zOrder) & Warm Paper PDF export.
        let ink = BoardPaletteColor.defaultLightPalette[0].cgColor
        let fill = CommittedFill(
            contours: [[CGPoint(x: 0, y: 0), CGPoint(x: 80, y: 0), CGPoint(x: 80, y: 80), CGPoint(x: 0, y: 80)]],
            color: ink,
            opacity: 0.5,
            presetIndex: 0,
            contentsScale: 2.0
        )
        let stroke = CommittedStroke(
            kind: .pen,
            points: [CGPoint(x: 10, y: 10), CGPoint(x: 70, y: 70)],
            lineWidth: 3.0,
            color: ink,
            presetIndex: 0,
            contentsScale: 2.0
        )
        let wbData = try XCTUnwrap(WhiteboardWBExporter.exportWBData(strokes: [stroke], fills: [fill]))
        let decoded = try JSONDecoder().decode(WhiteboardWBExporter.WBDocument.self, from: wbData)
        XCTAssertEqual(decoded.fills.count, 1)
        XCTAssertEqual(decoded.strokes.count, 1)
        XCTAssertEqual(decoded.fills[0].zOrder, 0)
        XCTAssertNil(decoded.fills[0].groupId)
        XCTAssertEqual(decoded.strokes[0].zOrder, 1)
        XCTAssertFalse(decoded.strokes[0].isHighlighter)
        XCTAssertNil(decoded.strokes[0].groupId)

        let pdfData = try XCTUnwrap(WhiteboardPDFExporter.exportPDFData(
            strokes: [stroke],
            fills: [fill],
            boardMode: .whiteboard,
            isWarmPaper: true
        ))
        XCTAssertGreaterThan(pdfData.count, 100)
        let pdfDoc = try XCTUnwrap(CGPDFDocument(try XCTUnwrap(CGDataProvider(data: pdfData as CFData))))
        XCTAssertEqual(pdfDoc.numberOfPages, 1)
    }
}
