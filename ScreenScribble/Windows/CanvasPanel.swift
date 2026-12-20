import AppKit
import QuartzCore

/// Full-display transparent, borderless, non-activating NSPanel hosting the Core Animation canvas.
/// Floats above regular and full-screen Spaces while staying just below the menu bar and floating toolbar.
final class CanvasPanel: NSPanel {
    /// Camera overlay with pass-through/hover OFF in transparent mode sits just below strokes so strokes draw on top.
    nonisolated static let transparentCameraUnderStrokesLevel = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
    /// Transparent annotation mode sits just below the macOS menu bar (`.statusBar`).
    nonisolated static let transparentLevel: NSWindow.Level = .mainMenu
    /// Opaque Whiteboard / Blackboard backdrop sits 1 level above `.statusBar` so the macOS menu bar and Dock stay hidden behind the board.
    nonisolated static let boardBackdropLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    /// Camera overlay with pass-through/hover OFF in whiteboard mode sits between the opaque board backdrop and the strokes.
    nonisolated static let boardCameraUnderStrokesLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
    /// Whiteboard / Blackboard strokes sit above both the opaque board backdrop and under-stroke cameras.
    nonisolated static let boardLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)
    /// Floating camera overlays (hover-enabled, Option-dragged, tucked, or full-screen Cameras) sit above boards and strokes.
    nonisolated static let floatingOverlayLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 4)
    /// Interactive presenter chrome (floating Toolbar, Keystrokes HUD) sits one level ABOVE cameras so an opaque
    /// (click-through) camera video can never hide toolbar buttons that would then be clicked blindly.
    nonisolated static let presenterChromeLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 5)
    /// Keyboard Cleaning HUD ("Turn Off" button) sits above all other presenter chrome so it is always reachable.
    nonisolated static let keyboardCleaningHUDLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 6)

    var onKeyDown: ((NSEvent) -> Bool)?
    var onDidBecomeKey: (() -> Void)?
    private var lastUnhandledCommandKeyEquivalent: (timestamp: TimeInterval, keyCode: UInt16)?

    init(screenFrame: NSRect) {
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        // Sit above regular & full-screen app windows, just below menu bar (.statusBar) in transparent mode.
        level = Self.transparentLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        // Barely non-zero alpha (rounds to 0 visually) ensures WindowServer never treats
        // transparent areas on secondary / Sidecar displays as click-through holes.
        backgroundColor = NSColor(white: 0, alpha: 0.001)
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        acceptsMouseMovedEvents = false
        ignoresMouseEvents = false
    }

    func updateLevel(for boardMode: BoardMode) {
        let targetLevel = (boardMode == .transparent) ? Self.transparentLevel : Self.boardLevel
        if level != targetLevel {
            level = targetLevel
        }
    }

    override var canBecomeKey: Bool { !ignoresMouseEvents }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        onDidBecomeKey?()
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           let last = lastUnhandledCommandKeyEquivalent,
           last.timestamp == event.timestamp,
           last.keyCode == event.keyCode {
            lastUnhandledCommandKeyEquivalent = nil
            super.keyDown(with: event)
            return
        }
        lastUnhandledCommandKeyEquivalent = nil
        if let onKeyDown, onKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        if let onKeyDown, onKeyDown(event) {
            lastUnhandledCommandKeyEquivalent = nil
            return true
        }
        lastUnhandledCommandKeyEquivalent = (event.timestamp, event.keyCode)
        return super.performKeyEquivalent(with: event)
    }
}

/// Lightweight click-through opaque backdrop panel for Whiteboard / Blackboard mode.
/// Sits at `CanvasPanel.boardBackdropLevel` (below `boardCameraUnderStrokesLevel` and `boardLevel`),
/// allowing cameras with hover/pass-through OFF to float above the board while strokes still draw on top of the camera.
final class BoardBackdropPanel: NSPanel {
    let backdropView: BoardBackdropView

    init(screenFrame: NSRect) {
        self.backdropView = BoardBackdropView(frame: NSRect(origin: .zero, size: screenFrame.size))
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        level = CanvasPanel.boardBackdropLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        ignoresMouseEvents = true

        backdropView.autoresizingMask = [.width, .height]
        contentView = backdropView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func sync(boardMode: BoardMode, pattern: BoardPattern, panOffset: CGPoint) {
        backdropView.sync(boardMode: boardMode, pattern: pattern, panOffset: panOffset)
    }
}

@MainActor
final class BoardBackdropView: NSView {
    private let colorLayer = CALayer()
    private let gridLayer = CALayer()
    private var lastBoardMode: BoardMode?
    private var lastPattern: BoardPattern?
    private var lastScale: CGFloat = 0
    private var currentPanOffset: CGPoint = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        guard let root = layer else { return }
        let noActions: [String: CAAction] = [
            "frame": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull(),
            "backgroundColor": NSNull()
        ]
        root.actions = noActions
        root.masksToBounds = true
        colorLayer.actions = noActions
        gridLayer.actions = noActions
        root.addSublayer(colorLayer)
        root.addSublayer(gridLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if colorLayer.frame != bounds {
            colorLayer.frame = bounds
        }
        if !gridLayer.isHidden {
            layoutGridLayer()
        }
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2.0
        guard scale != lastScale else { return }
        lastScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        colorLayer.contentsScale = scale
        gridLayer.contentsScale = scale
        if let mode = lastBoardMode, let pattern = lastPattern {
            updatePattern(boardMode: mode, pattern: pattern)
        }
        CATransaction.commit()
    }

    func sync(boardMode: BoardMode, pattern: BoardPattern, panOffset: CGPoint) {
        currentPanOffset = panOffset
        let shouldHideGrid = (pattern == .none || boardMode == .transparent)
        let currentScale = window?.backingScaleFactor ?? 2.0
        let modeChanged = (lastBoardMode != boardMode)
        let patternChanged = (lastPattern != pattern)
        let scaleChanged = (lastScale != currentScale)
        let boundsChanged = (colorLayer.frame != bounds)

        // Fast path during pan when appearance is unchanged and grid is hidden.
        if !modeChanged && !patternChanged && !scaleChanged && !boundsChanged && shouldHideGrid && gridLayer.isHidden {
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if boundsChanged {
            colorLayer.frame = bounds
        }
        if modeChanged {
            colorLayer.backgroundColor = boardMode.cgColor
        }
        if gridLayer.isHidden != shouldHideGrid {
            gridLayer.isHidden = shouldHideGrid
        }
        if modeChanged || patternChanged || scaleChanged {
            lastBoardMode = boardMode
            lastPattern = pattern
            lastScale = currentScale
            layer?.contentsScale = currentScale
            colorLayer.contentsScale = currentScale
            gridLayer.contentsScale = currentScale
            updatePattern(boardMode: boardMode, pattern: pattern)
        }
        if !shouldHideGrid {
            layoutGridLayer()
        }
        CATransaction.commit()
    }

    private func layoutGridLayer() {
        guard !gridLayer.isHidden else { return }
        let spacing = AnnotationCanvasView.boardGridSpacing
        let targetSize = CGSize(width: bounds.width + spacing * 2, height: bounds.height + spacing * 2)
        if gridLayer.bounds.size != targetSize {
            gridLayer.bounds = CGRect(origin: .zero, size: targetSize)
        }
        let wrappedX = currentPanOffset.x.truncatingRemainder(dividingBy: spacing)
        let wrappedY = currentPanOffset.y.truncatingRemainder(dividingBy: spacing)
        let targetPosition = CGPoint(x: bounds.midX + wrappedX, y: bounds.midY + wrappedY)
        if gridLayer.position != targetPosition {
            gridLayer.position = targetPosition
        }
    }

    private func updatePattern(boardMode: BoardMode, pattern: BoardPattern) {
        guard pattern != .none, boardMode != .transparent else {
            gridLayer.backgroundColor = NSColor.clear.cgColor
            return
        }

        let spacing = AnnotationCanvasView.boardGridSpacing
        let isDark = (boardMode == .blackboard)
        let inkColor: NSColor
        switch pattern {
        case .grid:
            inkColor = isDark ? NSColor(white: 1.0, alpha: 0.18) : NSColor(white: 0.0, alpha: 0.15)
        case .dots:
            inkColor = isDark ? NSColor(white: 1.0, alpha: 0.13) : NSColor(white: 0.0, alpha: 0.11)
        case .ruled, .none:
            inkColor = isDark ? NSColor(white: 1.0, alpha: 0.08) : NSColor(white: 0.0, alpha: 0.07)
        }

        let tile = NSImage(size: NSSize(width: spacing, height: spacing), flipped: false) { rect in
            switch pattern {
            case .dots:
                inkColor.setFill()
                let dotSize: CGFloat = 2.0
                let dotRect = NSRect(
                    x: (rect.width - dotSize) * 0.5,
                    y: (rect.height - dotSize) * 0.5,
                    width: dotSize,
                    height: dotSize
                )
                NSBezierPath(ovalIn: dotRect).fill()
            case .grid:
                inkColor.setStroke()
                let path = NSBezierPath()
                path.lineWidth = 0.65
                let dash: [CGFloat] = [3.0, 6.0]
                path.setLineDash(dash, count: dash.count, phase: 0)
                path.move(to: NSPoint(x: 0.325, y: 0))
                path.line(to: NSPoint(x: 0.325, y: rect.height))
                path.move(to: NSPoint(x: 0, y: 0.325))
                path.line(to: NSPoint(x: rect.width, y: 0.325))
                path.stroke()
            case .ruled:
                inkColor.setStroke()
                let path = NSBezierPath()
                path.lineWidth = 0.75
                path.move(to: NSPoint(x: 0, y: 0.375))
                path.line(to: NSPoint(x: rect.width, y: 0.375))
                path.stroke()
            case .none:
                break
            }
            return true
        }
        gridLayer.backgroundColor = NSColor(patternImage: tile).cgColor
    }
}
