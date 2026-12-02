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
                aspectRatio: .ratio16x9,
                shape: .roundedRect,
                edgeStyle: .blurredEdge,
                width: 999,
                cornerRadius: 40,
                edgeFeatherAmount: 0.99,
                borderWidth: 15,
                isMirrored: false,
                zoom: 9.0,
                position: .topRight,
                customOrigin: nil,
                hoverBehavior: .fadeClickThrough,
                hoverOpacity: 0.01
            ),
            for: "cam-continuity-iphone"
        )

        let savedA = state.profile(for: "cam-continuity-iphone")
        XCTAssertEqual(savedA.aspectRatio, .ratio16x9)
        XCTAssertEqual(savedA.edgeStyle, .blurredEdge)
        XCTAssertEqual(savedA.width, CameraDeviceProfile.widthRange.upperBound)
        XCTAssertEqual(savedA.edgeFeatherAmount, CameraDeviceProfile.edgeFeatherRange.upperBound, accuracy: 0.001)
        XCTAssertEqual(savedA.borderWidth, CameraDeviceProfile.borderWidthRange.upperBound)
        XCTAssertEqual(savedA.zoom, CameraDeviceProfile.zoomRange.upperBound, accuracy: 0.001)
        XCTAssertFalse(savedA.isMirrored)
        XCTAssertEqual(savedA.position, .topRight)
        XCTAssertEqual(savedA.hoverBehavior, .fadeClickThrough)
        XCTAssertEqual(savedA.hoverOpacity, 0.05, accuracy: 0.001)

        // Customize camera B independently (different shape, edge style, hover, and free-drag origin)
        var camB = state.profile(for: "cam-facetime-hd")
        camB.aspectRatio = .ratio1x1
        camB.shape = .circle
        camB.edgeStyle = .liquidGlass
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

        XCTAssertEqual(reloadedA.aspectRatio, .ratio16x9)
        XCTAssertEqual(reloadedA.edgeStyle, .blurredEdge)
        XCTAssertEqual(reloadedA.hoverBehavior, .fadeClickThrough)
        XCTAssertEqual(reloadedA.position, .topRight)

        XCTAssertEqual(reloadedB.shape, .circle)
        XCTAssertEqual(reloadedB.edgeStyle, .liquidGlass)
        XCTAssertEqual(reloadedB.hoverBehavior, .fadeAndBlur)
        XCTAssertEqual(reloadedB.hoverOpacity, 0.35, accuracy: 0.001)
        XCTAssertEqual(reloadedB.customOrigin, CGPoint(x: 410, y: 260))

        XCTAssertEqual(reloadedC.position, .topLeft)
        XCTAssertEqual(reloadedC.edgeStyle, .feathered)

        // Snapping camera B clears only camera B's custom origin
        reloaded.snapCamera("cam-facetime-hd", to: .bottomCenter)
        XCTAssertNil(reloaded.profile(for: "cam-facetime-hd").customOrigin)
        XCTAssertEqual(reloaded.profile(for: "cam-facetime-hd").position, .bottomCenter)

        // Cycling all active cameras rotates every enabled camera independently
        reloaded.cycleAllCameraPositions()
        XCTAssertEqual(reloaded.profile(for: "cam-continuity-iphone").position, .bottomRight) // topRight -> bottomRight
        XCTAssertEqual(reloaded.profile(for: "cam-facetime-hd").position, .bottomRight) // bottomCenter -> bottomRight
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
        XCTAssertEqual(reloaded.profile(for: "cam-continuity-iphone").edgeStyle, .blurredEdge)
        XCTAssertEqual(reloaded.profile(for: "cam-facetime-hd").edgeStyle, .liquidGlass)
    }
}
