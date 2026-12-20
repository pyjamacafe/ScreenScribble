import AppKit
import SwiftUI

/// Click-through, non-activating Liquid Glass HUD panel displaying live keystrokes on an enabled screen.
/// Uses a fixed, generously sized transparent canvas anchored to the chosen screen edge/corner so pills
/// glide and fade smoothly at 120Hz with ZERO NSWindow frame resize jitter, and orders out automatically
/// once the final exit animation completes (0.0% idle CPU/GPU).
final class KeystrokeHUDPanel: NSPanel {
    private var lastScreenFrame: NSRect = .zero
    private var lastPosition: KeystrokePosition = .bottomCenter

    init(state: SessionState, store: KeystrokeHUDStore) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 108),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        level = CanvasPanel.presenterChromeLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        ignoresMouseEvents = true

        contentView = NSHostingView(rootView: KeystrokeHUDView(state: state, store: store))
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func updatePlacement(screen: NSScreen, position: KeystrokePosition) {
        let visible = screen.visibleFrame
        guard visible != lastScreenFrame || position != lastPosition else { return }
        lastScreenFrame = visible
        lastPosition = position

        let marginX: CGFloat = 24
        let marginY: CGFloat = 28
        // M16: use the full usable width (no 780 pt cap) so 6–10 stacked keystrokes fit; anything that
        // still overflows drops the OLDEST pills first (see `NewestFirstHStack`).
        let panelW = Self.panelWidth(forVisibleWidth: visible.width, marginX: marginX)
        let panelH = min(max(72, visible.height - marginY * 2), 108)

        let x: CGFloat
        let y: CGFloat
        switch position {
        case .bottomLeft:
            x = visible.minX + marginX
            y = visible.minY + marginY
        case .bottomCenter:
            x = visible.midX - panelW * 0.5
            y = visible.minY + marginY
        case .bottomRight:
            x = visible.maxX - panelW - marginX
            y = visible.minY + marginY
        case .topLeft:
            x = visible.minX + marginX
            y = visible.maxY - panelH - marginY
        case .topRight:
            x = visible.maxX - panelW - marginX
            y = visible.maxY - panelH - marginY
        }

        setFrame(NSRect(x: round(x), y: round(y), width: round(panelW), height: round(panelH)), display: true)
    }

    nonisolated static func panelWidth(forVisibleWidth visibleWidth: CGFloat, marginX: CGFloat = 24) -> CGFloat {
        max(min(360, visibleWidth), visibleWidth - marginX * 2)
    }
}

/// Horizontal stack that always keeps the NEWEST (trailing) subviews visible: when the proposed width
/// cannot fit every pill, the oldest (leading) pills are laid out off-panel instead of clipping the
/// newest keystroke.
struct NewestFirstHStack: Layout {
    var spacing: CGFloat = 8

    /// Number of trailing items (by width) that fit in `maxWidth`. Always at least 1 when non-empty.
    nonisolated static func visibleTrailingCount(widths: [CGFloat], spacing: CGFloat, maxWidth: CGFloat) -> Int {
        var total: CGFloat = 0
        var count = 0
        for width in widths.reversed() {
            let added = (count == 0 ? 0 : spacing) + width
            if count > 0 && total + added > maxWidth { break }
            total += added
            count += 1
        }
        return count
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let visible = Self.visibleTrailingCount(
            widths: sizes.map(\.width),
            spacing: spacing,
            maxWidth: proposal.width ?? .infinity
        )
        let shown = sizes.suffix(visible)
        let width = shown.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, shown.count - 1))
        let height = shown.map(\.height).max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let visible = Self.visibleTrailingCount(widths: sizes.map(\.width), spacing: spacing, maxWidth: bounds.width)
        let hiddenCount = subviews.count - visible
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            let size = sizes[index]
            if index < hiddenCount {
                // Park overflowed (oldest) pills far outside the panel; the window clips them.
                subview.place(at: CGPoint(x: bounds.minX - 100_000, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
                continue
            }
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
            x += size.width + spacing
        }
    }
}

/// Graceful macOS 27 Liquid Glass renderer for horizontal stacked keystrokes.
struct KeystrokeHUDView: View {
    @Bindable var state: SessionState
    @Bindable var store: KeystrokeHUDStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glassNamespace

    private var frameAlignment: Alignment {
        switch state.keystrokePosition {
        case .bottomLeft: return .bottomLeading
        case .bottomCenter: return .bottom
        case .bottomRight: return .bottomTrailing
        case .topLeft: return .topLeading
        case .topRight: return .topTrailing
        }
    }

    private var pillTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }

        let isTop = (state.keystrokePosition == .topLeft || state.keystrokePosition == .topRight)
        let insertY: CGFloat = isTop ? -8 : 8
        let removeY: CGFloat = isTop ? -5 : 5

        return .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.95))
                .combined(with: .offset(y: insertY)),
            removal: .opacity
                .combined(with: .scale(scale: 0.96))
                .combined(with: .offset(y: removeY))
        )
    }

    var body: some View {
        ZStack(alignment: frameAlignment) {
            Color.clear

            GlassEffectContainer(spacing: 4) {
                NewestFirstHStack(spacing: 8) {
                    ForEach(store.entries) { entry in
                        keycapPill(entry)
                    }
                }
                .padding(10)
            }
            .animation(
                reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.20, dampingFraction: 1.0),
                value: store.revision
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: frameAlignment)
    }

    private func keycapPill(_ entry: KeystrokeEntry) -> some View {
        Text(entry.displayText)
            .font(.system(size: 19, weight: .semibold, design: .rounded))
            .monospaced()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .glassEffectID(entry.id, in: glassNamespace)
            .glassEffectTransition(reduceMotion ? .materialize : .matchedGeometry)
            .transition(pillTransition)
    }
}
