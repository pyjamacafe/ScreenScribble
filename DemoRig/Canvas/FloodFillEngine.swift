import CoreGraphics
import Foundation
import QuartzCore

/// Lightweight value snapshot of a committed flood fill (no live CALayer) for undo/redo history.
struct FillSnapshot {
    let id: UUID
    let contours: [[CGPoint]]
    let boundingBox: CGRect
    let color: CGColor
    let opacity: Double
    let presetIndex: Int
}

/// Immutable vectorized flood-fill region (outer contour + optional interior holes),
/// rendered with the even-odd fill rule behind pen/sharpie strokes.
@MainActor
final class CommittedFill {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let noActions: [String: CAAction] = [
        "path": NSNull(),
        "frame": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "transform": NSNull(),
        "fillColor": NSNull(),
        "opacity": NSNull()
    ]

    let id: UUID
    private(set) var contours: [[CGPoint]]
    private(set) var boundingBox: CGRect
    private(set) var color: CGColor
    let opacity: Double
    let presetIndex: Int
    let layer: CAShapeLayer

    var snapshot: FillSnapshot {
        FillSnapshot(
            id: id,
            contours: contours,
            boundingBox: boundingBox,
            color: color,
            opacity: opacity,
            presetIndex: presetIndex
        )
    }

    convenience init(snapshot: FillSnapshot, contentsScale: CGFloat) {
        self.init(
            id: snapshot.id,
            contours: snapshot.contours,
            color: snapshot.color,
            opacity: snapshot.opacity,
            presetIndex: snapshot.presetIndex,
            contentsScale: contentsScale
        )
    }

    init(
        id: UUID = UUID(),
        contours: [[CGPoint]],
        color: CGColor,
        opacity: Double = 0.85,
        presetIndex: Int = -1,
        contentsScale: CGFloat
    ) {
        self.id = id
        self.contours = contours
        self.color = color
        self.opacity = opacity
        self.presetIndex = presetIndex

        let bounds = Self.computeBoundingBox(for: contours)
        self.boundingBox = bounds

        let localPath = Self.makeCGPath(from: contours, offset: bounds.origin)
        let shape = CAShapeLayer()
        shape.actions = Self.noActions
        shape.frame = bounds
        shape.contentsScale = contentsScale
        shape.fillColor = color.copy(alpha: CGFloat(opacity)) ?? color
        shape.fillRule = .evenOdd
        shape.strokeColor = nil
        shape.path = localPath
        self.layer = shape
    }

    func translate(by delta: CGPoint) {
        guard delta.x.isFinite, delta.y.isFinite else { return }
        guard abs(delta.x) > 0.0001 || abs(delta.y) > 0.0001 else { return }
        for li in contours.indices {
            for pi in contours[li].indices {
                contours[li][pi].x += delta.x
                contours[li][pi].y += delta.y
            }
        }
        boundingBox = boundingBox.offsetBy(dx: delta.x, dy: delta.y)
        layer.frame = boundingBox
    }

    /// Updates the rendered fill color in place (used for live Light/Dark board palette adaptation).
    func updateColor(_ newColor: CGColor) {
        if Self.colorsEqual(color, newColor) { return }
        color = newColor
        layer.fillColor = newColor.copy(alpha: CGFloat(opacity)) ?? newColor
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

    func contains(worldPoint: CGPoint) -> Bool {
        guard boundingBox.contains(worldPoint) else { return false }
        let local = CGPoint(x: worldPoint.x - boundingBox.origin.x, y: worldPoint.y - boundingBox.origin.y)
        return layer.path?.contains(local, using: .evenOdd) ?? false
    }

    func intersectsContourEdge(from start: CGPoint, to end: CGPoint) -> Bool {
        for loop in contours where loop.count >= 3 {
            for i in loop.indices {
                let a = loop[i]
                let b = loop[(i + 1) % loop.count]
                if StrokeGeometry.segmentsIntersect(start, end, a, b) {
                    return true
                }
            }
        }
        return false
    }

    static func computeBoundingBox(for contours: [[CGPoint]]) -> CGRect {
        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        var found = false
        for loop in contours {
            for p in loop {
                guard p.x.isFinite, p.y.isFinite else { continue }
                if p.x < minX { minX = p.x }
                if p.x > maxX { maxX = p.x }
                if p.y < minY { minY = p.y }
                if p.y > maxY { maxY = p.y }
                found = true
            }
        }
        guard found else { return .zero }
        return CGRect(
            x: floor(minX - 1),
            y: floor(minY - 1),
            width: ceil((maxX - minX) + 2),
            height: ceil((maxY - minY) + 2)
        )
    }

    static func makeCGPath(from contours: [[CGPoint]], offset: CGPoint = .zero) -> CGPath {
        let path = CGMutablePath()
        for loop in contours where loop.count >= 3 {
            path.move(to: CGPoint(x: loop[0].x - offset.x, y: loop[0].y - offset.y))
            for i in 1..<loop.count {
                path.addLine(to: CGPoint(x: loop[i].x - offset.x, y: loop[i].y - offset.y))
            }
            path.closeSubpath()
        }
        return path
    }
}

/// Fast local-region scanline flood fill with contour vectorization (ported from Tissue Box).
/// - Rasterizes only nearby strokes into a bounded 1-byte-per-pixel mask.
/// - Aborts cleanly if the fill touches the outer margin (no bleeding on open shapes).
/// - Expands slightly under the stroke centerline (zero anti-aliasing halo).
/// - Traces closed outer + hole contours and simplifies via RDP into a crisp vector polygon.
nonisolated enum FloodFillEngine {
    struct BarrierStroke: Sendable {
        let points: [CGPoint]
        let boundingBox: CGRect
        let lineWidth: CGFloat
    }

    private static let maxGridDimension: CGFloat = 1024

    static func computeContours(
        at tapPoint: CGPoint,
        strokes: [BarrierStroke],
        gapTolerance: CGFloat = 2.5
    ) -> [[CGPoint]]? {
        guard tapPoint.x.isFinite, tapPoint.y.isFinite, gapTolerance.isFinite else { return nil }
        let safeGapTolerance = max(0, gapTolerance)
        let barrierStrokes = strokes.filter {
            $0.points.count >= 2
                && !$0.boundingBox.isNull
                && !$0.boundingBox.isInfinite
                && $0.boundingBox.origin.x.isFinite
                && $0.boundingBox.origin.y.isFinite
                && $0.boundingBox.size.width.isFinite
                && $0.boundingBox.size.height.isFinite
                && $0.lineWidth.isFinite
        }
        guard !barrierStrokes.isEmpty else { return nil }

        let initialRadius: CGFloat = 600
        var searchRect = CGRect(
            x: tapPoint.x - initialRadius,
            y: tapPoint.y - initialRadius,
            width: initialRadius * 2,
            height: initialRadius * 2
        )

        var localStrokes: [BarrierStroke] = []
        var unionBounds = CGRect.null
        for s in barrierStrokes where s.boundingBox.intersects(searchRect) {
            localStrokes.append(s)
            unionBounds = unionBounds.isNull ? s.boundingBox : unionBounds.union(s.boundingBox)
        }
        guard !localStrokes.isEmpty, !unionBounds.isNull else { return nil }

        // Expand once if included strokes extend beyond initial searchRect
        if !searchRect.contains(unionBounds) {
            searchRect = unionBounds.insetBy(dx: -20, dy: -20)
            localStrokes.removeAll(keepingCapacity: true)
            unionBounds = .null
            for s in barrierStrokes where s.boundingBox.intersects(searchRect) {
                localStrokes.append(s)
                unionBounds = unionBounds.isNull ? s.boundingBox : unionBounds.union(s.boundingBox)
            }
        }

        guard !unionBounds.isNull, unionBounds.contains(tapPoint) else { return nil }

        let margin: CGFloat = max(12, safeGapTolerance * 2 + 6)
        guard margin.isFinite else { return nil }
        let region = unionBounds.insetBy(dx: -margin, dy: -margin)
        guard !region.isNull,
              !region.isInfinite,
              region.origin.x.isFinite,
              region.origin.y.isFinite,
              region.width.isFinite,
              region.height.isFinite,
              region.width > 2,
              region.height > 2 else {
            return nil
        }

        let maxDim = max(region.width, region.height)
        guard maxDim.isFinite, maxDim > 0 else { return nil }
        let fullGridScale = min(maxLocalGridScale, maxGridDimension / maxDim)
        guard fullGridScale.isFinite, fullGridScale > 0 else { return nil }

        // A small shape next to one huge Whiteboard line would otherwise rasterize the whole union at a tiny
        // `gridScale` (e.g. 0.17 px/pt), destroying fill accuracy. First try a full-resolution local window
        // around the tap; the bleed guard rejects it whenever the region reaches the window edge, in which
        // case fall back to the full union bounds.
        if fullGridScale < maxLocalGridScale - 0.0001 {
            let half = localWindowSize * 0.5
            let localWindow = CGRect(x: tapPoint.x - half, y: tapPoint.y - half, width: localWindowSize, height: localWindowSize)
            let localRegion = region.intersection(localWindow)
            if !localRegion.isNull, localRegion.width > 2, localRegion.height > 2,
               let contours = computeContours(
                   at: tapPoint,
                   strokes: localStrokes,
                   region: localRegion,
                   gridScale: min(maxLocalGridScale, (maxGridDimension * maxLocalGridScale) / max(localRegion.width, localRegion.height)),
                   gapTolerance: safeGapTolerance
               ) {
                return contours
            }
        }

        return computeContours(
            at: tapPoint,
            strokes: localStrokes,
            region: region,
            gridScale: fullGridScale,
            gapTolerance: safeGapTolerance
        )
    }

    /// Side (pt) of the full-resolution local window tried before falling back to the full union bounds.
    private static let localWindowSize: CGFloat = 1024
    private static let maxLocalGridScale: CGFloat = 2.0

    private static func computeContours(
        at tapPoint: CGPoint,
        strokes localStrokes: [BarrierStroke],
        region: CGRect,
        gridScale: CGFloat,
        gapTolerance safeGapTolerance: CGFloat
    ) -> [[CGPoint]]? {
        guard !region.isNull,
              !region.isInfinite,
              region.origin.x.isFinite,
              region.origin.y.isFinite,
              region.width.isFinite,
              region.height.isFinite,
              region.width > 2,
              region.height > 2,
              region.contains(tapPoint) else {
            return nil
        }
        guard gridScale.isFinite, gridScale > 0 else { return nil }
        let rawW = (region.width * gridScale).rounded(.up)
        let rawH = (region.height * gridScale).rounded(.up)
        guard rawW.isFinite, rawH.isFinite,
              rawW >= 4, rawH >= 4,
              rawW <= maxGridDimension * 2 + 4,
              rawH <= maxGridDimension * 2 + 4 else {
            return nil
        }
        let w = Int(rawW)
        let h = Int(rawH)
        guard w >= 4, h >= 4 else { return nil }

        // 1. Rasterize barrier strokes into a 1-byte-per-pixel grayscale buffer (Y-up world space).
        // Buffer row y=0 corresponds to top of CGContext (world maxY = region.minY + h / gridScale).
        var barrier = [UInt8](repeating: 0, count: w * h)
        let rasterOK = barrier.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }

            // CGContext is Y-up (row 0 in memory is the top row = y = h in CGContext).
            // Mapping world (x, y) -> CGContext ((x - region.minX) * gridScale, (y - region.minY) * gridScale)
            // places world y at buffer row: row = h - 1 - Int((y - region.minY) * gridScale).
            ctx.scaleBy(x: gridScale, y: gridScale)
            ctx.translateBy(x: -region.minX, y: -region.minY)
            ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            let extraWidth = safeGapTolerance * 2
            for s in localStrokes {
                let path = StrokeGeometry.buildSmoothedPath(from: s.points)
                ctx.setLineWidth(max(s.lineWidth + extraWidth, 1.5 / gridScale))
                ctx.addPath(path)
                ctx.strokePath()
            }
            return true
        }
        guard rasterOK else { return nil }

        // 2. Locate open seed pixel in buffer coordinates (row 0 = top = world maxY)
        let rawSeedXF = ((tapPoint.x - region.minX) * gridScale).rounded()
        let rawSeedYF = ((tapPoint.y - region.minY) * gridScale).rounded()
        guard rawSeedXF.isFinite, rawSeedYF.isFinite,
              rawSeedXF >= -16, rawSeedXF <= CGFloat(w + 16),
              rawSeedYF >= -16, rawSeedYF <= CGFloat(h + 16) else {
            return nil
        }
        let rawSeedX = Int(rawSeedXF)
        let rawSeedY = h - 1 - Int(rawSeedYF)
        guard let (seedX, seedY) = findOpenSeed(near: (rawSeedX, rawSeedY), barrier: barrier, width: w, height: h) else {
            return nil
        }

        // 3. Scanline flood fill with bleed guard
        var filled = [UInt8](repeating: 0, count: w * h)
        var minFX = seedX, maxFX = seedX, minFY = seedY, maxFY = seedY
        var stack: [(Int, Int)] = [(seedX, seedY)]
        stack.reserveCapacity(1024)

        @inline(__always)
        func isOpen(_ x: Int, _ y: Int) -> Bool {
            let idx = y * w + x
            return filled[idx] == 0 && barrier[idx] < 64
        }

        while let (sx, sy) = stack.popLast() {
            if !isOpen(sx, sy) { continue }

            var lx = sx
            while lx > 0 && isOpen(lx - 1, sy) { lx -= 1 }
            var rx = sx
            while rx < w - 1 && isOpen(rx + 1, sy) { rx += 1 }

            // Open shape bleed guard
            if lx == 0 || rx == w - 1 || sy == 0 || sy == h - 1 {
                return nil
            }

            let rowOffset = sy * w
            for x in lx...rx {
                filled[rowOffset + x] = 1
            }
            if lx < minFX { minFX = lx }
            if rx > maxFX { maxFX = rx }
            if sy < minFY { minFY = sy }
            if sy > maxFY { maxFY = sy }

            for ny in [sy - 1, sy + 1] {
                var inSpan = false
                for x in lx...rx {
                    if isOpen(x, ny) {
                        if !inSpan {
                            stack.append((x, ny))
                            inSpan = true
                        }
                    } else {
                        inSpan = false
                    }
                }
            }
        }

        // Release barrier buffer immediately once scanline flood fill finishes.
        barrier.removeAll(keepingCapacity: false)

        // 4. Expand mask slightly under stroke centerline to eliminate anti-aliasing halo
        let rawExpand = ((safeGapTolerance + 1.0) * gridScale).rounded(.up)
        let expandRadius = rawExpand.isFinite ? Int(min(max(rawExpand, 1), 24)) : 24
        let cropMinX = max(0, minFX - expandRadius - 1)
        let cropMaxX = min(w - 1, maxFX + expandRadius + 1)
        let cropMinY = max(0, minFY - expandRadius - 1)
        let cropMaxY = min(h - 1, maxFY + expandRadius + 1)
        let cw = cropMaxX - cropMinX + 1
        let ch = cropMaxY - cropMinY + 1
        guard cw >= 3, ch >= 3 else { return nil }

        let pw = cw + 2
        let ph = ch + 2
        var mask = [UInt8](repeating: 0, count: pw * ph)
        for y in 0..<ch {
            let srcRow = (cropMinY + y) * w + cropMinX
            let dstRow = (y + 1) * pw + 1
            for x in 0..<cw {
                mask[dstRow + x] = filled[srcRow + x]
            }
        }
        // Release the full-grid fill buffer before dilation & contour tracing.
        filled.removeAll(keepingCapacity: false)
        if expandRadius > 0 {
            dilateEuclidean(&mask, width: pw, height: ph, radius: expandRadius)
        }

        // 5. Trace closed vector contours
        let gridLoops = traceContours(mask: mask, width: pw, height: ph)
        mask.removeAll(keepingCapacity: false)
        guard !gridLoops.isEmpty else { return nil }

        // 6. Map buffer grid coordinates back to Y-up world coordinates, smooth & simplify
        let invScale = 1.0 / gridScale
        guard invScale.isFinite else { return nil }
        var contours: [[CGPoint]] = []
        contours.reserveCapacity(gridLoops.count)

        for loop in gridLoops {
            var pts = loop.map { gp -> CGPoint in
                let bufX = CGFloat(cropMinX - 1 + gp.x)
                let bufY = CGFloat(cropMinY - 1 + gp.y)
                let worldX = region.minX + bufX * invScale
                let worldY = region.minY + (CGFloat(h) - bufY) * invScale
                return CGPoint(x: worldX, y: worldY)
            }

            if pts.count >= 4 {
                pts = chaikinClosed(pts, maxInset: 0.5 * invScale)
            }
            if pts.count > 4 {
                var closed = pts
                closed.append(pts[0])
                var simplified = simplifyRDP(closed, tolerance: max(0.45, 0.7 * invScale))
                if simplified.count > 1, simplified.last == simplified.first {
                    simplified.removeLast()
                }
                pts = simplified
            }
            if pts.count >= 3 {
                contours.append(pts)
            }
        }

        return contours.isEmpty ? nil : contours
    }

    // MARK: - Helpers

    private static func findOpenSeed(
        near seed: (Int, Int),
        barrier: [UInt8],
        width w: Int,
        height h: Int
    ) -> (Int, Int)? {
        let (sx, sy) = seed
        if sx > 0, sx < w - 1, sy > 0, sy < h - 1, barrier[sy * w + sx] < 64 {
            return (sx, sy)
        }
        for r in 1...4 {
            for dy in -r...r {
                for dx in -r...r where abs(dx) == r || abs(dy) == r {
                    let nx = sx + dx, ny = sy + dy
                    if nx > 0, nx < w - 1, ny > 0, ny < h - 1, barrier[ny * w + nx] < 64 {
                        return (nx, ny)
                    }
                }
            }
        }
        return nil
    }

    /// Isotropic (Euclidean disc) dilation of a binary mask by `radius` pixels using an exact separable squared
    /// Euclidean Distance Transform (Felzenszwalb–Huttenlocher lower envelope), O(W·H). Unlike a square box
    /// kernel this never over-expands by √2·R on 45° diagonals, so fills stop under round stroke barriers
    /// instead of bleeding past thin diagonal strokes. The 1-px outer frame is left untouched (always 0).
    private static func dilateEuclidean(
        _ buffer: inout [UInt8],
        width w: Int,
        height h: Int,
        radius r: Int
    ) {
        guard w > 2, h > 2, r > 0 else { return }
        let innerW = w - 2
        let innerH = h - 2
        let inf = Int32.max / 4
        let rSq = r * r

        // Pass 1 (columns): exact 1D vertical squared distance to the nearest set pixel.
        var colDist = [Int32](repeating: inf, count: innerW * innerH)
        for x in 0..<innerW {
            var last = -1
            for y in 0..<innerH {
                if buffer[(y + 1) * w + (x + 1)] != 0 { last = y }
                if last >= 0 {
                    let d = Int32(y - last)
                    colDist[y * innerW + x] = d * d
                }
            }
            last = -1
            for y in stride(from: innerH - 1, through: 0, by: -1) {
                if buffer[(y + 1) * w + (x + 1)] != 0 { last = y }
                if last >= 0 {
                    let d = Int32(last - y)
                    let idx = y * innerW + x
                    if d * d < colDist[idx] { colDist[idx] = d * d }
                }
            }
        }

        // Pass 2 (rows): 1D lower envelope of parabolas f(q) + (x - q)² per row.
        var f = [Int32](repeating: 0, count: innerW)
        var v = [Int](repeating: 0, count: innerW)
        var z = [Double](repeating: 0, count: innerW + 1)
        for y in 0..<innerH {
            let rowBase = y * innerW
            var k = -1
            for q in 0..<innerW {
                let fq = colDist[rowBase + q]
                f[q] = fq
                guard fq < inf else { continue }
                if k < 0 {
                    k = 0
                    v[0] = q
                    z[0] = -.infinity
                    z[1] = .infinity
                    continue
                }
                var s: Double
                repeat {
                    let p = v[k]
                    s = (Double(fq) + Double(q * q) - (Double(f[p]) + Double(p * p))) / Double(2 * (q - p))
                    if s <= z[k] { k -= 1 } else { break }
                } while k >= 0
                k += 1
                v[k] = q
                z[k] = k == 0 ? -.infinity : s
                z[k + 1] = .infinity
            }
            let dstRow = (y + 1) * w + 1
            guard k >= 0 else {
                for x in 0..<innerW { buffer[dstRow + x] = 0 }
                continue
            }
            var j = 0
            for x in 0..<innerW {
                while z[j + 1] < Double(x) { j += 1 }
                let p = v[j]
                let dx = x - p
                let dSq = Int(f[p]) + dx * dx
                buffer[dstRow + x] = dSq <= rSq ? 1 : 0
            }
        }
    }

    private struct GridPoint: Hashable {
        let x: Int
        let y: Int
    }

    /// Compact inline outgoing edge storage (each vertex in a 4-connected binary pixel grid has at most 2 outgoing edges).
    private struct OutgoingEdges {
        var count: UInt8 = 0
        var first: Int32 = 0
        var second: Int32 = 0

        @inline(__always)
        mutating func append(_ target: Int32) {
            if count == 0 {
                first = target
                count = 1
            } else if count == 1 {
                second = target
                count = 2
            }
        }
    }

    private static func traceContours(mask: [UInt8], width w: Int, height h: Int) -> [[GridPoint]] {
        let vw = w + 1
        let vh = h + 1
        var outgoing = [OutgoingEdges](repeating: OutgoingEdges(), count: vw * vh)
        var activeVertices: [Int32] = []
        activeVertices.reserveCapacity(min(vw * vh, (w + h) * 4))

        @inline(__always)
        func addEdge(fromX: Int, fromY: Int, toX: Int, toY: Int) {
            let from = fromY * vw + fromX
            let to = Int32(toY * vw + toX)
            if outgoing[from].count == 0 {
                activeVertices.append(Int32(from))
            }
            outgoing[from].append(to)
        }

        for y in 1..<(h - 1) {
            let row = y * w
            for x in 1..<(w - 1) where mask[row + x] != 0 {
                if mask[(y - 1) * w + x] == 0 {
                    addEdge(fromX: x, fromY: y, toX: x + 1, toY: y)
                }
                if mask[row + (x + 1)] == 0 {
                    addEdge(fromX: x + 1, fromY: y, toX: x + 1, toY: y + 1)
                }
                if mask[(y + 1) * w + x] == 0 {
                    addEdge(fromX: x + 1, fromY: y + 1, toX: x, toY: y + 1)
                }
                if mask[row + (x - 1)] == 0 {
                    addEdge(fromX: x, fromY: y + 1, toX: x, toY: y)
                }
            }
        }

        var loops: [[GridPoint]] = []

        for startInt32 in activeVertices {
            let start = Int(startInt32)
            while outgoing[start].count > 0 {
                let startX = start % vw
                let startY = start / vw
                let startPt = GridPoint(x: startX, y: startY)
                var loop: [GridPoint] = [startPt]
                var curr = start
                var currX = startX
                var currY = startY
                var prevDirX = 0
                var prevDirY = 0

                while outgoing[curr].count > 0 {
                    let edges = outgoing[curr]
                    let next: Int
                    if edges.count == 1 {
                        outgoing[curr].count = 0
                        next = Int(edges.first)
                    } else if prevDirX == 0 && prevDirY == 0 {
                        next = Int(edges.first)
                        outgoing[curr] = OutgoingEdges(count: 1, first: edges.second, second: 0)
                    } else {
                        let rightDirX = -prevDirY
                        let rightDirY = prevDirX
                        let rightOffset = rightDirY * vw + rightDirX
                        if (Int(edges.first) - curr) == rightOffset {
                            next = Int(edges.first)
                            outgoing[curr] = OutgoingEdges(count: 1, first: edges.second, second: 0)
                        } else if (Int(edges.second) - curr) == rightOffset {
                            next = Int(edges.second)
                            outgoing[curr] = OutgoingEdges(count: 1, first: edges.first, second: 0)
                        } else {
                            next = Int(edges.first)
                            outgoing[curr] = OutgoingEdges(count: 1, first: edges.second, second: 0)
                        }
                    }

                    let diff = next - curr
                    let dx: Int
                    let dy: Int
                    if diff == 1 {
                        dx = 1; dy = 0
                    } else if diff == -1 {
                        dx = -1; dy = 0
                    } else if diff == vw {
                        dx = 0; dy = 1
                    } else if diff == -vw {
                        dx = 0; dy = -1
                    } else {
                        dx = (next % vw) - currX
                        dy = (next / vw) - currY
                    }
                    let nextX = currX + dx
                    let nextY = currY + dy
                    prevDirX = dx
                    prevDirY = dy
                    if next == start { break }

                    let nextPt = GridPoint(x: nextX, y: nextY)
                    if loop.count >= 2 {
                        let a = loop[loop.count - 2]
                        let b = loop[loop.count - 1]
                        if (b.x - a.x) * (nextPt.y - b.y) == (b.y - a.y) * (nextPt.x - b.x) {
                            loop[loop.count - 1] = nextPt
                        } else {
                            loop.append(nextPt)
                        }
                    } else {
                        loop.append(nextPt)
                    }
                    curr = next
                    currX = nextX
                    currY = nextY
                }

                if loop.count >= 3 {
                    loops.append(loop)
                }
            }
        }
        return loops
    }

    private static func chaikinClosed(_ pts: [CGPoint], maxInset: CGFloat) -> [CGPoint] {
        let n = pts.count
        guard n >= 3 else { return pts }
        var out: [CGPoint] = []
        out.reserveCapacity(n * 2)
        for i in 0..<n {
            let p0 = pts[i]
            let p1 = pts[(i + 1) % n]
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let len = hypot(dx, dy)
            guard len > 1e-6 else {
                out.append(p0)
                continue
            }
            let t = min(0.25, maxInset / len)
            out.append(CGPoint(x: p0.x + dx * t, y: p0.y + dy * t))
            out.append(CGPoint(x: p1.x - dx * t, y: p1.y - dy * t))
        }
        return out
    }

    private static func simplifyRDP(_ points: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
        let count = points.count
        guard count > 2 else { return points }
        let tolSq = tolerance * tolerance
        var keep = [Bool](repeating: false, count: count)
        keep[0] = true
        keep[count - 1] = true

        var stack: [(start: Int, end: Int)] = [(0, count - 1)]
        while let (start, end) = stack.popLast() {
            guard end - start > 1 else { continue }
            let first = points[start]
            let last = points[end]

            var maxDistSq: CGFloat = 0
            var splitIndex = start
            for i in (start + 1)..<end {
                let dSq = StrokeGeometry.pointToSegmentDistanceSquared(point: points[i], segmentStart: first, segmentEnd: last)
                if dSq > maxDistSq {
                    maxDistSq = dSq
                    splitIndex = i
                }
            }

            if maxDistSq > tolSq, splitIndex > start, splitIndex < end {
                keep[splitIndex] = true
                stack.append((splitIndex, end))
                stack.append((start, splitIndex))
            }
        }

        var result: [CGPoint] = []
        result.reserveCapacity(count)
        for i in 0..<count where keep[i] {
            result.append(points[i])
        }
        return result
    }
}
