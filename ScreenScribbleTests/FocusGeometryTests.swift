import CoreGraphics
import XCTest
@testable import ScreenScribble

final class FocusGeometryTests: XCTestCase {
    func testCenteredSpotlightPartitionsScreenWithZeroGapsOrOverlaps() {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let layout = FocusCutoutLayout.compute(bounds: bounds, center: CGPoint(x: 960.4, y: 540.3), radius: 120.2)

        // Snapped to exact integer coordinates
        XCTAssertEqual(layout.centerTileFrame, CGRect(x: 840, y: 420, width: 240, height: 240))
        XCTAssertEqual(layout.bottomStrip, CGRect(x: 0, y: 0, width: 1920, height: 420))
        XCTAssertEqual(layout.topStrip, CGRect(x: 0, y: 660, width: 1920, height: 420))
        XCTAssertEqual(layout.leftStrip, CGRect(x: 0, y: 420, width: 840, height: 240))
        XCTAssertEqual(layout.rightStrip, CGRect(x: 1080, y: 420, width: 840, height: 240))

        // Sum of areas must equal exact full-screen area (zero overlap, zero gaps)
        let totalArea = area(layout.centerTileFrame)
            + area(layout.topStrip)
            + area(layout.bottomStrip)
            + area(layout.leftStrip)
            + area(layout.rightStrip)
        XCTAssertEqual(totalArea, area(bounds), accuracy: 0.001)
    }

    func testCornerSpotlightClampsStripsCleanlyWithoutNegativeDimensions() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let layout = FocusCutoutLayout.compute(bounds: bounds, center: CGPoint(x: 20, y: 15), radius: 100)

        XCTAssertEqual(layout.bottomStrip.height, 0)
        XCTAssertEqual(layout.leftStrip.width, 0)
        XCTAssertGreaterThan(layout.topStrip.height, 0)
        XCTAssertGreaterThan(layout.rightStrip.width, 0)

        // Intersected visible area of tile + 4 strips must still cover 100% of screen bounds
        let visibleTile = layout.centerTileFrame.intersection(bounds)
        let totalVisibleArea = area(visibleTile)
            + area(layout.topStrip)
            + area(layout.bottomStrip)
            + area(layout.leftStrip)
            + area(layout.rightStrip)
        XCTAssertEqual(totalVisibleArea, area(bounds), accuracy: 0.001)
    }

    func testSeamlessOverlapLayoutExpandsCenterTileAndEliminatesEdgeGaps() {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let layout = FocusCutoutLayout.compute(bounds: bounds, center: CGPoint(x: 500, y: 400), radius: 100, overlap: 2)

        // Center tile has 2pt opaque rim beyond radius 100 on all 4 sides
        XCTAssertEqual(layout.centerTileFrame, CGRect(x: 398, y: 298, width: 204, height: 204))
        // Strips overlap into that opaque rim (top starts at 500 <= tile.maxY 502, bottom ends at 300 >= tile.minY 298)
        XCTAssertLessThan(layout.topStrip.minY, layout.centerTileFrame.maxY)
        XCTAssertGreaterThan(layout.bottomStrip.maxY, layout.centerTileFrame.minY)
        XCTAssertGreaterThan(layout.leftStrip.maxX, layout.centerTileFrame.minX)
        XCTAssertLessThan(layout.rightStrip.minX, layout.centerTileFrame.maxX)
        // Left/right strips also overlap top/bottom strips vertically
        XCTAssertLessThan(layout.leftStrip.minY, layout.bottomStrip.maxY)
        XCTAssertGreaterThan(layout.leftStrip.maxY, layout.topStrip.minY)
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
