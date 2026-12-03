import CoreGraphics
import Foundation
import QuartzCore

/// Immutable vectorized flood-fill region (outer contour + optional interior holes),
/// rendered with the even-odd fill rule behind pen/sharpie strokes.
@MainActor
final class CommittedFill {
    let id: UUID
    private(set) var contours: [[CGPoint]]
    private(set) var boundingBox: CGRect
    private(set) var color: CGColor
    let opacity: Double
    let presetIndex: Int
    let layer: CAShapeLayer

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
        shape.actions = [
            "path": NSNull(),
            "frame": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "opacity": NSNull()
        ]
        shape.frame = bounds
        shape.contentsScale = contentsScale
        shape.fillColor = color.copy(alpha: CGFloat(opacity)) ?? color
        shape.fillRule = .evenOdd
        shape.strokeColor = nil
        shape.path = localPath
        self.layer = shape
    }

    func translate(by delta: CGPoint) {
        guard abs(delta.x) > 0.0001 || abs(delta.y) > 0.0001 else { return }
        contours = contours.map { loop in
            loop.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }
        }
        boundingBox = boundingBox.offsetBy(dx: delta.x, dy: delta.y)
        layer.frame = boundingBox
    }

    /// Updates the rendered fill color in place (used for live Light/Dark board palette adaptation).
    func updateColor(_ newColor: CGColor) {
        color = newColor
        layer.fillColor = newColor.copy(alpha: CGFloat(opacity)) ?? newColor
    }

    func contains(worldPoint: CGPoint) -> Bool {
        guard boundingBox.contains(worldPoint) else { return false }
        let local = CGPoint(x: worldPoint.x - boundingBox.origin.x, y: worldPoint.y - boundingBox.origin.y)
        return layer.path?.contains(local, using: .evenOdd) ?? false
    }

    static func computeBoundingBox(for contours: [[CGPoint]]) -> CGRect {
        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        var found = false
        for loop in contours {
            for p in loop {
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
        let barrierStrokes = strokes.filter { $0.points.count >= 2 }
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

        let margin: CGFloat = max(12, gapTolerance * 2 + 6)
        let region = unionBounds.insetBy(dx: -margin, dy: -margin)
        guard region.width > 2, region.height > 2 else { return nil }

        let maxDim = max(region.width, region.height)
        let gridScale = min(2.0, maxGridDimension / maxDim)
        let w = Int((region.width * gridScale).rounded(.up))
        let h = Int((region.height * gridScale).rounded(.up))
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

            let extraWidth = max(0, gapTolerance) * 2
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
        let rawSeedX = Int(((tapPoint.x - region.minX) * gridScale).rounded())
        let rawSeedY = h - 1 - Int(((tapPoint.y - region.minY) * gridScale).rounded())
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

        // 4. Expand mask slightly under stroke centerline to eliminate anti-aliasing halo
        let expandRadius = min(max(Int(((gapTolerance + 1.0) * gridScale).rounded(.up)), 1), 24)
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

        if expandRadius > 0 {
            mask = dilateSeparable(mask, width: pw, height: ph, radius: expandRadius)
        }

        // 5. Trace closed vector contours
        let gridLoops = traceContours(mask: mask, width: pw, height: ph)
        guard !gridLoops.isEmpty else { return nil }

        // 6. Map buffer grid coordinates back to Y-up world coordinates, smooth & simplify
        let invScale = 1.0 / gridScale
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

    private static func dilateSeparable(_ src: [UInt8], width w: Int, height h: Int, radius r: Int) -> [UInt8] {
        var horiz = [UInt8](repeating: 0, count: w * h)
        for y in 1..<(h - 1) {
            let row = y * w
            var count = 0
            for x in 1..<min(w - 1, 1 + r) { count += Int(src[row + x]) }
            for x in 1..<(w - 1) {
                let addX = x + r
                if addX < w - 1 { count += Int(src[row + addX]) }
                let remX = x - r - 1
                if remX >= 1 { count -= Int(src[row + remX]) }
                if count > 0 { horiz[row + x] = 1 }
            }
        }

        var dst = [UInt8](repeating: 0, count: w * h)
        for x in 1..<(w - 1) {
            var count = 0
            for y in 1..<min(h - 1, 1 + r) { count += Int(horiz[y * w + x]) }
            for y in 1..<(h - 1) {
                let addY = y + r
                if addY < h - 1 { count += Int(horiz[addY * w + x]) }
                let remY = y - r - 1
                if remY >= 1 { count -= Int(horiz[remY * w + x]) }
                if count > 0 { dst[y * w + x] = 1 }
            }
        }
        return dst
    }

    private struct GridPoint: Hashable {
        let x: Int
        let y: Int
    }

    private static func traceContours(mask: [UInt8], width w: Int, height h: Int) -> [[GridPoint]] {
        var outgoing: [GridPoint: [GridPoint]] = [:]

        for y in 1..<(h - 1) {
            let row = y * w
            for x in 1..<(w - 1) where mask[row + x] != 0 {
                if mask[(y - 1) * w + x] == 0 {
                    outgoing[GridPoint(x: x, y: y), default: []].append(GridPoint(x: x + 1, y: y))
                }
                if mask[row + (x + 1)] == 0 {
                    outgoing[GridPoint(x: x + 1, y: y), default: []].append(GridPoint(x: x + 1, y: y + 1))
                }
                if mask[(y + 1) * w + x] == 0 {
                    outgoing[GridPoint(x: x + 1, y: y + 1), default: []].append(GridPoint(x: x, y: y + 1))
                }
                if mask[row + (x - 1)] == 0 {
                    outgoing[GridPoint(x: x, y: y + 1), default: []].append(GridPoint(x: x, y: y))
                }
            }
        }

        var loops: [[GridPoint]] = []
        while let (start, nextList) = outgoing.first {
            guard !nextList.isEmpty else {
                outgoing.removeValue(forKey: start)
                continue
            }

            var loop: [GridPoint] = [start]
            var curr = start
            var prevDir = (0, 0)

            while true {
                guard var candidates = outgoing[curr], !candidates.isEmpty else { break }
                let chosenIdx: Int
                if candidates.count == 1 || prevDir == (0, 0) {
                    chosenIdx = 0
                } else {
                    let rightDir = (-prevDir.1, prevDir.0)
                    chosenIdx = candidates.firstIndex(where: {
                        ($0.x - curr.x, $0.y - curr.y) == rightDir
                    }) ?? 0
                }
                let next = candidates.remove(at: chosenIdx)
                if candidates.isEmpty {
                    outgoing.removeValue(forKey: curr)
                } else {
                    outgoing[curr] = candidates
                }

                prevDir = (next.x - curr.x, next.y - curr.y)
                if next == start { break }

                if loop.count >= 2 {
                    let a = loop[loop.count - 2]
                    let b = loop[loop.count - 1]
                    if (b.x - a.x) * (next.y - b.y) == (b.y - a.y) * (next.x - b.x) {
                        loop[loop.count - 1] = next
                    } else {
                        loop.append(next)
                    }
                } else {
                    loop.append(next)
                }
                curr = next
            }

            if loop.count >= 3 {
                loops.append(loop)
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
        guard points.count > 2 else { return points }
        let tolSq = tolerance * tolerance
        let first = points[0]
        let last = points[points.count - 1]

        var maxDistSq: CGFloat = 0
        var splitIndex = 0
        for i in 1..<(points.count - 1) {
            let dSq = StrokeGeometry.pointToSegmentDistanceSquared(point: points[i], segmentStart: first, segmentEnd: last)
            if dSq > maxDistSq {
                maxDistSq = dSq
                splitIndex = i
            }
        }

        if maxDistSq > tolSq {
            let left = simplifyRDP(Array(points[0...splitIndex]), tolerance: tolerance)
            let right = simplifyRDP(Array(points[splitIndex..<points.count]), tolerance: tolerance)
            return Array(left.dropLast()) + right
        } else {
            return [first, last]
        }
    }
}
