import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Native macOS 27 Liquid Glass Settings / Preferences window with horizontal icon+text tabs on top.
/// Unloaded completely when closed so idle memory and CPU remain minimal.
struct SettingsView: View {
    private enum SettingsTab: String, CaseIterable, Identifiable {
        case general
        case tools
        case keystrokes
        case camera
        case shortcuts
        case about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: return "General"
            case .tools: return "Tools & Board"
            case .keystrokes: return "Keystrokes"
            case .camera: return "Camera"
            case .shortcuts: return "Shortcuts"
            case .about: return "About"
            }
        }

        var symbolName: String {
            switch self {
            case .general: return "gearshape"
            case .tools: return "paintbrush.pointed"
            case .keystrokes: return "command.square"
            case .camera: return "video.circle"
            case .shortcuts: return "keyboard"
            case .about: return "info.circle"
            }
        }
    }

    @Bindable var state: SessionState
    @Bindable var updateManager: UpdateManager
    @Bindable var keystrokeMonitor: KeystrokeMonitor
    @Bindable var cameraCaptureManager: CameraCaptureManager
    @State private var selectedTab: SettingsTab = .general
    @State private var hoveredTab: SettingsTab? = nil

    var body: some View {
        VStack(spacing: 0) {
            // Horizontal icon + text-on-right Liquid Glass tab bar
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(SettingsTab.allCases) { tab in
                        let isSelected = (selectedTab == tab)
                        let isHovered = (hoveredTab == tab)
                        Button {
                            selectedTab = tab
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tab.symbolName)
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text(tab.title)
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                            .background {
                                if isSelected {
                                    Capsule()
                                        .fill(Color.accentColor.opacity(0.16))
                                } else if isHovered {
                                    Capsule()
                                        .fill(Color.primary.opacity(0.08))
                                }
                            }
                            .contentShape(Capsule())
                        }
                        .buttonStyle(SettingsPressButtonStyle(pressedScale: 0.97))
                        .onHover { hovering in
                            hoveredTab = hovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .glassEffect(.regular, in: Capsule())
            }
            .animation(.easeOut(duration: 0.12), value: hoveredTab)
            .padding(.top, 10)
            .padding(.bottom, 8)

            Divider()

            Group {
                switch selectedTab {
                case .general:
                    GeneralSettingsPane(state: state)
                case .tools:
                    ToolsSettingsPane(state: state)
                case .keystrokes:
                    KeystrokesSettingsPane(state: state, keystrokeMonitor: keystrokeMonitor)
                case .camera:
                    CameraSettingsPane(state: state, cameraCaptureManager: cameraCaptureManager)
                case .shortcuts:
                    ShortcutsSettingsPane(state: state)
                case .about:
                    AboutSettingsPane(updateManager: updateManager)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 650, height: 610)
        .background(SettingsWindowConfigurator())
        .onAppear {
            guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate()
        }
        .onDisappear {
            guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }
}

/// Ensures the Settings window floats cleanly on top while open without stealing focus on re-renders.
private struct SettingsWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            configure(window: view.window, bringToFront: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configure(window: nsView.window, bringToFront: false)
        }
    }

    private func configure(window: NSWindow?, bringToFront: Bool) {
        guard let window else { return }
        if window.level != .floating {
            window.level = .floating
        }
        window.collectionBehavior.insert(.moveToActiveSpace)
        if bringToFront {
            window.makeKeyAndOrderFront(nil)
        }
    }
}

private struct SettingsPressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - General Pane

private struct GeneralSettingsPane: View {
    @Bindable var state: SessionState
    @State private var launchAtLogin: Bool = false
    @State private var logFileSizeText: String = "Empty"
    @State private var copiedLogPath: Bool = false

    var body: some View {
        Form {
            Section("Activation") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Global Toggle Shortcut")
                        Text("Show or hide the annotation overlay from any app or Space.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HotkeyRecorderView(shortcut: $state.globalHotkey)
                }

                Toggle(isOn: $launchAtLogin) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Launch at Login")
                        Text("Keep ScreenScribble ready in the menu bar when you sign in.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: launchAtLogin) { _, newValue in
                    state.launchAtLogin = newValue
                }
            }

            Section("Displays") {
                ForEach(state.connectedDisplays) { display in
                    let isEnabled = state.isDisplayEnabled(display.id)
                    let isDisplayPencilOnly = state.isDisplayPencilOnly(display.id)
                    HStack(spacing: 10) {
                        Toggle(isOn: Binding(
                            get: { isEnabled },
                            set: { state.setDisplayEnabled($0, for: display.id) }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(display.name)
                                Text(display.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if isEnabled {
                            Button {
                                state.setPencilOnly(!isDisplayPencilOnly, for: display.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "applepencil")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text("Pencil Only")
                                        .font(.caption.weight(.medium))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .foregroundStyle(isDisplayPencilOnly || state.pencilOnlyMode ? Color.accentColor : .secondary)
                                .background {
                                    Capsule().fill(
                                        isDisplayPencilOnly || state.pencilOnlyMode
                                            ? Color.accentColor.opacity(0.16)
                                            : Color.primary.opacity(0.07)
                                    )
                                }
                                .contentShape(Capsule())
                            }
                            .buttonStyle(SettingsPressButtonStyle(pressedScale: 0.96))
                            .disabled(state.pencilOnlyMode)
                            .help(
                                state.pencilOnlyMode
                                    ? "All displays are locked to Apple Pencil Only below."
                                    : (isDisplayPencilOnly
                                        ? "This display ignores palm & mouse touches (click to allow mouse/trackpad)."
                                        : "Lock only this display (e.g. Sidecar iPad) to Apple Pencil input.")
                            )
                        }
                    }
                }

                Text("Unchecked displays are completely excluded. Toggle \"Pencil Only\" on a Sidecar iPad to ignore resting palms forever while keeping Mac trackpad drawing active on other screens.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Canvas & Toolbar") {
                Toggle(isOn: $state.autoClearOnHide) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-Clear on Hide")
                        Text(
                            state.autoClearOnHide
                                ? "Drawings clear automatically whenever the overlay is hidden."
                                : "Drawings are retained across hide/show until you click Clear."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: $state.pencilOnlyMode) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple Pencil / Stylus Only (All Displays)")
                        Text(
                            state.pencilOnlyMode
                                ? "All displays strictly accept Apple Pencil / stylus strokes; mouse & trackpad clicks are ignored."
                                : "Automatic Sticky Pencil Lock stays engaged per-display after Pencil use (even when lifted outside hover) until you glide your Mac mouse/trackpad."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: Binding(
                    get: { state.isToolbarVisible },
                    set: { state.setToolbarVisible($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show Floating Toolbar")
                        Text("Off by default on activation. Toggle anytime with \(state.shortcut(for: .toggleToolbar).displayString) or the menu bar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Debug Mode") {
                Toggle(isOn: $state.diagnosticLoggingEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Debug Mode")
                        Text(
                            state.diagnosticLoggingEnabled
                                ? "Recording pointer, stylus, touch, focus, and overlay events locally to ~/ScreenScribble-diagnostics.log."
                                : "Off by default (zero overhead). Enable to capture input & overlay events for troubleshooting issues like Sidecar touch."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: state.diagnosticLoggingEnabled) { _, _ in
                    logFileSizeText = DiagnosticLogger.shared.currentLogFileSizeString
                }

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Log File: \(logFileSizeText)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(DiagnosticLogger.shared.logFileURL.path)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()

                    Button("Reveal Log") {
                        DiagnosticLogger.shared.revealLogInFinder()
                    }
                    .buttonStyle(.bordered)

                    Button(copiedLogPath ? "Copied" : "Copy Path") {
                        DiagnosticLogger.shared.copyLogPathToPasteboard()
                        copiedLogPath = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedLogPath = false
                        }
                    }
                    .buttonStyle(.bordered)

                    Button("Clear") {
                        DiagnosticLogger.shared.clearLog()
                        logFileSizeText = DiagnosticLogger.shared.currentLogFileSizeString
                    }
                    .buttonStyle(.bordered)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Report an Issue")
                            Text("Tip: Turn on **Debug Mode**, reproduce the problem, then click **Reveal Log** and attach `~/ScreenScribble-diagnostics.log` to your GitHub issue.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button("New GitHub Issue…") {
                            openNewGitHubIssue()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            launchAtLogin = state.launchAtLogin
            state.refreshConnectedDisplays()
            logFileSizeText = DiagnosticLogger.shared.currentLogFileSizeString
        }
    }

    private func openNewGitHubIssue() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let body = """
        **Describe the issue**
        <!-- What happened and what did you expect? -->

        **Steps to reproduce**
        1. 
        2. 

        **Environment**
        - ScreenScribble: v\(version) (build \(build))
        - macOS: \(osVersion)

        **Debug Log**
        <!-- Please attach ~/ScreenScribble-diagnostics.log (enable "Debug Mode" in Settings -> General -> Debug Mode, reproduce the issue, then click Reveal Log). -->
        """

        var components = URLComponents(string: "https://github.com/pyjamacafe/ScreenScribble/issues/new")
        components?.queryItems = [
            URLQueryItem(name: "body", value: body)
        ]
        if let url = components?.url {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Tools & Board Pane

private struct ToolsSettingsPane: View {
    @Bindable var state: SessionState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringStrokePreview = false

    var body: some View {
        Form {
            Section("Pen") {
                HStack {
                    Text("Default Color")
                    Spacer()
                    HStack(spacing: 8) {
                        ForEach(PenColor.allCases) { color in
                            Button {
                                state.penColor = color
                            } label: {
                                Circle()
                                    .fill(color.swiftUIColor)
                                    .frame(width: 20, height: 20)
                                    .overlay {
                                        Circle()
                                            .strokeBorder(
                                                state.penColor == color ? Color.primary : Color.primary.opacity(0.22),
                                                lineWidth: state.penColor == color ? 2.2 : 0.75
                                            )
                                    }
                            }
                            .buttonStyle(SettingsPressButtonStyle(pressedScale: 0.92))
                            .help(color.title)
                        }
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Stroke Width")
                        Text("\(state.penWidth.title) (\(state.penWidth.displayPoints))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        let cycleWidth = {
                            let all = PenWidth.allCases
                            if let idx = all.firstIndex(of: state.penWidth) {
                                state.penWidth = all[(idx + 1) % all.count]
                            }
                        }
                        if reduceMotion {
                            cycleWidth()
                        } else {
                            withAnimation(.snappy(duration: 0.16)) {
                                cycleWidth()
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Capsule()
                                .fill(state.penColor.swiftUIColor)
                                .frame(width: 112, height: state.penWidth.points)
                                .frame(height: 16)

                            HStack(spacing: 3) {
                                ForEach(PenWidth.allCases) { width in
                                    Circle()
                                        .fill(state.penWidth == width ? Color.primary : Color.primary.opacity(0.25))
                                        .frame(width: 4.5, height: 4.5)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background {
                            if isHoveringStrokePreview {
                                Capsule().fill(Color.primary.opacity(0.08))
                            }
                        }
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(SettingsPressButtonStyle(pressedScale: 0.97))
                    .onHover { isHoveringStrokePreview = $0 }
                    .animation(.easeOut(duration: 0.12), value: isHoveringStrokePreview)
                    .help("Click to cycle thickness: Fine → Medium → Bold")
                }
            }

            Section("Flood Fill") {
                HStack {
                    Text("Fill Opacity")
                    Slider(value: $state.fillOpacity, in: 0.15...1.0, step: 0.05)
                    Text("\(Int((state.fillOpacity * 100).rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }

                Text("Click inside any closed stroke with the Fill tool to color it. You can also adjust opacity from the floating toolbar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Sharpie") {
                Toggle(isOn: $state.sharpiePersistent) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Persistent Strokes")
                        Text(
                            state.sharpiePersistent
                                ? "Sharpie strokes remain on screen and can be selectively removed with the Eraser."
                                : "Sharpie strokes smoothly fade away after the timeout below."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text("Glow Color")
                    Spacer()
                    HStack(spacing: 8) {
                        ForEach(SharpieColor.allCases) { color in
                            Button {
                                state.sharpieColor = color
                            } label: {
                                Circle()
                                    .fill(color.swiftUIColor)
                                    .frame(width: 20, height: 20)
                                    .shadow(color: color.swiftUIColor.opacity(0.55), radius: 3)
                                    .overlay {
                                        Circle()
                                            .strokeBorder(
                                                state.sharpieColor == color ? Color.primary : Color.primary.opacity(0.22),
                                                lineWidth: state.sharpieColor == color ? 2.2 : 0.75
                                            )
                                    }
                            }
                            .buttonStyle(SettingsPressButtonStyle(pressedScale: 0.92))
                            .help(color.title)
                        }
                    }
                }

                if !state.sharpiePersistent {
                    HStack {
                        Text("Fade Timeout")
                        Slider(value: $state.sharpieFadeDuration, in: 0.4...3.0, step: 0.1)
                        Text("\(state.sharpieFadeDuration, specifier: "%.1f")s")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }

            Section("Focus Spotlight") {
                HStack {
                    Text("Circle Radius")
                    Slider(
                        value: Binding(
                            get: { Double(state.focusRadius) },
                            set: { state.focusRadius = CGFloat($0) }
                        ),
                        in: Double(SessionState.focusRadiusRange.lowerBound)...Double(SessionState.focusRadiusRange.upperBound),
                        step: 5
                    )
                    Text("\(Int(state.focusRadius)) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                }

                HStack {
                    Text("Dim Outside")
                    Slider(value: $state.focusDimOpacity, in: 0.25...0.85, step: 0.05)
                    Text("\(Int(state.focusDimOpacity * 100))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }

                Text("Borderless soft spotlight. Scroll or press [ / ] while Focus is active to resize live.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Board") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Default Board Backdrop")
                        Text(state.preferredBoardStyle == .whiteboard ? "Whiteboard (Light)" : "Blackboard (Dark)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        ForEach([BoardMode.whiteboard, BoardMode.blackboard], id: \.self) { mode in
                            let isSelected = state.preferredBoardStyle == mode
                            Button {
                                state.preferredBoardStyle = mode
                            } label: {
                                Circle()
                                    .fill(mode == .whiteboard ? Color.white : Color(red: 0.10, green: 0.11, blue: 0.13))
                                    .frame(width: 22, height: 22)
                                    .overlay {
                                        Circle()
                                            .strokeBorder(
                                                isSelected ? Color.accentColor : Color.primary.opacity(0.28),
                                                lineWidth: isSelected ? 2.4 : 0.9
                                            )
                                    }
                            }
                            .buttonStyle(SettingsPressButtonStyle(pressedScale: 0.92))
                            .help(mode == .whiteboard ? "Whiteboard (Light)" : "Blackboard (Dark)")
                        }
                    }
                }

                Picker("Background Pattern", selection: $state.boardPattern) {
                    ForEach(BoardPattern.allCases) { pattern in
                        Text(pattern.title).tag(pattern)
                    }
                }
                .pickerStyle(.segmented)

                Toggle(isOn: $state.whiteboardAutoSaveEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-Save Whiteboards (.wb)")
                        Text("Automatically preserves every whiteboard session as a Tissue Box .wb file with no prompts.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Whiteboards Folder")
                        Text(state.resolvedWhiteboardSaveDirectoryURL.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.title = "Choose Whiteboards Auto-Save Folder"
                        panel.prompt = "Select Folder"
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.canCreateDirectories = true
                        panel.allowsMultipleSelection = false
                        panel.directoryURL = state.resolvedWhiteboardSaveDirectoryURL
                        if panel.runModal() == .OK, let url = panel.url {
                            state.whiteboardSaveDirectoryPath = url.path
                        }
                    }
                    .buttonStyle(.bordered)

                    Button("Reveal") {
                        let dir = state.resolvedWhiteboardSaveDirectoryURL
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(dir)
                    }
                    .buttonStyle(.bordered)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Whiteboard Pen Palette")
                            Text("Separate customizable colors used on Whiteboard and Blackboard (keys 1–\(state.boardPalette.count)).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Reset") {
                            state.resetBoardPalette()
                        }
                        .controlSize(.small)
                    }

                    HStack(spacing: 8) {
                        ForEach(Array(state.boardPalette.enumerated()), id: \.element.id) { index, entry in
                            VStack(spacing: 3) {
                                ColorPicker(
                                    "",
                                    selection: Binding(
                                        get: { entry.swiftUIColor },
                                        set: { state.updateBoardPaletteColor(at: index, color: $0) }
                                    ),
                                    supportsOpacity: false
                                )
                                .labelsHidden()
                                .frame(width: 28, height: 24)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(
                                            state.selectedBoardPaletteIndex == index ? Color.accentColor : Color.clear,
                                            lineWidth: 2
                                        )
                                }
                                .onTapGesture {
                                    state.selectedBoardPaletteIndex = index
                                }

                                if state.boardPalette.count > 1 {
                                    Button {
                                        state.removeBoardPaletteColor(at: index)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove color")
                                }
                            }
                        }

                        if state.boardPalette.count < 9 {
                            Button {
                                state.addBoardPaletteColor()
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Add custom color to Whiteboard palette")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Keystrokes Pane

private struct KeystrokesSettingsPane: View {
    @Bindable var state: SessionState
    @Bindable var keystrokeMonitor: KeystrokeMonitor
    @State private var isResettingPermissions = false
    @State private var didCopyResetCommand = false

    private let previewTokens = ["⌘⇧P", "g", "↩"]

    var body: some View {
        Form {
            Section("Keystroke Display") {
                Toggle(isOn: $state.showKeystrokes) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show Keystrokes on Screen")
                        Text("Works independently of the drawing overlay. Toggle globally with \(state.shortcut(for: .toggleKeystrokes).displayString).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Global Keystroke Permission")
                            Text(
                                keystrokeMonitor.hasPermission
                                    ? "Granted — displaying keystrokes across all apps even when annotations are off. Password fields are automatically excluded."
                                    : "Enable ScreenScribble in Device Control & Data Access (Accessibility) to display keystrokes while using other apps."
                            )
                            .font(.caption)
                            .foregroundStyle(keystrokeMonitor.hasPermission ? Color.green : Color.orange)
                        }
                        Spacer()
                        if keystrokeMonitor.hasPermission {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                        }
                    }

                    if !keystrokeMonitor.hasPermission {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("1. Open **Device Control & Data Access…**.\n2. After an update, stale entries are cleared automatically — if toggling still does nothing, click **Reset Stale Permissions** below so macOS registers the new version.\n3. Toggle **ScreenScribble** ON, then click **Restart App**.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 8) {
                                Button("Device Control & Data Access…") {
                                    keystrokeMonitor.openAccessibilitySettings()
                                }
                                .buttonStyle(.borderedProminent)

                                Button("Reveal App") {
                                    keystrokeMonitor.revealAppInFinder()
                                }
                                .buttonStyle(.bordered)

                                Button("Restart App") {
                                    AppRelauncher.relaunch()
                                }
                                .buttonStyle(.bordered)
                            }

                            HStack(spacing: 10) {
                                Button(isResettingPermissions ? "Resetting…" : "Reset Stale Permissions") {
                                    isResettingPermissions = true
                                    Task {
                                        await keystrokeMonitor.resetStalePermissionsAndRePrompt()
                                        isResettingPermissions = false
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isResettingPermissions)
                                .help("Removes stale macOS TCC entries from previous versions and registers the current build.")

                                Button(didCopyResetCommand ? "Copied Command" : "Copy Terminal Reset Command") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(KeystrokeMonitor.tccResetTerminalCommand(), forType: .string)
                                    didCopyResetCommand = true
                                    Task { @MainActor in
                                        try? await Task.sleep(for: .seconds(1.8))
                                        didCopyResetCommand = false
                                    }
                                }
                                .buttonStyle(.link)
                                .font(.caption2)
                            }
                        }
                    }
                }
            }

            Section("Appearance & Retention") {
                Stepper(value: $state.keystrokeMaxCount, in: 1...10) {
                    HStack {
                        Text("Retained Keystrokes")
                        Spacer()
                        Text("\(state.keystrokeMaxCount)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text("Retention Duration")
                    Slider(value: $state.keystrokeDuration, in: 0.5...5.0, step: 0.1)
                    Text("\(state.keystrokeDuration, specifier: "%.1f")s")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }

                Picker("Screen Position", selection: $state.keystrokePosition) {
                    ForEach(KeystrokePosition.allCases) { pos in
                        Text(pos.title).tag(pos)
                    }
                }
            }

            Section("Ignored Applications") {
                if state.keystrokeIgnoredApps.isEmpty {
                    Text("No ignored applications. Password fields are always excluded automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(state.keystrokeIgnoredApps) { app in
                        HStack(spacing: 10) {
                            Image(nsImage: iconForIgnoredApp(app))
                                .resizable()
                                .frame(width: 20, height: 20)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(app.name)
                                Text(app.bundleIdentifier)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button {
                                state.removeIgnoredKeystrokeApp(bundleIdentifier: app.bundleIdentifier)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Stop ignoring \(app.name)")
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button("Add Application…") {
                        presentAddApplicationPanel()
                    }
                    .buttonStyle(.bordered)

                    let runningApps = availableRunningAppsToIgnore()
                    Menu("Add Running App") {
                        if runningApps.isEmpty {
                            Text("All running apps are already ignored")
                        } else {
                            ForEach(runningApps) { app in
                                Button(app.name) {
                                    state.addIgnoredKeystrokeApp(app)
                                }
                            }
                        }
                    }
                    .fixedSize()

                    Spacer()

                    if !state.keystrokeIgnoredApps.isEmpty {
                        Button("Clear All") {
                            state.clearIgnoredKeystrokeApps()
                        }
                        .controlSize(.small)
                    }
                }

                Text("Keystrokes typed while any listed app is active will not be displayed on screen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Live Preview") {
                HStack {
                    Spacer()
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 6) {
                            ForEach(previewTokens.prefix(state.keystrokeMaxCount), id: \.self) { token in
                                previewPill(token)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            keystrokeMonitor.refreshPermissionStatus()
        }
        .task {
            // While this Settings tab is open and awaiting permission, re-check every 1.5s
            // so the badge flips to granted automatically (cancelled on disappear -> 0% idle CPU).
            while !Task.isCancelled && !keystrokeMonitor.hasPermission {
                try? await Task.sleep(for: .seconds(1.5))
                keystrokeMonitor.refreshPermissionStatus()
            }
        }
    }

    private func previewPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .monospaced()
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .glassEffect(.regular, in: Capsule())
    }

    private func iconForIgnoredApp(_ app: IgnoredKeystrokeApp) -> NSImage {
        if let path = app.bundlePath, FileManager.default.fileExists(atPath: path) {
            return NSWorkspace.shared.icon(forFile: path)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleIdentifier) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSWorkspace.shared.icon(for: .applicationBundle)
    }

    private func availableRunningAppsToIgnore() -> [IgnoredKeystrokeApp] {
        let ignored = state.ignoredKeystrokeBundleIDs
        let ownBundleID = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> IgnoredKeystrokeApp? in
                guard let bundleID = app.bundleIdentifier,
                      bundleID != ownBundleID,
                      !ignored.contains(bundleID),
                      seen.insert(bundleID).inserted else {
                    return nil
                }
                let name = app.localizedName ?? bundleID
                return IgnoredKeystrokeApp(
                    bundleIdentifier: bundleID,
                    name: name,
                    bundlePath: app.bundleURL?.path
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func presentAddApplicationPanel() {
        let panel = NSOpenPanel()
        panel.title = "Choose Applications to Ignore"
        panel.prompt = "Ignore"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)

        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let bundle = Bundle(url: url),
                  let bundleID = bundle.bundleIdentifier else { continue }
            let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            state.addIgnoredKeystrokeApp(
                IgnoredKeystrokeApp(
                    bundleIdentifier: bundleID,
                    name: displayName,
                    bundlePath: url.path
                )
            )
        }
    }
}

// MARK: - Camera Pane

private struct CameraSettingsPane: View {
    @Bindable var state: SessionState
    @Bindable var cameraCaptureManager: CameraCaptureManager

    private var activeEditingID: String {
        if !state.editingCameraID.isEmpty,
           cameraCaptureManager.availableDevices.contains(where: { $0.id == state.editingCameraID }) {
            return state.editingCameraID
        }
        if let firstEnabled = state.enabledCameraIDs.first(where: { id in
            cameraCaptureManager.availableDevices.contains(where: { $0.id == id })
        }) {
            return firstEnabled
        }
        return cameraCaptureManager.availableDevices.first?.id ?? SessionState.defaultCameraProfileKey
    }

    private var activeEditingProfile: CameraDeviceProfile {
        state.profile(for: activeEditingID)
    }

    private var editingCameraDisplayName: String {
        cameraCaptureManager.availableDevices.first(where: { $0.id == activeEditingID })?.name ?? "Default Camera"
    }

    @State private var selectedOrientation: CameraOrientation = .landscape

    private var activeOrientation: CameraOrientation {
        if activeEditingProfile.aspectRatio == .ratio1x1 {
            return selectedOrientation
        }
        return activeEditingProfile.aspectRatio.orientation
    }

    private func updateEditingProfile(_ mutate: (inout CameraDeviceProfile) -> Void) {
        let id = activeEditingID
        var updated = state.profile(for: id)
        mutate(&updated)
        state.setProfile(updated, for: id)
    }

    var body: some View {
        Form {
            Section("Floating Camera Overlays") {
                Toggle(isOn: $state.showCameraOverlay) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show Camera Overlays")
                        Text("Float one or more live cameras above annotations. Toggle globally with \(state.shortcut(for: .toggleCamera).displayString).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Camera Access")
                        if cameraCaptureManager.hasPermission {
                            Text("Granted — cameras shut off completely when hidden (0% idle CPU).")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else if cameraCaptureManager.isPermissionDenied {
                            Text("Denied — enable ScreenScribble in System Settings → Privacy & Security → Camera.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else {
                            Text("Prompted only when you enable Camera Overlays.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if cameraCaptureManager.hasPermission {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    } else if cameraCaptureManager.isPermissionDenied {
                        Button("Open Camera Settings…") {
                            cameraCaptureManager.openCameraPrivacySettings()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Grant Access") {
                            Task {
                                _ = await cameraCaptureManager.requestAccessIfNeeded()
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                if let error = cameraCaptureManager.lastErrorMessage, state.showCameraOverlay {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("macOS Video Effects")
                        Text("Portrait, Studio Light, and Background Replacement in macOS Control Center (applies app-wide across active cameras).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open Video Effects…") {
                        cameraCaptureManager.openSystemVideoEffects()
                    }
                    .buttonStyle(.bordered)
                    .disabled(!state.showCameraOverlay)
                }
            }

            Section("Active Cameras (Multi-Select)") {
                if cameraCaptureManager.availableDevices.isEmpty {
                    Text("No cameras detected. Connect a webcam or iPhone (Continuity Camera) to configure it here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(cameraCaptureManager.availableDevices) { device in
                        let isEnabled = state.isCameraEnabled(device.id)
                        let isSelectedForEdit = (activeEditingID == device.id)
                        let deviceProfile = state.profile(for: device.id)

                        HStack(spacing: 10) {
                            Toggle(isOn: Binding(
                                get: { isEnabled },
                                set: { enabled in
                                    state.setCameraEnabled(enabled, for: device.id)
                                    if enabled {
                                        state.editingCameraID = device.id
                                    }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(device.name)
                                            .fontWeight(isSelectedForEdit ? .semibold : .regular)
                                        if device.isExternal {
                                            Text("External")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.primary.opacity(0.08), in: Capsule())
                                        }
                                    }
                                    Text("\(deviceProfile.aspectRatio.title) · \(deviceProfile.shape.title) · \(deviceProfile.edgeStyle.title) · \(deviceProfile.customOrigin == nil ? deviceProfile.position.title : "Custom")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            Button(isSelectedForEdit ? "Editing" : "Configure") {
                                state.editingCameraID = device.id
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(isSelectedForEdit ? .accentColor : nil)
                        }
                    }

                    Text("Check multiple cameras to display them simultaneously. Click **Configure** on any camera to customize its individual settings below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Framing & Shape — \(editingCameraDisplayName)") {
                Picker("Orientation", selection: Binding(
                    get: { activeOrientation },
                    set: { newOrientation in
                        selectedOrientation = newOrientation
                        updateEditingProfile { profile in
                            profile.aspectRatio = profile.aspectRatio.flipped(to: newOrientation)
                        }
                    }
                )) {
                    ForEach(CameraOrientation.allCases) { orientation in
                        Text(orientation.title).tag(orientation)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(activeEditingProfile.shape == .circle)

                Picker("Aspect Ratio", selection: Binding(
                    get: { activeEditingProfile.aspectRatio },
                    set: { newValue in
                        if newValue != .ratio1x1 {
                            selectedOrientation = newValue.orientation
                        }
                        updateEditingProfile { $0.aspectRatio = newValue }
                    }
                )) {
                    ForEach(CameraAspectRatio.cases(for: activeOrientation)) { ratio in
                        Text(ratio.title).tag(ratio)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(activeEditingProfile.shape == .circle)

                Picker("Shape", selection: Binding(
                    get: { activeEditingProfile.shape },
                    set: { newValue in updateEditingProfile { $0.shape = newValue } }
                )) {
                    ForEach(CameraShape.allCases) { shape in
                        Text(shape.title).tag(shape)
                    }
                }
                .pickerStyle(.segmented)

                HStack {
                    Text("Overlay Width")
                    Slider(
                        value: Binding(
                            get: { Double(activeEditingProfile.width) },
                            set: { newValue in updateEditingProfile { $0.width = CGFloat(newValue) } }
                        ),
                        in: Double(CameraDeviceProfile.widthRange.lowerBound)...Double(CameraDeviceProfile.widthRange.upperBound),
                        step: 4
                    )
                    Text("\(Int(activeEditingProfile.width.rounded())) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                }

                HStack {
                    Text("Digital Zoom")
                    Slider(
                        value: Binding(
                            get: { activeEditingProfile.zoom },
                            set: { newValue in updateEditingProfile { $0.zoom = newValue } }
                        ),
                        in: CameraDeviceProfile.zoomRange,
                        step: 0.05
                    )
                    Text("\(activeEditingProfile.zoom, specifier: "%.2f")×")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                }

                Toggle("Mirror Horizontally", isOn: Binding(
                    get: { activeEditingProfile.isMirrored },
                    set: { newValue in updateEditingProfile { $0.isMirrored = newValue } }
                ))

                HStack {
                    Text("All settings below apply only to \(editingCameraDisplayName).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset Camera Preset") {
                        state.resetProfile(for: activeEditingID)
                    }
                    .controlSize(.small)
                }
            }

            Section("Background & Edge Style — \(editingCameraDisplayName)") {
                Picker("Person Segmentation", selection: Binding(
                    get: { activeEditingProfile.backgroundMode },
                    set: { newValue in updateEditingProfile { $0.backgroundMode = newValue } }
                )) {
                    ForEach(CameraBackgroundMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(activeEditingProfile.backgroundMode.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Edge Style", selection: Binding(
                    get: { activeEditingProfile.edgeStyle },
                    set: { newValue in updateEditingProfile { $0.edgeStyle = newValue } }
                )) {
                    ForEach(CameraEdgeStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Text(activeEditingProfile.edgeStyle.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if activeEditingProfile.edgeStyle == .feathered {
                    HStack {
                        Text("Edge Softness")
                        Slider(
                            value: Binding(
                                get: { activeEditingProfile.edgeFeatherAmount },
                                set: { newValue in updateEditingProfile { $0.edgeFeatherAmount = newValue } }
                            ),
                            in: CameraDeviceProfile.edgeFeatherRange,
                            step: 0.01
                        )
                        Text("\(Int((activeEditingProfile.edgeFeatherAmount * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }

                if activeEditingProfile.shape == .roundedRect {
                    HStack {
                        Text("Corner Radius")
                        Slider(
                            value: Binding(
                                get: { Double(activeEditingProfile.cornerRadius) },
                                set: { newValue in updateEditingProfile { $0.cornerRadius = CGFloat(newValue) } }
                            ),
                            in: Double(CameraDeviceProfile.cornerRadiusRange.lowerBound)...Double(CameraDeviceProfile.cornerRadiusRange.upperBound),
                            step: 2
                        )
                        Text("\(Int(activeEditingProfile.cornerRadius.rounded())) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }

                if activeEditingProfile.edgeStyle == .clean && activeEditingProfile.backgroundMode != .transparentCutout {
                    HStack {
                        Text("Border Width")
                        Slider(
                            value: Binding(
                                get: { Double(activeEditingProfile.borderWidth) },
                                set: { newValue in updateEditingProfile { $0.borderWidth = CGFloat(newValue) } }
                            ),
                            in: Double(CameraDeviceProfile.borderWidthRange.lowerBound)...Double(CameraDeviceProfile.borderWidthRange.upperBound),
                            step: 0.5
                        )
                        Text("\(activeEditingProfile.borderWidth, specifier: "%.1f") pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }
            }

            Section("Position & Cursor Hover — \(editingCameraDisplayName)") {
                HStack {
                    Picker("Smart Position", selection: Binding(
                        get: { activeEditingProfile.position },
                        set: { state.snapCamera(activeEditingID, to: $0) }
                    )) {
                        ForEach(CameraSmartPosition.allCases) { pos in
                            Text(pos.title).tag(pos)
                        }
                    }

                    Button("Cycle Corner") {
                        state.cycleCameraPosition(for: activeEditingID)
                    }
                    .buttonStyle(.bordered)
                }

                Text("Hold **⌥ Option** to drag or right-click any camera overlay (cameras stay click-through otherwise so you can draw and click behind them). Cycle all active camera corners globally with \(state.shortcut(for: .cycleCameraPosition).displayString).")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Cursor Hover", selection: Binding(
                    get: { activeEditingProfile.hoverBehavior },
                    set: { newValue in updateEditingProfile { $0.hoverBehavior = newValue } }
                )) {
                    ForEach(CameraHoverBehavior.allCases) { behavior in
                        Text(behavior.title).tag(behavior)
                    }
                }
                .pickerStyle(.segmented)

                Text(activeEditingProfile.hoverBehavior.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if activeEditingProfile.hoverBehavior != .off {
                    HStack {
                        Text("Hover Opacity")
                        Slider(
                            value: Binding(
                                get: { activeEditingProfile.hoverOpacity },
                                set: { newValue in updateEditingProfile { $0.hoverOpacity = newValue } }
                            ),
                            in: CameraDeviceProfile.hoverOpacityRange,
                            step: 0.01
                        )
                        Text("\(Int((activeEditingProfile.hoverOpacity * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            cameraCaptureManager.refreshAuthorizationStatus()
            cameraCaptureManager.refreshDevices()
            if state.editingCameraID.isEmpty, let first = cameraCaptureManager.availableDevices.first {
                state.editingCameraID = first.id
            }
        }
    }
}

// MARK: - Shortcuts Pane

private struct ShortcutsSettingsPane: View {
    @Bindable var state: SessionState

    private let appActions: [ShortcutAction] = [
        .toggleOverlay,
        .toggleKeystrokes,
        .toggleCamera,
        .cycleCameraPosition,
        .openSettings,
        .quit
    ]
    private let toolActions: [ShortcutAction] = [
        .pen, .sharpie, .fill, .eraser, .select, .focus,
        .toggleBoard, .cycleBoardPattern, .captureScene, .toggleToolbar, .clearCanvas
    ]

    private var duplicateShortcuts: Set<KeyShortcut> {
        var seen = Set<KeyShortcut>()
        var duplicates = Set<KeyShortcut>()
        for action in ShortcutAction.allCases {
            let s = state.shortcut(for: action)
            if !seen.insert(s).inserted {
                duplicates.insert(s)
            }
        }
        return duplicates
    }

    var body: some View {
        Form {
            Section("Global & App") {
                ForEach(appActions) { action in
                    shortcutEditorRow(for: action)
                }
            }

            Section("Tools & Canvas") {
                ForEach(toolActions) { action in
                    shortcutEditorRow(for: action)
                }
            }

            Section("Built-In Controls") {
                readOnlyRow(action: "Select Pen Color (1–5) / Sharpie Color (1–4)", keys: "1 – 5")
                readOnlyRow(action: "Increase / Decrease Pen Width", keys: "+ / -")
                readOnlyRow(action: "Clear Canvas (Alternate)", keys: "⌫ / ⌦")
                readOnlyRow(action: "Resize Focus Circle", keys: "Scroll or [ / ]")
                readOnlyRow(action: "Previous / Next Whiteboard Scene", keys: ", / .")
                readOnlyRow(action: "Undo / Redo", keys: "⌘Z / ⌘⇧Z")
                readOnlyRow(action: "Hide Overlay", keys: "Esc")
            }

            if state.hasCustomShortcuts {
                Section {
                    HStack {
                        Spacer()
                        Button("Reset All Shortcuts to Defaults") {
                            state.resetAllShortcuts()
                        }
                        Spacer()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func shortcutEditorRow(for action: ShortcutAction) -> some View {
        let current = state.shortcut(for: action)
        let isDuplicate = duplicateShortcuts.contains(current)

        return HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(action.title)
                if isDuplicate {
                    Text("Conflicts with another shortcut")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            HotkeyRecorderView(
                shortcut: Binding(
                    get: { state.shortcut(for: action) },
                    set: { state.setShortcut($0, for: action) }
                ),
                defaultShortcut: action.defaultShortcut,
                requiresModifier: action.requiresModifier
            )
        }
    }

    private func readOnlyRow(action: String, keys: String) -> some View {
        HStack {
            Text(action)
            Spacer()
            Text(keys)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospaced()
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .glassEffect(.regular, in: Capsule())
        }
    }
}

// MARK: - About Pane

private struct AboutSettingsPane: View {
    @Bindable var updateManager: UpdateManager
    private let repositoryURL = URL(string: "https://github.com/pyjamacafe/ScreenScribble")!

    var body: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 72, height: 72)

                    VStack(spacing: 4) {
                        Text("ScreenScribble")
                            .font(.title2.weight(.bold))

                        Text("Version v\(updateManager.currentVersionString) (build \(updateManager.currentBuildString))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    Text("A lightweight, zero-idle-CPU macOS screen annotation, spotlight focus, and live keystroke overlay built with SwiftUI, AppKit, and Core Animation.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }

            Section("Updates") {
                Toggle("Check for Updates Automatically", isOn: $updateManager.checkAutomatically)

                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Software Updates")
                        updateStatusLabel
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    if updateManager.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    }

                    if let release = updateManager.availableRelease {
                        Button("View") {
                            updateManager.openReleasesPage()
                        }
                        .buttonStyle(.bordered)

                        Button("Install \(release.tagName)") {
                            Task {
                                await updateManager.installAndRelaunch(release)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(updateManager.isBusy)
                    } else {
                        Button(updateManager.isInstalling ? "Installing…" : (updateManager.isChecking ? "Checking…" : "Check Now")) {
                            Task {
                                await updateManager.checkForUpdates(userInitiated: true)
                            }
                        }
                        .disabled(updateManager.isBusy)
                    }
                }
            }

            Section("Links & License") {
                HStack {
                    Text("Source Code")
                    Spacer()
                    Link("github.com/pyjamacafe/ScreenScribble", destination: repositoryURL)
                }

                HStack {
                    Text("Releases & Changelog")
                    Spacer()
                    Button("Open GitHub Releases…") {
                        updateManager.openReleasesPage()
                    }
                    .buttonStyle(.link)
                }

                HStack {
                    Text("License")
                    Spacer()
                    Text("MIT License")
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Author")
                    Spacer()
                    Text("© Piyush Itankar")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var updateStatusLabel: some View {
        switch updateManager.status {
        case .idle:
            Text("Checks GitHub Releases on launch (at most once every 24 hours).")
        case .checking:
            Text("Checking GitHub Releases…")
        case .upToDate(let version):
            Text("You're up to date (v\(version)).")
        case .justUpdated(let version):
            Text("Successfully updated to v\(version).")
                .foregroundStyle(.green)
        case .updateAvailable(let release):
            Text("New release \(release.tagName) is ready to install.")
                .foregroundStyle(.green)
        case .installing(let step):
            Text(step)
        case .failed(let message):
            Text(message)
                .foregroundStyle(.orange)
        }
    }
}
