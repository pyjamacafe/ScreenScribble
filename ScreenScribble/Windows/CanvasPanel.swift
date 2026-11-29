import AppKit

/// Full-display transparent, borderless, non-activating NSPanel hosting the Core Animation canvas.
/// Floats above regular and full-screen Spaces while staying just below the menu bar and floating toolbar.
final class CanvasPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?

    init(screenFrame: NSRect) {
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        // Sit above regular & full-screen app windows, just below menu bar (.statusBar) and ToolbarPanel.
        level = .mainMenu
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
