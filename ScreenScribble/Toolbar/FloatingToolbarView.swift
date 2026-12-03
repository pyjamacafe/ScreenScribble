import SwiftUI

/// Compact, draggable macOS 27 Liquid Glass floating toolbar for the 6 core controls:
/// Pen, Sharpie, Eraser, Focus, Board Mode (Transparent / Whiteboard / Blackboard), and Clear.
struct FloatingToolbarView: View {
    private enum ActiveDrawer: Equatable {
        case none
        case pen
        case fill
        case sharpie
        case board
    }

    @Bindable var state: SessionState
    var onSizeChange: ((CGSize) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glassNamespace
    @State private var activeDrawer: ActiveDrawer = .none
    @State private var hoveredID: String? = nil

    private var drawerTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .scale(scale: 0.94, anchor: .bottom).combined(with: .opacity)
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 8) {
                switch activeDrawer {
                case .pen where state.activeTool == .pen:
                    penOptionsDrawer
                        .glassEffectID("pen-drawer", in: glassNamespace)
                        .transition(drawerTransition)
                case .fill where state.activeTool == .fill:
                    fillOptionsDrawer
                        .glassEffectID("fill-drawer", in: glassNamespace)
                        .transition(drawerTransition)
                case .sharpie where state.activeTool == .sharpie:
                    sharpieOptionsDrawer
                        .glassEffectID("sharpie-drawer", in: glassNamespace)
                        .transition(drawerTransition)
                case .board:
                    boardOptionsDrawer
                        .glassEffectID("board-drawer", in: glassNamespace)
                        .transition(drawerTransition)
                default:
                    EmptyView()
                }

                mainCapsule
                    .glassEffectID("main-toolbar", in: glassNamespace)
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
    }

    // MARK: - Primary Capsule

    private var visibleTools: [AnnotationTool] {
        if state.boardMode != .transparent {
            return AnnotationTool.allCases.filter { $0 != .focus }
        }
        return AnnotationTool.allCases
    }

    private var mainCapsule: some View {
        HStack(spacing: 4) {
            // Core annotation tools (Focus is hidden on Whiteboard/Blackboard)
            ForEach(visibleTools) { tool in
                toolButton(for: tool)
            }

            Divider()
                .frame(height: 20)
                .padding(.horizontal, 4)

            // 5: Board Mode (Transparent / Whiteboard / Blackboard)
            boardModeButton

            // 6: Clear Canvas
            actionButton(
                id: "action-clear",
                symbol: "trash",
                help: "Clear Canvas (\(state.shortcut(for: .clearCanvas).displayString) or ⌫)",
                isDisabled: !state.hasStrokes
            ) {
                state.clearCanvas()
            }

            Divider()
                .frame(height: 20)
                .padding(.horizontal, 4)

            // Hide Toolbar (keep overlay active)
            actionButton(
                id: "action-hide-toolbar",
                symbol: "xmark",
                help: "Hide Floating Toolbar (\(state.shortcut(for: .toggleToolbar).displayString))",
                isDisabled: false
            ) {
                activeDrawer = .none
                state.setToolbarVisible(false)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    // MARK: - Tool Buttons with Hover Highlight

    private func toolButton(for tool: AnnotationTool) -> some View {
        let hoverKey = "tool-\(tool.id)"
        let isSelected = state.activeTool == tool
        let isHovered = hoveredID == hoverKey
        let accent = toolAccent(for: tool)

        return Button {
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
        } label: {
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
                    Circle()
                        .fill(state.activePenSwiftUIColor)
                        .stroke(.primary.opacity(0.35), lineWidth: 0.75)
                        .frame(width: 8, height: 8)
                        .offset(x: -4, y: -4)
                } else if tool == .sharpie {
                    Circle()
                        .fill(state.activeSharpieSwiftUIColor)
                        .stroke(.primary.opacity(0.35), lineWidth: 0.75)
                        .frame(width: 8, height: 8)
                        .offset(x: -4, y: -4)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(ToolbarPressButtonStyle())
        .onHover { hovering in
            updateHover(hoverKey, isHovering: hovering)
        }
        .help(toolHelpText(for: tool))
    }

    private var boardModeButton: some View {
        let hoverKey = "tool-board"
        let isBoardActive = state.boardMode != .transparent
        let isHovered = hoveredID == hoverKey

        return Button {
            activeDrawer = (activeDrawer == .board) ? .none : .board
        } label: {
            Image(systemName: state.boardMode.symbolName)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 34, height: 32)
                .foregroundStyle(isBoardActive ? .primary : .secondary)
                .background {
                    if isBoardActive {
                        Capsule().fill(Color.accentColor.opacity(isHovered ? 0.30 : 0.20))
                    } else if isHovered {
                        Capsule().fill(Color.primary.opacity(0.12))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(ToolbarPressButtonStyle())
        .onHover { hovering in
            updateHover(hoverKey, isHovering: hovering)
        }
        .help("Board Mode: \(state.boardMode.title) (\(state.shortcut(for: .toggleBoard).displayString))")
    }

    private func actionButton(
        id: String,
        symbol: String,
        help: String,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = !isDisabled && hoveredID == id
        return Button(action: action) {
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
        .buttonStyle(ToolbarPressButtonStyle())
        .disabled(isDisabled)
        .onHover { hovering in
            updateHover(id, isHovering: hovering)
        }
        .help(help)
    }

    // MARK: - Morphing Liquid Glass Drawers

    private var penOptionsDrawer: some View {
        HStack(spacing: 10) {
            colorSwatchesRow

            Divider().frame(height: 18)

            HStack(spacing: 4) {
                ForEach(PenWidth.allCases) { width in
                    let hoverKey = "pen-width-\(width.id)"
                    let isHovered = hoveredID == hoverKey
                    Button {
                        state.penWidth = width
                    } label: {
                        Circle()
                            .fill(state.penWidth == width ? state.activePenSwiftUIColor : .primary.opacity(0.65))
                            .frame(width: width.previewDotDiameter, height: width.previewDotDiameter)
                            .frame(width: 24, height: 24)
                            .background {
                                if state.penWidth == width {
                                    Circle().fill(Color.primary.opacity(0.16))
                                } else if isHovered {
                                    Circle().fill(Color.primary.opacity(0.10))
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                    .onHover { updateHover(hoverKey, isHovering: $0) }
                    .help("\(width.title) Pen (\(width.displayPoints))")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    /// Tissue-Box–matched Fill sub-toolbar: color presets, checkerboard opacity cycler (25/50/75/100%),
    /// gap-closing cycler (Strict / Auto / Wide), and Replace vs Blend overlap toggle.
    private var fillOptionsDrawer: some View {
        HStack(spacing: 10) {
            if state.boardMode != .transparent {
                boardSquarePresetRow
            } else {
                colorSwatchesRow
            }

            Divider().frame(height: 22)

            HStack(spacing: 6) {
                // Single checkerboard opacity swatch cycling 25% -> 50% -> 75% -> 100% -> 25%
                let opacityKey = "fill-opacity-cycle"
                Button {
                    state.cycleFillOpacity()
                } label: {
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
                                hoveredID == opacityKey ? Color.primary.opacity(0.55) : Color.primary.opacity(0.25),
                                lineWidth: 1
                            )
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                .onHover { updateHover(opacityKey, isHovering: $0) }
                .help("Opacity: \(Int((state.fillOpacity * 100).rounded()))% (click to cycle 25% / 50% / 75% / 100%)")

                // Single icon-only cycle button for Gap Closing: Strict (0) -> Auto (2.5) -> Wide (5)
                let gapKey = "fill-gap-cycle"
                Button {
                    state.cycleFillGapTolerance()
                } label: {
                    Image(systemName: state.fillGapSymbolName)
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26)
                        .foregroundStyle(.primary)
                        .background(
                            hoveredID == gapKey ? Color.primary.opacity(0.14) : Color.primary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                .onHover { updateHover(gapKey, isHovering: $0) }
                .help("Gap Closing: \(state.fillGapLabel) (click to cycle Strict / Auto / Wide)")

                // Icon-only toggle between Replace (default, no blending) and Blend
                let overlapKey = "fill-overlap-toggle"
                let isBlend = (state.fillOverlapMode == .blend)
                Button {
                    state.fillOverlapMode = isBlend ? .replace : .blend
                } label: {
                    Image(systemName: isBlend ? "square.on.square" : "square.filled.on.square")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26)
                        .foregroundStyle(isBlend ? .white : .primary)
                        .background(
                            isBlend
                                ? Color.accentColor
                                : (hoveredID == overlapKey ? Color.primary.opacity(0.14) : Color.primary.opacity(0.08)),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                .onHover { updateHover(overlapKey, isHovering: $0) }
                .help(
                    isBlend
                        ? "Blend Mode: refilling layers colors together (click to switch to Replace)"
                        : "Replace Mode: refilling replaces the existing color (click to switch to Blend)"
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var boardSquarePresetRow: some View {
        HStack(spacing: 4) {
            ForEach(Array(state.boardPalette.enumerated()), id: \.element.id) { index, color in
                let hoverKey = "board-fill-color-\(color.id.uuidString)"
                let isHovered = hoveredID == hoverKey
                let isSelected = (state.selectedBoardPaletteIndex == index)
                Button {
                    state.selectedBoardPaletteIndex = index
                } label: {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(color.swiftUIColor)
                        .frame(width: 20, height: 20)
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.primary : Color.primary.opacity(isHovered ? 0.45 : 0.22),
                                    lineWidth: isSelected ? 1.8 : 0.75
                                )
                        }
                        .shadow(color: .black.opacity(0.1), radius: 0.5)
                        .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                .onHover { updateHover(hoverKey, isHovering: $0) }
                .help(color.name)
            }
        }
    }

    private var colorSwatchesRow: some View {
        HStack(spacing: 6) {
            if state.boardMode == .transparent {
                ForEach(PenColor.allCases) { color in
                    let hoverKey = "pen-color-\(color.id)"
                    let isHovered = hoveredID == hoverKey
                    Button {
                        state.penColor = color
                    } label: {
                        Circle()
                            .fill(color.swiftUIColor)
                            .frame(width: 18, height: 18)
                            .overlay {
                                Circle()
                                    .strokeBorder(
                                        state.penColor == color ? Color.primary : Color.primary.opacity(0.22),
                                        lineWidth: state.penColor == color ? 2.2 : 0.75
                                    )
                            }
                            .frame(width: 24, height: 24)
                            .background {
                                if isHovered {
                                    Circle().fill(Color.primary.opacity(0.10))
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                    .onHover { updateHover(hoverKey, isHovering: $0) }
                    .help(color.title)
                }
            } else {
                ForEach(Array(state.boardPalette.enumerated()), id: \.element.id) { index, color in
                    let hoverKey = "board-pen-color-\(color.id.uuidString)"
                    let isHovered = hoveredID == hoverKey
                    let isSelected = (state.selectedBoardPaletteIndex == index)
                    Button {
                        state.selectedBoardPaletteIndex = index
                    } label: {
                        Circle()
                            .fill(color.swiftUIColor)
                            .frame(width: 18, height: 18)
                            .overlay {
                                Circle()
                                    .strokeBorder(
                                        isSelected ? Color.primary : Color.primary.opacity(0.22),
                                        lineWidth: isSelected ? 2.2 : 0.75
                                    )
                            }
                            .frame(width: 24, height: 24)
                            .background {
                                if isHovered {
                                    Circle().fill(Color.primary.opacity(0.10))
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                    .onHover { updateHover(hoverKey, isHovering: $0) }
                    .help(color.name)
                }
            }
        }
    }

    private var sharpieOptionsDrawer: some View {
        HStack(spacing: 10) {
            if state.boardMode != .transparent {
                colorSwatchesRow
            } else {
                HStack(spacing: 6) {
                    ForEach(SharpieColor.allCases) { color in
                        let hoverKey = "sharpie-color-\(color.id)"
                        let isHovered = hoveredID == hoverKey
                        Button {
                            state.sharpieColor = color
                        } label: {
                            Circle()
                                .fill(color.swiftUIColor)
                                .frame(width: 18, height: 18)
                                .overlay {
                                    Circle()
                                        .strokeBorder(
                                            state.sharpieColor == color ? Color.primary : Color.primary.opacity(0.22),
                                            lineWidth: state.sharpieColor == color ? 2.2 : 0.75
                                        )
                                }
                                .frame(width: 24, height: 24)
                                .background {
                                    if isHovered {
                                        Circle().fill(Color.primary.opacity(0.10))
                                    }
                                }
                                .contentShape(Circle())
                        }
                        .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                        .onHover { updateHover(hoverKey, isHovering: $0) }
                        .help(color.title)
                    }
                }
            }

            Divider().frame(height: 18)

            let modeKey = "sharpie-persist-toggle"
            let isModeHovered = hoveredID == modeKey
            Button {
                state.sharpiePersistent.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: state.sharpiePersistent ? "pin.fill" : "timer")
                        .font(.system(size: 11, weight: .semibold))
                    Text(state.sharpiePersistent ? "Persistent" : "Auto-Fade")
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background {
                    Capsule().fill(
                        state.sharpiePersistent
                            ? state.activeSharpieSwiftUIColor.opacity(isModeHovered ? 0.28 : 0.18)
                            : Color.primary.opacity(isModeHovered ? 0.16 : 0.08)
                    )
                }
                .contentShape(Capsule())
            }
            .buttonStyle(ToolbarPressButtonStyle())
            .onHover { updateHover(modeKey, isHovering: $0) }
            .help(state.sharpiePersistent ? "Sharpie stays until erased or cleared (click to switch to Auto-Fade)" : "Sharpie fades automatically (click to switch to Persistent)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var boardOptionsDrawer: some View {
        HStack(spacing: 6) {
            ForEach(BoardMode.allCases) { mode in
                let hoverKey = "board-\(mode.id)"
                let isHovered = hoveredID == hoverKey
                Button {
                    state.setBoardMode(mode)
                    activeDrawer = .none
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode.symbolName)
                            .font(.system(size: 12, weight: .semibold))
                        Text(mode.shortTitle)
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background {
                        if state.boardMode == mode {
                            Capsule().fill(Color.accentColor.opacity(isHovered ? 0.30 : 0.22))
                        } else if isHovered {
                            Capsule().fill(Color.primary.opacity(0.12))
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(ToolbarPressButtonStyle())
                .onHover { updateHover(hoverKey, isHovering: $0) }
            }

            Divider().frame(height: 18)

            HStack(spacing: 4) {
                ForEach(BoardPattern.allCases) { pattern in
                    let patKey = "board-pattern-\(pattern.id)"
                    let isPatHovered = hoveredID == patKey
                    Button {
                        state.boardPattern = pattern
                    } label: {
                        Image(systemName: pattern.symbolName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background {
                                if state.boardPattern == pattern {
                                    Circle().fill(Color.accentColor.opacity(isPatHovered ? 0.30 : 0.22))
                                } else if isPatHovered {
                                    Circle().fill(Color.primary.opacity(0.12))
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                    .onHover { updateHover(patKey, isHovering: $0) }
                    .help("Background: \(pattern.title)")
                }
            }

            if state.boardMode != .transparent {
                Divider().frame(height: 18)

                let captureKey = "board-capture-scene"
                Button {
                    state.captureBoardScene()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Scene")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background {
                        if hoveredID == captureKey {
                            Capsule().fill(Color.primary.opacity(0.12))
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(ToolbarPressButtonStyle())
                .onHover { updateHover(captureKey, isHovering: $0) }
                .help("Capture Scene (\(state.shortcut(for: .captureScene).displayString))")

                if !state.boardScenes.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(Array(state.boardScenes.enumerated()), id: \.element.id) { index, scene in
                            let sceneKey = "board-scene-\(scene.id.uuidString)"
                            Button {
                                state.navigateToBoardScene(id: scene.id)
                            } label: {
                                Text("S\(index + 1)")
                                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 4)
                                    .background {
                                        Capsule().fill(
                                            hoveredID == sceneKey
                                                ? Color.accentColor.opacity(0.28)
                                                : Color.primary.opacity(0.10)
                                        )
                                    }
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(ToolbarPressButtonStyle(pressedScale: 0.94))
                            .onHover { updateHover(sceneKey, isHovering: $0) }
                            .help("Jump to \(scene.name) (right-click to delete)")
                            .contextMenu {
                                Button("Delete \(scene.name)", role: .destructive) {
                                    state.deleteBoardScene(id: scene.id)
                                }
                            }
                        }
                    }
                }
            }

            if state.hasBoardStrokes {
                Divider().frame(height: 18)

                let saveKey = "board-save-wb"
                Button {
                    activeDrawer = .none
                    state.saveWhiteboardAsPDF()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Save .wb")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background {
                        if hoveredID == saveKey {
                            Capsule().fill(Color.primary.opacity(0.12))
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(ToolbarPressButtonStyle())
                .onHover { updateHover(saveKey, isHovering: $0) }
                .help("Save Whiteboard (.wb)…")

                let clearKey = "board-clear"
                Button {
                    state.clearWhiteboard()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26, height: 24)
                        .background {
                            if hoveredID == clearKey {
                                Circle().fill(Color.primary.opacity(0.12))
                            }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(ToolbarPressButtonStyle())
                .onHover { updateHover(clearKey, isHovering: $0) }
                .help("Clear Whiteboard")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    // MARK: - Helpers

    private func updateHover(_ id: String, isHovering: Bool) {
        if isHovering {
            hoveredID = id
        } else if hoveredID == id {
            hoveredID = nil
        }
    }

    private func toolAccent(for tool: AnnotationTool) -> Color {
        switch tool {
        case .pen: return state.activePenSwiftUIColor
        case .sharpie: return state.activeSharpieSwiftUIColor
        case .eraser: return .pink
        case .fill: return state.activePenSwiftUIColor
        case .select: return .accentColor
        case .focus: return .indigo
        }
    }

    private func toolHelpText(for tool: AnnotationTool) -> String {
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
