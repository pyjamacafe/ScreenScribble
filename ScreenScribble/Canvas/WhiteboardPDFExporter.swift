import AppKit
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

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

        for stroke in strokes {
            let path = StrokeGeometry.buildSmoothedPath(from: stroke.points, offset: offset)
            switch stroke.kind {
            case .pen:
                ctx.addPath(path)
                ctx.setStrokeColor(stroke.color)
                ctx.setLineWidth(stroke.lineWidth)
                ctx.strokePath()

            case .sharpie:
                // Outer soft halo
                ctx.addPath(path)
                ctx.setStrokeColor(stroke.color.copy(alpha: 0.35) ?? stroke.color)
                ctx.setLineWidth(stroke.lineWidth * 2.2)
                ctx.strokePath()

                // Main beam
                ctx.addPath(path)
                ctx.setStrokeColor(stroke.color.copy(alpha: 0.92) ?? stroke.color)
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
