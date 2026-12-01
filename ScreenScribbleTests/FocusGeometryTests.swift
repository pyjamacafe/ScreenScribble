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
    func testFocusSpotlightLayerAvoidsOffscreenGroupOpacityAndResizesStationary() {
        let spotlight = FocusSpotlightLayer()
        spotlight.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)

        spotlight.setActive(true, center: CGPoint(x: 960, y: 540), radius: 120, dimOpacity: 0.62, scale: 2.0)

        // Must never trigger full-screen offscreen FBO rendering (OBS ScreenCaptureKit bottleneck)
        XCTAssertFalse(spotlight.allowsGroupOpacity)
        XCTAssertEqual(spotlight.opacity, 1.0, accuracy: 0.0001)
        XCTAssertFalse(spotlight.isHidden)

        // Cutout tile should expand cleanly when radius changes while cursor is stationary
        let initialTileFrame = spotlight.sublayers?.last?.frame ?? .zero
        XCTAssertEqual(initialTileFrame.width, (120 + FocusSpotlightLayer.solidRimPadding) * 2, accuracy: 0.01)

        spotlight.updateAppearance(radius: 180, dimOpacity: 0.50, scale: 2.0)
        let resizedTileFrame = spotlight.sublayers?.last?.frame ?? .zero
        XCTAssertEqual(resizedTileFrame.width, (180 + FocusSpotlightLayer.solidRimPadding) * 2, accuracy: 0.01)
        XCTAssertFalse(spotlight.allowsGroupOpacity)
        XCTAssertEqual(spotlight.opacity, 1.0, accuracy: 0.0001)
    }

    private func area(_ rect: CGRect) -> CGFloat {
        max(0, rect.width) * max(0, rect.height)
    }
}
