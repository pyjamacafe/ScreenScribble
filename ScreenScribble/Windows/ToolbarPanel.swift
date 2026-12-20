import AppKit
import SwiftUI

/// Separate floating non-activating NSPanel for the macOS 27 Liquid Glass toolbar.
/// Isolated from CanvasPanel so it stays clickable during Pass-Through mode and never triggers
/// SwiftUI layout work during 120Hz canvas drawing.
private final class ToolbarHostingView: NSHostingView<FloatingToolbarView> {
    var onPointerExited: (() -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerExited?()
    }
}

final class ToolbarPanel: NSPanel {
    var onPointerExited: (() -> Void)?
    private var hasPositionedInitially = false
    /// L5: horizontal center the user chose (initial bottom-center placement or a manual drag). Drawer
    /// open/close resizes anchor on THIS center — the clamped on-screen center of a wide drawer near a
    /// screen edge is never written back, so closing the drawer returns the capsule to where it was.
    private(set) var preferredHorizontalCenter: CGFloat?
    private var isApplyingProgrammaticFrame = false
    private var moveObserver: NSObjectProtocol?

    init(state: SessionState) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = CanvasPanel.presenterChromeLevel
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
        let hosting = ToolbarHostingView(rootView: rootView)
        hosting.onPointerExited = { [weak self] in
            self?.onPointerExited?()
        }
        contentView = hosting

        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWindowDidMove()
            }
        }
    }

    isolated deinit {
        if let moveObserver {
            NotificationCenter.default.removeObserver(moveObserver)
        }
    }

    /// Records the user's drag target (window-background drags) as the preferred center.
    private func handleWindowDidMove() {
        guard !isApplyingProgrammaticFrame, hasPositionedInitially else { return }
        preferredHorizontalCenter = frame.midX
    }

    private func applyFrame(_ rect: NSRect, display: Bool) {
        isApplyingProgrammaticFrame = true
        setFrame(rect, display: display)
        isApplyingProgrammaticFrame = false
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
        preferredHorizontalCenter = visible.midX
        applyFrame(Self.clampedFrame(candidate, within: visible), display: true)
    }

    func clampToVisibleFrame(fallbackScreen: NSScreen) {
        let visible = (screen ?? fallbackScreen).visibleFrame
        let clamped = Self.clampedFrame(frame, within: visible)
        if clamped != frame {
            applyFrame(clamped, display: true)
        }
    }

    /// Frame for a content resize: bottom edge stays put, horizontally centered on `preferredCenterX`
    /// (falling back to the current center), clamped into `visible`.
    static func resizedFrame(
        currentFrame: NSRect,
        targetSize: CGSize,
        preferredCenterX: CGFloat?,
        visible: NSRect?
    ) -> NSRect {
        let centerX = preferredCenterX ?? currentFrame.midX
        let candidate = NSRect(
            x: round(centerX - targetSize.width * 0.5),
            y: round(currentFrame.minY),
            width: targetSize.width,
            height: targetSize.height
        )
        guard let visible else { return candidate }
        return clampedFrame(candidate, within: visible)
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
            let target = Self.resizedFrame(
                currentFrame: frame,
                targetSize: CGSize(width: targetWidth, height: targetHeight),
                preferredCenterX: preferredHorizontalCenter,
                visible: (screen ?? NSScreen.main)?.visibleFrame
            )
            // L5: `display: true` so the resized glass capsule redraws in the same pass (no stale frame).
            applyFrame(target, display: true)
        } else {
            setContentSize(NSSize(width: targetWidth, height: targetHeight))
        }
    }
}
