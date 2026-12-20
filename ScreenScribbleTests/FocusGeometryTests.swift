import AppKit
import CoreGraphics
import XCTest
@testable import ScreenScribble

final class FocusGeometryTests: XCTestCase {
    // `FocusCutoutLayout` (the old 5-strip layout) was dead code in production and has been removed together with
    // its 3 tests; the tests below exercise the real `FocusSpotlightLayer` and `AnnotationCanvasView` Focus paths.

    @MainActor
    private func makeFocusCanvasInWindow(
        state: SessionState,
        frame: NSRect = NSRect(x: 0, y: 0, width: 1200, height: 800)
    ) -> (AnnotationCanvasView, NSWindow) {
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(frame.origin)
        let canvas = AnnotationCanvasView(frame: NSRect(origin: .zero, size: frame.size), state: state)
        window.contentView = canvas
        canvas.frame = NSRect(origin: .zero, size: frame.size)
        return (canvas, window)
    }

    @MainActor
    private func makeFocusState(_ suiteName: String) -> (SessionState, UserDefaults) {
        let defaults = UserDefaults(suiteName: suiteName)!
        let state = SessionState(defaults: defaults)
        state.isOverlayVisible = true
        state.boardMode = .transparent
        state.selectTool(.focus)
        return (state, defaults)
    }

    /// M11(1): Apple Pencil hover delivered through the global `.mouseMoved` monitor must be treated as stylus input:
    /// it keeps sticky Pencil Lock engaged instead of being counted as a 4-step Mac mouse glide that unlocks it.
    @MainActor
    func testGlobalFocusStylusHoverKeepsStickyPencilLockAndMouseGlideStillUnlocks() {
        let suiteName = "com.screenscribble.tests.focusglobalstylus.\(UUID().uuidString)"
        let (state, defaults) = makeFocusState(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let (canvas, window) = makeFocusCanvasInWindow(state: state)
        defer { window.close() }

        canvas.handleTabletProximity(isEntering: true, at: 10.0)
        XCTAssertTrue(canvas.isStickyPencilLockEngaged)

        // Smooth 15 pt Pencil hover steps well past the 1.5 s grace window (would unlock if treated as mouse glide).
        for i in 0..<8 {
            canvas.handleGlobalFocusMouseMoved(
                screenPoint: NSPoint(x: 300 + CGFloat(i) * 15, y: 300),
                timestamp: 12.0 + Double(i) * 0.02,
                isStylus: true
            )
        }
        XCTAssertTrue(canvas.isStickyPencilLockEngaged, "Global Pencil hover must never unlock sticky Pencil Lock")
        XCTAssertTrue(canvas.isFocusSpotlightVisible, "Global Pencil hover should drive the Focus spotlight")

        // A genuine smooth Mac mouse glide after the grace window still unlocks it.
        for i in 0..<8 {
            canvas.handleGlobalFocusMouseMoved(
                screenPoint: NSPoint(x: 300 + CGFloat(i) * 15, y: 400),
                timestamp: 20.0 + Double(i) * 0.02,
                isStylus: false
            )
        }
        XCTAssertFalse(canvas.isStickyPencilLockEngaged, "Smooth mouse glide should still unlock sticky Pencil Lock")
    }

    /// M11(1): a rejected / off-display global delivery must not claim its timestamp and swallow the same-timestamp
    /// local Pencil hover this display should render.
    @MainActor
    func testRejectedGlobalFocusEventDoesNotSwallowSameTimestampLocalHover() async throws {
        let suiteName = "com.screenscribble.tests.focusglobalts.\(UUID().uuidString)"
        let (state, defaults) = makeFocusState(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let (canvas, window) = makeFocusCanvasInWindow(state: state)
        defer { window.close() }

        canvas.handleGlobalFocusMouseMoved(screenPoint: NSPoint(x: -4000, y: -4000), timestamp: 30.0, isStylus: false)
        XCTAssertFalse(canvas.isFocusSpotlightVisible)

        canvas.handlePointerMoved(at: CGPoint(x: 320, y: 280), isStylus: true, timestamp: 30.0)
        XCTAssertTrue(canvas.isFocusSpotlightVisible, "Same-timestamp local Pencil hover must not be deduplicated away")
        XCTAssertEqual(canvas.currentFocusTileFrame.midX, 320, accuracy: 1.0)
        XCTAssertEqual(canvas.currentFocusTileFrame.midY, 280, accuracy: 1.0)

        // The accepted local event DID claim timestamp 30.0, so a duplicate global delivery is ignored.
        canvas.handleGlobalFocusMouseMoved(screenPoint: NSPoint(x: 600, y: 600), timestamp: 30.0, isStylus: true)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(canvas.currentFocusTileFrame.midX, 320, accuracy: 1.0)
    }

    /// M11(2): trackpad momentum scroll delivered to this display after the cursor left it must not resize/redraw Focus.
    @MainActor
    func testFocusScrollWheelIgnoresOffDisplayMomentumEvents() throws {
        let suiteName = "com.screenscribble.tests.focusscroll.\(UUID().uuidString)"
        let (state, defaults) = makeFocusState(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let (canvas, window) = makeFocusCanvasInWindow(state: state)
        defer { window.close() }

        canvas.handlePointerMoved(at: CGPoint(x: 300, y: 300), isStylus: false, timestamp: 40.0)
        XCTAssertTrue(canvas.isFocusSpotlightVisible)
        let radiusBefore = state.focusRadius
        let tileBefore = canvas.currentFocusTileFrame

        func makeScroll(atCGLocation location: CGPoint) throws -> NSEvent {
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 12, wheel2: 0, wheel3: 0))
            cg.location = location
            return try XCTUnwrap(NSEvent(cgEvent: cg))
        }

        // Far off this display (negative AppKit coordinates).
        let offDisplay = try makeScroll(atCGLocation: CGPoint(x: -6000, y: 60000))
        XCTAssertFalse(canvas.bounds.contains(canvas.convert(offDisplay.locationInWindow, from: nil)))
        canvas.scrollWheel(with: offDisplay)
        XCTAssertEqual(state.focusRadius, radiusBefore, accuracy: 0.001, "Off-display momentum must not resize Focus")
        XCTAssertEqual(canvas.currentFocusTileFrame, tileBefore, "Off-display momentum must not move/black out Focus")
        XCTAssertTrue(canvas.isFocusSpotlightVisible)

        // Positive control: an in-bounds scroll still adjusts the radius.
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        guard mainHeight > 0 else { return }
        let inside = try makeScroll(atCGLocation: CGPoint(x: 300, y: mainHeight - 300))
        guard canvas.bounds.contains(canvas.convert(inside.locationInWindow, from: nil)), abs(inside.scrollingDeltaY) > 0.01 else { return }
        canvas.scrollWheel(with: inside)
        XCTAssertNotEqual(state.focusRadius, radiusBefore, accuracy: 0.001)
    }

    @MainActor
    func testFocusSpotlightLayerUsesPartialDirtyRectsAndAvoidsOffscreenGroupOpacity() {
        let spotlight = FocusSpotlightLayer()
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 720)
        spotlight.frame = bounds

        spotlight.setActive(true, center: CGPoint(x: 400, y: 360), radius: 120, dimOpacity: 0.62, scale: 2.0)
        spotlight.displayIfNeeded()

        // Must never trigger full-screen offscreen FBO rendering (OBS ScreenCaptureKit bottleneck)
        XCTAssertFalse(spotlight.allowsGroupOpacity)
        XCTAssertTrue((spotlight.sublayers ?? []).isEmpty)
        XCTAssertEqual(spotlight.opacity, Float(0.62), accuracy: 0.0001)
        XCTAssertFalse(spotlight.isHidden)
        XCTAssertEqual(spotlight.currentTileFrame.width, (120 + FocusSpotlightLayer.solidRimPadding) * 2, accuracy: 0.01)

        // Small cursor move must invalidate ONLY the localized old ∪ new spotlight region (< 15% of display),
        // never the full 100% display (prevents Sidecar & OBS ScreenCaptureKit frame drops).
        spotlight.updateCursor(to: CGPoint(x: 420, y: 365), radius: 120, dimOpacity: 0.62, scale: 2.0)
        XCTAssertEqual(spotlight.lastInvalidatedRects.count, 1)
        let smallMoveDirtyArea = spotlight.lastInvalidatedRects.reduce(0) { $0 + area($1) }
        XCTAssertLessThan(smallMoveDirtyArea, area(bounds) * 0.15)
        spotlight.displayIfNeeded()

        // Large jump invalidates two disjoint small rects instead of the full display
        spotlight.updateCursor(to: CGPoint(x: 1000, y: 365), radius: 120, dimOpacity: 0.62, scale: 2.0)
        XCTAssertEqual(spotlight.lastInvalidatedRects.count, 2)
        let jumpDirtyArea = spotlight.lastInvalidatedRects.reduce(0) { $0 + area($1) }
        XCTAssertLessThan(jumpDirtyArea, area(bounds) * 0.20)
        spotlight.displayIfNeeded()

        // Resizing while stationary expands cutout cleanly and updates GPU opacity
        spotlight.updateAppearance(radius: 180, dimOpacity: 0.50, scale: 2.0)
        XCTAssertEqual(spotlight.currentTileFrame.width, (180 + FocusSpotlightLayer.solidRimPadding) * 2, accuracy: 0.01)
        XCTAssertFalse(spotlight.allowsGroupOpacity)
        XCTAssertTrue((spotlight.sublayers ?? []).isEmpty)
        XCTAssertEqual(spotlight.opacity, Float(0.50), accuracy: 0.0001)
        spotlight.displayIfNeeded()

        // Changing ONLY dimOpacity modulates GPU layer.opacity with zero CPU backing-store invalidation
        spotlight.updateAppearance(radius: 180, dimOpacity: 0.85, scale: 2.0)
        XCTAssertFalse(spotlight.allowsGroupOpacity)
        XCTAssertTrue((spotlight.sublayers ?? []).isEmpty)
        XCTAssertEqual(spotlight.opacity, Float(0.85), accuracy: 0.0001)
        XCTAssertTrue(spotlight.lastInvalidatedRects.isEmpty)

        // Deactivating releases backing-store VRAM cleanly
        spotlight.setActive(false, center: .zero, radius: 180, dimOpacity: 0.85, scale: 2.0)
        XCTAssertTrue(spotlight.isHidden)
        XCTAssertNil(spotlight.contents)
    }

    private func area(_ rect: CGRect) -> CGFloat {
        max(0, rect.width) * max(0, rect.height)
    }
}
