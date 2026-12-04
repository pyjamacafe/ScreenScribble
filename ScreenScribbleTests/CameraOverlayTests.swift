import AppKit
import XCTest
@testable import ScreenScribble

final class CameraOverlayTests: XCTestCase {
    func testAspectRatioSizingAndCircleOverride() {
        XCTAssertEqual(
            CameraAspectRatio.ratio16x9.size(forBaseWidth: 320, shape: .roundedRect),
            CGSize(width: 320, height: 180)
        )
        XCTAssertEqual(
            CameraAspectRatio.ratio4x3.size(forBaseWidth: 280, shape: .roundedRect),
            CGSize(width: 280, height: 210)
        )
        XCTAssertEqual(
            CameraAspectRatio.ratio1x1.size(forBaseWidth: 240, shape: .squircle),
            CGSize(width: 240, height: 240)
        )
        XCTAssertEqual(
            CameraAspectRatio.ratio3x4.size(forBaseWidth: 240, shape: .roundedRect),
            CGSize(width: 240, height: 320)
        )

        // Circle always enforces a 1:1 square bounding box regardless of aspect ratio
        XCTAssertEqual(
            CameraAspectRatio.ratio16x9.size(forBaseWidth: 260, shape: .circle),
            CGSize(width: 260, height: 260)
        )
    }

    func testSmartPositionPlacementAndMagneticCornerSnapping() {
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 280, height: 210)

        let bottomRight = CameraSmartPosition.bottomRight.frame(for: size, in: visible, margin: 24)
        XCTAssertEqual(bottomRight, NSRect(x: 1136, y: 24, width: 280, height: 210))

        let topLeft = CameraSmartPosition.topLeft.frame(for: size, in: visible, margin: 24)
        XCTAssertEqual(topLeft, NSRect(x: 24, y: 666, width: 280, height: 210))

        // Dropping within snapThreshold (44pt) of Bottom Right snaps cleanly to Bottom Right
        let nearBottomRight = CameraSmartPosition.snappedFrame(
            from: NSPoint(x: 1118, y: 38),
            size: size,
            in: visible,
            snapThreshold: 44,
            margin: 24
        )
        XCTAssertEqual(nearBottomRight.snappedPosition, .bottomRight)
        XCTAssertEqual(nearBottomRight.frame, bottomRight)

        // Dropping in the middle of the screen preserves the free-dragged origin
        let midDrop = CameraSmartPosition.snappedFrame(
            from: NSPoint(x: 520, y: 340),
            size: size,
            in: visible,
            snapThreshold: 44,
            margin: 24
        )
        XCTAssertNil(midDrop.snappedPosition)
        XCTAssertEqual(midDrop.frame.origin, NSPoint(x: 520, y: 340))

        // Corner cycling order
        XCTAssertEqual(CameraSmartPosition.bottomRight.nextCorner, .bottomLeft)
        XCTAssertEqual(CameraSmartPosition.bottomLeft.nextCorner, .topLeft)
        XCTAssertEqual(CameraSmartPosition.topLeft.nextCorner, .topRight)
        XCTAssertEqual(CameraSmartPosition.topRight.nextCorner, .bottomRight)
    }

    @MainActor
    func testMultiCameraSelectionAutoAssignsCornersAndIsolatesIndividualSettings() {
        let suiteName = "com.screenscribble.tests.multicamera.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)

        // Disabled by default on fresh install (zero camera prompt)
        XCTAssertFalse(state.showCameraOverlay)
        XCTAssertTrue(state.enabledCameraIDs.isEmpty)

        // Enable three cameras simultaneously — each automatically gets a distinct unoccupied corner
        state.setCameraEnabled(true, for: "cam-continuity-iphone")
        state.setCameraEnabled(true, for: "cam-facetime-hd")
        state.setCameraEnabled(true, for: "cam-usb-desk")

        XCTAssertEqual(state.enabledCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd", "cam-usb-desk"])
        XCTAssertEqual(state.profile(for: "cam-continuity-iphone").position, .bottomRight)
        XCTAssertEqual(state.profile(for: "cam-facetime-hd").position, .bottomLeft)
        XCTAssertEqual(state.profile(for: "cam-usb-desk").position, .topLeft)

        // Customize camera A with out-of-range values to verify clamping + full isolation
        state.setProfile(
            CameraDeviceProfile(
                aspectRatio: .ratio7x5,
                shape: .roundedRect,
                edgeStyle: .feathered,
                backgroundMode: .transparentCutout,
                width: 999,
                cornerRadius: 40,
                edgeFeatherAmount: 0.99,
                borderWidth: 15,
                isMirrored: false,
                zoom: 9.0,
                position: .centerRight,
                customOrigin: nil,
                hoverBehavior: .fadeClickThrough,
                hoverOpacity: -0.2
            ),
            for: "cam-continuity-iphone"
        )

        let savedA = state.profile(for: "cam-continuity-iphone")
        XCTAssertEqual(savedA.aspectRatio, .ratio7x5)
        XCTAssertEqual(savedA.edgeStyle, .feathered)
        XCTAssertEqual(savedA.backgroundMode, .transparentCutout)
        XCTAssertEqual(savedA.width, CameraDeviceProfile.widthRange.upperBound)
        XCTAssertEqual(savedA.edgeFeatherAmount, CameraDeviceProfile.edgeFeatherRange.upperBound, accuracy: 0.001)
        XCTAssertEqual(savedA.borderWidth, CameraDeviceProfile.borderWidthRange.upperBound)
        XCTAssertEqual(savedA.zoom, CameraDeviceProfile.zoomRange.upperBound, accuracy: 0.001)
        XCTAssertFalse(savedA.isMirrored)
        XCTAssertEqual(savedA.position, .centerRight)
        XCTAssertEqual(savedA.hoverBehavior, .fadeClickThrough)
        XCTAssertEqual(savedA.hoverOpacity, 0.0, accuracy: 0.001)

        // Customize camera B independently (different shape, edge style, background mode, hover, and free-drag origin)
        var camB = state.profile(for: "cam-facetime-hd")
        camB.aspectRatio = .ratio5x7
        camB.shape = .circle
        camB.edgeStyle = .clean
        camB.backgroundMode = .blurredBackground
        camB.hoverBehavior = .fadeAndBlur
        camB.hoverOpacity = 0.35
        state.setProfile(camB, for: "cam-facetime-hd")
        state.commitCameraDrag(for: "cam-facetime-hd", origin: CGPoint(x: 410, y: 260), snappedPosition: nil)

        state.showCameraOverlay = true

        // Reload from UserDefaults — verifies multi-camera selection and individual profiles persist
        let reloaded = SessionState(defaults: defaults)
        XCTAssertTrue(reloaded.showCameraOverlay)
        XCTAssertEqual(reloaded.enabledCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd", "cam-usb-desk"])

        let reloadedA = reloaded.profile(for: "cam-continuity-iphone")
        let reloadedB = reloaded.profile(for: "cam-facetime-hd")
        let reloadedC = reloaded.profile(for: "cam-usb-desk")

        XCTAssertEqual(reloadedA.aspectRatio, .ratio7x5)
        XCTAssertEqual(reloadedA.edgeStyle, .feathered)
        XCTAssertEqual(reloadedA.backgroundMode, .transparentCutout)
        XCTAssertEqual(reloadedA.hoverBehavior, .fadeClickThrough)
        XCTAssertEqual(reloadedA.hoverOpacity, 0.0, accuracy: 0.001)
        XCTAssertEqual(reloadedA.position, .centerRight)

        XCTAssertEqual(reloadedB.shape, .circle)
        XCTAssertEqual(reloadedB.edgeStyle, .clean)
        XCTAssertEqual(reloadedB.backgroundMode, .blurredBackground)
        XCTAssertEqual(reloadedB.hoverBehavior, .fadeAndBlur)
        XCTAssertEqual(reloadedB.hoverOpacity, 0.35, accuracy: 0.001)
        XCTAssertEqual(reloadedB.customOrigin, CGPoint(x: 410, y: 260))

        XCTAssertEqual(reloadedC.position, .topLeft)
        XCTAssertEqual(reloadedC.edgeStyle, .feathered)
        XCTAssertEqual(reloadedC.backgroundMode, .off)

        // Snapping camera B clears only camera B's custom origin
        reloaded.snapCamera("cam-facetime-hd", to: .centerLeft)
        XCTAssertNil(reloaded.profile(for: "cam-facetime-hd").customOrigin)
        XCTAssertEqual(reloaded.profile(for: "cam-facetime-hd").position, .centerLeft)

        // Cycling all active cameras rotates every enabled camera independently
        reloaded.cycleAllCameraPositions()
        XCTAssertEqual(reloaded.profile(for: "cam-continuity-iphone").position, .bottomRight) // centerRight -> bottomRight
        XCTAssertEqual(reloaded.profile(for: "cam-facetime-hd").position, .bottomRight) // centerLeft -> bottomRight
        XCTAssertEqual(reloaded.profile(for: "cam-usb-desk").position, .topRight) // topLeft -> topRight

        // Disabling one camera keeps the others enabled
        reloaded.setCameraEnabled(false, for: "cam-usb-desk")
        XCTAssertEqual(reloaded.enabledCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd"])

        // Global toggle hides all activated cameras without losing enabledCameraIDs or individual profiles,
        // and toggling back on restores all activated cameras.
        reloaded.toggleCameraOverlay()
        XCTAssertFalse(reloaded.showCameraOverlay)
        XCTAssertEqual(reloaded.enabledCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd"])

        reloaded.toggleCameraOverlay()
        XCTAssertTrue(reloaded.showCameraOverlay)
        XCTAssertEqual(reloaded.enabledCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd"])
        XCTAssertEqual(reloaded.profile(for: "cam-continuity-iphone").edgeStyle, .feathered)
        XCTAssertEqual(reloaded.profile(for: "cam-facetime-hd").edgeStyle, .clean)
    }

    func testOrientationAspectRatioFlippingAndCenterPlacement() {
        XCTAssertEqual(CameraAspectRatio.ratio7x5.orientation, .landscape)
        XCTAssertEqual(CameraAspectRatio.ratio5x7.orientation, .portrait)
        XCTAssertEqual(CameraAspectRatio.ratio7x5.flipped(to: .portrait), .ratio5x7)
        XCTAssertEqual(CameraAspectRatio.ratio5x7.flipped(to: .landscape), .ratio7x5)
        XCTAssertEqual(CameraAspectRatio.ratio16x9.flipped(to: .portrait), .ratio9x16)
        XCTAssertEqual(CameraAspectRatio.ratio4x3.flipped(to: .portrait), .ratio3x4)
        XCTAssertEqual(CameraAspectRatio.ratio1x1.flipped(to: .portrait), .ratio1x1)

        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 280, height: 200)
        let leftFrame = CameraSmartPosition.centerLeft.frame(for: size, in: visible, margin: 24)
        let rightFrame = CameraSmartPosition.centerRight.frame(for: size, in: visible, margin: 24)

        XCTAssertEqual(leftFrame.minX, 24)
        XCTAssertEqual(leftFrame.midY, visible.midY, accuracy: 1.0)
        XCTAssertEqual(rightFrame.maxX, visible.maxX - 24)
        XCTAssertEqual(rightFrame.midY, visible.midY, accuracy: 1.0)

        // Legacy edge styles decode gracefully
        let legacyBlurred = try? JSONDecoder().decode(CameraEdgeStyle.self, from: Data(#""blurredEdge""#.utf8))
        let legacyGlass = try? JSONDecoder().decode(CameraEdgeStyle.self, from: Data(#""liquidGlass""#.utf8))
        XCTAssertEqual(legacyBlurred, .feathered)
        XCTAssertEqual(legacyGlass, .clean)
    }

    func testCameraWindowLevelAllowsStrokesOnTopWhenHoverBehaviorIsOff() {
        // Transparent mode + hover OFF: camera sits below CanvasPanel strokes
        let transparentOff = CameraOverlayPanel.targetWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .transparent,
            optionKeyHeld: false
        )
        XCTAssertLessThan(transparentOff.rawValue, CanvasPanel.transparentLevel.rawValue)

        // Whiteboard mode + hover OFF: camera sits ABOVE opaque board backdrop and BELOW CanvasPanel strokes
        let boardOff = CameraOverlayPanel.targetWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .whiteboard,
            optionKeyHeld: false
        )
        XCTAssertGreaterThan(boardOff.rawValue, CanvasPanel.boardBackdropLevel.rawValue)
        XCTAssertLessThan(boardOff.rawValue, CanvasPanel.boardLevel.rawValue)

        // Holding Option temporarily promotes camera above strokes so dragging/right-click works
        let boardOffOption = CameraOverlayPanel.targetWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .whiteboard,
            optionKeyHeld: true
        )
        XCTAssertEqual(boardOffOption, CanvasPanel.floatingOverlayLevel)

        // Hover enabled (Fade / Fade & Blur / Click-Through): camera stays on top of strokes
        let boardFade = CameraOverlayPanel.targetWindowLevel(
            hoverBehavior: .fade,
            isOverlayVisible: true,
            boardMode: .whiteboard,
            optionKeyHeld: false
        )
        XCTAssertEqual(boardFade, CanvasPanel.floatingOverlayLevel)

        // Tucked camera handle stays at floatingOverlayLevel so it is always clickable
        let boardOffTucked = CameraOverlayPanel.targetWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .whiteboard,
            optionKeyHeld: false,
            isTucked: true
        )
        XCTAssertEqual(boardOffTucked, CanvasPanel.floatingOverlayLevel)
    }

    func testCameraTuckEdgeDetectionAndFrameGeometry() {
        let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let secondaryRight = NSRect(x: 1440, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 280, height: 210)

        // Dragged past outer left edge -> tucks left
        let pastLeft = NSRect(x: -90, y: 300, width: size.width, height: size.height)
        XCTAssertEqual(
            CameraTuckEdge.detectedTuckEdge(for: pastLeft, in: primary, allScreenFrames: [primary]),
            .left
        )

        // Dragged past outer right edge -> tucks right
        let pastRight = NSRect(x: 1440 - size.width + 90, y: 300, width: size.width, height: size.height)
        XCTAssertEqual(
            CameraTuckEdge.detectedTuckEdge(for: pastRight, in: primary, allScreenFrames: [primary]),
            .right
        )

        // Dragged across inner boundary between two adjacent displays -> does NOT tuck
        XCTAssertNil(
            CameraTuckEdge.detectedTuckEdge(for: pastRight, in: primary, allScreenFrames: [primary, secondaryRight])
        )

        // Centered on screen -> does NOT tuck
        let centered = NSRect(x: 500, y: 300, width: size.width, height: size.height)
        XCTAssertNil(
            CameraTuckEdge.detectedTuckEdge(for: centered, in: primary, allScreenFrames: [primary])
        )

        // Tucked frame leaves exactly handlePeekWidth peeking out on the edge
        let leftTucked = CameraTuckEdge.left.tuckedFrame(for: size, currentY: 320, in: primary)
        XCTAssertEqual(leftTucked.maxX, primary.minX + CameraTuckEdge.handlePeekWidth)
        XCTAssertEqual(leftTucked.minY, 320)

        let rightTucked = CameraTuckEdge.right.tuckedFrame(for: size, currentY: 320, in: primary)
        XCTAssertEqual(rightTucked.minX, primary.maxX - CameraTuckEdge.handlePeekWidth)
        XCTAssertEqual(rightTucked.minY, 320)

        // Untucking slides back cleanly onto the screen at the same Y
        let leftUntucked = CameraTuckEdge.left.untuckedFrame(for: size, currentY: 320, in: primary, margin: 24)
        XCTAssertEqual(leftUntucked.minX, 24)
        XCTAssertEqual(leftUntucked.minY, 320)

        let rightUntucked = CameraTuckEdge.right.untuckedFrame(for: size, currentY: 320, in: primary, margin: 24)
        XCTAssertEqual(rightUntucked.maxX, primary.maxX - 24)
        XCTAssertEqual(rightUntucked.minY, 320)
    }

    @MainActor
    func testCameraStartTuckedSettingAndLiveMagneticLatching() {
        let suiteName = "com.screenscribble.tests.cameralatch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        var profile = state.profile(for: "cam-a")
        XCTAssertFalse(profile.startTucked)
        profile.startTucked = true
        profile.position = .topLeft
        state.setProfile(profile, for: "cam-a")

        let reloaded = SessionState(defaults: defaults)
        let reloadedProfile = reloaded.profile(for: "cam-a")
        XCTAssertTrue(reloadedProfile.startTucked)
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        XCTAssertEqual(reloadedProfile.preferredTuckEdge(in: screen), .left)

        // Live magnetic latching during drag
        let size = CGSize(width: 280, height: 210)
        let topLeftAnchor = CameraSmartPosition.topLeft.frame(for: size, in: screen).origin

        // Within latchThreshold (32 pt) -> latches directly to topLeftAnchor
        let nearTopLeft = NSPoint(x: topLeftAnchor.x + 20, y: topLeftAnchor.y - 12)
        let latched = CameraSmartPosition.latchedDragOrigin(
            rawOrigin: nearTopLeft,
            size: size,
            in: screen
        )
        XCTAssertEqual(latched.latchedPosition, .topLeft)
        XCTAssertEqual(latched.origin, topLeftAnchor)

        // Hysteresis: stays latched at 38 pt (< releaseThreshold 46 pt) when already latched
        let hysteresisPoint = NSPoint(x: topLeftAnchor.x + 38, y: topLeftAnchor.y)
        let stillLatched = CameraSmartPosition.latchedDragOrigin(
            rawOrigin: hysteresisPoint,
            size: size,
            in: screen,
            currentLatchedPosition: .topLeft
        )
        XCTAssertEqual(stillLatched.latchedPosition, .topLeft)
        XCTAssertEqual(stillLatched.origin, topLeftAnchor)

        // Beyond releaseThreshold -> unlatches smoothly to raw origin
        let pulledAway = NSPoint(x: topLeftAnchor.x + 60, y: topLeftAnchor.y)
        let unlatched = CameraSmartPosition.latchedDragOrigin(
            rawOrigin: pulledAway,
            size: size,
            in: screen,
            currentLatchedPosition: .topLeft
        )
        XCTAssertNil(unlatched.latchedPosition)
        XCTAssertEqual(unlatched.origin, pulledAway)

        // Pushing past the outer left edge immediately releases latch so PiP tucking is never blocked
        let pushingOffLeft = NSPoint(x: -10, y: topLeftAnchor.y)
        let offEdge = CameraSmartPosition.latchedDragOrigin(
            rawOrigin: pushingOffLeft,
            size: size,
            in: screen,
            currentLatchedPosition: .topLeft
        )
        XCTAssertNil(offEdge.latchedPosition)
        XCTAssertEqual(offEdge.origin, pushingOffLeft)
    }

    @MainActor
    func testStopAllExecutesTeardownAfterRemovingControllers() {
        let manager = CameraCaptureManager()
        let session = manager.session(for: "synthetic-camera-id")
        XCTAssertFalse(session.isRunning)

        let panel = CameraOverlayPanel(
            cameraID: "synthetic-camera-id",
            cameraName: "Test Camera",
            session: session,
            profile: .default
        )
        panel.detachSession()
        panel.close()

        let stoppedExpectation = expectation(description: "stopAll completes teardown for removed controller")
        manager.stopAll {
            stoppedExpectation.fulfill()
        }

        wait(for: [stoppedExpectation], timeout: 2.0)
        XCTAssertFalse(manager.isRunning)
        XCTAssertFalse(session.isRunning)
        XCTAssertTrue(session.inputs.isEmpty)
        XCTAssertTrue(session.outputs.isEmpty)
    }
}
