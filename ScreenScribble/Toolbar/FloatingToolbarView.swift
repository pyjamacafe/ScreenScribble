import SwiftUI

private enum FloatingToolbarActiveDrawer: Equatable {
    case none
    case pen
    case fill
    case sharpie
    case board
}

/// Compact, draggable macOS 27 Liquid Glass floating toolbar for the 6 core controls:
/// Pen, Sharpie, Eraser, Focus, Board Mode (Transparent / Whiteboard / Blackboard), and Clear.
struct FloatingToolbarView: View {
    @Bindable var state: SessionState
    var onSizeChange: ((CGSize) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glassNamespace
    @State private var activeDrawer: FloatingToolbarActiveDrawer = .none

    private var isToolbarActive: Bool {
        state.isOverlayVisible && state.isToolbarVisible
    }

    /// M16: an opaque Whiteboard / Blackboard covers the macOS Menu Bar and Dock, so when the full toolbar
    /// is hidden a compact pill stays on screen as the mouse / stylus-only way out.
    private var showsCompactBoardExit: Bool {
        !state.isToolbarVisible && state.boardMode != .transparent
    }

    private var drawerTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .scale(scale: 0.94, anchor: .bottom).combined(with: .opacity)
    }

    private var drawerGlassTransition: GlassEffectTransition {
        reduceMotion ? .materialize : .matchedGeometry
    }

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            VStack(spacing: 8) {
                if showsCompactBoardExit {
                    ToolbarCompactBoardExitView(state: state, isActive: state.isOverlayVisible)
                        .glassEffectID("compact-board-exit", in: glassNamespace)
                } else {
                    fullToolbarContent
                }
            }
            .padding(10)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.14) : .snappy(duration: 0.20), value: activeDrawer)
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            onSizeChange?(newSize)
        }
        .onChange(of: state.activeTool) { _, newTool in
            switch (activeDrawer, newTool) {
            case (.pen, .pen), (.fill, .fill), (.sharpie, .sharpie):
                break
            default:
                activeDrawer = .none
            }
        }
        .onChange(of: state.isToolbarVisible) { _, _ in
            activeDrawer = .none
        }
        .onChange(of: state.isOverlayVisible) { _, _ in
            activeDrawer = .none
        }
    }

    @ViewBuilder
    private var fullToolbarContent: some View {
                switch activeDrawer {
                case .pen where state.activeTool == .pen:
                    ToolbarPenOptionsDrawer(state: state, isToolbarActive: isToolbarActive)
                        .glassEffectID("pen-drawer", in: glassNamespace)
                        .glassEffectTransition(drawerGlassTransition)
                        .transition(drawerTransition)
                case .fill where state.activeTool == .fill:
                    ToolbarFillOptionsDrawer(state: state, isToolbarActive: isToolbarActive)
                        .glassEffectID("fill-drawer", in: glassNamespace)
                        .glassEffectTransition(drawerGlassTransition)
                        .transition(drawerTransition)
                case .sharpie where state.activeTool == .sharpie:
                    ToolbarSharpieOptionsDrawer(state: state, isToolbarActive: isToolbarActive)
                        .glassEffectID("sharpie-drawer", in: glassNamespace)
                        .glassEffectTransition(drawerGlassTransition)
                        .transition(drawerTransition)
                case .board:
                    ToolbarBoardOptionsDrawer(
                        state: state,
                        activeDrawer: $activeDrawer,
                        isToolbarActive: isToolbarActive
                    )
                    .glassEffectID("board-drawer", in: glassNamespace)
                    .glassEffectTransition(drawerGlassTransition)
                    .transition(drawerTransition)
                default:
                    EmptyView()
                }

                ToolbarMainCapsuleView(
                    state: state,
                    activeDrawer: $activeDrawer,
                    isToolbarActive: isToolbarActive
                )
                .glassEffectID("main-toolbar", in: glassNamespace)
    }
}

// MARK: - Compact Board Exit (M16)

/// Minimal always-available controls while an opaque board hides the Menu Bar / Dock and the full
/// toolbar is hidden: show the toolbar, return to the transparent overlay, or hide annotations.
private struct ToolbarCompactBoardExitView: View {
    @Bindable var state: SessionState
    let isActive: Bool

    var body: some View {
        HStack(spacing: 4) {
            ToolbarActionButton(
                symbol: "slider.horizontal.3",
                help: "Show Floating Toolbar (\(state.shortcut(for: .toggleToolbar).displayString))",
                isDisabled: false,
                isToolbarActive: isActive
            ) {
                state.setToolbarVisible(true)
            }
            ToolbarActionButton(
                symbol: BoardMode.transparent.symbolName,
                help: "Exit \(state.boardMode.title) (\(state.shortcut(for: .toggleBoard).displayString))",
                isDisabled: false,
                isToolbarActive: isActive
            ) {
                state.setBoardMode(.transparent, updatePreference: false)
            }
            ToolbarActionButton(
                symbol: "xmark",
                help: "Hide Annotations (Esc)",
                isDisabled: false,
                isToolbarActive: isActive
            ) {
                state.hideOverlay()
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .glassEffect(.regular.interactive(), in: Capsule())
    }
}

// MARK: - Accessibility & Selection Ring Helpers (M16)

private extension View {
    /// VoiceOver label + selected trait for icon-only toolbar controls.
    func toolbarAccessibility(_ label: String, isSelected: Bool = false) -> some View {
        self
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(label))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}

/// Dual "halo" selection ring that stays visible on ANY swatch colour (incl. Ink Black in Light Mode and
/// Chalk White in Dark Mode): an accent-coloured outer ring separated from the swatch by a thin
/// window-background gap ring.
private struct SwatchSelectionRing<S: InsettableShape>: View {
    let shape: S
    let isSelected: Bool
    let isHovered: Bool
    var unselectedLineWidth: CGFloat = 0.75

    var body: some View {
        if isSelected {
            ZStack {
                shape.strokeBorder(Color.accentColor, lineWidth: 2.2)
                shape.inset(by: 2.2).strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.2)
            }
        } else {
            shape.strokeBorder(Color.primary.opacity(isHovered ? 0.45 : 0.22), lineWidth: unselectedLineWidth)
        }
    }
}

// MARK: - Primary Capsule

private struct ToolbarMainCapsuleView: View {
    @Bindable var state: SessionState
    @Binding var activeDrawer: FloatingToolbarActiveDrawer
    let isToolbarActive: Bool

    private var visibleTools: [AnnotationTool] {
        if state.boardMode != .transparent {
            return AnnotationTool.allCases.filter { $0 != .focus }
        }
        return AnnotationTool.allCases
    }

    var body: some View {
        HStack(spacing: 4) {
            // Core annotation tools (Focus is hidden on Whiteboard/Blackboard)
            ForEach(visibleTools) { tool in
                ToolbarToolButton(
                    state: state,
                    tool: tool,
                    activeDrawer: $activeDrawer,
                    isToolbarActive: isToolbarActive
                )
            }

            Divider()
                .frame(height: 20)
                .padding(.horizontal, 4)

            // 5: Board Mode (Transparent / Whiteboard / Blackboard)
            ToolbarBoardModeButton(
                state: state,
                activeDrawer: $activeDrawer,
                isToolbarActive: isToolbarActive
            )

            // 6: Clear Canvas
            ToolbarClearCanvasButton(
                state: state,
                isToolbarActive: isToolbarActive
            )

            Divider()
                .frame(height: 20)
                .padding(.horizontal, 4)

            // Hide Toolbar (keep overlay active)
            ToolbarHideButton(
                state: state,
                activeDrawer: $activeDrawer,
                isToolbarActive: isToolbarActive
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }
}

private struct ToolbarToolButton: View {
    @Bindable var state: SessionState
    let tool: AnnotationTool
    @Binding var activeDrawer: FloatingToolbarActiveDrawer
    let isToolbarActive: Bool

    private var accent: Color {
        switch tool {
        case .pen, .sharpie, .fill, .select:
            return .accentColor
        case .eraser:
            return .pink
        case .focus:
            return .indigo
        }
    }

    private var helpText: String {
        let key = state.shortcut(for: ShortcutAction.action(for: tool)).displayString
        switch tool {
        case .pen:
            return "Pen (\(key)) — Click again for color & width"
        case .sharpie:
            return "Sharpie (\(key)) — Click again for color & persistent/timeout mode"
        case .eraser:
            return "Eraser (\(key)) — Selectively erase strokes & fills"
        case .fill:
            return "Flood Fill (\(key)) — Click inside a closed shape to fill (click again for color & opacity)"
        case .select:
            return "Select (\(key)) — Drag to select & move strokes (⌫ deletes)"
        case .focus:
            return "Toggle Focus Spotlight (\(key)) — Scroll or [ / ] to resize"
        }
    }

    var body: some View {
        let isSelected = state.activeTool == tool

        ToolbarHoverButton(hoverEnabled: isToolbarActive) {
            switch tool {
            case .pen:
                if state.activeTool == .pen {
                    activeDrawer = (activeDrawer == .pen) ? .none : .pen
                } else {
                    state.selectTool(.pen)
                    activeDrawer = .none
                }
            case .sharpie:
                if state.activeTool == .sharpie {
                    activeDrawer = (activeDrawer == .sharpie) ? .none : .sharpie
                } else {
                    state.selectTool(.sharpie)
                    activeDrawer = .none
                }
            case .eraser:
                activeDrawer = .none
                state.selectTool(.eraser)
            case .fill:
                if state.activeTool == .fill {
                    activeDrawer = (activeDrawer == .fill) ? .none : .fill
                } else {
                    state.selectTool(.fill)
                    activeDrawer = (state.boardMode != .transparent) ? .fill : .none
                }
            case .select:
                activeDrawer = .none
                state.selectTool(.select)
            case .focus:
                activeDrawer = .none
                state.toggleFocus()
            }
        } label: { isHovered in
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: tool.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 32)
                    .foregroundStyle(isSelected ? accent : .primary)
                    .background {
                        if isSelected {
                            Capsule().fill(accent.opacity(isHovered ? 0.30 : 0.20))
                        } else if isHovered {
                            Capsule().fill(Color.primary.opacity(0.12))
                        }
                    }

                if tool == .pen || tool == .fill {
                    ToolbarToolColorDot(color: state.activePenSwiftUIColor)
                } else if tool == .sharpie {
                    ToolbarToolColorDot(color: state.activeSharpieSwiftUIColor)
                }
            }
            .contentShape(Capsule())
        }
        .help(helpText)
        .toolbarAccessibility(tool.title, isSelected: isSelected)
    }
}

private struct ToolbarToolColorDot: View {
    let color: Color

    var body: some View {
        Circle()
            .fill(color)
            .stroke(.primary.opacity(0.35), lineWidth: 0.75)
            .frame(width: 8, height: 8)
            .offset(x: -4, y: -4)
    }
}

private struct ToolbarBoardModeButton: View {
    @Bindable var state: SessionState
    @Binding var activeDrawer: FloatingToolbarActiveDrawer
    let isToolbarActive: Bool

    private var boardHelpText: String {
        let shortcut = state.shortcut(for: .toggleBoard).displayString
        if state.boardMode != .transparent && state.boardThemePreference == .system {
            let appearance = state.boardMode == .blackboard ? "Dark" : "Light"
            return "Board Mode: Match System (\(appearance)) (\(shortcut))"
        }
        return "Board Mode: \(state.boardMode.title) (\(shortcut))"
    }

    var body: some View {
        let isBoardActive = state.boardMode != .transparent

        ToolbarHoverButton(hoverEnabled: isToolbarActive) {
            activeDrawer = (activeDrawer == .board) ? .none : .board
        } label: { isHovered in
            Image(systemName: state.boardMode.symbolName)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 34, height: 32)
                .foregroundStyle(isBoardActive ? Color.accentColor : .primary)
                .background {
                    if isBoardActive {
                        Capsule().fill(Color.accentColor.opacity(isHovered ? 0.30 : 0.20))
                    } else if isHovered {
                        Capsule().fill(Color.primary.opacity(0.12))
                    }
                }
                .contentShape(Capsule())
        }
        .help(boardHelpText)
        .toolbarAccessibility("Board Mode: \(state.boardMode.title)", isSelected: isBoardActive)
    }
}

private struct ToolbarClearCanvasButton: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        ToolbarActionButton(
            symbol: "trash",
            help: "Clear Canvas (\(state.shortcut(for: .clearCanvas).displayString) or ⌫)",
            isDisabled: !state.hasStrokes,
            isToolbarActive: isToolbarActive
        ) {
            state.clearCanvas()
        }
    }
}

private struct ToolbarHideButton: View {
    @Bindable var state: SessionState
    @Binding var activeDrawer: FloatingToolbarActiveDrawer
    let isToolbarActive: Bool

    var body: some View {
        ToolbarActionButton(
            symbol: "xmark",
            help: "Hide Floating Toolbar (\(state.shortcut(for: .toggleToolbar).displayString))",
            isDisabled: false,
            isToolbarActive: isToolbarActive
        ) {
            activeDrawer = .none
            state.setToolbarVisible(false)
        }
    }
}

private struct ToolbarActionButton: View {
    let symbol: String
    let help: String
    var accessibilityLabel: String? = nil
    let isDisabled: Bool
    let isToolbarActive: Bool
    let action: () -> Void

    var body: some View {
        ToolbarHoverButton(isDisabled: isDisabled, hoverEnabled: isToolbarActive, action: action) { isHovered in
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .semibold))
                .frame(width: 32, height: 32)
                .foregroundStyle(isDisabled ? .tertiary : .primary)
                .background {
                    if isHovered {
                        Circle().fill(Color.primary.opacity(0.12))
                    }
                }
                .contentShape(Circle())
        }
        .help(help)
        .toolbarAccessibility(accessibilityLabel ?? help)
    }
}

// MARK: - Morphing Liquid Glass Drawers

private struct ToolbarPenOptionsDrawer: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 10) {
            ToolbarPenColorSwatchesRow(state: state, isToolbarActive: isToolbarActive)

            Divider().frame(height: 18)

            ToolbarPenWidthRow(state: state, isToolbarActive: isToolbarActive)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }
}

private struct ToolbarPenWidthRow: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(PenWidth.allCases) { width in
                ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                    state.penWidth = width
                } label: { isHovered in
                    let isSelectedWidth = (state.penWidth == width)
                    Circle()
                        .fill(isSelectedWidth ? Color.accentColor : .primary.opacity(0.68))
                        .frame(width: width.previewDotDiameter, height: width.previewDotDiameter)
                        .frame(width: 24, height: 24)
                        .background {
                            if isSelectedWidth {
                                Circle().fill(Color.accentColor.opacity(0.20))
                            } else if isHovered {
                                Circle().fill(Color.primary.opacity(0.10))
                            }
                        }
                        .contentShape(Circle())
                }
                .help("\(width.title) Pen (\(width.displayPoints))")
                .toolbarAccessibility("\(width.title) Pen Width", isSelected: state.penWidth == width)
            }
        }
    }
}

/// Tissue-Box–matched Fill sub-toolbar: color presets, checkerboard opacity cycler (25/50/75/100%),
/// gap-closing cycler (Strict / Auto / Wide), and Replace vs Blend overlap toggle.
private struct ToolbarFillOptionsDrawer: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 10) {
            if state.boardMode != .transparent {
                ToolbarBoardSquarePresetRow(state: state, isToolbarActive: isToolbarActive)
            } else {
                ToolbarPenColorSwatchesRow(state: state, isToolbarActive: isToolbarActive)
            }

            Divider().frame(height: 22)

            ToolbarFillControlsRow(state: state, isToolbarActive: isToolbarActive)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }
}

private struct ToolbarFillControlsRow: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 6) {
            // Single checkerboard opacity swatch cycling 25% -> 50% -> 75% -> 100% -> 25%
            ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                state.cycleFillOpacity()
            } label: { isHovered in
                ZStack {
                    FillCheckerboardSwatch()
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(state.activePenSwiftUIColor.opacity(state.fillOpacity))
                }
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            isHovered ? Color.primary.opacity(0.55) : Color.primary.opacity(0.25),
                            lineWidth: 1
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .help("Opacity: \(Int((state.fillOpacity * 100).rounded()))% (click to cycle 25% / 50% / 75% / 100%)")
            .toolbarAccessibility("Fill Opacity \(Int((state.fillOpacity * 100).rounded())) percent")

            // Single icon-only cycle button for Gap Closing: Strict (0) -> Auto (2.5) -> Wide (5)
            ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                state.cycleFillGapTolerance()
            } label: { isHovered in
                Image(systemName: state.fillGapSymbolName)
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 26, height: 26)
                    .foregroundStyle(.primary)
                    .background(
                        isHovered ? Color.primary.opacity(0.14) : Color.primary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .help("Gap Closing: \(state.fillGapLabel) (click to cycle Strict / Auto / Wide)")
            .toolbarAccessibility("Gap Closing \(state.fillGapLabel)")

            // Icon-only toggle between Replace (default, no blending) and Blend
            let isBlend = (state.fillOverlapMode == .blend)
            ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                state.fillOverlapMode = isBlend ? .replace : .blend
            } label: { isHovered in
                Image(systemName: isBlend ? "square.on.square" : "square.filled.on.square")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 26, height: 26)
                    .foregroundStyle(isBlend ? .white : .primary)
                    .background(
                        isBlend
                            ? Color.accentColor
                            : (isHovered ? Color.primary.opacity(0.14) : Color.primary.opacity(0.08)),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .help(
                isBlend
                    ? "Blend Mode: refilling layers colors together (click to switch to Replace)"
                    : "Replace Mode: refilling replaces the existing color (click to switch to Blend)"
            )
            .toolbarAccessibility("Blend Fills", isSelected: isBlend)
        }
    }
}

private struct ToolbarBoardSquarePresetRow: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(state.boardPalette.enumerated()), id: \.element.id) { index, color in
                let isSelected = (state.selectedBoardPaletteIndex == index)
                ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                    state.selectedBoardPaletteIndex = index
                } label: { isHovered in
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(color.swiftUIColor)
                        .frame(width: 20, height: 20)
                        .overlay {
                            SwatchSelectionRing(
                                shape: RoundedRectangle(cornerRadius: 4, style: .continuous),
                                isSelected: isSelected,
                                isHovered: isHovered
                            )
                        }
                        .shadow(color: .black.opacity(0.1), radius: 0.5)
                        .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .help(color.name)
                .toolbarAccessibility("Fill Color \(color.name)", isSelected: isSelected)
            }
        }
    }
}

private struct ToolbarPenColorSwatchesRow: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 6) {
            if state.boardMode == .transparent {
                ForEach(PenColor.allCases) { color in
                    ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                        state.penColor = color
                    } label: { isHovered in
                        Circle()
                            .fill(color.swiftUIColor)
                            .frame(width: 18, height: 18)
                            .overlay {
                                SwatchSelectionRing(shape: Circle(), isSelected: state.penColor == color, isHovered: false)
                            }
                            .frame(width: 24, height: 24)
                            .background {
                                if isHovered {
                                    Circle().fill(Color.primary.opacity(0.10))
                                }
                            }
                            .contentShape(Circle())
                    }
                    .help(color.title)
                    .toolbarAccessibility("Pen Color \(color.title)", isSelected: state.penColor == color)
                }
            } else {
                ForEach(Array(state.boardPalette.enumerated()), id: \.element.id) { index, color in
                    let isSelected = (state.selectedBoardPaletteIndex == index)
                    ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                        state.selectedBoardPaletteIndex = index
                    } label: { isHovered in
                        Circle()
                            .fill(color.swiftUIColor)
                            .frame(width: 18, height: 18)
                            .overlay {
                                SwatchSelectionRing(shape: Circle(), isSelected: isSelected, isHovered: false)
                            }
                            .frame(width: 24, height: 24)
                            .background {
                                if isHovered {
                                    Circle().fill(Color.primary.opacity(0.10))
                                }
                            }
                            .contentShape(Circle())
                    }
                    .help(color.name)
                    .toolbarAccessibility("Board Color \(color.name)", isSelected: isSelected)
                }
            }
        }
    }
}

private struct ToolbarSharpieOptionsDrawer: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 10) {
            if state.boardMode != .transparent {
                ToolbarPenColorSwatchesRow(state: state, isToolbarActive: isToolbarActive)
            } else {
                ToolbarSharpieColorSwatchesRow(state: state, isToolbarActive: isToolbarActive)
            }

            Divider().frame(height: 18)

            ToolbarSharpiePersistenceButton(state: state, isToolbarActive: isToolbarActive)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }
}

private struct ToolbarSharpieColorSwatchesRow: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 6) {
            ForEach(SharpieColor.allCases) { color in
                ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                    state.sharpieColor = color
                } label: { isHovered in
                    Circle()
                        .fill(color.swiftUIColor)
                        .frame(width: 18, height: 18)
                        .overlay {
                            SwatchSelectionRing(shape: Circle(), isSelected: state.sharpieColor == color, isHovered: false)
                        }
                        .frame(width: 24, height: 24)
                        .background {
                            if isHovered {
                                Circle().fill(Color.primary.opacity(0.10))
                            }
                        }
                        .contentShape(Circle())
                }
                .help(color.title)
                .toolbarAccessibility("Sharpie Color \(color.title)", isSelected: state.sharpieColor == color)
            }
        }
    }
}

private struct ToolbarSharpiePersistenceButton: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        ToolbarHoverButton(hoverEnabled: isToolbarActive) {
            state.sharpiePersistent.toggle()
        } label: { isModeHovered in
            HStack(spacing: 5) {
                Image(systemName: state.sharpiePersistent ? "pin.fill" : "timer")
                    .font(.system(size: 11, weight: .semibold))
                Text(state.sharpiePersistent ? "Persistent" : "Auto-Fade")
                    .font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(state.sharpiePersistent ? Color.accentColor : .primary)
            .background {
                Capsule().fill(
                    state.sharpiePersistent
                        ? Color.accentColor.opacity(isModeHovered ? 0.28 : 0.18)
                        : Color.primary.opacity(isModeHovered ? 0.16 : 0.08)
                )
            }
            .contentShape(Capsule())
        }
        .help(state.sharpiePersistent ? "Sharpie stays until erased or cleared (click to switch to Auto-Fade)" : "Sharpie fades automatically (click to switch to Persistent)")
        .toolbarAccessibility(state.sharpiePersistent ? "Sharpie Mode Persistent" : "Sharpie Mode Auto-Fade")
    }
}

private struct ToolbarBoardOptionsDrawer: View {
    @Bindable var state: SessionState
    @Binding var activeDrawer: FloatingToolbarActiveDrawer
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 6) {
            ToolbarBoardModesRow(state: state, activeDrawer: $activeDrawer, isToolbarActive: isToolbarActive)

            Divider().frame(height: 18)

            ToolbarBoardPatternsRow(state: state, isToolbarActive: isToolbarActive)

            if state.boardMode != .transparent {
                ToolbarBoardScenesControls(state: state, isToolbarActive: isToolbarActive)
            }

            if state.hasBoardStrokes {
                ToolbarBoardExportAndClearControls(
                    state: state,
                    activeDrawer: $activeDrawer,
                    isToolbarActive: isToolbarActive
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }
}

private struct ToolbarBoardModesRow: View {
    @Bindable var state: SessionState
    @Binding var activeDrawer: FloatingToolbarActiveDrawer
    let isToolbarActive: Bool

    var body: some View {
        boardOptionButton(
            title: BoardMode.transparent.shortTitle,
            symbol: BoardMode.transparent.symbolName,
            isSelected: state.boardMode == .transparent,
            help: "Transparent (Overlay on Screen)"
        ) {
            state.setBoardMode(.transparent, updatePreference: false)
        }

        boardOptionButton(
            title: "Auto",
            symbol: BoardThemePreference.system.symbolName,
            isSelected: state.boardMode != .transparent && state.boardThemePreference == .system,
            help: "Match System Appearance (Currently \(state.isSystemDarkMode ? "Dark" : "Light"))"
        ) {
            state.setBoardThemePreference(.system, activateBoard: true)
        }

        boardOptionButton(
            title: BoardMode.whiteboard.shortTitle,
            symbol: BoardMode.whiteboard.symbolName,
            isSelected: state.boardMode == .whiteboard && state.boardThemePreference == .light,
            help: BoardMode.whiteboard.title
        ) {
            state.setBoardMode(.whiteboard, updatePreference: true)
        }

        boardOptionButton(
            title: BoardMode.blackboard.shortTitle,
            symbol: BoardMode.blackboard.symbolName,
            isSelected: state.boardMode == .blackboard && state.boardThemePreference == .dark,
            help: BoardMode.blackboard.title
        ) {
            state.setBoardMode(.blackboard, updatePreference: true)
        }
    }

    @ViewBuilder
    private func boardOptionButton(
        title: String,
        symbol: String,
        isSelected: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        ToolbarHoverButton(hoverEnabled: isToolbarActive) {
            action()
            activeDrawer = .none
        } label: { isHovered in
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(isSelected ? Color.accentColor : .primary)
            .background {
                if isSelected {
                    Capsule().fill(Color.accentColor.opacity(isHovered ? 0.30 : 0.22))
                } else if isHovered {
                    Capsule().fill(Color.primary.opacity(0.12))
                }
            }
            .contentShape(Capsule())
        }
        .help(help)
        .toolbarAccessibility(help, isSelected: isSelected)
    }
}

private struct ToolbarBoardPatternsRow: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(BoardPattern.allCases) { pattern in
                ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                    state.boardPattern = pattern
                } label: { isPatHovered in
                    Image(systemName: pattern.symbolName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .foregroundStyle(state.boardPattern == pattern ? Color.accentColor : .primary)
                        .background {
                            if state.boardPattern == pattern {
                                Circle().fill(Color.accentColor.opacity(isPatHovered ? 0.30 : 0.22))
                            } else if isPatHovered {
                                Circle().fill(Color.primary.opacity(0.12))
                            }
                        }
                        .contentShape(Circle())
                }
                .help("Background: \(pattern.title)")
                .toolbarAccessibility("Background \(pattern.title)", isSelected: state.boardPattern == pattern)
            }
        }
    }
}

private struct ToolbarBoardScenesControls: View {
    @Bindable var state: SessionState
    let isToolbarActive: Bool

    var body: some View {
        Divider().frame(height: 18)

        ToolbarHoverButton(hoverEnabled: isToolbarActive) {
            state.captureBoardScene()
        } label: { isHovered in
            HStack(spacing: 4) {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("Scene")
                    .font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background {
                if isHovered {
                    Capsule().fill(Color.primary.opacity(0.12))
                }
            }
            .contentShape(Capsule())
        }
        .help("Capture Scene (\(state.shortcut(for: .captureScene).displayString))")
        .toolbarAccessibility("Capture Scene")

        if !state.boardScenes.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(Array(state.boardScenes.enumerated()), id: \.element.id) { index, scene in
                        ToolbarHoverButton(pressedScale: 0.94, hoverEnabled: isToolbarActive) {
                            state.navigateToBoardScene(id: scene.id)
                        } label: { isHovered in
                            Text("S\(index + 1)")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background {
                                    Capsule().fill(
                                        isHovered
                                            ? Color.accentColor.opacity(0.28)
                                            : Color.primary.opacity(0.10)
                                    )
                                }
                                .contentShape(Capsule())
                        }
                        .help("Jump to \(scene.name) (right-click to delete)")
                        .accessibilityLabel(Text("Jump to \(scene.name)"))
                        .contextMenu {
                            Button("Delete \(scene.name)", role: .destructive) {
                                state.deleteBoardScene(id: scene.id)
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 260)
        }
    }
}

private struct ToolbarBoardExportAndClearControls: View {
    @Bindable var state: SessionState
    @Binding var activeDrawer: FloatingToolbarActiveDrawer
    let isToolbarActive: Bool

    var body: some View {
        Divider().frame(height: 18)

        ToolbarHoverButton(hoverEnabled: isToolbarActive) {
            activeDrawer = .none
            state.saveWhiteboardAsPDF()
        } label: { isHovered in
            HStack(spacing: 4) {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                Text("Save .wb")
                    .font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background {
                if isHovered {
                    Capsule().fill(Color.primary.opacity(0.12))
                }
            }
            .contentShape(Capsule())
        }
        .help("Save Whiteboard (.wb)…")
        .toolbarAccessibility("Save Whiteboard")

        ToolbarHoverButton(hoverEnabled: isToolbarActive) {
            state.clearWhiteboard()
        } label: { isHovered in
            Image(systemName: "trash")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 24)
                .background {
                    if isHovered {
                        Circle().fill(Color.primary.opacity(0.12))
                    }
                }
                .contentShape(Circle())
        }
        .help("Clear Whiteboard")
        .toolbarAccessibility("Clear Whiteboard")
    }
}

/// Isolates per-button hover state so hovering a single toolbar button does not re-evaluate `FloatingToolbarView.body`.
private struct ToolbarHoverButton<Label: View>: View {
    var pressedScale: CGFloat = 0.96
    var isDisabled: Bool = false
    var hoverEnabled: Bool = true
    var action: () -> Void
    @ViewBuilder var label: (_ isHovered: Bool) -> Label

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            label(!isDisabled && isHovered)
        }
        .buttonStyle(ToolbarPressButtonStyle(pressedScale: pressedScale))
        .disabled(isDisabled)
        .onHover { hovering in
            guard hoverEnabled, !isDisabled else {
                if isHovered { isHovered = false }
                return
            }
            isHovered = hovering
        }
        .onChange(of: isDisabled) { _, disabled in
            if disabled && isHovered { isHovered = false }
        }
        .onChange(of: hoverEnabled) { _, enabled in
            if !enabled && isHovered { isHovered = false }
        }
        .onDisappear {
            isHovered = false
        }
    }
}

private struct FillCheckerboardSwatch: View {
    var body: some View {
        Canvas { ctx, size in
            let tile: CGFloat = 5
            let cols = Int(ceil(size.width / tile))
            let rows = Int(ceil(size.height / tile))
            for r in 0..<rows {
                for c in 0..<cols {
                    let isLight = (r + c).isMultiple(of: 2)
                    let rect = CGRect(x: CGFloat(c) * tile, y: CGFloat(r) * tile, width: tile, height: tile)
                    ctx.fill(Path(rect), with: .color(isLight ? Color.white.opacity(0.85) : Color.gray.opacity(0.35)))
                }
            }
        }
    }
}

private struct ToolbarPressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
