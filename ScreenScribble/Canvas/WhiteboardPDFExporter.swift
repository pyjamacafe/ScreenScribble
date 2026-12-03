import AppKit
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

// MARK: - Tissue Box Compatible `.wb` Exporter

/// Exports ScreenScribble's infinite Whiteboard/Blackboard strokes to the portable `.wb` JSON format
/// 100% compatible with macOS, iPadOS, and Web **Tissue Box** (`SaveData`).
///
/// Key format details matched to Tissue Box (`BoardStore.swift` / `DrawingModel.swift` / `wbCodec.ts`):
/// - `CGPoint` encodes as `[x, y]` in **Y-down** canvas coordinates (ScreenScribble is Y-up, so Y is flipped).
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
    }

    struct WBFill: Codable, Equatable, Sendable {
        let id: UUID
        let contours: [[CGPoint]]
        let color: WBCodableColor
        let opacity: Double
        let presetIndex: Int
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

    static let originMargin: CGFloat = 100.0

    /// Encodes committed board strokes, flood fills, and captured scenes into Tissue Box `.wb` JSON data
    /// with Y-down coordinates normalized so even far-panned drawings open cleanly near `(100, 100)` in Tissue Box.
    static func exportWBData(
        strokes: [CommittedStroke],
        fills: [CommittedFill] = [],
        scenes: [BoardScene] = []
    ) -> Data? {
        let nonEmptyStrokes = strokes.filter { !$0.points.isEmpty }
        let nonEmptyFills = fills.filter { !$0.contours.isEmpty }
        guard !nonEmptyStrokes.isEmpty || !nonEmptyFills.isEmpty || !scenes.isEmpty else { return nil }

        var minX = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for stroke in nonEmptyStrokes {
            for p in stroke.points {
                if p.x < minX { minX = p.x }
                if p.y > maxY { maxY = p.y }
            }
        }
        for fill in nonEmptyFills {
            for loop in fill.contours {
                for p in loop {
                    if p.x < minX { minX = p.x }
                    if p.y > maxY { maxY = p.y }
                }
            }
        }
        if !minX.isFinite || !maxY.isFinite {
            for sc in scenes {
                let x = CGFloat(sc.centerX)
                let y = CGFloat(sc.centerY)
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

        func toWBCodableColor(_ cgColor: CGColor) -> WBCodableColor {
            let nsColor = (NSColor(cgColor: cgColor) ?? NSColor.black).usingColorSpace(.sRGB) ?? NSColor.black
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            nsColor.getRed(&r, green: &g, blue: &b, alpha: &a)
            return WBCodableColor(r: Double(r), g: Double(g), b: Double(b), a: Double(a))
        }

        func resolveWBColorAndPreset(
            for cgColor: CGColor,
            presetIndex: Int
        ) -> (color: WBCodableColor, presetIndex: Int) {
            if presetIndex >= 0,
               BoardPaletteColor.matchesDefaultPreset(cgColor, at: presetIndex) {
                let lightPreset = BoardPaletteColor.defaultLightPalette[presetIndex]
                return (
                    color: WBCodableColor(r: lightPreset.red, g: lightPreset.green, b: lightPreset.blue, a: lightPreset.alpha),
                    presetIndex: presetIndex
                )
            }
            return (color: toWBCodableColor(cgColor), presetIndex: -1)
        }

        let wbStrokes: [WBStroke] = nonEmptyStrokes.map { stroke in
            let resolved = resolveWBColorAndPreset(for: stroke.color, presetIndex: stroke.presetIndex)
            return WBStroke(
                id: stroke.id,
                points: stroke.points.map(toWBPoint),
                color: resolved.color,
                lineWidth: stroke.lineWidth,
                isEraser: false,
                presetIndex: resolved.presetIndex,
                isCatmullRom: false,
                isSharpie: stroke.kind == .sharpie
            )
        }

        let wbFills: [WBFill] = nonEmptyFills.map { fill in
            let resolved = resolveWBColorAndPreset(for: fill.color, presetIndex: fill.presetIndex)
            return WBFill(
                id: fill.id,
                contours: fill.contours.map { loop in loop.map(toWBPoint) },
                color: resolved.color,
                opacity: fill.opacity,
                presetIndex: resolved.presetIndex
            )
        }

        let wbScenes: [WBScene] = scenes.map { sc in
            let pt = toWBPoint(CGPoint(x: sc.centerX, y: sc.centerY))
            return WBScene(
                id: sc.id,
                name: sc.name,
                centerX: Double(pt.x),
                centerY: Double(pt.y),
                scale: sc.scale
            )
        }

        let document = WBDocument(
            strokes: wbStrokes,
            placedImages: [],
            fills: wbFills,
            scenes: wbScenes,
            shapes: [],
            textLabels: []
        )

        return try? JSONEncoder().encode(document)
    }

    static func defaultFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "\(formatter.string(from: date)).wb"
    }

    /// Writes `.wb` JSON data atomically into `url`, creating parent directories automatically.
    @discardableResult
    static func writeWBFile(
        strokes: [CommittedStroke],
        fills: [CommittedFill] = [],
        scenes: [BoardScene] = [],
        to url: URL
    ) -> Bool {
        guard let data = exportWBData(strokes: strokes, fills: fills, scenes: scenes) else { return false }
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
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
        guard let data = exportWBData(strokes: strokes, fills: fills, scenes: scenes) else {
            return false
        }

        let wbType = UTType(filenameExtension: "wb") ?? .json
        let panel = NSSavePanel()
        panel.title = "Save Whiteboard (.wb)"
        panel.prompt = "Save"
        panel.allowedContentTypes = [wbType]
        panel.allowsOtherFileTypes = true
        panel.canCreateDirectories = true
        let targetDir = directoryURL ?? SessionState.defaultWhiteboardSaveDirectoryURL
        try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        panel.directoryURL = targetDir
        panel.nameFieldStringValue = defaultFileName()

        let previousPolicy = NSApplication.shared.activationPolicy()
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate()
        }
        defer {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
               previousPolicy == .accessory {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
        }

        guard panel.runModal() == .OK, var url = panel.url else {
            return false
        }
        if url.pathExtension.lowercased() != "wb" {
            url.appendPathExtension("wb")
        }

        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
            return false
        }
    }
}

/// Renders infinite-canvas Whiteboard / Blackboard strokes to a crisp, resolution-independent vector PDF.
@MainActor
enum WhiteboardPDFExporter {
    static let pagePadding: CGFloat = 48.0

    /// Renders all provided strokes onto a single vector PDF page tightly framing the drawn content
    /// (with `pagePadding` margin) and filled with the chosen board backdrop (`whiteboard` or `blackboard`).
    static func exportPDFData(strokes: [CommittedStroke], boardMode: BoardMode) -> Data? {
        guard !strokes.isEmpty else { return nil }

        var unionBounds = CGRect.null
        for stroke in strokes {
            unionBounds = unionBounds.union(stroke.boundingBox)
        }
        guard !unionBounds.isNull, !unionBounds.isEmpty else { return nil }

        let paddedBounds = unionBounds.insetBy(dx: -pagePadding, dy: -pagePadding)
        var mediaBox = CGRect(
            x: 0,
            y: 0,
            width: max(320, ceil(paddedBounds.width)),
            height: max(240, ceil(paddedBounds.height))
        )

        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return nil
        }

        ctx.beginPDFPage(nil)

        // Fill board backdrop (default to Whiteboard light if transparent was passed)
        let backdropColor: CGColor = (boardMode == .blackboard)
            ? BoardMode.blackboard.cgColor
            : BoardMode.whiteboard.cgColor
        ctx.setFillColor(backdropColor)
        ctx.fill(mediaBox)

        // Translate world-space stroke coordinates into PDF page coordinates
        let offset = CGPoint(
            x: paddedBounds.minX - (mediaBox.width - paddedBounds.width) * 0.5,
            y: paddedBounds.minY - (mediaBox.height - paddedBounds.height) * 0.5
        )

        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        let resolvedPalette = BoardPaletteColor.defaultPalette(for: boardMode)
        for stroke in strokes {
            let strokeColor: CGColor
            if stroke.presetIndex >= 0,
               BoardPaletteColor.matchesDefaultPreset(stroke.color, at: stroke.presetIndex),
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
                // Outer soft halo
                ctx.addPath(path)
                ctx.setStrokeColor(strokeColor.copy(alpha: 0.35) ?? strokeColor)
                ctx.setLineWidth(stroke.lineWidth * 2.2)
                ctx.strokePath()

                // Main beam
                ctx.addPath(path)
                ctx.setStrokeColor(strokeColor.copy(alpha: 0.92) ?? strokeColor)
                ctx.setLineWidth(stroke.lineWidth)
                ctx.strokePath()

                // Bright hot core
                ctx.addPath(path)
                ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
                ctx.setLineWidth(max(1.8, stroke.lineWidth * 0.40))
                ctx.strokePath()
            }
        }

        ctx.endPDFPage()
        ctx.closePDF()

        return pdfData as Data
    }

    static func defaultFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "ScreenScribble-Whiteboard-\(formatter.string(from: date)).pdf"
    }

    /// Presents a native macOS Save Panel to write the whiteboard strokes as a vector PDF.
    /// Returns `true` if the user saved the file, `false` if cancelled or failed.
    @discardableResult
    static func presentSavePanel(strokes: [CommittedStroke], boardMode: BoardMode) -> Bool {
        guard let data = exportPDFData(strokes: strokes, boardMode: boardMode) else {
            return false
        }

        let panel = NSSavePanel()
        panel.title = "Save Whiteboard as PDF"
        panel.prompt = "Save PDF"
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultFileName()

        let previousPolicy = NSApplication.shared.activationPolicy()
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate()
        }
        defer {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
               previousPolicy == .accessory {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
        }

        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }

        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
            return false
        }
    }
}
