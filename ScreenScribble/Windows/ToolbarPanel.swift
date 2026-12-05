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
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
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
        let width = ceil(size.width)
        let height = ceil(size.height)
        let visible = screen.visibleFrame
        let candidate = NSRect(
            x: round(visible.midX - width * 0.5),
            y: round(visible.minY + 28),
            width: width,
            height: height
        )
        hasPositionedInitially = true
        setFrame(Self.clampedFrame(candidate, within: visible), display: true)
    }

    func clampToVisibleFrame(fallbackScreen: NSScreen) {
        let visible = (screen ?? fallbackScreen).visibleFrame
        let clamped = Self.clampedFrame(frame, within: visible)
        if clamped != frame {
            setFrame(clamped, display: true)
        }
    }

    static func clampedFrame(_ candidate: NSRect, within visible: NSRect, inset: CGFloat = 8) -> NSRect {
        let horizontalInset = min(inset, max(0, (visible.width - candidate.width) * 0.5))
        let verticalInset = min(inset, max(0, (visible.height - candidate.height) * 0.5))

        let x: CGFloat
        if candidate.width >= visible.width {
            x = visible.midX - candidate.width * 0.5
        } else {
            let minX = visible.minX + horizontalInset
            let maxX = visible.maxX - candidate.width - horizontalInset
            x = min(max(candidate.minX, minX), maxX)
        }

        let y: CGFloat
        if candidate.height >= visible.height {
            y = visible.minY
        } else {
            let minY = visible.minY + verticalInset
            let maxY = visible.maxY - candidate.height - verticalInset
            y = min(max(candidate.minY, minY), maxY)
        }

        return NSRect(x: round(x), y: round(y), width: candidate.width, height: candidate.height)
    }

    /// Resizes upward while keeping the bottom-center of the main toolbar capsule anchored under the cursor.
    private func resizeKeepingBottomCenter(to newSize: CGSize) {
        guard newSize.width > 10, newSize.height > 10 else { return }
        let targetWidth = ceil(newSize.width)
        let targetHeight = ceil(newSize.height)
        guard abs(frame.width - targetWidth) > 0.5 || abs(frame.height - targetHeight) > 0.5 else { return }

        if hasPositionedInitially {
            let candidate = NSRect(
                x: round(frame.midX - targetWidth * 0.5),
                y: round(frame.minY),
                width: targetWidth,
                height: targetHeight
            )
            let target: NSRect
            if let visible = (screen ?? NSScreen.main)?.visibleFrame {
                target = Self.clampedFrame(candidate, within: visible)
            } else {
                target = candidate
            }
            setFrame(target, display: false)
        } else {
            setContentSize(NSSize(width: targetWidth, height: targetHeight))
        }
    }
}
