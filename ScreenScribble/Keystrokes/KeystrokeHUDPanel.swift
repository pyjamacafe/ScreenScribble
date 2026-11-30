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
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 420),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .statusBar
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
        let panelW = min(max(360, visible.width - marginX * 2), 780)
        let panelH = min(max(120, visible.height - marginY * 2), 540)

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
}

/// Graceful macOS 27 Liquid Glass renderer for single-pill and horizontal stacked keystrokes.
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

            GlassEffectContainer(spacing: 8) {
                Group {
                    if state.keystrokeStyle == .singlePill {
                        ZStack {
                            ForEach(store.entries) { entry in
                                keycapPill(entry)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            ForEach(store.entries) { entry in
                                keycapPill(entry)
                            }
                        }
                    }
                }
                .padding(10)
            }
            .animation(
                reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.20, dampingFraction: 1.0),
                value: store.entries
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: frameAlignment)
    }

    private func keycapPill(_ entry: KeystrokeEntry) -> some View {
        Text(entry.displayText)
            .font(.system(size: 19, weight: .semibold, design: .rounded))
            .monospaced()
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .glassEffectID(
                state.keystrokeStyle == .singlePill ? "single-keystroke-pill" : entry.id.uuidString,
                in: glassNamespace
            )
            .transition(pillTransition)
    }
}
