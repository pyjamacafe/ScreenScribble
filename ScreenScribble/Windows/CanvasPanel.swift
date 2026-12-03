import AppKit
import QuartzCore

/// Full-display transparent, borderless, non-activating NSPanel hosting the Core Animation canvas.
/// Floats above regular and full-screen Spaces while staying just below the menu bar and floating toolbar.
final class CanvasPanel: NSPanel {
    /// Camera overlay with pass-through/hover OFF in transparent mode sits just below strokes so strokes draw on top.
    static let transparentCameraUnderStrokesLevel = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
    /// Transparent annotation mode sits just below the macOS menu bar (`.statusBar`).
    static let transparentLevel: NSWindow.Level = .mainMenu
    /// Opaque Whiteboard / Blackboard backdrop sits 1 level above `.statusBar` so the macOS menu bar and Dock stay hidden behind the board.
    static let boardBackdropLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    /// Camera overlay with pass-through/hover OFF in whiteboard mode sits between the opaque board backdrop and the strokes.
    static let boardCameraUnderStrokesLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
    /// Whiteboard / Blackboard strokes sit above both the opaque board backdrop and under-stroke cameras.
    static let boardLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)
    /// Floating presenter overlays (Toolbar, Keystrokes, hover-enabled Cameras, or Option-dragged Cameras) sit on top of everything.
    static let floatingOverlayLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 4)

    var onKeyDown: ((NSEvent) -> Bool)?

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

    override func keyDown(with event: NSEvent) {
        if let onKeyDown, onKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let onKeyDown, onKeyDown(event) {
            return true
        }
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
            defer: false
        )

        level = CanvasPanel.boardBackdropLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        backgroundColor = .clear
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
    private var lastGridSignature: String = ""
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
        colorLayer.frame = bounds
        layoutGridLayer()
        CATransaction.commit()
    }

    func sync(boardMode: BoardMode, pattern: BoardPattern, panOffset: CGPoint) {
        currentPanOffset = panOffset
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        colorLayer.frame = bounds
        colorLayer.backgroundColor = boardMode.cgColor
        gridLayer.isHidden = (pattern == .none || boardMode == .transparent)
        updatePatternIfNeeded(boardMode: boardMode, pattern: pattern)
        layoutGridLayer()
        CATransaction.commit()
    }

    private func layoutGridLayer() {
        let spacing = AnnotationCanvasView.boardGridSpacing
        let wrappedX = currentPanOffset.x.truncatingRemainder(dividingBy: spacing)
        let wrappedY = currentPanOffset.y.truncatingRemainder(dividingBy: spacing)
        gridLayer.frame = bounds
            .insetBy(dx: -spacing, dy: -spacing)
            .offsetBy(dx: wrappedX, dy: wrappedY)
    }

    private func updatePatternIfNeeded(boardMode: BoardMode, pattern: BoardPattern) {
        let signature = "\(boardMode.rawValue)_\(pattern.rawValue)"
        guard lastGridSignature != signature else { return }
        lastGridSignature = signature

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
