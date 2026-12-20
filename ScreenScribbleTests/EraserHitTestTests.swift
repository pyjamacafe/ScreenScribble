import CoreGraphics
import XCTest
@testable import ScreenScribble

final class EraserHitTestTests: XCTestCase {
    func testBoundingBoxRejectsFarPoints() {
        let points = [CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 10)]
        let box = StrokeGeometry.boundingBox(for: points, lineWidth: 5.0)

        let hit = StrokeGeometry.hitsPolyline(
            points: points,
            boundingBox: box,
            strokeWidth: 5.0,
            at: CGPoint(x: 60, y: 100),
            eraserRadius: 14.0
        )
        XCTAssertFalse(hit)
    }

    func testDirectHitOnMiddleOfSegment() {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)]
        let box = StrokeGeometry.boundingBox(for: points, lineWidth: 6.0)

        let hit = StrokeGeometry.hitsPolyline(
            points: points,
            boundingBox: box,
            strokeWidth: 6.0,
            at: CGPoint(x: 50, y: 15), // within 14 + 3 = 17pt
            eraserRadius: 14.0
        )
        XCTAssertTrue(hit)

        let miss = StrokeGeometry.hitsPolyline(
            points: points,
            boundingBox: box,
            strokeWidth: 6.0,
            at: CGPoint(x: 50, y: 20), // outside 17pt
            eraserRadius: 14.0
        )
        XCTAssertFalse(miss)
    }

    func testFastDragSweepAcrossThinStrokeDoesNotSkip() {
        let verticalStroke = [CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 200)]
        let box = StrokeGeometry.boundingBox(for: verticalStroke, lineWidth: 3.0)

        // Rapid horizontal sweep from x=20 to x=180 crossing x=100
        let hit = StrokeGeometry.hitsPolylineAlongSegment(
            points: verticalStroke,
            boundingBox: box,
            strokeWidth: 3.0,
            from: CGPoint(x: 20, y: 100),
            to: CGPoint(x: 180, y: 100),
            eraserRadius: 10.0
        )
        XCTAssertTrue(hit)
    }

    /// L4: fast corner flicks (long spans) are hit-tested against the RENDERED midpoint quadratic, not raw chords.
    func testFastCornerFlickHitTestsRenderedCurveInsteadOfRawChords() {
        // Right-angle flick with 200 pt spans: rendered as line (0,0)->(100,0), quad (100,0)~(200,0)~>(200,100),
        // line (200,100)->(200,200). The raw vertex (200,0) carries no ink (curve passes ~35 pt away).
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 0), CGPoint(x: 200, y: 200)]
        let box = StrokeGeometry.boundingBox(for: points, lineWidth: 4)

        XCTAssertFalse(
            StrokeGeometry.hitsPolyline(points: points, boundingBox: box, strokeWidth: 4, at: CGPoint(x: 200, y: 0), eraserRadius: 14),
            "Empty corner outside the rendered curve must not be erasable"
        )
        // Ink near the curve's apex (175, 25), ~14 pt inward, IS hit (raw chords are ~35 pt away).
        XCTAssertTrue(
            StrokeGeometry.hitsPolyline(points: points, boundingBox: box, strokeWidth: 4, at: CGPoint(x: 165, y: 35), eraserRadius: 14),
            "Visible curved ink must be erasable"
        )
        // Same for swept eraser segments
        XCTAssertTrue(
            StrokeGeometry.hitsPolylineAlongSegment(points: points, boundingBox: box, strokeWidth: 4, from: CGPoint(x: 165, y: 35), to: CGPoint(x: 185, y: 15), eraserRadius: 10),
            "Sweep crossing the curve apex (15 pt from both raw chords) must hit"
        )
        XCTAssertFalse(
            StrokeGeometry.hitsPolylineAlongSegment(points: points, boundingBox: box, strokeWidth: 4, from: CGPoint(x: 230, y: -30), to: CGPoint(x: 205, y: -5), eraserRadius: 10)
        )
    }

    /// L4: dense, short-span 120Hz input keeps the exact legacy raw-polyline behaviour.
    func testShortSpanStrokesKeepRawPolylineHitTesting() {
        var points: [CGPoint] = []
        for i in 0...40 {
            points.append(CGPoint(x: CGFloat(i) * 5, y: (i % 2 == 0) ? 0 : 6))
        }
        let box = StrokeGeometry.boundingBox(for: points, lineWidth: 3)
        var count = 0
        let rendered = StrokeGeometry.anyRenderedSegment(of: points) { _, _ in
            count += 1
            return false
        }
        XCTAssertFalse(rendered)
        XCTAssertEqual(count, (points.count - 1) * 2, "Short spans are visited as their two control chords only")
        XCTAssertTrue(StrokeGeometry.hitsPolyline(points: points, boundingBox: box, strokeWidth: 3, at: CGPoint(x: 100, y: 3), eraserRadius: 2))
        XCTAssertFalse(StrokeGeometry.hitsPolyline(points: points, boundingBox: box, strokeWidth: 3, at: CGPoint(x: 100, y: 30), eraserRadius: 2))
    }
}
