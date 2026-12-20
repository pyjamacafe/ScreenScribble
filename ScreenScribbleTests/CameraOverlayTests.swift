import AppKit
import AVFoundation
import os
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

        // Disabled by default on fresh install (zero camera prompt, no auto-selected camera)
        XCTAssertFalse(state.showCameraOverlay)
        XCTAssertTrue(state.selectedCameraIDs.isEmpty)
        XCTAssertTrue(state.enabledCameraIDs.isEmpty)

        // Enable three cameras simultaneously — each automatically gets selected & a distinct unoccupied corner
        state.setCameraEnabled(true, for: "cam-continuity-iphone")
        state.setCameraEnabled(true, for: "cam-facetime-hd")
        state.setCameraEnabled(true, for: "cam-usb-desk")

        XCTAssertEqual(state.selectedCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd", "cam-usb-desk"])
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
        XCTAssertEqual(savedA.width, CameraDeviceProfile.widthRange.upperBound)
        XCTAssertEqual(savedA.edgeFeatherAmount, CameraDeviceProfile.edgeFeatherRange.upperBound, accuracy: 0.001)
        XCTAssertEqual(savedA.borderWidth, CameraDeviceProfile.borderWidthRange.upperBound)
        XCTAssertEqual(savedA.zoom, CameraDeviceProfile.zoomRange.upperBound, accuracy: 0.001)
        XCTAssertFalse(savedA.isMirrored)
        XCTAssertEqual(savedA.position, .centerRight)
        XCTAssertEqual(savedA.hoverBehavior, .fadeClickThrough)
        XCTAssertEqual(savedA.hoverOpacity, 0.0, accuracy: 0.001)

        // Customize camera B independently (different shape, edge style, hover, and free-drag origin)
        var camB = state.profile(for: "cam-facetime-hd")
        camB.aspectRatio = .ratio5x7
        camB.shape = .circle
        camB.edgeStyle = .clean
        camB.hoverBehavior = .fadeAndBlur
        camB.hoverOpacity = 0.35
        state.setProfile(camB, for: "cam-facetime-hd")
        state.commitCameraDrag(for: "cam-facetime-hd", origin: CGPoint(x: 410, y: 260), snappedPosition: nil)

        state.showCameraOverlay = true

        // Reload from UserDefaults — verifies multi-camera selection and individual profiles persist
        let reloaded = SessionState(defaults: defaults)
        XCTAssertTrue(reloaded.showCameraOverlay)
        XCTAssertEqual(reloaded.selectedCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd", "cam-usb-desk"])
        XCTAssertEqual(reloaded.enabledCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd", "cam-usb-desk"])

        let reloadedA = reloaded.profile(for: "cam-continuity-iphone")
        let reloadedB = reloaded.profile(for: "cam-facetime-hd")
        let reloadedC = reloaded.profile(for: "cam-usb-desk")

        XCTAssertEqual(reloadedA.aspectRatio, .ratio7x5)
        XCTAssertEqual(reloadedA.edgeStyle, .feathered)
        XCTAssertEqual(reloadedA.hoverBehavior, .fadeClickThrough)
        XCTAssertEqual(reloadedA.hoverOpacity, 0.0, accuracy: 0.001)
        XCTAssertEqual(reloadedA.position, .centerRight)

        XCTAssertEqual(reloadedB.shape, .circle)
        XCTAssertEqual(reloadedB.edgeStyle, .clean)
        XCTAssertEqual(reloadedB.hoverBehavior, .fadeAndBlur)
        XCTAssertEqual(reloadedB.hoverOpacity, 0.35, accuracy: 0.001)
        XCTAssertEqual(reloadedB.customOrigin, CGPoint(x: 410, y: 260))

        XCTAssertEqual(reloadedC.position, .topLeft)
        XCTAssertEqual(reloadedC.edgeStyle, .feathered)

        // Snapping camera B clears only camera B's custom origin
        reloaded.snapCamera("cam-facetime-hd", to: .centerLeft)
        XCTAssertNil(reloaded.profile(for: "cam-facetime-hd").customOrigin)
        XCTAssertEqual(reloaded.profile(for: "cam-facetime-hd").position, .centerLeft)

        // Cycling all active cameras rotates every enabled camera independently
        reloaded.cycleAllCameraPositions()
        XCTAssertEqual(reloaded.profile(for: "cam-continuity-iphone").position, .bottomRight) // centerRight -> bottomRight
        XCTAssertEqual(reloaded.profile(for: "cam-facetime-hd").position, .bottomRight) // centerLeft -> bottomRight
        XCTAssertEqual(reloaded.profile(for: "cam-usb-desk").position, .topRight) // topLeft -> topRight

        // Hiding one camera disables its overlay while keeping it in selectedCameraIDs (menu bar & tabs)
        reloaded.setCameraEnabled(false, for: "cam-usb-desk")
        XCTAssertEqual(reloaded.enabledCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd"])
        XCTAssertEqual(reloaded.selectedCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd", "cam-usb-desk"])

        // Disconnecting removes it from both selectedCameraIDs and enabledCameraIDs
        reloaded.setCameraSelected(false, for: "cam-usb-desk")
        XCTAssertEqual(reloaded.selectedCameraIDs, ["cam-continuity-iphone", "cam-facetime-hd"])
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

        // H14: Full-screen camera never drops below .statusBar (stays at floatingOverlayLevel even when hover == .off)
        let transparentOffFullScreen = CameraOverlayPanel.targetWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .transparent,
            optionKeyHeld: false,
            isTucked: false,
            isFullScreen: true
        )
        XCTAssertEqual(transparentOffFullScreen, CanvasPanel.floatingOverlayLevel)
        XCTAssertGreaterThanOrEqual(transparentOffFullScreen.rawValue, NSWindow.Level.statusBar.rawValue)

        let boardOffFullScreen = CameraOverlayPanel.targetWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .whiteboard,
            optionKeyHeld: false,
            isTucked: false,
            isFullScreen: true
        )
        XCTAssertEqual(boardOffFullScreen, CanvasPanel.floatingOverlayLevel)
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

    @MainActor
    func testExplicitCameraSelectionMigrationKnownNamesAndNoAutoFallback() {
        // Never auto-connects unselected cameras or falls back to a default camera when empty.
        XCTAssertEqual(
            OverlayWindowManager.resolveActiveCameraIDs(
                selectedCameraIDs: [],
                enabledCameraIDs: [],
                connectedDeviceIDs: ["cam-1", "cam-2"]
            ),
            []
        )
        XCTAssertEqual(
            OverlayWindowManager.resolveActiveCameraIDs(
                selectedCameraIDs: ["cam-2"],
                enabledCameraIDs: ["cam-1", "cam-2", "cam-offline"],
                connectedDeviceIDs: ["cam-1", "cam-2"]
            ),
            ["cam-2"]
        )

        let suiteName = "com.screenscribble.tests.explicitcams.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Legacy upgrade: only `enabledCameraIDs` persisted -> migrates directly into `selectedCameraIDs`.
        defaults.set(["cam-old-1", "cam-old-2"], forKey: "enabledCameraIDs")
        let migrated = SessionState(defaults: defaults)
        XCTAssertEqual(migrated.selectedCameraIDs, ["cam-old-1", "cam-old-2"])
        XCTAssertEqual(migrated.enabledCameraIDs, ["cam-old-1", "cam-old-2"])

        // Selecting a new camera records its friendly name and ignores unselected devices in `rememberCameraNames`.
        migrated.setCameraSelected(true, for: "cam-usb", name: "Logitech 4K")
        let discovered = [
            CameraDeviceInfo(id: "cam-usb", name: "Logitech Brio 4K", isExternal: true),
            CameraDeviceInfo(id: "cam-unselected", name: "iPhone Camera", isExternal: true)
        ]
        migrated.rememberCameraNames(discovered)
        XCTAssertEqual(migrated.knownCameraNames["cam-usb"], "Logitech Brio 4K")
        XCTAssertNil(migrated.knownCameraNames["cam-unselected"])
        XCTAssertEqual(migrated.displayName(forCameraID: "cam-usb", connectedDevices: []), "Logitech Brio 4K")
        XCTAssertEqual(migrated.displayName(forCameraID: "cam-unknown", connectedDevices: []), "Saved Camera")

        // Disconnecting updates `editingCameraID` to the first remaining selected camera and persists empty selection.
        migrated.editingCameraID = "cam-usb"
        migrated.setCameraSelected(false, for: "cam-usb")
        XCTAssertEqual(migrated.editingCameraID, "cam-old-1")
        XCTAssertFalse(migrated.isCameraSelected("cam-usb"))
        XCTAssertFalse(migrated.isCameraEnabled("cam-usb"))

        migrated.setCameraSelected(false, for: "cam-old-1")
        migrated.setCameraSelected(false, for: "cam-old-2")
        let reloadedEmpty = SessionState(defaults: defaults)
        XCTAssertTrue(reloadedEmpty.selectedCameraIDs.isEmpty)
        XCTAssertTrue(reloadedEmpty.enabledCameraIDs.isEmpty)
    }

    func testLegacyCameraProfileWithBackgroundModeDecodesCleanly() throws {
        let legacyJSON = Data("""
        {
            "aspectRatio": "ratio16x9",
            "shape": "circle",
            "edgeStyle": "clean",
            "backgroundMode": "transparentCutout",
            "width": 320,
            "isMirrored": false
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(CameraDeviceProfile.self, from: legacyJSON)
        XCTAssertEqual(decoded.aspectRatio, .ratio16x9)
        XCTAssertEqual(decoded.shape, .circle)
        XCTAssertEqual(decoded.edgeStyle, .clean)
        XCTAssertEqual(decoded.width, 320)
        XCTAssertFalse(decoded.isMirrored)
        XCTAssertEqual(decoded.caption, .default)
        XCTAssertFalse(decoded.caption.hasVisibleText)
    }

    @MainActor
    func testCameraCaptionStyleFormattingMeasurementPersistenceAndPanelLayout() {
        // Empty and whitespace-only captions render nothing and add zero height.
        var profile = CameraDeviceProfile.default
        profile.shape = .circle
        profile.width = 260
        profile.edgeStyle = .clean
        profile.isMirrored = true
        XCTAssertEqual(profile.videoSize, CGSize(width: 260, height: 260))
        XCTAssertEqual(profile.overlaySize, CGSize(width: 260, height: 260))

        profile.caption.text = "   \n\t  "
        XCTAssertFalse(profile.caption.hasVisibleText)
        XCTAssertEqual(profile.captionLayout(), .empty)
        XCTAssertEqual(profile.overlaySize, CGSize(width: 260, height: 260))

        // Clamping guards NaN, out-of-range sizes, and text over maxTextLength.
        let unClamped = CameraCaptionStyle(
            text: String(repeating: "A", count: CameraCaptionStyle.maxTextLength + 30),
            fontFamily: "Helvetica Neue",
            fontSize: .nan,
            isBold: true,
            isItalic: true,
            isUnderlined: true
        ).clamped()
        XCTAssertEqual(unClamped.text.count, CameraCaptionStyle.maxTextLength)
        XCTAssertEqual(unClamped.fontSize, CameraCaptionStyle.defaultFontSize)
        XCTAssertEqual(CameraCaptionStyle(fontSize: 2).clamped().fontSize, CameraCaptionStyle.fontSizeRange.lowerBound)
        XCTAssertEqual(CameraCaptionStyle(fontSize: 200).clamped().fontSize, CameraCaptionStyle.fontSizeRange.upperBound)

        // Formatting attributes: bold, italic, underline, and synthetic italic fallback for System Rounded.
        let systemStyled = CameraCaptionStyle(
            text: "Host Cam",
            fontFamily: CameraCaptionFontPreset.system.rawValue,
            fontSize: 18,
            isBold: true,
            isItalic: true,
            isUnderlined: true
        )
        let sysAttr = systemStyled.attributedString()
        let sysAttrs = sysAttr.attributes(at: 0, effectiveRange: nil)
        let sysFont = sysAttrs[.font] as? NSFont
        XCTAssertNotNil(sysFont)
        XCTAssertEqual(sysFont?.pointSize ?? 0, 18, accuracy: 0.1)
        XCTAssertEqual(sysAttrs[.underlineStyle] as? Int, NSUnderlineStyle.single.rawValue)
        XCTAssertTrue(sysFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        XCTAssertTrue(
            sysFont?.fontDescriptor.symbolicTraits.contains(.italic) == true
                || ((sysAttrs[.obliqueness] as? NSNumber)?.doubleValue ?? 0) > 0
        )

        let roundedItalic = CameraCaptionStyle(
            text: "Rounded",
            fontFamily: CameraCaptionFontPreset.systemRounded.rawValue,
            fontSize: 16,
            isBold: false,
            isItalic: true,
            isUnderlined: false
        )
        let roundedAttrs = roundedItalic.attributedString().attributes(at: 0, effectiveRange: nil)
        let roundedFont = roundedAttrs[.font] as? NSFont
        XCTAssertTrue(
            roundedFont?.fontDescriptor.symbolicTraits.contains(.italic) == true
                || ((roundedAttrs[.obliqueness] as? NSNumber)?.doubleValue ?? 0) > 0
        )
        XCTAssertNil(roundedAttrs[.underlineStyle])

        // Persistence round-trip via SessionState.
        let suiteName = "com.screenscribble.tests.cameracaption.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = SessionState(defaults: defaults)
        profile.caption = systemStyled
        state.setProfile(profile, for: "cam-captioned")
        let reloadedCaption = SessionState(defaults: defaults).profile(for: "cam-captioned").caption
        XCTAssertEqual(reloadedCaption, systemStyled)

        // Overlay panel geometry: empty hides caption; non-empty keeps circle 1:1 above centered caption.
        let manager = CameraCaptureManager()
        let session = manager.session(for: "cam-captioned")
        var emptyProfile = profile
        emptyProfile.caption = .default
        let panel = CameraOverlayPanel(
            cameraID: "cam-captioned",
            cameraName: "Host",
            session: session,
            profile: emptyProfile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }
        XCTAssertFalse(panel.overlayContentView.isCaptionVisible)
        XCTAssertEqual(panel.overlayContentView.videoFrameInContent.size, CGSize(width: 260, height: 260))

        let captionedSize = profile.overlaySize
        XCTAssertEqual(captionedSize.width, 260)
        XCTAssertGreaterThan(captionedSize.height, 260)
        panel.apply(profile: profile)
        panel.setContentSize(captionedSize)
        panel.overlayContentView.layoutSubtreeIfNeeded()

        XCTAssertTrue(panel.overlayContentView.isCaptionVisible)
        let videoRect = panel.overlayContentView.videoFrameInContent
        let captionRect = panel.overlayContentView.captionFrameInContent
        XCTAssertEqual(videoRect.width, 260, accuracy: 0.5)
        XCTAssertEqual(videoRect.height, 260, accuracy: 0.5)
        XCTAssertEqual(captionRect.minY, 0, accuracy: 0.5)
        XCTAssertLessThan(captionRect.maxY, videoRect.minY)
        XCTAssertEqual(captionRect.midX, panel.overlayContentView.bounds.midX, accuracy: 1.0)
    }

    func testCameraSymbolsResolveToValidSFImages() {
        XCTAssertEqual(CameraDeviceInfo.featureSymbolName, "web.camera")
        let symbols = [
            CameraDeviceInfo.featureSymbolName,
            CameraDeviceInfo.featureFilledSymbolName,
            CameraDeviceInfo.emptySelectionSymbolName,
            CameraDeviceInfo.symbolName(forName: "FaceTime HD Camera", isExternal: false),
            CameraDeviceInfo.symbolName(forName: "Logitech Brio 4K", isExternal: true),
            CameraDeviceInfo.symbolName(forName: "Piyush's iPhone Camera", isExternal: true)
        ]
        for symbol in symbols {
            XCTAssertNotNil(
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
                "Missing SF Symbol: \(symbol)"
            )
        }
    }

    @MainActor
    func testStatusBarCamerasSubmenuShowsOnlySelectedCamerasWithIcons() {
        let suiteName = "com.screenscribble.tests.statuscameras.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = AppController(state: SessionState(defaults: defaults))
        let menuController = StatusBarMenuController(controller: controller)

        // 1. Empty selection -> shows empty state and Settings shortcut, never arbitrary unselected devices.
        controller.state.selectedCameraIDs = []
        let emptyMenu = NSMenu()
        menuController.rebuildMenu(emptyMenu)
        let emptyCamSubmenu = emptyMenu.items.first(where: { $0.title.hasPrefix("Cameras") })?.submenu
        XCTAssertNotNil(emptyCamSubmenu)
        let emptyTitles = emptyCamSubmenu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
        XCTAssertEqual(emptyTitles, ["No Cameras Selected", "Select Cameras in Settings…"])
        for item in emptyCamSubmenu?.items ?? [] where !item.isSeparatorItem {
            XCTAssertNotNil(item.image, "Missing SF Symbol on \(item.title)")
        }

        // 2. Explicitly selected offline camera -> appears with remembered name + Disconnected status and icon.
        controller.state.setCameraSelected(true, for: "synthetic-offline-cam", name: "Studio Desk Cam")
        let selectedMenu = NSMenu()
        menuController.rebuildMenu(selectedMenu)
        let selectedCamSubmenu = selectedMenu.items.first(where: { $0.title.hasPrefix("Cameras") })?.submenu
        XCTAssertNotNil(selectedCamSubmenu)
        let selectedTitles = selectedCamSubmenu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
        XCTAssertTrue(selectedTitles.contains("Studio Desk Cam (Disconnected)"))
        XCTAssertTrue(selectedTitles.contains("Manage Cameras…"))
        XCTAssertFalse(selectedTitles.contains("No Cameras Selected"))
        for item in selectedCamSubmenu?.items ?? [] where !item.isSeparatorItem {
            XCTAssertNotNil(item.image, "Missing SF Symbol on \(item.title)")
        }
    }

    @MainActor
    func testOptionDoubleClickFullScreenSettingPersistenceAndLegacyDecoding() throws {
        let suiteName = "com.screenscribble.tests.camfullscreen.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults, debouncePersistence: false)
        var profile = state.profile(for: "cam-fs")
        XCTAssertFalse(profile.optionDoubleClickFullScreen)

        profile.optionDoubleClickFullScreen = true
        state.setProfile(profile, for: "cam-fs")

        let reloaded = SessionState(defaults: defaults)
        XCTAssertTrue(reloaded.profile(for: "cam-fs").optionDoubleClickFullScreen)
        XCTAssertTrue(reloaded.profile(for: "cam-fs").clamped().optionDoubleClickFullScreen)

        // Legacy JSON missing `optionDoubleClickFullScreen` decodes cleanly to false.
        let legacyJSON = #"{"aspectRatio":"ratio16x9","shape":"circle","width":260}"#
        let decoded = try JSONDecoder().decode(CameraDeviceProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.optionDoubleClickFullScreen)

        // SF Symbol used in Settings & menu bar exists on macOS.
        XCTAssertNotNil(NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil))
    }

    func testOptionDoubleClickFullScreenGestureDecisionTruthTable() {
        // Requires Option held + double click + untucked + feature enabled to enter.
        XCTAssertTrue(CameraOverlayContentView.shouldToggleFullScreen(
            clickCount: 2, optionHeld: true, isTucked: false, isFullScreen: false, featureEnabled: true
        ))
        XCTAssertFalse(CameraOverlayContentView.shouldToggleFullScreen(
            clickCount: 2, optionHeld: true, isTucked: false, isFullScreen: false, featureEnabled: false
        ))
        XCTAssertFalse(CameraOverlayContentView.shouldToggleFullScreen(
            clickCount: 1, optionHeld: true, isTucked: false, isFullScreen: false, featureEnabled: true
        ))
        XCTAssertFalse(CameraOverlayContentView.shouldToggleFullScreen(
            clickCount: 2, optionHeld: false, isTucked: false, isFullScreen: false, featureEnabled: true
        ))
        XCTAssertFalse(CameraOverlayContentView.shouldToggleFullScreen(
            clickCount: 2, optionHeld: true, isTucked: true, isFullScreen: false, featureEnabled: true
        ))
        // Exiting full-screen via Option + double-click is always allowed even if toggle is later off.
        XCTAssertTrue(CameraOverlayContentView.shouldToggleFullScreen(
            clickCount: 2, optionHeld: true, isTucked: false, isFullScreen: true, featureEnabled: false
        ))
        // Holding Shift + Option does not trigger full-screen (reserved for Shift + Option + Click tuck).
        XCTAssertFalse(CameraOverlayContentView.shouldToggleFullScreen(
            clickCount: 2, optionHeld: true, shiftHeld: true, isTucked: false, isFullScreen: false, featureEnabled: true
        ))
    }

    @MainActor
    func testShiftOptionClickToTuckPersistenceGestureAndNearestEdge() throws {
        let suiteName = "com.screenscribble.tests.camshifttuck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults, debouncePersistence: false)
        var profile = state.profile(for: "cam-tuck")
        XCTAssertFalse(profile.shiftOptionClickToTuck)

        profile.shiftOptionClickToTuck = true
        state.setProfile(profile, for: "cam-tuck")

        let reloaded = SessionState(defaults: defaults)
        XCTAssertTrue(reloaded.profile(for: "cam-tuck").shiftOptionClickToTuck)
        XCTAssertTrue(reloaded.profile(for: "cam-tuck").clamped().shiftOptionClickToTuck)

        let legacyJSON = #"{"aspectRatio":"ratio4x3","shape":"roundedRect","width":280}"#
        let decoded = try JSONDecoder().decode(CameraDeviceProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.shiftOptionClickToTuck)

        XCTAssertNotNil(NSImage(systemSymbolName: "arrow.right.to.line", accessibilityDescription: nil))

        // Gesture truth table: requires Shift + Option + single-click + untucked + enabled.
        XCTAssertTrue(CameraOverlayContentView.shouldTuckOnShiftOptionClick(
            clickCount: 1, modifierFlags: [.shift, .option], isTucked: false, featureEnabled: true
        ))
        XCTAssertFalse(CameraOverlayContentView.shouldTuckOnShiftOptionClick(
            clickCount: 1, modifierFlags: [.shift, .option], isTucked: false, featureEnabled: false
        ))
        XCTAssertFalse(CameraOverlayContentView.shouldTuckOnShiftOptionClick(
            clickCount: 1, modifierFlags: [.option], isTucked: false, featureEnabled: true
        ))
        XCTAssertFalse(CameraOverlayContentView.shouldTuckOnShiftOptionClick(
            clickCount: 1, modifierFlags: [.shift], isTucked: false, featureEnabled: true
        ))
        XCTAssertFalse(CameraOverlayContentView.shouldTuckOnShiftOptionClick(
            clickCount: 2, modifierFlags: [.shift, .option], isTucked: false, featureEnabled: true
        ))
        XCTAssertFalse(CameraOverlayContentView.shouldTuckOnShiftOptionClick(
            clickCount: 1, modifierFlags: [.shift, .option], isTucked: true, featureEnabled: true
        ))

        // Nearest-edge selection picks left half -> .left, right half -> .right, exact center -> fallback.
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let leftRect = NSRect(x: 120, y: 200, width: 280, height: 210)
        let rightRect = NSRect(x: 1040, y: 200, width: 280, height: 210)
        let centerRect = NSRect(x: 580, y: 200, width: 280, height: 210)
        XCTAssertEqual(CameraTuckEdge.nearestTuckEdge(for: leftRect, in: visible, fallback: .right), .left)
        XCTAssertEqual(CameraTuckEdge.nearestTuckEdge(for: rightRect, in: visible, fallback: .left), .right)
        XCTAssertEqual(CameraTuckEdge.nearestTuckEdge(for: centerRect, in: visible, fallback: .right), .right)
        XCTAssertEqual(CameraTuckEdge.nearestTuckEdge(for: centerRect, in: visible, fallback: .left), .left)

        // Dispatching a real Shift + Option + mouseDown invokes onShiftOptionClickTuck and never enters drag.
        let session = AVCaptureSession()
        let panel = CameraOverlayPanel(
            cameraID: "cam-tuck-event",
            cameraName: "Desk Cam",
            session: session,
            profile: profile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }
        var tuckTriggeredCount = 0
        panel.onShiftOptionClickTuck = { tuckTriggeredCount += 1 }

        let shiftOptionDown = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [.shift, .option],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        )!
        panel.overlayContentView.mouseDown(with: shiftOptionDown)
        XCTAssertEqual(tuckTriggeredCount, 1)
        XCTAssertFalse(panel.isDragging)
    }

    @MainActor
    func testCameraOverlayPanelEnterExitFullScreenLayoutShadowHoverAndContextMenu() {
        let session = AVCaptureSession()
        var profile = CameraDeviceProfile.default
        profile.shape = .circle
        profile.edgeStyle = .clean
        profile.width = 260
        profile.hoverBehavior = .fadeAndBlur
        profile.hoverOpacity = 0.15
        profile.optionDoubleClickFullScreen = false
        profile.caption = CameraCaptionStyle(text: "Host", fontSize: 16, isBold: true)

        let panel = CameraOverlayPanel(
            cameraID: "cam-fs-panel",
            cameraName: "Desk Cam",
            session: session,
            profile: profile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }

        let initialFrame = NSRect(x: 900, y: 80, width: profile.overlaySize.width, height: profile.overlaySize.height)
        panel.setFrame(initialFrame, display: false)
        panel.overlayContentView.layoutSubtreeIfNeeded()

        XCTAssertFalse(panel.isFullScreen)
        XCTAssertTrue(panel.hasShadow)
        XCTAssertTrue(panel.overlayContentView.acceptsFirstMouse(for: nil))

        // Context menu hides "Enter Full Screen" when toggle is off.
        let dummyEvent = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: .zero,
            modifierFlags: [.option],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        let disabledMenuTitles = panel.overlayContentView.menu(for: dummyEvent)?.items.map(\.title) ?? []
        XCTAssertFalse(disabledMenuTitles.contains("Enter Full Screen"))
        XCTAssertFalse(disabledMenuTitles.contains("Exit Full Screen"))

        // Enable toggle -> context menu exposes "Enter Full Screen".
        profile.optionDoubleClickFullScreen = true
        panel.apply(profile: profile)
        let enabledMenuTitles = panel.overlayContentView.menu(for: dummyEvent)?.items.map(\.title) ?? []
        XCTAssertTrue(enabledMenuTitles.contains("Enter Full Screen"))

        // Enter full-screen: full-bleed video fills screen, caption overlays at bottom-center, no shadow, no hover fade.
        let screenFrame = NSRect(x: 0, y: 0, width: 1280, height: 720)
        panel.enterFullScreen(in: screenFrame, animated: false)
        panel.overlayContentView.layoutSubtreeIfNeeded()

        XCTAssertTrue(panel.isFullScreen)
        XCTAssertEqual(panel.frame, screenFrame)
        XCTAssertEqual(panel.preFullScreenFrame, initialFrame)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertEqual(panel.overlayContentView.videoFrameInContent, NSRect(origin: .zero, size: screenFrame.size))
        XCTAssertTrue(panel.overlayContentView.isCaptionVisible)
        XCTAssertEqual(panel.overlayContentView.captionFrameInContent.minY, 24, accuracy: 0.5)

        // Hovering in full-screen never fades out and respects Option for click-through vs interaction.
        panel.updateHoverState(hovered: true, behavior: .fadeAndBlur, hoverOpacity: 0.15, optionKeyHeld: false)
        XCTAssertEqual(panel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertTrue(panel.ignoresMouseEvents)

        panel.updateHoverState(hovered: true, behavior: .fadeAndBlur, hoverOpacity: 0.15, optionKeyHeld: true)
        XCTAssertEqual(panel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertFalse(panel.ignoresMouseEvents)

        // Context menu shows "Exit Full Screen" while full-screened.
        let fullScreenMenuTitles = panel.overlayContentView.menu(for: dummyEvent)?.items.map(\.title) ?? []
        XCTAssertTrue(fullScreenMenuTitles.contains("Exit Full Screen"))

        // Exit full-screen restores original frame, shadow, and PiP caption below video cutout.
        let visibleFrame = NSRect(x: 0, y: 0, width: 1280, height: 695)
        panel.exitFullScreen(fallbackVisibleFrame: visibleFrame, expectedSize: profile.overlaySize, animated: false)
        panel.overlayContentView.layoutSubtreeIfNeeded()

        XCTAssertFalse(panel.isFullScreen)
        XCTAssertNil(panel.preFullScreenFrame)
        XCTAssertTrue(panel.hasShadow)
        XCTAssertEqual(panel.frame, initialFrame)
        XCTAssertLessThan(panel.overlayContentView.captionFrameInContent.maxY, panel.overlayContentView.videoFrameInContent.minY)
    }

    @MainActor
    func testCameraLayerIndexDefaultPersistenceClampingAndBackToFrontOrdering() throws {
        // Default profile starts at layerIndex 1 and clamps out-of-range values to 0...99.
        XCTAssertEqual(CameraDeviceProfile.default.layerIndex, 1)
        var lowProfile = CameraDeviceProfile.default
        lowProfile.layerIndex = -5
        XCTAssertEqual(lowProfile.clamped().layerIndex, 0)

        var highProfile = CameraDeviceProfile.default
        highProfile.layerIndex = 250
        XCTAssertEqual(highProfile.clamped().layerIndex, 99)

        // Legacy profile JSON without `layerIndex` decodes safely to default (1).
        let legacyJSON = #"{"aspectRatio":"ratio4x3","shape":"roundedRect","width":280}"#.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(CameraDeviceProfile.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.layerIndex, CameraDeviceProfile.defaultLayerIndex)

        // Persistence round-trip via SessionState.
        let suiteName = "com.screenscribble.tests.cameraLayerIndex.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        var customProfile = CameraDeviceProfile.default
        customProfile.layerIndex = 0
        state.setProfile(customProfile, for: "cam-front")
        var backProfile = CameraDeviceProfile.default
        backProfile.layerIndex = 4
        state.setProfile(backProfile, for: "cam-back")

        let reloaded = SessionState(defaults: defaults)
        XCTAssertEqual(reloaded.profile(for: "cam-front").layerIndex, 0)
        XCTAssertEqual(reloaded.profile(for: "cam-back").layerIndex, 4)

        // Pure back-to-front Z-ordering: lowest layerIndex ends up LAST (topmost).
        let indices: [String: Int] = [
            "cam-a": 3,
            "cam-b": 0,
            "cam-c": 1,
            "cam-d": 2
        ]
        let ordered = OverlayWindowManager.backToFrontCameraOrder(
            cameraIDs: ["cam-a", "cam-b", "cam-c", "cam-d"],
            layerIndexForID: { indices[$0] ?? 1 },
            selectionOrder: ["cam-a", "cam-b", "cam-c", "cam-d"]
        )
        XCTAssertEqual(ordered, ["cam-a", "cam-d", "cam-c", "cam-b"])

        // Ties break deterministically by selectionOrder (earlier selected stays on top), then ID.
        let tieOrdered = OverlayWindowManager.backToFrontCameraOrder(
            cameraIDs: ["cam-2", "cam-1", "cam-3"],
            layerIndexForID: { _ in 1 },
            selectionOrder: ["cam-1", "cam-2", "cam-3"]
        )
        XCTAssertEqual(tieOrdered, ["cam-3", "cam-2", "cam-1"])

        let unselectedTie = OverlayWindowManager.backToFrontCameraOrder(
            cameraIDs: ["cam-a", "cam-b"],
            layerIndexForID: { _ in 2 },
            selectionOrder: []
        )
        XCTAssertEqual(unselectedTie, ["cam-b", "cam-a"])

        // Single or empty lists return unchanged.
        XCTAssertEqual(
            OverlayWindowManager.backToFrontCameraOrder(cameraIDs: ["solo"], layerIndexForID: { _ in 1 }, selectionOrder: ["solo"]),
            ["solo"]
        )
        XCTAssertEqual(
            OverlayWindowManager.backToFrontCameraOrder(cameraIDs: [], layerIndexForID: { _ in 1 }, selectionOrder: []),
            []
        )
    }

    @MainActor
    func testCameraOverlayPanelLayerOrderContextMenuLevelChangeAndZOrderSync() {
        // Verify SF Symbols used for layer order UI resolve on macOS.
        for symbol in [
            "square.3.layers.3d.top.filled",
            "square.2.layers.3d.top.filled",
            "square.2.layers.3d.bottom.filled",
            "number"
        ] {
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "Missing SF Symbol: \(symbol)")
        }

        let session = AVCaptureSession()
        var profile = CameraDeviceProfile.default
        profile.layerIndex = 2
        let panel = CameraOverlayPanel(
            cameraID: "cam-z-panel",
            cameraName: "Overhead Cam",
            session: session,
            profile: profile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }

        // Context menu exposes Layer Order submenu with Bring Forward / Send Backward / #0..#5.
        var receivedActions: [CameraContextMenuAction] = []
        panel.onContextMenuAction = { receivedActions.append($0) }

        let dummyRightClick = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: .zero,
            modifierFlags: [.option],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        )!
        let menu = panel.overlayContentView.menu(for: dummyRightClick)
        let layerRoot = menu?.items.first(where: { $0.title == "Layer Order (#2)" })
        XCTAssertNotNil(layerRoot)
        let layerSubmenu = layerRoot?.submenu
        XCTAssertNotNil(layerSubmenu)

        let bringForward = layerSubmenu?.items.first(where: { $0.title == "Bring Forward (#1)" })
        XCTAssertNotNil(bringForward)
        XCTAssertTrue(bringForward?.isEnabled == true)

        let sendBackward = layerSubmenu?.items.first(where: { $0.title == "Send Backward (#3)" })
        XCTAssertNotNil(sendBackward)
        XCTAssertTrue(sendBackward?.isEnabled == true)

        let currentItem = layerSubmenu?.items.first(where: { $0.title == "#2" })
        XCTAssertEqual(currentItem?.state, .on)

        let topItem = layerSubmenu?.items.first(where: { $0.title == "#0 (Top)" })
        XCTAssertNotNil(topItem)
        XCTAssertEqual(topItem?.state, .off)

        // Triggering a Layer Order menu item delivers `.setLayerIndex`.
        if let bringForward, let action = bringForward.action {
            NSApp.sendAction(action, to: bringForward.target, from: bringForward)
        }
        if let topItem, let action = topItem.action {
            NSApp.sendAction(action, to: topItem.target, from: topItem)
        }
        XCTAssertEqual(receivedActions, [.setLayerIndex(1), .setLayerIndex(0)])

        // At lower bound (0), Bring Forward is disabled; at upper bound (99), Send Backward is disabled.
        profile.layerIndex = 0
        panel.apply(profile: profile)
        let minMenu = panel.overlayContentView.menu(for: dummyRightClick)?
            .items.first(where: { $0.title == "Layer Order (#0)" })?.submenu
        XCTAssertEqual(minMenu?.items.first(where: { $0.title == "Bring Forward" })?.isEnabled, false)
        XCTAssertEqual(minMenu?.items.first(where: { $0.title == "#0 (Top)" })?.state, .on)

        profile.layerIndex = 99
        panel.apply(profile: profile)
        let maxMenu = panel.overlayContentView.menu(for: dummyRightClick)?
            .items.first(where: { $0.title == "Layer Order (#99)" })?.submenu
        XCTAssertEqual(maxMenu?.items.first(where: { $0.title == "Send Backward" })?.isEnabled, false)

        // updateWindowLevel returns true only when level actually changes.
        let initialChange = panel.updateWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .transparent,
            optionKeyHeld: false
        )
        XCTAssertTrue(initialChange)
        let repeatedSameLevel = panel.updateWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .transparent,
            optionKeyHeld: false
        )
        XCTAssertFalse(repeatedSameLevel)

        // Clicking a panel notifies onNeedsZOrderSync so a lower-priority camera cannot stay on top.
        var zSyncCount = 0
        panel.onNeedsZOrderSync = { zSyncCount += 1 }
        let optionClick = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [.option],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        )!
        panel.overlayContentView.mouseDown(with: optionClick)
        XCTAssertGreaterThanOrEqual(zSyncCount, 1)
    }

    @MainActor
    func testEffectiveCameraWindowLevelsPreventHigherIndexCameraJumpingAboveLowerIndexUnderAnnotations() {
        let underTransparent = CanvasPanel.transparentCameraUnderStrokesLevel
        let underBoard = CanvasPanel.boardCameraUnderStrokesLevel
        let floating = CanvasPanel.floatingOverlayLevel

        // User's exact scenario: Overlay 1 (#1, hover = .off) + Overlay 2 (#2, hover = .fadeClickThrough)
        // When annotations turn on (transparent mode), Overlay 1 drops below strokes (23), so Overlay 2
        // MUST clamp down to 23 too instead of staying at 29 above Overlay 1.
        let transparentMixed = OverlayWindowManager.effectiveCameraWindowLevels(
            cameraIDs: ["overlay-2", "overlay-1"],
            layerIndexForID: { $0 == "overlay-1" ? 1 : 2 },
            selectionOrder: ["overlay-2", "overlay-1"],
            desiredLevelForID: { id in
                CameraOverlayPanel.targetWindowLevel(
                    hoverBehavior: id == "overlay-1" ? .off : .fadeClickThrough,
                    isOverlayVisible: true,
                    boardMode: .transparent,
                    optionKeyHeld: false
                )
            }
        )
        XCTAssertEqual(transparentMixed["overlay-1"], underTransparent)
        XCTAssertEqual(transparentMixed["overlay-2"], underTransparent)

        // Same invariant in Whiteboard / Blackboard mode: Overlay 2 clamps to boardCameraUnderStrokesLevel.
        let boardMixed = OverlayWindowManager.effectiveCameraWindowLevels(
            cameraIDs: ["overlay-2", "overlay-1"],
            layerIndexForID: { $0 == "overlay-1" ? 1 : 2 },
            selectionOrder: ["overlay-2", "overlay-1"],
            desiredLevelForID: { id in
                CameraOverlayPanel.targetWindowLevel(
                    hoverBehavior: id == "overlay-1" ? .off : .fade,
                    isOverlayVisible: true,
                    boardMode: .whiteboard,
                    optionKeyHeld: false
                )
            }
        )
        XCTAssertEqual(boardMixed["overlay-1"], underBoard)
        XCTAssertEqual(boardMixed["overlay-2"], underBoard)

        // Reverse order: Face Cam (#1, hover = .fadeClickThrough) stays ABOVE annotations (29),
        // while Desk Cam (#2, hover = .off) stays BELOW annotations (23).
        let faceOverDesk = OverlayWindowManager.effectiveCameraWindowLevels(
            cameraIDs: ["desk", "face"],
            layerIndexForID: { $0 == "face" ? 1 : 2 },
            selectionOrder: ["desk", "face"],
            desiredLevelForID: { id in
                CameraOverlayPanel.targetWindowLevel(
                    hoverBehavior: id == "desk" ? .off : .fadeClickThrough,
                    isOverlayVisible: true,
                    boardMode: .transparent,
                    optionKeyHeld: false
                )
            }
        )
        XCTAssertEqual(faceOverDesk["face"], floating)
        XCTAssertEqual(faceOverDesk["desk"], underTransparent)

        // 3-camera chain: #0 (fade) stays above strokes (29), #1 (off) sits under strokes (23),
        // and #2 (fade) is clamped to under strokes (23) so it never jumps above #1.
        let threeCams = OverlayWindowManager.effectiveCameraWindowLevels(
            cameraIDs: ["c2", "c0", "c1"],
            layerIndexForID: { id in
                switch id {
                case "c0": return 0
                case "c1": return 1
                default: return 2
                }
            },
            selectionOrder: ["c0", "c1", "c2"],
            desiredLevelForID: { id in
                CameraOverlayPanel.targetWindowLevel(
                    hoverBehavior: id == "c1" ? .off : .fade,
                    isOverlayVisible: true,
                    boardMode: .transparent,
                    optionKeyHeld: false
                )
            }
        )
        XCTAssertEqual(threeCams["c0"], floating)
        XCTAssertEqual(threeCams["c1"], underTransparent)
        XCTAssertEqual(threeCams["c2"], underTransparent)

        // When Option is held for dragging/gestures, all cameras rise to floatingOverlayLevel.
        let optionHeldLevels = OverlayWindowManager.effectiveCameraWindowLevels(
            cameraIDs: ["overlay-1", "overlay-2"],
            layerIndexForID: { $0 == "overlay-1" ? 1 : 2 },
            selectionOrder: ["overlay-1", "overlay-2"],
            desiredLevelForID: { id in
                CameraOverlayPanel.targetWindowLevel(
                    hoverBehavior: id == "overlay-1" ? .off : .fadeClickThrough,
                    isOverlayVisible: true,
                    boardMode: .transparent,
                    optionKeyHeld: true
                )
            }
        )
        XCTAssertEqual(optionHeldLevels["overlay-1"], floating)
        XCTAssertEqual(optionHeldLevels["overlay-2"], floating)
    }

    @MainActor
    func testEightBitFeatheredMaskGenerationAndExitFullScreenCoalescing() {
        let maskImage = CameraOverlayContentView.makeFeatheredMaskCGImage(
            size: CGSize(width: 120, height: 120),
            inset: 24,
            blurRadius: 8,
            scale: 2.0,
            shape: .roundedRect,
            cornerRadius: 20
        )
        XCTAssertNotNil(maskImage)
        if let maskImage {
            XCTAssertEqual(maskImage.bitsPerComponent, 8)
            XCTAssertEqual(maskImage.bitsPerPixel, 8)
            XCTAssertTrue(maskImage.isMask)
            XCTAssertEqual(maskImage.width, 240)
            XCTAssertEqual(maskImage.height, 240)

            // Verify CALayer masking with the 8-bit CGImage mask yields transparent corners and opaque center.
            let layer = CALayer()
            layer.frame = CGRect(x: 0, y: 0, width: 120, height: 120)
            layer.backgroundColor = CGColor(red: 1, green: 0, blue: 0, alpha: 1)
            let maskLayer = CALayer()
            maskLayer.frame = layer.bounds
            maskLayer.contents = maskImage
            layer.mask = maskLayer

            let outCtx = CGContext(
                data: nil,
                width: 120,
                height: 120,
                bitsPerComponent: 8,
                bytesPerRow: 120 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            layer.render(in: outCtx)
            let ptr = outCtx.data!.assumingMemoryBound(to: UInt8.self)
            XCTAssertEqual(ptr[3], 0)
            XCTAssertGreaterThan(ptr[(60 * 120 + 60) * 4 + 3], 240)
        }

        // Verify exiting full screen with animated=false rebuilds the feathered mask once at target size (not at full screen).
        let session = AVCaptureSession()
        var profile = CameraDeviceProfile.default
        profile.edgeStyle = .feathered
        profile.width = 240
        let panel = CameraOverlayPanel(
            cameraID: "cam-feather",
            cameraName: "Feather Cam",
            session: session,
            profile: profile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }

        panel.setFrame(NSRect(x: 100, y: 100, width: 240, height: 180), display: false)
        panel.overlayContentView.layoutSubtreeIfNeeded()
        let initialRebuilds = panel.overlayContentView.featheredMaskRebuildCountForTesting

        panel.enterFullScreen(in: NSRect(x: 0, y: 0, width: 1440, height: 900), animated: false)
        panel.overlayContentView.layoutSubtreeIfNeeded()
        XCTAssertNil(panel.overlayContentView.featheredMaskImageForTesting)

        panel.exitFullScreen(
            fallbackVisibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
            expectedSize: CGSize(width: 240, height: 180),
            animated: false
        )
        panel.overlayContentView.layoutSubtreeIfNeeded()

        XCTAssertEqual(panel.overlayContentView.featheredMaskRebuildCountForTesting, initialRebuilds + 1)
        let restoredMask = panel.overlayContentView.featheredMaskImageForTesting
        XCTAssertNotNil(restoredMask)
        XCTAssertEqual(restoredMask?.bitsPerPixel, 8)
    }

    func testCaptionStyleMeasurementAndFontCacheAreConsistentAndBounded() {
        let style = CameraCaptionStyle(
            text: "Dr. Jane Doe — Keynote",
            fontFamily: CameraCaptionFontPreset.systemRounded.rawValue,
            fontSize: 16,
            isBold: true,
            isItalic: true,
            isUnderlined: false
        )

        let first = style.measuredLayout(forVideoWidth: 320, edgeStyle: .clean)
        let second = style.measuredLayout(forVideoWidth: 320, edgeStyle: .clean)
        XCTAssertEqual(first, second)
        XCTAssertGreaterThan(first.pillSize.width, 0)
        XCTAssertGreaterThan(first.pillSize.height, 0)
        XCTAssertGreaterThanOrEqual(CameraCaptionStyle.cachedFontCountForTesting, 1)
        XCTAssertGreaterThanOrEqual(CameraCaptionStyle.cachedLayoutCountForTesting, 1)

        // Drive > 150 distinct styles/widths to verify both caches stay strictly bounded.
        for i in 0..<160 {
            let varied = CameraCaptionStyle(
                text: "Caption \(i)",
                fontFamily: CameraCaptionFontPreset.system.rawValue,
                fontSize: CGFloat(10 + (i % 38)),
                isBold: i.isMultiple(of: 2),
                isItalic: i.isMultiple(of: 3),
                isUnderlined: false
            )
            _ = varied.measuredLayout(forVideoWidth: CGFloat(220 + i), edgeStyle: .feathered)
        }
        XCTAssertLessThanOrEqual(CameraCaptionStyle.cachedFontCountForTesting, 64)
        XCTAssertLessThanOrEqual(CameraCaptionStyle.cachedLayoutCountForTesting, 128)
    }

    func testC2FrameRateCapGuardsPreventObjectiveCExceptions() {
        let range15To60 = CameraFrameDurationRange(
            minFrameDuration: CMTime(value: 1, timescale: 60),
            maxFrameDuration: CMTime(value: 1, timescale: 15)
        )
        let target30 = CMTime(value: 1, timescale: 30)

        // 1. Standard 60 fps webcam with currentMax = 1/60 -> updates max first to 1/30, then min to 1/30.
        let standardPlan = CameraCaptureManager.resolveFrameRateCapPlan(
            CameraFrameRateCapSnapshot(
                maxFPS: 30,
                isAutoVideoFrameRateEnabled: false,
                isVideoFrameDurationLocked: false,
                isFollowingExternalSyncDevice: false,
                currentMinFrameDuration: CMTime(value: 1, timescale: 60),
                currentMaxFrameDuration: CMTime(value: 1, timescale: 60),
                supportedRanges: [range15To60]
            )
        )
        XCTAssertEqual(standardPlan, CameraFrameRateCapPlan(minFrameDuration: target30, maxFrameDuration: target30))

        // 2. Auto Low-Light FPS enabled -> must skip (setting duration throws NSInvalidArgumentException).
        XCTAssertNil(
            CameraCaptureManager.resolveFrameRateCapPlan(
                CameraFrameRateCapSnapshot(
                    maxFPS: 30,
                    isAutoVideoFrameRateEnabled: true,
                    isVideoFrameDurationLocked: false,
                    isFollowingExternalSyncDevice: false,
                    supportedRanges: [range15To60]
                )
            )
        )

        // 3. Video frame duration locked or following external sync device -> must skip.
        XCTAssertNil(
            CameraCaptureManager.resolveFrameRateCapPlan(
                CameraFrameRateCapSnapshot(
                    maxFPS: 30,
                    isAutoVideoFrameRateEnabled: false,
                    isVideoFrameDurationLocked: true,
                    isFollowingExternalSyncDevice: false,
                    supportedRanges: [range15To60]
                )
            )
        )
        XCTAssertNil(
            CameraCaptureManager.resolveFrameRateCapPlan(
                CameraFrameRateCapSnapshot(
                    maxFPS: 30,
                    isAutoVideoFrameRateEnabled: false,
                    isVideoFrameDurationLocked: false,
                    isFollowingExternalSyncDevice: true,
                    supportedRanges: [range15To60]
                )
            )
        )

        // 4. Portrait Effect / system video effect restricting range to <= 24 fps -> must skip 1/30.
        let portrait24Only = CameraFrameDurationRange(
            minFrameDuration: CMTime(value: 1, timescale: 24),
            maxFrameDuration: CMTime(value: 1, timescale: 15)
        )
        XCTAssertNil(
            CameraCaptureManager.resolveFrameRateCapPlan(
                CameraFrameRateCapSnapshot(
                    maxFPS: 30,
                    isAutoVideoFrameRateEnabled: false,
                    isVideoFrameDurationLocked: false,
                    isFollowingExternalSyncDevice: false,
                    supportedRanges: [range15To60],
                    activeEffectRanges: [portrait24Only]
                )
            )
        )
        XCTAssertNil(
            CameraCaptureManager.resolveFrameRateCapPlan(
                CameraFrameRateCapSnapshot(
                    maxFPS: 30,
                    isAutoVideoFrameRateEnabled: false,
                    isVideoFrameDurationLocked: false,
                    isFollowingExternalSyncDevice: false,
                    supportedRanges: [range15To60],
                    activeEffectRanges: [nil]
                )
            )
        )

        // 5. Portrait Effect supporting 30 fps (1/30...1/15) -> allowed.
        let portrait30 = CameraFrameDurationRange(
            minFrameDuration: CMTime(value: 1, timescale: 30),
            maxFrameDuration: CMTime(value: 1, timescale: 15)
        )
        XCTAssertNotNil(
            CameraCaptureManager.resolveFrameRateCapPlan(
                CameraFrameRateCapSnapshot(
                    maxFPS: 30,
                    isAutoVideoFrameRateEnabled: false,
                    isVideoFrameDurationLocked: false,
                    isFollowingExternalSyncDevice: false,
                    supportedRanges: [range15To60],
                    activeEffectRanges: [portrait30]
                )
            )
        )

        // 6. Camera already running at <= 30 fps (e.g. 24 fps) -> no write needed.
        XCTAssertNil(
            CameraCaptureManager.resolveFrameRateCapPlan(
                CameraFrameRateCapSnapshot(
                    maxFPS: 30,
                    isAutoVideoFrameRateEnabled: false,
                    isVideoFrameDurationLocked: false,
                    isFollowingExternalSyncDevice: false,
                    currentMinFrameDuration: CMTime(value: 1, timescale: 24),
                    supportedRanges: [range15To60]
                )
            )
        )
    }

    @MainActor
    func testH14UpdateWindowLevelNeverDropsFullScreenCameraBelowStatusBar() {
        let session = AVCaptureSession()
        var profile = CameraDeviceProfile.default
        profile.hoverBehavior = .off
        profile.optionDoubleClickFullScreen = true
        let panel = CameraOverlayPanel(
            cameraID: "cam-h14",
            cameraName: "Keynote Cam",
            session: session,
            profile: profile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }

        // Before full-screen: transparent annotations + hover OFF sits below strokes (< .statusBar).
        _ = panel.updateWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .transparent,
            optionKeyHeld: false
        )
        XCTAssertEqual(panel.level, CanvasPanel.transparentCameraUnderStrokesLevel)

        // Enter full-screen and release Option: level must promote to floatingOverlayLevel (>= .statusBar).
        panel.enterFullScreen(in: NSRect(x: 0, y: 0, width: 1440, height: 900), animated: false)
        _ = panel.updateWindowLevel(
            hoverBehavior: .off,
            isOverlayVisible: true,
            boardMode: .transparent,
            optionKeyHeld: false
        )
        XCTAssertEqual(panel.level, CanvasPanel.floatingOverlayLevel)
        XCTAssertGreaterThanOrEqual(panel.level.rawValue, NSWindow.Level.statusBar.rawValue)
    }

    @MainActor
    func testM7TuckedPanelOnlyInterceptsClicksInsidePeekingHandle() {
        let session = AVCaptureSession()
        var profile = CameraDeviceProfile.default
        profile.width = 320
        profile.aspectRatio = .ratio16x9
        profile.caption = CameraCaptionStyle(text: "Speaker")
        let panel = CameraOverlayPanel(
            cameraID: "cam-m7",
            cameraName: "Speaker Cam",
            session: session,
            profile: profile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }

        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(CameraSmartPosition.bottomRight.frame(for: profile.overlaySize, in: visible), display: false)
        panel.tuck(to: .right, in: visible, animated: false)
        panel.overlayContentView.layoutSubtreeIfNeeded()

        XCTAssertTrue(panel.isTucked)
        XCTAssertTrue(panel.overlayContentView.isVideoHostHiddenForTesting)
        XCTAssertFalse(panel.overlayContentView.isCaptionVisible)

        let handleRect = panel.overlayContentView.tuckHandleFrameInContent
        XCTAssertEqual(handleRect.minX, 0, accuracy: 0.5)
        XCTAssertEqual(handleRect.width, CameraTuckEdge.handlePeekWidth, accuracy: 0.5)

        let insideHandle = NSPoint(x: handleRect.midX, y: handleRect.midY)
        let aboveHandleOnEdge = NSPoint(x: handleRect.midX, y: min(panel.frame.height - 2, handleRect.maxY + 12))
        let belowHandleOnEdge = NSPoint(x: handleRect.midX, y: max(2, handleRect.minY - 12))
        let offScreenBody = NSPoint(x: handleRect.maxX + 80, y: handleRect.midY)

        XCTAssertNotNil(panel.overlayContentView.hitTest(insideHandle))
        XCTAssertNil(panel.overlayContentView.hitTest(aboveHandleOnEdge))
        XCTAssertNil(panel.overlayContentView.hitTest(belowHandleOnEdge))
        XCTAssertNil(panel.overlayContentView.hitTest(offScreenBody))

        // MouseDown & context menu outside the handle while tucked are ignored completely.
        let outsideMouseDown = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: offScreenBody,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 10,
            clickCount: 1,
            pressure: 1
        )!
        panel.overlayContentView.mouseDown(with: outsideMouseDown)
        XCTAssertFalse(panel.isDragging)
        XCTAssertNil(panel.overlayContentView.menu(for: outsideMouseDown))

        let insideRightClick = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: insideHandle,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 11,
            clickCount: 1,
            pressure: 1
        )!
        XCTAssertNotNil(panel.overlayContentView.menu(for: insideRightClick))
    }

    @MainActor
    func testM8UntuckPreservesSmartCornerPresetAndEnterFullScreenWhileTuckedRestoresOnScreenFrame() {
        let session = AVCaptureSession()
        let profile = CameraDeviceProfile.default
        let panel = CameraOverlayPanel(
            cameraID: "cam-m8",
            cameraName: "Corner Cam",
            session: session,
            profile: profile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }

        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let screenFrame = NSRect(x: 0, y: 0, width: 1440, height: 925)
        let bottomRightFrame = CameraSmartPosition.bottomRight.frame(for: profile.overlaySize, in: visible)

        // 1. Camera at .bottomRight -> tucked -> untucked: commits snappedPosition == .bottomRight (not nil customOrigin).
        panel.setFrame(bottomRightFrame, display: false)
        var committedOrigin: NSPoint?
        var committedPreset: CameraSmartPosition?
        panel.onPositionCommitted = { origin, preset in
            committedOrigin = origin
            committedPreset = preset
        }

        panel.tuck(to: .right, in: visible, animated: false)
        XCTAssertFalse(panel.ignoresMouseEvents)

        panel.untuck(in: visible, animated: false)
        XCTAssertEqual(committedPreset, .bottomRight)
        XCTAssertEqual(committedOrigin, bottomRightFrame.origin)
        XCTAssertEqual(panel.frame, bottomRightFrame)
        XCTAssertTrue(panel.ignoresMouseEvents)

        // Free-dragged mid-edge Y away from corners stays unsnapped (nil preset).
        panel.setFrame(NSRect(x: bottomRightFrame.minX, y: 170, width: bottomRightFrame.width, height: bottomRightFrame.height), display: false)
        panel.tuck(to: .right, in: visible, animated: false)
        panel.untuck(in: visible, animated: false)
        XCTAssertNil(committedPreset)
        XCTAssertEqual(committedOrigin?.y ?? 0, 170, accuracy: 0.5)

        // 2. Entering full-screen directly while tucked saves the untucked on-screen frame and restores click-through.
        panel.setFrame(bottomRightFrame, display: false)
        panel.tuck(to: .right, in: visible, animated: false)
        XCTAssertTrue(panel.isTucked)
        XCTAssertFalse(panel.ignoresMouseEvents)

        panel.enterFullScreen(in: screenFrame, animated: false)
        XCTAssertFalse(panel.isTucked)
        XCTAssertTrue(panel.isFullScreen)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertEqual(panel.preFullScreenFrame, bottomRightFrame)

        panel.exitFullScreen(fallbackVisibleFrame: visible, expectedSize: profile.overlaySize, animated: false)
        XCTAssertFalse(panel.isFullScreen)
        XCTAssertEqual(panel.frame, bottomRightFrame)
    }

    @MainActor
    func testM10CoalescedAsyncDiscoveryAndSingleFeatheredMaskRebuildOnResize() async {
        // 1. CameraCaptureManager coalesces rapid refreshDevices() calls without blocking @MainActor.
        let callCount = OSAllocatedUnfairLock(initialState: 0)
        let syntheticCam = CameraDeviceInfo(id: "cam-mock-1", name: "Mock Studio Cam", isExternal: true)
        let manager = CameraCaptureManager {
            callCount.withLock { $0 += 1 }
            return ([syntheticCam], syntheticCam.id)
        }
        await manager.waitForPendingDeviceRefresh()
        XCTAssertEqual(manager.availableDevices, [syntheticCam])
        XCTAssertEqual(callCount.withLock { $0 }, 1)

        // Immediate follow-up refreshDevices() calls (as in performCameraOverlaySync after discovery completes)
        // coalesce to zero redundant DiscoverySession invocations.
        manager.refreshDevices()
        manager.refreshDevices()
        await manager.waitForPendingDeviceRefresh()
        XCTAssertEqual(callCount.withLock { $0 }, 1)

        // 2. Changing feathered profile shape + width before resizing panel builds the CGImage mask ONCE (not twice).
        let session = AVCaptureSession()
        var profile = CameraDeviceProfile.default
        profile.edgeStyle = .feathered
        profile.shape = .roundedRect
        profile.width = 240
        let panel = CameraOverlayPanel(
            cameraID: "cam-m10",
            cameraName: "Perf Cam",
            session: session,
            profile: profile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }

        let baselineRebuilds = panel.overlayContentView.featheredMaskRebuildCountForTesting

        var updated = profile
        updated.shape = .circle
        updated.width = 360
        panel.apply(profile: updated)
        panel.updateFrame(NSRect(origin: .zero, size: updated.overlaySize), animated: false)
        panel.overlayContentView.layoutSubtreeIfNeeded()

        XCTAssertEqual(panel.overlayContentView.featheredMaskRebuildCountForTesting, baselineRebuilds + 1)
    }

    @MainActor
    func testL9ProportionalPortraitFittingLeadingWhitespaceCaptionAndAnimatedTuckAlpha() {
        // 1. Portrait 9:16 @ 560 pt (560x996) on a 720p screen scales width & height proportionally
        // and never jumps back to 996 pt when dragged off a corner preset.
        let screen720p = NSRect(x: 0, y: 0, width: 1280, height: 695)
        var portraitProfile = CameraDeviceProfile.default
        portraitProfile.aspectRatio = .ratio9x16
        portraitProfile.width = 560
        let rawSize = portraitProfile.overlaySize
        XCTAssertEqual(rawSize, CGSize(width: 560, height: 996))

        let anchored = CameraSmartPosition.bottomRight.frame(for: rawSize, in: screen720p)
        XCTAssertLessThanOrEqual(anchored.height, screen720p.height - 48)
        XCTAssertEqual(anchored.width / anchored.height, 9.0 / 16.0, accuracy: 0.01)

        let midScreenDrop = CameraSmartPosition.snappedFrame(
            from: NSPoint(x: 220, y: 24),
            size: rawSize,
            in: screen720p
        )
        XCTAssertNil(midScreenDrop.snappedPosition)
        XCTAssertEqual(midScreenDrop.frame.size, anchored.size)

        // 2. >=120 leading spaces never produce an empty caption pill, while preserving visible text after leading spaces.
        let spacesOnly = CameraCaptionStyle(text: String(repeating: " ", count: 140))
        XCTAssertEqual(spacesOnly.measuredLayout(forVideoWidth: 280, edgeStyle: .clean), .empty)

        let leadingSpacesThenName = CameraCaptionStyle(text: String(repeating: " ", count: 130) + "Keynote Host")
        let clampedWithName = leadingSpacesThenName.clamped()
        XCTAssertEqual(clampedWithName.trimmedText, "Keynote Host")
        XCTAssertGreaterThan(leadingSpacesThenName.measuredLayout(forVideoWidth: 280, edgeStyle: .clean).pillSize.height, 0)

        // Short in-progress typing with a trailing space (<= 120 chars) keeps the trailing space intact.
        XCTAssertEqual(CameraCaptionStyle(text: "Dr. ").clamped().text, "Dr. ")

        // 3. Animated untuck does not snap captionPillView.alphaValue to 1.0 synchronously during layout().
        let session = AVCaptureSession()
        var captionedProfile = CameraDeviceProfile.default
        captionedProfile.caption = CameraCaptionStyle(text: "Live Presenter")
        let panel = CameraOverlayPanel(
            cameraID: "cam-l9",
            cameraName: "Caption Cam",
            session: session,
            profile: captionedProfile
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }

        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(CameraSmartPosition.bottomRight.frame(for: captionedProfile.overlaySize, in: visible), display: false)
        panel.tuck(to: .right, in: visible, animated: false)
        XCTAssertEqual(panel.overlayContentView.captionAlphaForTesting, 0.0, accuracy: 0.001)

        // Trigger animated untuck followed immediately by a synchronous layout pass:
        // before L9 fix, layoutLayersAndMasks snapped captionPillView.alphaValue directly to 1.0 on every layout().
        panel.overlayContentView.setTuckedEdge(nil, animated: true)
        panel.overlayContentView.setCaptionAlphaForTesting(0.42)
        panel.overlayContentView.layout()
        XCTAssertTrue(panel.overlayContentView.isCaptionVisible)
        XCTAssertEqual(panel.overlayContentView.captionAlphaForTesting, 0.42, accuracy: 0.001)
    }

    @MainActor
    func testPiPTuckTabUsesCompactChevronBezelFlushMaskAndHoverState() {
        XCTAssertEqual(CameraTuckEdge.handlePeekWidth, 32)

        let tabRect = CGRect(x: 0, y: 0, width: 32, height: 100)
        let rightPath = CameraPiPTuckTabView.bezelFlushTabPath(in: tabRect, edge: .right, cornerRadius: 12)
        // Outer right bezel corners (maxX, minY) and (maxX, maxY) must be square (inside/on path bounds).
        XCTAssertTrue(rightPath.contains(CGPoint(x: 31.5, y: 0.5)), "Right bezel bottom corner must be square")
        XCTAssertTrue(rightPath.contains(CGPoint(x: 31.5, y: 99.5)), "Right bezel top corner must be square")
        // Inner left corners must be rounded (pixel at (0.5, 0.5) clipped outside radius 12 curve).
        XCTAssertFalse(rightPath.contains(CGPoint(x: 0.5, y: 0.5)), "Inner left bottom corner must be rounded")
        XCTAssertFalse(rightPath.contains(CGPoint(x: 0.5, y: 99.5)), "Inner left top corner must be rounded")

        let leftPath = CameraPiPTuckTabView.bezelFlushTabPath(in: tabRect, edge: .left, cornerRadius: 12)
        XCTAssertTrue(leftPath.contains(CGPoint(x: 0.5, y: 0.5)), "Left bezel bottom corner must be square")
        XCTAssertTrue(leftPath.contains(CGPoint(x: 0.5, y: 99.5)), "Left bezel top corner must be square")
        XCTAssertFalse(leftPath.contains(CGPoint(x: 31.5, y: 0.5)), "Inner right bottom corner must be rounded")
        XCTAssertFalse(leftPath.contains(CGPoint(x: 31.5, y: 99.5)), "Inner right top corner must be rounded")

        let session = AVCaptureSession()
        let panel = CameraOverlayPanel(
            cameraID: "cam-pip-tab",
            cameraName: "PiP Cam",
            session: session,
            profile: .default
        )
        defer {
            panel.detachSession()
            panel.orderOut(nil)
            panel.close()
        }

        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.tuck(to: .right, in: visible, animated: false)
        panel.overlayContentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.overlayContentView.tuckHandleConfiguredEdgeForTesting, .right)
        XCTAssertEqual(panel.overlayContentView.tuckHandleSymbolNameForTesting, "chevron.compact.left")
        XCTAssertEqual(panel.overlayContentView.tuckHandleFrameInContent.width, 32, accuracy: 0.5)

        panel.tuck(to: .left, in: visible, animated: false)
        panel.overlayContentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.overlayContentView.tuckHandleConfiguredEdgeForTesting, .left)
        XCTAssertEqual(panel.overlayContentView.tuckHandleSymbolNameForTesting, "chevron.compact.right")
        XCTAssertEqual(panel.overlayContentView.tuckHandleFrameInContent.width, 32, accuracy: 0.5)
    }
}
