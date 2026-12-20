import CoreGraphics
import QuartzCore

/// Drawable stroke kinds managed by the vector canvas and selectively removable by the Eraser.
enum StrokeKind: Sendable, Equatable {
    case pen
    case sharpie

    var isErasable: Bool {
        switch self {
        case .pen, .sharpie: return true
        }
    }
}

/// Pure geometry helpers for O(1) incremental stroke smoothing, tight bounds, and fast eraser hit-testing.
enum StrokeGeometry {
    static let minimumSampleDistance: CGFloat = 2.0

    static func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
        CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
    }

    static func distanceSquared(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return dx * dx + dy * dy
    }

    /// Exact squared distance from point `p` to line segment `a`–`b` without `sqrt`.
    static func pointToSegmentDistanceSquared(point p: CGPoint, segmentStart a: CGPoint, segmentEnd b: CGPoint) -> CGFloat {
        let vx = b.x - a.x
        let vy = b.y - a.y
        let wx = p.x - a.x
        let wy = p.y - a.y

        let lenSq = vx * vx + vy * vy
        if lenSq <= 0.0001 {
            return wx * wx + wy * wy
        }

        let t = max(0, min(1, (wx * vx + wy * vy) / lenSq))
        let projX = a.x + t * vx
        let projY = a.y + t * vy
        let dx = p.x - projX
        let dy = p.y - projY
        return dx * dx + dy * dy
    }

    /// Exact squared distance between 2D line segments `a`–`b` and `c`–`d` without `sqrt`.
    static func segmentToSegmentDistanceSquared(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> CGFloat {
        // Check for strict interior crossing (endpoint touches & collinear overlaps yield 0 below).
        let d1 = (d.x - c.x) * (a.y - c.y) - (d.y - c.y) * (a.x - c.x)
        let d2 = (d.x - c.x) * (b.y - c.y) - (d.y - c.y) * (b.x - c.x)
        if (d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0) {
            let d3 = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
            let d4 = (b.x - a.x) * (d.y - a.y) - (b.y - a.y) * (d.x - a.x)
            if (d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0) {
                return 0
            }
        }

        let da = pointToSegmentDistanceSquared(point: a, segmentStart: c, segmentEnd: d)
        let db = pointToSegmentDistanceSquared(point: b, segmentStart: c, segmentEnd: d)
        let dc = pointToSegmentDistanceSquared(point: c, segmentStart: a, segmentEnd: b)
        let dd = pointToSegmentDistanceSquared(point: d, segmentStart: a, segmentEnd: b)
        return min(min(da, db), min(dc, dd))
    }

    /// Exact 2D segment-segment intersection test (handles proper crossings, endpoint touches, and collinear overlaps).
    static func segmentsIntersect(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        guard a.x.isFinite, a.y.isFinite,
              b.x.isFinite, b.y.isFinite,
              c.x.isFinite, c.y.isFinite,
              d.x.isFinite, d.y.isFinite else {
            return false
        }
        if max(a.x, b.x) < min(c.x, d.x) || max(c.x, d.x) < min(a.x, b.x) ||
           max(a.y, b.y) < min(c.y, d.y) || max(c.y, d.y) < min(a.y, b.y) {
            return false
        }
        let abx = b.x - a.x
        let aby = b.y - a.y
        let cdx = d.x - c.x
        let cdy = d.y - c.y

        let d1 = cdx * (a.y - c.y) - cdy * (a.x - c.x)
        let d2 = cdx * (b.y - c.y) - cdy * (b.x - c.x)
        let d3 = abx * (c.y - a.y) - aby * (c.x - a.x)
        let d4 = abx * (d.y - a.y) - aby * (d.x - a.x)

        if ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) &&
           ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0)) {
            return true
        }

        @inline(__always)
        func onBox(_ p: CGPoint, _ s: CGPoint, _ e: CGPoint) -> Bool {
            p.x >= min(s.x, e.x) && p.x <= max(s.x, e.x) &&
            p.y >= min(s.y, e.y) && p.y <= max(s.y, e.y)
        }

        if d1 == 0 && onBox(a, c, d) { return true }
        if d2 == 0 && onBox(b, c, d) { return true }
        if d3 == 0 && onBox(c, a, b) { return true }
        if d4 == 0 && onBox(d, a, b) { return true }
        return false
    }

    /// Computes a tight bounding box around points, padded for stroke width, rounded caps, and optional glow/shadow.
    static func boundingBox(for points: [CGPoint], lineWidth: CGFloat, extraPadding: CGFloat = 0) -> CGRect {
        var minX = CGFloat.infinity
        var maxX = -CGFloat.infinity
        var minY = CGFloat.infinity
        var maxY = -CGFloat.infinity

        for p in points {
            guard p.x.isFinite, p.y.isFinite else { continue }
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }
            if p.y > maxY { maxY = p.y }
        }
        guard minX.isFinite, maxX.isFinite, minY.isFinite, maxY.isFinite else { return .zero }

        let safeWidth = lineWidth.isFinite ? max(0, lineWidth) : 0
        let safeExtra = extraPadding.isFinite ? max(0, extraPadding) : 0
        let pad = ceil(safeWidth * 0.5) + 2.0 + ceil(safeExtra)
        return CGRect(
            x: floor(minX - pad),
            y: floor(minY - pad),
            width: ceil((maxX - minX) + pad * 2.0),
            height: ceil((maxY - minY) + pad * 2.0)
        )
    }

    /// Builds a smooth quadratic midpoint path from decimated points, optionally translated by `-offset`.
    static func buildSmoothedPath(from points: [CGPoint], offset: CGPoint = .zero) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }

        let p0 = CGPoint(x: first.x - offset.x, y: first.y - offset.y)
        if points.count == 1 {
            path.move(to: p0)
            path.addLine(to: p0)
            return path
        }

        path.move(to: p0)
        if points.count == 2 {
            let p1 = CGPoint(x: points[1].x - offset.x, y: points[1].y - offset.y)
            path.addLine(to: p1)
            return path
        }

        var prev = p0
        for i in 1..<points.count {
            let curr = CGPoint(x: points[i].x - offset.x, y: points[i].y - offset.y)
            let mid = midpoint(prev, curr)
            if i == 1 {
                path.addLine(to: mid)
            } else {
                path.addQuadCurve(to: mid, control: prev)
            }
            prev = curr
        }
        path.addLine(to: prev)
        return path
    }

    /// Spans longer than this (pt) are hit-tested against the actual rendered midpoint quadratic Bézier instead
    /// of the raw control chords (fast corner flicks can bow up to `span / 8` away from the chords).
    static let curvedHitTestSpanThreshold: CGFloat = 64.0
    private static let curvedHitTestFlatteningStep: CGFloat = 8.0
    private static let curvedHitTestMaxSubdivisions: Int = 32

    /// Visits the line segments approximating the stroke as it is RENDERED by `buildSmoothedPath`
    /// (`p0 → m1`, quads `m_i →(p_i)→ m_{i+1}`, `m_{n-1} → p_{n-1}`). Quads whose neighbouring spans are all
    /// `<= curvedHitTestSpanThreshold` are visited as their two control chords, which is exactly the raw
    /// polyline (zero extra cost for normal 120Hz input); longer quads are flattened along the true curve.
    /// Returns `true` as soon as `body` returns `true`. Allocation-free.
    static func anyRenderedSegment(
        of points: [CGPoint],
        _ body: (CGPoint, CGPoint) -> Bool
    ) -> Bool {
        let n = points.count
        guard n >= 2 else { return false }
        if n == 2 {
            let a = points[0], b = points[1]
            guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { return false }
            return body(a, b)
        }
        let thresholdSq = curvedHitTestSpanThreshold * curvedHitTestSpanThreshold
        for i in 1..<n {
            let a = points[i - 1]
            let b = points[i]
            guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { continue }
            // Each raw span `a→b` is rendered as: second half of the quad at `a` (or a straight line from p0)
            // followed by first half of the quad at `b` (or a straight line into the final point).
            let mid = midpoint(a, b)
            let spanIsLong = distanceSquared(a, b) > thresholdSq

            // First half: from `a`'s side to the span midpoint.
            if i == 1 {
                if body(a, mid) { return true }
            } else {
                let prev = points[i - 2]
                let prevIsLong = prev.x.isFinite && prev.y.isFinite && distanceSquared(prev, a) > thresholdSq
                if (spanIsLong || prevIsLong) && prev.x.isFinite && prev.y.isFinite {
                    // Second half (t in 0.5...1) of the quad from mid(prev,a) via control `a` to `mid`.
                    if anyQuadSegment(from: midpoint(prev, a), control: a, to: mid, tStart: 0.5, body) { return true }
                } else if body(a, mid) {
                    return true
                }
            }

            // Second half: from the span midpoint to `b`'s side.
            if i == n - 1 {
                if body(mid, b) { return true }
            } else {
                let next = points[i + 1]
                let nextIsLong = next.x.isFinite && next.y.isFinite && distanceSquared(b, next) > thresholdSq
                if (spanIsLong || nextIsLong) && next.x.isFinite && next.y.isFinite {
                    // First half (t in 0...0.5) of the quad from `mid` via control `b` to mid(b,next).
                    if anyQuadSegment(from: mid, control: b, to: midpoint(b, next), tEnd: 0.5, body) { return true }
                } else if body(mid, b) {
                    return true
                }
            }
        }
        return false
    }

    /// Flattens the `[tStart, tEnd]` portion of a quadratic Bézier into chords and feeds them to `body`.
    private static func anyQuadSegment(
        from p0: CGPoint,
        control c: CGPoint,
        to p2: CGPoint,
        tStart: CGFloat = 0,
        tEnd: CGFloat = 1,
        _ body: (CGPoint, CGPoint) -> Bool
    ) -> Bool {
        let controlLength = (hypot(c.x - p0.x, c.y - p0.y) + hypot(p2.x - c.x, p2.y - c.y)) * (tEnd - tStart)
        guard controlLength.isFinite else { return false }
        let steps = max(1, min(curvedHitTestMaxSubdivisions, Int((controlLength / curvedHitTestFlatteningStep).rounded(.up))))
        @inline(__always)
        func eval(_ t: CGFloat) -> CGPoint {
            let u = 1 - t
            return CGPoint(
                x: u * u * p0.x + 2 * u * t * c.x + t * t * p2.x,
                y: u * u * p0.y + 2 * u * t * c.y + t * t * p2.y
            )
        }
        var prev = eval(tStart)
        for s in 1...steps {
            let t = tStart + (tEnd - tStart) * CGFloat(s) / CGFloat(steps)
            let curr = eval(t)
            if body(prev, curr) { return true }
            prev = curr
        }
        return false
    }

    /// Checks whether a point (with eraser radius) hits a stroke's rendered (smoothed) path.
    static func hitsPolyline(
        points: [CGPoint],
        boundingBox: CGRect,
        strokeWidth: CGFloat,
        at point: CGPoint,
        eraserRadius: CGFloat
    ) -> Bool {
        guard point.x.isFinite, point.y.isFinite, strokeWidth.isFinite, eraserRadius.isFinite else { return false }
        let hitRadius = eraserRadius + strokeWidth * 0.5
        guard hitRadius.isFinite, hitRadius >= 0 else { return false }
        let queryRect = CGRect(
            x: point.x - hitRadius,
            y: point.y - hitRadius,
            width: hitRadius * 2,
            height: hitRadius * 2
        )
        guard boundingBox.intersects(queryRect) else { return false }

        let thresholdSq = hitRadius * hitRadius
        guard let first = points.first else { return false }
        if points.count == 1 {
            guard first.x.isFinite, first.y.isFinite else { return false }
            return distanceSquared(first, point) <= thresholdSq
        }

        return anyRenderedSegment(of: points) { a, b in
            pointToSegmentDistanceSquared(point: point, segmentStart: a, segmentEnd: b) <= thresholdSq
        }
    }

    /// Checks whether an eraser drag segment intersects a stroke (prevents skipping thin strokes on fast sweeps).
    static func hitsPolylineAlongSegment(
        points: [CGPoint],
        boundingBox: CGRect,
        strokeWidth: CGFloat,
        from start: CGPoint,
        to end: CGPoint,
        eraserRadius: CGFloat
    ) -> Bool {
        guard start.x.isFinite, start.y.isFinite,
              end.x.isFinite, end.y.isFinite,
              strokeWidth.isFinite, eraserRadius.isFinite else {
            return false
        }
        let hitRadius = eraserRadius + strokeWidth * 0.5
        let dist = hypot(end.x - start.x, end.y - start.y)
        guard dist.isFinite, hitRadius.isFinite, hitRadius >= 0 else { return false }

        if dist <= 0.0001 {
            return hitsPolyline(
                points: points,
                boundingBox: boundingBox,
                strokeWidth: strokeWidth,
                at: start,
                eraserRadius: eraserRadius
            )
        }

        let segMinX = min(start.x, end.x) - hitRadius
        let segMinY = min(start.y, end.y) - hitRadius
        let segRect = CGRect(
            x: segMinX,
            y: segMinY,
            width: abs(end.x - start.x) + hitRadius * 2,
            height: abs(end.y - start.y) + hitRadius * 2
        )
        guard boundingBox.intersects(segRect) else { return false }

        guard let first = points.first else { return false }
        let thresholdSq = hitRadius * hitRadius
        if points.count == 1 {
            guard first.x.isFinite, first.y.isFinite else { return false }
            return pointToSegmentDistanceSquared(point: first, segmentStart: start, segmentEnd: end) <= thresholdSq
        }

        return anyRenderedSegment(of: points) { a, b in
            segmentToSegmentDistanceSquared(start, end, a, b) <= thresholdSq
        }
    }
}

/// Incremental O(1) path builder shared by both Pen and Sharpie so strokes stay silky-smooth at 120Hz.
struct IncrementalStrokeBuilder {
    private(set) var points: [CGPoint] = []
    private(set) var path = CGMutablePath()
    let minimumDistanceSquared: CGFloat

    init(minimumDistance: CGFloat = StrokeGeometry.minimumSampleDistance) {
        self.minimumDistanceSquared = minimumDistance * minimumDistance
    }

    mutating func begin(at point: CGPoint) {
        points.removeAll(keepingCapacity: true)
        path = CGMutablePath()
        points.append(point)
        path.move(to: point)
        path.addLine(to: point)
    }

    @discardableResult
    mutating func append(_ point: CGPoint) -> Bool {
        guard let last = points.last else {
            begin(at: point)
            return true
        }
        guard StrokeGeometry.distanceSquared(last, point) >= minimumDistanceSquared else {
            return false
        }

        if points.count == 1 {
            let p0 = points[0]
            path = CGMutablePath()
            path.move(to: p0)
            path.addLine(to: StrokeGeometry.midpoint(p0, point))
        } else {
            let mid = StrokeGeometry.midpoint(last, point)
            path.addQuadCurve(to: mid, control: last)
        }

        points.append(point)
        return true
    }

    mutating func finish() {
        guard points.count >= 2, let last = points.last else { return }
        path.addLine(to: last)
    }
}

/// Single vector tier in the 4-layer Sharpie stroke profile (shared by committed layers, live 120Hz drawing, and PDF export).
struct SharpieTierSpec: Equatable, Sendable {
    let widthMultiplier: CGFloat
    let minWidth: CGFloat
    let alpha: CGFloat
    let isCore: Bool

    func lineWidth(for baseLineWidth: CGFloat) -> CGFloat {
        max(minWidth, baseLineWidth * widthMultiplier)
    }
}

/// Shared 4-layer vector-glow Sharpie visual (outer glow, mid halo, vibrant mid beam, bright white-hot core).
/// Uses pure Core Animation CAShapeLayers over the exact same smooth quadratic CGPath as Pen with zero Gaussian shadow blur.
@MainActor
final class SharpieStrokeLayer: CALayer {
    nonisolated static let baseLineWidth: CGFloat = 6.0
    nonisolated static let glowPadding: CGFloat = 4.0

    nonisolated static let tierSpecs: [SharpieTierSpec] = [
        SharpieTierSpec(widthMultiplier: 1.34, minWidth: 0, alpha: 0.10, isCore: false),
        SharpieTierSpec(widthMultiplier: 1.17, minWidth: 0, alpha: 0.18, isCore: false),
        SharpieTierSpec(widthMultiplier: 1.0, minWidth: 0, alpha: 0.95, isCore: false),
        SharpieTierSpec(widthMultiplier: 0.36, minWidth: 1.6, alpha: 0.88, isCore: true)
    ]

    private let outerGlowLayer = CAShapeLayer()
    private let midHaloLayer = CAShapeLayer()
    private let beamLayer = CAShapeLayer()
    private let coreLayer = CAShapeLayer()

    override init() {
        super.init()
        MainActor.assumeIsolated {
            setupSublayers()
        }
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupSublayers() {
        actions = Self.noActions
        masksToBounds = false

        for sub in [outerGlowLayer, midHaloLayer, beamLayer, coreLayer] {
            sub.actions = Self.noActions
            sub.fillColor = nil
            sub.lineCap = .round
            sub.lineJoin = .round
            addSublayer(sub)
        }
    }

    func configure(color: CGColor, lineWidth: CGFloat = SharpieStrokeLayer.baseLineWidth, contentsScale: CGFloat) {
        self.contentsScale = contentsScale
        self.rasterizationScale = contentsScale
        let sublayers = [outerGlowLayer, midHaloLayer, beamLayer, coreLayer]
        for (sub, spec) in zip(sublayers, Self.tierSpecs) {
            sub.contentsScale = contentsScale
            sub.strokeColor = spec.isCore
                ? CGColor(red: 1, green: 1, blue: 1, alpha: spec.alpha)
                : (color.copy(alpha: spec.alpha) ?? color)
            sub.lineWidth = spec.lineWidth(for: lineWidth)
        }
        updateRasterizationPolicy()
    }

    func updateContentsScale(_ scale: CGFloat) {
        self.contentsScale = scale
        self.rasterizationScale = scale
        outerGlowLayer.contentsScale = scale
        midHaloLayer.contentsScale = scale
        beamLayer.contentsScale = scale
        coreLayer.contentsScale = scale
        updateRasterizationPolicy()
    }

    /// Largest committed-Sharpie offscreen bitmap side (px) worth caching via `shouldRasterize`.
    nonisolated static let maxRasterizedPixelDimension: CGFloat = 4096
    /// Largest committed-Sharpie offscreen bitmap area (px²) worth caching via `shouldRasterize` (2048 × 2048).
    nonisolated static let maxRasterizedPixelArea: CGFloat = 2048 * 2048

    /// `true` when a committed Sharpie of `size` points at `scale` is small enough to rasterize once into an
    /// offscreen cache. Huge strokes (full-screen diagonals, multi-thousand-point Whiteboard sweeps) would
    /// allocate tens of MB of VRAM each or exceed Metal's 16,384 px texture limit, so they fall back to the
    /// 4 vector `CAShapeLayer`s instead.
    nonisolated static func shouldRasterize(size: CGSize, scale: CGFloat) -> Bool {
        guard size.width.isFinite, size.height.isFinite, scale.isFinite, scale > 0 else { return false }
        let pxW = max(0, size.width) * scale
        let pxH = max(0, size.height) * scale
        return max(pxW, pxH) <= maxRasterizedPixelDimension && pxW * pxH <= maxRasterizedPixelArea
    }

    /// Re-evaluates `shouldRasterize` for the current bounds and backing scale.
    func updateRasterizationPolicy() {
        let enable = Self.shouldRasterize(size: bounds.size, scale: contentsScale)
        if shouldRasterize != enable {
            shouldRasterize = enable
        }
        if enable, rasterizationScale != contentsScale {
            rasterizationScale = contentsScale
        }
    }

    func setPath(_ path: CGPath?) {
        outerGlowLayer.path = path
        midHaloLayer.path = path
        beamLayer.path = path
        coreLayer.path = path
    }

    private static let noActions: [String: CAAction] = [
        "path": NSNull(),
        "frame": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "transform": NSNull(),
        "opacity": NSNull(),
        "strokeColor": NSNull(),
        "lineWidth": NSNull(),
        "shouldRasterize": NSNull(),
        "rasterizationScale": NSNull()
    ]
}

/// Lightweight value snapshot of a committed stroke (no live CALayer) for undo/redo history.
struct StrokeSnapshot {
    let id: UUID
    let kind: StrokeKind
    let points: [CGPoint]
    let boundingBox: CGRect
    let lineWidth: CGFloat
    let color: CGColor
    let presetIndex: Int
}

/// Immutable committed stroke (Pen or Sharpie) backed by a tight-framed Core Animation layer.
@MainActor
final class CommittedStroke {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let penNoActions: [String: CAAction] = [
        "strokeColor": NSNull(),
        "frame": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "transform": NSNull(),
        "path": NSNull(),
        "opacity": NSNull()
    ]

    let id: UUID
    let kind: StrokeKind
    private(set) var points: [CGPoint]
    private(set) var boundingBox: CGRect
    let lineWidth: CGFloat
    private(set) var color: CGColor
    let presetIndex: Int
    let layer: CALayer

    var snapshot: StrokeSnapshot {
        StrokeSnapshot(
            id: id,
            kind: kind,
            points: points,
            boundingBox: boundingBox,
            lineWidth: lineWidth,
            color: color,
            presetIndex: presetIndex
        )
    }

    convenience init(snapshot: StrokeSnapshot, contentsScale: CGFloat) {
        self.init(
            id: snapshot.id,
            kind: snapshot.kind,
            points: snapshot.points,
            lineWidth: snapshot.lineWidth,
            color: snapshot.color,
            presetIndex: snapshot.presetIndex,
            contentsScale: contentsScale
        )
    }

    init(
        id: UUID = UUID(),
        kind: StrokeKind,
        points: [CGPoint],
        lineWidth: CGFloat,
        color: CGColor,
        presetIndex: Int = -1,
        contentsScale: CGFloat
    ) {
        self.id = id
        self.kind = kind
        self.points = points
        self.lineWidth = lineWidth
        self.color = color
        self.presetIndex = presetIndex

        let extraPad: CGFloat = (kind == .sharpie) ? SharpieStrokeLayer.glowPadding : 0
        let bounds = StrokeGeometry.boundingBox(for: points, lineWidth: lineWidth, extraPadding: extraPad)
        self.boundingBox = bounds
        let localPath = StrokeGeometry.buildSmoothedPath(from: points, offset: bounds.origin)

        switch kind {
        case .pen:
            let shape = CAShapeLayer()
            shape.actions = Self.penNoActions
            shape.frame = bounds
            shape.contentsScale = contentsScale
            shape.fillColor = nil
            shape.strokeColor = color
            shape.lineWidth = lineWidth
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.path = localPath
            self.layer = shape

        case .sharpie:
            let sharpie = SharpieStrokeLayer()
            sharpie.frame = bounds
            sharpie.configure(color: color, lineWidth: lineWidth, contentsScale: contentsScale)
            sharpie.setPath(localPath)
            sharpie.updateRasterizationPolicy()
            self.layer = sharpie
        }
    }

    /// Translates the stroke in world coordinates in O(1) GPU time (zero path re-rasterization).
    func translate(by delta: CGPoint) {
        guard delta.x.isFinite, delta.y.isFinite else { return }
        guard abs(delta.x) > 0.0001 || abs(delta.y) > 0.0001 else { return }
        for i in points.indices {
            points[i].x += delta.x
            points[i].y += delta.y
        }
        boundingBox = boundingBox.offsetBy(dx: delta.x, dy: delta.y)
        layer.frame = boundingBox
    }

    /// Updates backing scale for the stroke layer and any child layers (e.g. Sharpie sublayers).
    func updateContentsScale(_ scale: CGFloat) {
        switch kind {
        case .pen:
            layer.contentsScale = scale
        case .sharpie:
            (layer as? SharpieStrokeLayer)?.updateContentsScale(scale)
        }
    }

    /// Updates the rendered stroke color in place (used for live Light/Dark board palette adaptation).
    func updateColor(_ newColor: CGColor, contentsScale: CGFloat) {
        if Self.colorsEqual(color, newColor) {
            if layer.contentsScale != contentsScale {
                updateContentsScale(contentsScale)
            }
            return
        }
        color = newColor
        switch kind {
        case .pen:
            layer.contentsScale = contentsScale
            (layer as? CAShapeLayer)?.strokeColor = newColor
        case .sharpie:
            (layer as? SharpieStrokeLayer)?.configure(color: newColor, lineWidth: lineWidth, contentsScale: contentsScale)
        }
    }

    private static func colorsEqual(_ lhs: CGColor, _ rhs: CGColor) -> Bool {
        if lhs == rhs { return true }
        guard let lc = lhs.converted(to: sRGBColorSpace, intent: .defaultIntent, options: nil)?.components,
              let rc = rhs.converted(to: sRGBColorSpace, intent: .defaultIntent, options: nil)?.components,
              lc.count == 4, rc.count == 4 else {
            return false
        }
        return abs(lc[0] - rc[0]) < 0.0005
            && abs(lc[1] - rc[1]) < 0.0005
            && abs(lc[2] - rc[2]) < 0.0005
            && abs(lc[3] - rc[3]) < 0.0005
    }
}
