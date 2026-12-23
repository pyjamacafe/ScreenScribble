import AppKit
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

// MARK: - Tissue Box Compatible `.wb` Exporter

private func clampUnit(_ value: Double, fallback: Double = 0) -> Double {
    value.isFinite ? min(max(value, 0), 1) : fallback
}

extension BoardPaletteColor {
    /// RGB **and** alpha match (within `tolerance`): a custom translucent swatch that merely shares a default
    /// preset's RGB must keep its own alpha instead of being collapsed onto the opaque preset.
    func matches(red r: Double, green g: Double, blue b: Double, alpha a: Double, tolerance: Double = 0.02) -> Bool {
        matches(red: r, green: g, blue: b, tolerance: tolerance) && abs(alpha - a) <= tolerance
    }

    /// `matchesDefaultPreset` that additionally requires the color's alpha to match the preset's alpha.
    static func matchesDefaultPresetIncludingAlpha(_ cgColor: CGColor, at presetIndex: Int, tolerance: Double = 0.02) -> Bool {
        guard matchesDefaultPreset(cgColor, at: presetIndex, tolerance: tolerance) else { return false }
        let fallback = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        let alpha = Double(((NSColor(cgColor: cgColor) ?? fallback).usingColorSpace(.sRGB) ?? fallback).alphaComponent)
        let light = defaultLightPalette[presetIndex].alpha
        let dark = defaultDarkPalette[presetIndex].alpha
        return abs(alpha - light) <= tolerance || abs(alpha - dark) <= tolerance
    }
}

/// Exports DemoRig's infinite Whiteboard/Blackboard strokes to the portable `.wb` JSON format
/// 100% compatible with macOS, iPadOS, and Web **Tissue Box** (`SaveData`).
///
/// Key format details matched to Tissue Box (`BoardStore.swift` / `DrawingModel.swift` / `wbCodec.ts`):
/// - `CGPoint` encodes as `[x, y]` in **Y-down** canvas coordinates (DemoRig is Y-up, so Y is flipped).
/// - `CodableColor` encodes as `{ "r": ..., "g": ..., "b": ..., "a": ... }` in sRGB.
/// - `presetIndex >= 0` (0…8) maps to Tissue Box's theme-adaptive Light/Dark preset slots so a white stroke
///   drawn on Blackboard (`presetIndex = 0`) renders as Ink Black on Tissue Box's Light whiteboard and Chalk White on Dark.
///   Custom (non-default) colors export `presetIndex = -1` so Tissue Box renders their exact RGB.
/// - `isSharpie = true` preserves Sharpie strokes natively in Tissue Box.
@MainActor
enum WhiteboardWBExporter {
    struct WBCodableColor: Codable, Equatable, Sendable {
        let r: Double
        let g: Double
        let b: Double
        let a: Double
    }

    struct WBStroke: Codable, Equatable, Sendable {
        let id: UUID
        let points: [CGPoint]
        let color: WBCodableColor
        let lineWidth: CGFloat
        let isEraser: Bool
        let presetIndex: Int
        let isCatmullRom: Bool
        let isSharpie: Bool
        let isHighlighter: Bool
        let zOrder: Int?
        let groupId: UUID?
    }

    struct WBFill: Codable, Equatable, Sendable {
        let id: UUID
        let contours: [[CGPoint]]
        let color: WBCodableColor
        let opacity: Double
        let presetIndex: Int
        let zOrder: Int?
        let groupId: UUID?
    }

    struct WBScene: Codable, Equatable, Sendable {
        let id: UUID
        let name: String
        let centerX: Double
        let centerY: Double
        let scale: Double
    }

    struct WBEmptyRecord: Codable, Equatable, Sendable {}

    struct WBDocument: Codable, Equatable, Sendable {
        let strokes: [WBStroke]
        let placedImages: [WBEmptyRecord]
        let fills: [WBFill]
        let scenes: [WBScene]
        let shapes: [WBEmptyRecord]
        let textLabels: [WBEmptyRecord]
    }

    struct WBSnapshot: Sendable {
        struct StrokePayload: Sendable {
            let id: UUID
            let points: [CGPoint]
            let color: WBCodableColor
            let lineWidth: CGFloat
            let presetIndex: Int
            let isSharpie: Bool
        }

        struct FillPayload: Sendable {
            let id: UUID
            let contours: [[CGPoint]]
            let color: WBCodableColor
            let opacity: Double
            let presetIndex: Int
        }

        let strokes: [StrokePayload]
        let fills: [FillPayload]
        let boardMode: BoardMode
        let scenes: [BoardScene]
    }

    nonisolated static let originMargin: CGFloat = 100.0

    private static let fallbackSRGBBlack = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)

    private static let fileNameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter
    }()

    /// Captures an immutable `Sendable` snapshot on `@MainActor`, converting each `CGColor` to sRGB only once,
    /// so JSON encoding and atomic disk writes can safely run off the main thread.
    @MainActor
    static func makeSnapshot(
        strokes: [CommittedStroke],
        fills: [CommittedFill] = [],
        boardMode: BoardMode = .whiteboard,
        palette: [BoardPaletteColor] = BoardPaletteColor.defaultLightPalette,
        scenes: [BoardScene] = []
    ) -> WBSnapshot? {
        let nonEmptyStrokes = strokes.filter { stroke in
            stroke.points.contains(where: { $0.x.isFinite && $0.y.isFinite })
        }
        let nonEmptyFills = fills.filter { fill in
            fill.contours.contains(where: { loop in
                loop.contains(where: { $0.x.isFinite && $0.y.isFinite })
            })
        }
        let validScenes = scenes.filter { $0.centerX.isFinite && $0.centerY.isFinite }
        guard !nonEmptyStrokes.isEmpty || !nonEmptyFills.isEmpty || !validScenes.isEmpty else { return nil }

        _ = palette

        func resolveWBColorAndPreset(
            for cgColor: CGColor,
            presetIndex: Int
        ) -> (color: WBCodableColor, presetIndex: Int) {
            let srgb = (NSColor(cgColor: cgColor) ?? fallbackSRGBBlack).usingColorSpace(.sRGB) ?? fallbackSRGBBlack
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
            // Display-P3 colors converted to sRGB may land outside 0...1 (extended sRGB); `.wb` expects 0...1.
            let dr = clampUnit(Double(r)), dg = clampUnit(Double(g)), db = clampUnit(Double(b)), da = clampUnit(Double(a), fallback: 1)

            if presetIndex >= 0,
               BoardPaletteColor.defaultLightPalette.indices.contains(presetIndex),
               BoardPaletteColor.defaultDarkPalette.indices.contains(presetIndex),
               BoardPaletteColor.defaultLightPalette[presetIndex].matches(red: dr, green: dg, blue: db, alpha: da)
                || BoardPaletteColor.defaultDarkPalette[presetIndex].matches(red: dr, green: dg, blue: db, alpha: da) {
                let lightPreset = BoardPaletteColor.defaultLightPalette[presetIndex]
                return (
                    color: WBCodableColor(r: lightPreset.red, g: lightPreset.green, b: lightPreset.blue, a: lightPreset.alpha),
                    presetIndex: presetIndex
                )
            }
            return (color: WBCodableColor(r: dr, g: dg, b: db, a: da), presetIndex: -1)
        }

        let strokePayloads: [WBSnapshot.StrokePayload] = nonEmptyStrokes.map { stroke in
            let resolved = resolveWBColorAndPreset(for: stroke.color, presetIndex: stroke.presetIndex)
            return WBSnapshot.StrokePayload(
                id: stroke.id,
                points: stroke.points,
                color: resolved.color,
                lineWidth: stroke.lineWidth.isFinite ? stroke.lineWidth : 2.0,
                presetIndex: resolved.presetIndex,
                isSharpie: stroke.kind == .sharpie
            )
        }

        let fillPayloads: [WBSnapshot.FillPayload] = nonEmptyFills.map { fill in
            let resolved = resolveWBColorAndPreset(for: fill.color, presetIndex: fill.presetIndex)
            return WBSnapshot.FillPayload(
                id: fill.id,
                contours: fill.contours,
                color: resolved.color,
                opacity: fill.opacity.isFinite ? fill.opacity : 0.85,
                presetIndex: resolved.presetIndex
            )
        }

        return WBSnapshot(
            strokes: strokePayloads,
            fills: fillPayloads,
            boardMode: boardMode,
            scenes: validScenes
        )
    }

    /// Encodes a pre-captured `WBSnapshot` into Tissue Box `.wb` JSON data off the main actor.
    nonisolated static func exportWBData(from snapshot: WBSnapshot) -> Data? {
        let nonEmptyStrokes = snapshot.strokes.filter { !$0.points.isEmpty }
        let nonEmptyFills = snapshot.fills.filter { $0.contours.contains(where: { !$0.isEmpty }) }
        guard !nonEmptyStrokes.isEmpty || !nonEmptyFills.isEmpty || !snapshot.scenes.isEmpty else { return nil }

        var minX = CGFloat.infinity
        var maxY = -CGFloat.infinity
        for stroke in nonEmptyStrokes {
            for p in stroke.points {
                guard p.x.isFinite, p.y.isFinite else { continue }
                if p.x < minX { minX = p.x }
                if p.y > maxY { maxY = p.y }
            }
        }
        for fill in nonEmptyFills {
            for loop in fill.contours {
                for p in loop {
                    guard p.x.isFinite, p.y.isFinite else { continue }
                    if p.x < minX { minX = p.x }
                    if p.y > maxY { maxY = p.y }
                }
            }
        }
        if !minX.isFinite || !maxY.isFinite {
            for sc in snapshot.scenes {
                let x = CGFloat(sc.centerX)
                let y = CGFloat(sc.centerY)
                guard x.isFinite, y.isFinite else { continue }
                if x < minX { minX = x }
                if y > maxY { maxY = y }
            }
        }
        guard minX.isFinite, maxY.isFinite else { return nil }

        func toWBPoint(_ p: CGPoint) -> CGPoint {
            CGPoint(
                x: (p.x - minX) + originMargin,
                y: (maxY - p.y) + originMargin
            )
        }

        var nextZOrder = 0
        let wbFills: [WBFill] = nonEmptyFills.compactMap { fill in
            let finiteContours: [[CGPoint]] = fill.contours.compactMap { loop in
                let mapped = loop.compactMap { p -> CGPoint? in
                    guard p.x.isFinite, p.y.isFinite else { return nil }
                    return toWBPoint(p)
                }
                return mapped.isEmpty ? nil : mapped
            }
            guard !finiteContours.isEmpty else { return nil }
            let z = nextZOrder
            nextZOrder += 1
            return WBFill(
                id: fill.id,
                contours: finiteContours,
                color: fill.color,
                opacity: fill.opacity.isFinite ? fill.opacity : 0.85,
                presetIndex: fill.presetIndex,
                zOrder: z,
                groupId: nil
            )
        }

        let wbStrokes: [WBStroke] = nonEmptyStrokes.compactMap { stroke in
            let finitePoints = stroke.points.compactMap { p -> CGPoint? in
                guard p.x.isFinite, p.y.isFinite else { return nil }
                return toWBPoint(p)
            }
            guard !finitePoints.isEmpty else { return nil }
            let z = nextZOrder
            nextZOrder += 1
            return WBStroke(
                id: stroke.id,
                points: finitePoints,
                color: stroke.color,
                lineWidth: stroke.lineWidth.isFinite ? stroke.lineWidth : 2.0,
                isEraser: false,
                presetIndex: stroke.presetIndex,
                isCatmullRom: false,
                isSharpie: stroke.isSharpie,
                isHighlighter: false,
                zOrder: z,
                groupId: nil
            )
        }

        let wbScenes: [WBScene] = snapshot.scenes.compactMap { sc in
            guard sc.centerX.isFinite, sc.centerY.isFinite else { return nil }
            let pt = toWBPoint(CGPoint(x: sc.centerX, y: sc.centerY))
            return WBScene(
                id: sc.id,
                name: sc.name,
                centerX: Double(pt.x),
                centerY: Double(pt.y),
                scale: sc.scale.isFinite ? sc.scale : 1.0
            )
        }

        guard !wbStrokes.isEmpty || !wbFills.isEmpty || !wbScenes.isEmpty else { return nil }

        let document = WBDocument(
            strokes: wbStrokes,
            placedImages: [],
            fills: wbFills,
            scenes: wbScenes,
            shapes: [],
            textLabels: []
        )

        do {
            return try JSONEncoder().encode(document)
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in
                DiagnosticLogger.shared.log("export", "wbEncodeFailed", details: message)
            }
            return nil
        }
    }

    /// Writes a pre-captured `WBSnapshot` atomically into `url` off the main actor, creating parent directories automatically.
    @discardableResult
    nonisolated static func writeWBFile(snapshot: WBSnapshot, to url: URL) -> Bool {
        guard let data = exportWBData(from: snapshot) else { return false }
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            let fileName = url.lastPathComponent
            let message = error.localizedDescription
            Task { @MainActor in
                DiagnosticLogger.shared.log("export", "wbWriteFailed", details: "\(fileName): \(message)")
            }
            return false
        }
    }

    /// Encodes committed board strokes, flood fills, and captured scenes into Tissue Box `.wb` JSON data
    /// with Y-down coordinates normalized so even far-panned drawings open cleanly near `(100, 100)` in Tissue Box.
    static func exportWBData(
        strokes: [CommittedStroke],
        fills: [CommittedFill] = [],
        scenes: [BoardScene] = []
    ) -> Data? {
        guard let snapshot = makeSnapshot(strokes: strokes, fills: fills, scenes: scenes) else {
            return nil
        }
        return exportWBData(from: snapshot)
    }

    static func defaultFileName(date: Date = Date()) -> String {
        "\(fileNameDateFormatter.string(from: date)).wb"
    }

    /// Writes `.wb` JSON data atomically into `url`, creating parent directories automatically.
    @discardableResult
    static func writeWBFile(
        strokes: [CommittedStroke],
        fills: [CommittedFill] = [],
        scenes: [BoardScene] = [],
        to url: URL
    ) -> Bool {
        guard let snapshot = makeSnapshot(strokes: strokes, fills: fills, scenes: scenes) else { return false }
        return writeWBFile(snapshot: snapshot, to: url)
    }

    private static func hasExportableContent(
        strokes: [CommittedStroke],
        fills: [CommittedFill],
        scenes: [BoardScene]
    ) -> Bool {
        if strokes.contains(where: { $0.points.contains(where: { $0.x.isFinite && $0.y.isFinite }) }) {
            return true
        }
        if fills.contains(where: { $0.contours.contains(where: { $0.contains(where: { $0.x.isFinite && $0.y.isFinite }) }) }) {
            return true
        }
        return scenes.contains(where: { $0.centerX.isFinite && $0.centerY.isFinite })
    }

    /// Presents a native macOS Save Panel to write the whiteboard as a Tissue Box `.wb` file.
    /// Returns `true` if the user saved the file, `false` if cancelled or failed.
    @discardableResult
    static func presentSavePanel(
        strokes: [CommittedStroke],
        fills: [CommittedFill] = [],
        scenes: [BoardScene] = [],
        directoryURL: URL? = nil
    ) -> Bool {
        guard hasExportableContent(strokes: strokes, fills: fills, scenes: scenes) else {
            return false
        }

        let wbType = UTType(filenameExtension: "wb") ?? .json
        let panel = NSSavePanel()
        panel.title = "Save Whiteboard (.wb)"
        panel.prompt = "Save"
        panel.allowedContentTypes = [wbType]
        panel.allowsOtherFileTypes = false
        panel.canCreateDirectories = true
        let targetDir = directoryURL ?? SessionState.defaultWhiteboardSaveDirectoryURL
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        } catch {
            DiagnosticLogger.shared.log("export", "wbCreateDirFailed", details: error.localizedDescription)
        }
        panel.directoryURL = targetDir
        panel.nameFieldStringValue = defaultFileName()

        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            NSApplication.shared.activate()
        }

        guard panel.runModal() == .OK, var url = panel.url else {
            return false
        }
        if url.pathExtension.lowercased() != "wb" {
            url.appendPathExtension("wb")
        }

        guard let data = exportWBData(strokes: strokes, fills: fills, scenes: scenes) else {
            return false
        }

        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            DiagnosticLogger.shared.log("export", "wbSavePanelWriteFailed", details: error.localizedDescription)
            let alert = NSAlert(error: error)
            alert.runModal()
            return false
        }
    }
}

/// Renders infinite-canvas Whiteboard / Blackboard strokes to a crisp, resolution-independent vector PDF.
@MainActor
enum WhiteboardPDFExporter {
    /// Vector Sharpie tiers mirrored from `SharpieStrokeLayer.configure` so PDFs match the on-screen glow.
    struct SharpiePDFTier: Equatable, Sendable {
        let widthMultiplier: CGFloat
        let minWidth: CGFloat
        let alpha: CGFloat
        let isCore: Bool

        static let all: [SharpiePDFTier] = SharpieStrokeLayer.tierSpecs.map {
            SharpiePDFTier(
                widthMultiplier: $0.widthMultiplier,
                minWidth: $0.minWidth,
                alpha: $0.alpha,
                isCore: $0.isCore
            )
        }
    }

    static let pagePadding: CGFloat = 48.0
    private static let maxPageDimension: CGFloat = 14_400.0

    private static let fileNameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter
    }()

    private static func isValidBounds(_ rect: CGRect) -> Bool {
        !rect.isNull
            && !rect.isEmpty
            && !rect.isInfinite
            && rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.width.isFinite
            && rect.height.isFinite
    }

    /// Renders all provided fills and strokes onto a single vector PDF page tightly framing the drawn content
    /// (with `pagePadding` margin) and filled with the chosen board backdrop (`whiteboard` or `blackboard`).
    static func exportPDFData(
        strokes: [CommittedStroke],
        fills: [CommittedFill] = [],
        boardMode: BoardMode,
        isWarmPaper: Bool = false
    ) -> Data? {
        let nonEmptyStrokes = strokes.filter { !$0.points.isEmpty && isValidBounds($0.boundingBox) }
        let nonEmptyFills = fills.filter {
            $0.contours.contains(where: { $0.count >= 3 }) && isValidBounds($0.boundingBox)
        }
        guard !nonEmptyStrokes.isEmpty || !nonEmptyFills.isEmpty else { return nil }

        var unionBounds = CGRect.null
        for fill in nonEmptyFills {
            unionBounds = unionBounds.isNull ? fill.boundingBox : unionBounds.union(fill.boundingBox)
        }
        for stroke in nonEmptyStrokes {
            unionBounds = unionBounds.isNull ? stroke.boundingBox : unionBounds.union(stroke.boundingBox)
        }
        guard isValidBounds(unionBounds) else { return nil }

        let paddedBounds = unionBounds.insetBy(dx: -pagePadding, dy: -pagePadding)
        guard paddedBounds.width.isFinite, paddedBounds.height.isFinite else { return nil }

        let rawWidth = max(320, ceil(paddedBounds.width))
        let rawHeight = max(240, ceil(paddedBounds.height))
        let fitScale = min(1.0, min(maxPageDimension / rawWidth, maxPageDimension / rawHeight))
        var mediaBox = CGRect(
            x: 0,
            y: 0,
            width: max(1, min(maxPageDimension, ceil(rawWidth * fitScale))),
            height: max(1, min(maxPageDimension, ceil(rawHeight * fitScale)))
        )

        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            DiagnosticLogger.shared.log("export", "pdfContextCreateFailed", details: "size=\(Int(mediaBox.width))x\(Int(mediaBox.height))")
            return nil
        }

        ctx.beginPDFPage(nil)

        // Fill board backdrop (default to Whiteboard light if transparent was passed)
        let backdropColor: CGColor = (boardMode == .blackboard)
            ? BoardMode.blackboard.cgColor
            : BoardMode.whiteboard.cgColor(warmPaper: isWarmPaper)
        ctx.setFillColor(backdropColor)
        ctx.fill(mediaBox)

        ctx.saveGState()
        if fitScale < 1.0 {
            ctx.scaleBy(x: fitScale, y: fitScale)
        }

        // Translate world-space coordinates into PDF page coordinates
        let unscaledPageWidth = mediaBox.width / fitScale
        let unscaledPageHeight = mediaBox.height / fitScale
        let offset = CGPoint(
            x: paddedBounds.minX - (unscaledPageWidth - paddedBounds.width) * 0.5,
            y: paddedBounds.minY - (unscaledPageHeight - paddedBounds.height) * 0.5
        )

        let resolvedPalette = BoardPaletteColor.defaultPalette(for: boardMode)

        // Render flood fills behind strokes using even-odd fill rule
        for fill in nonEmptyFills {
            let baseColor: CGColor
            if fill.presetIndex >= 0,
               BoardPaletteColor.matchesDefaultPresetIncludingAlpha(fill.color, at: fill.presetIndex),
               resolvedPalette.indices.contains(fill.presetIndex) {
                baseColor = resolvedPalette[fill.presetIndex].cgColor
            } else {
                baseColor = fill.color
            }
            let alpha = fill.opacity.isFinite ? CGFloat(min(max(fill.opacity, 0), 1)) : 0.85
            let path = CommittedFill.makeCGPath(from: fill.contours, offset: offset)
            ctx.addPath(path)
            ctx.setFillColor(baseColor.copy(alpha: alpha) ?? baseColor)
            ctx.fillPath(using: .evenOdd)
        }

        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for stroke in nonEmptyStrokes {
            let strokeColor: CGColor
            if stroke.presetIndex >= 0,
               BoardPaletteColor.matchesDefaultPresetIncludingAlpha(stroke.color, at: stroke.presetIndex),
               resolvedPalette.indices.contains(stroke.presetIndex) {
                strokeColor = resolvedPalette[stroke.presetIndex].cgColor
            } else {
                strokeColor = stroke.color
            }

            let path = StrokeGeometry.buildSmoothedPath(from: stroke.points, offset: offset)
            switch stroke.kind {
            case .pen:
                ctx.addPath(path)
                ctx.setStrokeColor(strokeColor)
                ctx.setLineWidth(stroke.lineWidth)
                ctx.strokePath()

            case .sharpie:
                // Same 4 vector tiers as the on-screen `SharpieStrokeLayer` (outer glow, mid halo, beam, core).
                for tier in SharpiePDFTier.all {
                    ctx.addPath(path)
                    ctx.setStrokeColor(tier.isCore
                        ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: tier.alpha)
                        : (strokeColor.copy(alpha: tier.alpha) ?? strokeColor))
                    ctx.setLineWidth(max(tier.minWidth, stroke.lineWidth * tier.widthMultiplier))
                    ctx.strokePath()
                }
            }
        }

        ctx.restoreGState()
        ctx.endPDFPage()
        ctx.closePDF()

        return pdfData as Data
    }

    static func defaultFileName(date: Date = Date()) -> String {
        "DemoRig-Whiteboard-\(fileNameDateFormatter.string(from: date)).pdf"
    }

    /// Presents a native macOS Save Panel to write the whiteboard strokes as a vector PDF.
    /// Returns `true` if the user saved the file, `false` if cancelled or failed.
    @discardableResult
    static func presentSavePanel(
        strokes: [CommittedStroke],
        fills: [CommittedFill] = [],
        boardMode: BoardMode,
        isWarmPaper: Bool = false,
        directoryURL: URL? = nil
    ) -> Bool {
        let hasValidStroke = strokes.contains(where: { !$0.points.isEmpty && isValidBounds($0.boundingBox) })
        let hasValidFill = fills.contains(where: { $0.contours.contains(where: { $0.count >= 3 }) && isValidBounds($0.boundingBox) })
        guard hasValidStroke || hasValidFill else {
            return false
        }

        let panel = NSSavePanel()
        panel.title = "Save Whiteboard as PDF"
        panel.prompt = "Save PDF"
        panel.allowedContentTypes = [.pdf]
        panel.allowsOtherFileTypes = false
        panel.canCreateDirectories = true
        let targetDir = directoryURL ?? SessionState.defaultWhiteboardSaveDirectoryURL
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        } catch {
            DiagnosticLogger.shared.log("export", "pdfCreateDirFailed", details: error.localizedDescription)
        }
        panel.directoryURL = targetDir
        panel.nameFieldStringValue = defaultFileName()

        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            NSApplication.shared.activate()
        }

        guard panel.runModal() == .OK, var url = panel.url else {
            return false
        }
        if url.pathExtension.lowercased() != "pdf" {
            url.appendPathExtension("pdf")
        }

        guard let data = exportPDFData(strokes: strokes, fills: fills, boardMode: boardMode, isWarmPaper: isWarmPaper) else {
            return false
        }

        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            DiagnosticLogger.shared.log("export", "pdfSavePanelWriteFailed", details: error.localizedDescription)
            let alert = NSAlert(error: error)
            alert.runModal()
            return false
        }
    }
}
