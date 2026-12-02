import AppKit

/// Full-display transparent, borderless, non-activating NSPanel hosting the Core Animation canvas.
/// Floats above regular and full-screen Spaces while staying just below the menu bar and floating toolbar.
final class CanvasPanel: NSPanel {
    /// Transparent annotation mode sits just below the macOS menu bar (`.statusBar`).
    static let transparentLevel: NSWindow.Level = .mainMenu
    /// Whiteboard / Blackboard mode sits 1 level above `.statusBar` so the macOS menu bar and Dock stay hidden behind the board.
    static let boardLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    /// Floating presenter overlays (Camera, Toolbar, Keystrokes) sit 1 level above the board.
    static let floatingOverlayLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)

    var onKeyDown: ((NSEvent) -> Bool)?
    var onKeyUp: ((NSEvent) -> Bool)?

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

    override func keyUp(with event: NSEvent) {
        if let onKeyUp, onKeyUp(event) {
            return
        }
        super.keyUp(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let onKeyDown, onKeyDown(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
