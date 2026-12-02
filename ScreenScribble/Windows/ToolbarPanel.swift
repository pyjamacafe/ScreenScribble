import AppKit
import SwiftUI

/// Separate floating non-activating NSPanel for the macOS 27 Liquid Glass toolbar.
/// Isolated from CanvasPanel so it stays clickable during Pass-Through mode and never triggers
/// SwiftUI layout work during 120Hz canvas drawing.
final class ToolbarPanel: NSPanel {
    private var hasPositionedInitially = false

    init(state: SessionState) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = CanvasPanel.floatingOverlayLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        ignoresMouseEvents = false

        let rootView = FloatingToolbarView(state: state) { [weak self] newSize in
            self?.resizeKeepingBottomCenter(to: newSize)
        }
        let hosting = NSHostingView(rootView: rootView)
        contentView = hosting
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func positionAtBottomCenter(of screen: NSScreen) {
        contentView?.layoutSubtreeIfNeeded()
        let size = contentView?.fittingSize ?? frame.size
        let visible = screen.visibleFrame
        let x = visible.midX - size.width * 0.5
        let y = visible.minY + 28
        hasPositionedInitially = true
        setFrame(
            NSRect(x: round(x), y: round(y), width: ceil(size.width), height: ceil(size.height)),
            display: true
        )
    }

    /// Resizes upward while keeping the bottom-center of the main toolbar capsule anchored under the cursor.
    private func resizeKeepingBottomCenter(to newSize: CGSize) {
        guard newSize.width > 10, newSize.height > 10 else { return }
        let targetWidth = ceil(newSize.width)
        let targetHeight = ceil(newSize.height)
        guard abs(frame.width - targetWidth) > 0.5 || abs(frame.height - targetHeight) > 0.5 else { return }

        if hasPositionedInitially {
            let midX = frame.midX
            let minY = frame.minY
            setFrame(
                NSRect(
                    x: round(midX - targetWidth * 0.5),
                    y: round(minY),
                    width: targetWidth,
                    height: targetHeight
                ),
                display: false
            )
        } else {
            setContentSize(NSSize(width: targetWidth, height: targetHeight))
        }
    }
}
