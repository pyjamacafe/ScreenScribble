import AppKit
import AVFoundation
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

/// Native macOS Settings / Preferences window with a left sidebar, centered app identity header,
/// and bottom-left update controls. Unloaded completely when closed so idle memory and CPU remain minimal.
struct SettingsView: View {
    private enum SettingsTab: String, CaseIterable, Identifiable {
        case general
        case annotations
        case whiteboard
        case keystrokes
        case camera
        case recording
        case shortcuts
        case about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: return "General"
            case .annotations: return "Annotations"
            case .whiteboard: return "Whiteboard"
            case .keystrokes: return "Keystrokes"
            case .camera: return "Camera"
            case .recording: return "Recording"
            case .shortcuts: return "Shortcuts"
            case .about: return "About"
            }
        }

        var symbolName: String {
            switch self {
            case .general: return "gearshape"
            case .annotations: return "paintbrush.pointed"
            case .whiteboard: return "rectangle.on.rectangle"
            case .keystrokes: return "command.square"
            case .camera: return "video.circle"
            case .recording: return "record.circle"
            case .shortcuts: return "keyboard"
            case .about: return "info.circle"
            }
        }

        var summary: String {
            switch self {
            case .general:
                return "Control how ScreenScribble starts, choose which monitors allow overlays, and enable optional troubleshooting logs."
            case .annotations:
                return "Draw directly over any app, code editor, or slide deck using Pen, glowing Sharpie, Flood Fill, Eraser, and a cursor-following Focus Spotlight."
            case .whiteboard:
                return "Switch from transparent screen drawing to a full-screen Whiteboard or Blackboard with dot/grid/ruled patterns, custom Light & Dark palettes, saved scenes, and automatic .wb backups."
            case .keystrokes:
                return "Display the keys and shortcuts you press in a floating pill overlay—great for coding tutorials and live demos. Password fields are always hidden automatically."
            case .camera:
                return "Float one or more live webcam or iPhone (Continuity Camera) video feeds on screen with custom shapes, corners, hover-fade, edge tucking, and background cutout."
            case .recording:
                return "Record your screen, annotations, keystrokes, camera overlays, and audio natively at crisp 2K Retina quality using Apple hardware encoding (0% CPU when idle)."
            case .shortcuts:
                return "Customize global hotkeys that work from any app and quick single-key tool shortcuts while the annotation canvas is active."
            case .about:
                return "Check for new releases, see your installed version, and access ScreenScribble's documentation and source repository."
            }
        }
    }

    @Bindable var state: SessionState
    @Bindable var updateManager: UpdateManager
    @Bindable var keystrokeMonitor: KeystrokeMonitor
    @Bindable var cameraCaptureManager: CameraCaptureManager
    @Bindable var recordingManager: ScreenRecordingManager
    @State private var selectedTab: SettingsTab = .general

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
                .ignoresSafeArea(.container, edges: .top)
            detailPane
        }
        .frame(width: 780, height: 620)
        .background(SettingsWindowConfigurator())
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            // Centered App Icon + App Name header
            VStack(spacing: 7) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 48, height: 48)
                    .shadow(color: .black.opacity(0.14), radius: 4, y: 2)

                Text("ScreenScribble")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 12)
            .padding(.bottom, 16)

            // Vertical tab list (hover state isolated per row so hovering never redraws detailPane)
            VStack(spacing: 3) {
                ForEach(SettingsTab.allCases) { tab in
                    SettingsSidebarTabButton(
                        title: tab.title,
                        symbolName: tab.symbolName,
                        isSelected: selectedTab == tab,
                        showBadge: tab == .about && updateManager.availableRelease != nil
                    ) {
                        selectedTab = tab
                    }
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 8)

            // Bottom update action & version footer
            sidebarFooter
        }
        .frame(width: 204)
        .frame(maxHeight: .infinity)
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: .top)
    }

    private var sidebarFooter: some View {
        VStack(spacing: 8) {
            Divider()
                .padding(.bottom, 2)

            sidebarUpdateButton

            sidebarVersionLabel
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
    }

    @ViewBuilder
    private var sidebarUpdateButton: some View {
        if let release = updateManager.availableRelease {
            Button {
                Task {
                    await updateManager.installAndRelaunch(release)
                }
            } label: {
                Label("Update to \(release.tagName)", systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(updateManager.isBusy)
        } else if case .installing(let step) = updateManager.status {
            Button {} label: {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(step)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(true)
        } else if updateManager.isChecking {
            Button {} label: {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Checking…")
                        .font(.system(size: 12, weight: .medium))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(true)
        } else if case .failed(let message) = updateManager.status {
            Button {
                Task {
                    await updateManager.checkForUpdates(userInitiated: true)
                }
            } label: {
                Label("Retry Update", systemImage: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help(message)
        } else {
            Button {
                Task {
                    await updateManager.checkForUpdates(userInitiated: true)
                }
            } label: {
                Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
    }

    @ViewBuilder
    private var sidebarVersionLabel: some View {
        switch updateManager.status {
        case .upToDate, .justUpdated:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.green)
                Text("v\(updateManager.currentVersionString) · Up to date")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity)
        case .failed(let message):
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                Text("v\(updateManager.currentVersionString)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity)
            .help(message)
        default:
            Text("v\(updateManager.currentVersionString)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(maxWidth: .infinity)
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 9) {
                    SettingsIconBadge(symbol: selectedTab.symbolName, color: .accentColor)
                    Text(selectedTab.title)
                        .font(.system(size: 16, weight: .semibold))
                    Spacer()
                }

                Text(selectedTab.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 12)

            Divider()

            Group {
                switch selectedTab {
                case .general:
                    GeneralSettingsPane(state: state)
                case .annotations:
                    AnnotationsSettingsPane(state: state)
                case .whiteboard:
                    WhiteboardSettingsPane(state: state)
                case .keystrokes:
                    KeystrokesSettingsPane(state: state, keystrokeMonitor: keystrokeMonitor)
                case .camera:
                    CameraSettingsPane(state: state, cameraCaptureManager: cameraCaptureManager)
                case .recording:
                    RecordingSettingsPane(state: state, recordingManager: recordingManager)
                case .shortcuts:
                    ShortcutsSettingsPane(state: state)
                case .about:
                    AboutSettingsPane(updateManager: updateManager)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Sidebar tab row isolating hover state so pointer movement only updates the hovered row.
private struct SettingsSidebarTabButton: View {
    let title: String
    let symbolName: String
    let isSelected: Bool
    let showBadge: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbolName)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .frame(width: 18, alignment: .center)
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                Spacer(minLength: 0)
                if showBadge {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.15))
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(SettingsPressButtonStyle(pressedScale: 0.98))
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onDisappear { isHovered = false }
    }
}

/// Presents an `NSOpenPanel` asynchronously as a sheet on the Settings window (falling back to modeless `begin`).
@MainActor
private func presentOpenPanel(_ panel: NSOpenPanel) async -> NSApplication.ModalResponse {
    if let hostWindow = NSApplication.shared.keyWindow
        ?? NSApplication.shared.windows.first(where: { $0.isVisible && $0.title == "ScreenScribble Settings" }) {
        return await panel.beginSheetModal(for: hostWindow)
    }
    return await panel.begin()
}

/// Ensures the Settings window floats cleanly on top with a full-size transparent titlebar for the sidebar.
/// Configures each backing `NSWindow` once via its `Coordinator` to avoid mutating style masks on every update.
private struct SettingsWindowConfigurator: NSViewRepresentable {
    @MainActor
    final class Coordinator {
        var configuredWindowID: ObjectIdentifier?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        Task { @MainActor in
            Self.configureIfNeeded(window: view.window, coordinator: coordinator, bringToFront: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let window = nsView.window else { return }
        let id = ObjectIdentifier(window)
        guard context.coordinator.configuredWindowID != id else { return }
        let coordinator = context.coordinator
        Task { @MainActor in
            Self.configureIfNeeded(window: window, coordinator: coordinator, bringToFront: false)
        }
    }

    @MainActor
    private static func configureIfNeeded(window: NSWindow?, coordinator: Coordinator, bringToFront: Bool) {
        guard let window else { return }
        let id = ObjectIdentifier(window)
        guard coordinator.configuredWindowID != id else { return }
        coordinator.configuredWindowID = id

        if window.level != .floating {
            window.level = .floating
        }
        if !window.collectionBehavior.contains(.moveToActiveSpace) {
            window.collectionBehavior.insert(.moveToActiveSpace)
        }
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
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

/// Compact rounded-square SF Symbol badge matching native macOS System Settings row iconography.
private struct SettingsIconBadge: View {
    let symbol: String
    var color: Color = .accentColor

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 22, height: 22)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// Reusable label for Settings rows combining an icon badge with title and optional subtitle.
private struct SettingsRowLabel: View {
    let title: String
    var subtitle: String? = nil
    let symbol: String
    var color: Color = .accentColor

    var body: some View {
        HStack(alignment: subtitle == nil ? .center : .top, spacing: 10) {
            SettingsIconBadge(symbol: symbol, color: color)
                .padding(.top, subtitle == nil ? 0 : 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Plain-English callout explaining why a macOS privacy permission is needed and what won't work without it.
private struct SettingsPermissionExplanation: View {
    let whyNeeded: String
    let ifNotGranted: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("**Why it's needed:** \(whyNeeded)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("**Without this permission:** \(ifNotGranted)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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
                    SettingsRowLabel(
                        title: "Global Toggle Shortcut",
                        subtitle: "Show or hide the annotation overlay from any app or Space.",
                        symbol: "command",
                        color: .blue
                    )
                    Spacer()
                    HotkeyRecorderView(
                        shortcut: $state.globalHotkey,
                        onSuspendGlobalHotkeys: { state.onSuspendGlobalHotkeys?($0) }
                    )
                }

                Toggle(isOn: Binding(
                    get: { launchAtLogin },
                    set: { newValue in
                        state.launchAtLogin = newValue
                        launchAtLogin = state.launchAtLogin
                    }
                )) {
                    SettingsRowLabel(
                        title: "Launch at Login",
                        subtitle: "Keep ScreenScribble ready in the menu bar when you sign in.",
                        symbol: "power.circle",
                        color: .green
                    )
                }
            }

            Section("Displays") {
                ForEach(state.connectedDisplays) { display in
                    let isEnabled = state.isDisplayEnabled(display.id)
                    let isDisplayPencilOnly = state.isDisplayPencilOnly(display.id)
                    let isSidecar = display.name.localizedCaseInsensitiveContains("ipad")
                        || display.name.localizedCaseInsensitiveContains("sidecar")
                    HStack(spacing: 10) {
                        Toggle(isOn: Binding(
                            get: { isEnabled },
                            set: { state.setDisplayEnabled($0, for: display.id) }
                        )) {
                            SettingsRowLabel(
                                title: display.name,
                                subtitle: display.subtitle,
                                symbol: isSidecar ? "ipad.landscape" : "display",
                                color: isSidecar ? .purple : .indigo
                            )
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

            Section("Debug Mode") {
                Toggle(isOn: $state.diagnosticLoggingEnabled) {
                    SettingsRowLabel(
                        title: "Debug Mode",
                        subtitle: state.diagnosticLoggingEnabled
                            ? "Recording pointer, stylus, touch, focus, and overlay events locally to ~/ScreenScribble-diagnostics.log."
                            : "Off by default (zero overhead). Enable to capture input & overlay events for troubleshooting issues like Sidecar touch.",
                        symbol: "ladybug",
                        color: .red
                    )
                }
                .onChange(of: state.diagnosticLoggingEnabled) { _, _ in
                    Task {
                        logFileSizeText = await DiagnosticLogger.shared.loadLogFileSizeString()
                    }
                }

                HStack(spacing: 8) {
                    HStack(alignment: .top, spacing: 10) {
                        SettingsIconBadge(symbol: "doc.text", color: .secondary)
                            .padding(.top, 1)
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
                    }
                    Spacer()

                    Button {
                        Task {
                            await DiagnosticLogger.shared.revealLogInFinderAsync()
                        }
                    } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .help("Reveal log file in Finder")

                    Button {
                        DiagnosticLogger.shared.copyLogPathToPasteboard()
                        copiedLogPath = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedLogPath = false
                        }
                    } label: {
                        Label(copiedLogPath ? "Copied" : "Copy Path", systemImage: copiedLogPath ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        DiagnosticLogger.shared.clearLog()
                        Task {
                            logFileSizeText = await DiagnosticLogger.shared.loadLogFileSizeString()
                        }
                    } label: {
                        Label("Clear", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 10) {
                        HStack(alignment: .top, spacing: 10) {
                            SettingsIconBadge(symbol: "exclamationmark.bubble", color: .blue)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Report an Issue")
                                Text("Tip: Turn on **Debug Mode**, reproduce the problem, then click **Reveal** and attach `~/ScreenScribble-diagnostics.log` to your GitHub issue.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        Button {
                            DiagnosticLogger.openNewGitHubIssue()
                        } label: {
                            Label("New GitHub Issue…", systemImage: "arrow.up.right.square")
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
        }
        .task {
            logFileSizeText = await DiagnosticLogger.shared.loadLogFileSizeString()
        }
    }
}

// MARK: - Annotations Pane

private struct AnnotationsSettingsPane: View {
    @Bindable var state: SessionState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringStrokePreview = false

    var body: some View {
        Form {
            Section("Canvas & Toolbar") {
                Toggle(isOn: $state.autoClearOnHide) {
                    SettingsRowLabel(
                        title: "Auto-Clear on Hide",
                        subtitle: state.autoClearOnHide
                            ? "Drawings clear automatically whenever the overlay is hidden."
                            : "Drawings are retained across hide/show until you click Clear.",
                        symbol: "eraser",
                        color: .orange
                    )
                }

                Toggle(isOn: $state.pencilOnlyMode) {
                    SettingsRowLabel(
                        title: "Apple Pencil / Stylus Only (All Displays)",
                        subtitle: state.pencilOnlyMode
                            ? "All displays strictly accept Apple Pencil / stylus strokes; mouse & trackpad clicks are ignored."
                            : "Automatic Sticky Pencil Lock stays engaged per-display after Pencil use (even when lifted outside hover) until you glide your Mac mouse/trackpad.",
                        symbol: "applepencil.and.scribble",
                        color: .purple
                    )
                }

                Toggle(isOn: Binding(
                    get: { state.isToolbarVisible },
                    set: { state.setToolbarVisible($0) }
                )) {
                    SettingsRowLabel(
                        title: "Show Floating Toolbar",
                        subtitle: "Off by default on activation. Toggle anytime with \(state.shortcut(for: .toggleToolbar).displayString) or the menu bar.",
                        symbol: "dock.rectangle",
                        color: .teal
                    )
                }
            }

            Section("Pen") {
                HStack {
                    SettingsRowLabel(title: "Default Color", symbol: "paintpalette", color: .pink)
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
                    SettingsRowLabel(
                        title: "Stroke Width",
                        subtitle: "\(state.penWidth.title) (\(state.penWidth.displayPoints))",
                        symbol: "scribble.variable",
                        color: .blue
                    )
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
                    SettingsRowLabel(title: "Fill Opacity", symbol: "drop.halffull", color: .cyan)
                    Slider(value: $state.fillOpacity, in: 0.15...1.0, step: 0.05)
                    Text("\(Int((state.fillOpacity * 100).rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }

                Picker(selection: Binding(
                    get: {
                        if state.fillGapTolerance < 1.0 { return 0 }
                        if state.fillGapTolerance < 4.0 { return 1 }
                        return 2
                    },
                    set: { idx in
                        switch idx {
                        case 0: state.fillGapTolerance = 0
                        case 2: state.fillGapTolerance = 5.0
                        default: state.fillGapTolerance = 2.5
                        }
                    }
                )) {
                    Text("Strict").tag(0)
                    Text("Auto").tag(1)
                    Text("Wide").tag(2)
                } label: {
                    SettingsRowLabel(title: "Gap Closing", symbol: state.fillGapSymbolName, color: .teal)
                }
                .pickerStyle(.segmented)

                Picker(selection: $state.fillOverlapMode) {
                    ForEach(FillOverlapMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Overlap Mode",
                        symbol: state.fillOverlapMode == .blend ? "square.on.square" : "square.filled.on.square",
                        color: .indigo
                    )
                }
                .pickerStyle(.segmented)

                Text("Click inside any closed stroke with the Fill tool to color it. You can also cycle opacity, gap closing, and Replace/Blend directly from the floating toolbar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Sharpie") {
                Toggle(isOn: $state.sharpiePersistent) {
                    SettingsRowLabel(
                        title: "Persistent Strokes",
                        subtitle: state.sharpiePersistent
                            ? "Sharpie strokes remain on screen and can be selectively removed with the Eraser."
                            : "Sharpie strokes smoothly fade away after the timeout below.",
                        symbol: "highlighter",
                        color: .orange
                    )
                }

                HStack {
                    SettingsRowLabel(title: "Glow Color", symbol: "sparkles", color: .purple)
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
                        SettingsRowLabel(title: "Fade Timeout", symbol: "timer", color: .orange)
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
                    SettingsRowLabel(title: "Circle Radius", symbol: "scope", color: .indigo)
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
                    SettingsRowLabel(title: "Dim Outside", symbol: "sun.min", color: .secondary)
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
        }
        .formStyle(.grouped)
    }
}

// MARK: - Whiteboard Pane

private struct WhiteboardSettingsPane: View {
    @Bindable var state: SessionState
    @State private var editingPaletteMode: BoardMode = .whiteboard

    var body: some View {
        Form {
            Section("Backdrop & Pattern") {
                HStack {
                    SettingsRowLabel(
                        title: "Default Board Backdrop",
                        subtitle: state.preferredBoardStyle == .whiteboard ? "Whiteboard (Light)" : "Blackboard (Dark)",
                        symbol: "rectangle.on.rectangle",
                        color: .blue
                    )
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

                Picker(selection: $state.boardPattern) {
                    ForEach(BoardPattern.allCases) { pattern in
                        Text(pattern.title).tag(pattern)
                    }
                } label: {
                    SettingsRowLabel(title: "Background Pattern", symbol: "grid", color: .teal)
                }
                .pickerStyle(.segmented)
            }

            Section("Color Palettes") {
                VStack(alignment: .leading, spacing: 8) {
                    let palette = state.palette(for: editingPaletteMode)
                    HStack {
                        SettingsRowLabel(
                            title: "Board Color Palettes",
                            subtitle: "Separate Tissue-Box–inspired palettes for Light & Dark boards (keys 1–\(palette.count)).",
                            symbol: "swatchpalette",
                            color: .pink
                        )
                        Spacer()
                        Picker("", selection: $editingPaletteMode) {
                            Text("Light").tag(BoardMode.whiteboard)
                            Text("Dark").tag(BoardMode.blackboard)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 112)

                        Button {
                            state.resetBoardPalette(for: editingPaletteMode)
                        } label: {
                            Label("Reset", systemImage: "arrow.counterclockwise")
                        }
                        .controlSize(.small)
                    }

                    HStack(spacing: 8) {
                        ForEach(Array(palette.enumerated()), id: \.element.id) { index, entry in
                            VStack(spacing: 3) {
                                ColorPicker(
                                    "",
                                    selection: Binding(
                                        get: { entry.swiftUIColor },
                                        set: { state.updateBoardPaletteColor(at: index, color: $0, for: editingPaletteMode) }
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

                                if palette.count > 1 {
                                    Button {
                                        state.removeBoardPaletteColor(at: index, for: editingPaletteMode)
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

                        if palette.count < 9 {
                            Button {
                                state.addBoardPaletteColor(for: editingPaletteMode)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Add custom color to \(editingPaletteMode == .blackboard ? "Blackboard" : "Whiteboard") palette")
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(editingPaletteMode == .blackboard
                                  ? Color(red: 0.10, green: 0.11, blue: 0.13)
                                  : Color(red: 0.97, green: 0.97, blue: 0.98))
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                    }
                }
            }

            Section("Auto-Save & Files") {
                Toggle(isOn: $state.whiteboardAutoSaveEnabled) {
                    SettingsRowLabel(
                        title: "Auto-Save Whiteboards (.wb)",
                        subtitle: "Automatically preserves every whiteboard session as a Tissue Box .wb file with no prompts.",
                        symbol: "externaldrive.badge.checkmark",
                        color: .green
                    )
                }

                HStack {
                    HStack(alignment: .top, spacing: 10) {
                        SettingsIconBadge(symbol: "folder", color: .blue)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Whiteboards Folder")
                            Text(state.resolvedWhiteboardSaveDirectoryURL.path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer()
                    Button {
                        let panel = NSOpenPanel()
                        panel.title = "Choose Whiteboards Auto-Save Folder"
                        panel.prompt = "Select Folder"
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.canCreateDirectories = true
                        panel.allowsMultipleSelection = false
                        panel.directoryURL = state.resolvedWhiteboardSaveDirectoryURL
                        Task { @MainActor in
                            if await presentOpenPanel(panel) == .OK, let url = panel.url {
                                state.whiteboardSaveDirectoryPath = url.path
                            }
                        }
                    } label: {
                        Label("Choose…", systemImage: "folder.badge.gearshape")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        let dir = state.resolvedWhiteboardSaveDirectoryURL
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(dir)
                    } label: {
                        Label("Reveal", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            editingPaletteMode = state.preferredBoardStyle == .blackboard ? .blackboard : .whiteboard
        }
    }
}

// MARK: - Keystrokes Pane

private struct KeystrokesSettingsPane: View {
    @Bindable var state: SessionState
    @Bindable var keystrokeMonitor: KeystrokeMonitor
    @State private var isResettingPermissions = false
    @State private var didCopyResetCommand = false
    @State private var isRecordingIgnoredKey = false
    @State private var ignoredKeyCaptureToken: UUID?
    @State private var iconCache: [String: NSImage] = [:]
    @State private var cachedRunningApps: [IgnoredKeystrokeApp] = []

    private static let fallbackAppIcon: NSImage = NSWorkspace.shared.icon(for: .applicationBundle)
    private let previewTokens = ["⌘⇧P", "g", "↩"]

    var body: some View {
        Form {
            Section("Keystroke Display") {
                Toggle(isOn: $state.showKeystrokes) {
                    SettingsRowLabel(
                        title: "Show Keystrokes on Screen",
                        subtitle: "Works independently of the drawing overlay. Toggle globally with \(state.shortcut(for: .toggleKeystrokes).displayString).",
                        symbol: "keyboard",
                        color: .blue
                    )
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        HStack(alignment: .top, spacing: 10) {
                            SettingsIconBadge(
                                symbol: "lock.shield",
                                color: keystrokeMonitor.hasPermission ? .green : .orange
                            )
                            .padding(.top, 1)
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
                        }
                        Spacer()
                        if keystrokeMonitor.hasPermission {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                        }
                    }

                    SettingsPermissionExplanation(
                        whyNeeded: "macOS requires Accessibility access so ScreenScribble can see which keys you press while typing in other apps (like VS Code, Terminal, or your browser) and display them in the floating HUD. Password fields are always hidden automatically.",
                        ifNotGranted: "Show Keystrokes will not appear when you type in other apps. Annotations, Whiteboard, Camera Overlays, Virtual Screen, and Screen Recording still work normally."
                    )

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
                                    state.flushPendingPersistence()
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
                        SettingsRowLabel(title: "Retained Keystrokes", symbol: "number.square", color: .indigo)
                        Spacer()
                        Text("\(state.keystrokeMaxCount)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    SettingsRowLabel(title: "Retention Duration", symbol: "timer", color: .orange)
                    Slider(value: $state.keystrokeDuration, in: 0.5...5.0, step: 0.1)
                    Text("\(state.keystrokeDuration, specifier: "%.1f")s")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }

                Picker(selection: $state.keystrokePosition) {
                    ForEach(KeystrokePosition.allCases) { pos in
                        Text(pos.title).tag(pos)
                    }
                } label: {
                    SettingsRowLabel(title: "Screen Position", symbol: "rectangle.inset.bottomleft.filled", color: .teal)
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
                            Image(nsImage: iconCache[app.bundleIdentifier] ?? Self.fallbackAppIcon)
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
                    Button {
                        presentAddApplicationPanel()
                    } label: {
                        Label("Add Application…", systemImage: "plus.app")
                    }
                    .buttonStyle(.bordered)

                    Menu {
                        if cachedRunningApps.isEmpty {
                            Text("All running apps are already ignored")
                        } else {
                            ForEach(cachedRunningApps) { app in
                                Button(app.name) {
                                    state.addIgnoredKeystrokeApp(app)
                                }
                            }
                        }
                    } label: {
                        Label("Add Running App", systemImage: "macwindow.badge.plus")
                    }
                    .fixedSize()

                    Spacer()

                    if !state.keystrokeIgnoredApps.isEmpty {
                        Button {
                            state.clearIgnoredKeystrokeApps()
                        } label: {
                            Label("Clear All", systemImage: "trash")
                        }
                        .controlSize(.small)
                    }
                }

                Text("Keystrokes typed while any listed app is active will not be displayed on screen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Ignored Keystrokes") {
                if state.keystrokeIgnoredShortcuts.isEmpty {
                    Text("No ignored keystrokes. Add any key or shortcut combo below to hide it from the on-screen Keystroke HUD.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 76), spacing: 8)],
                        alignment: .leading,
                        spacing: 8
                    ) {
                        ForEach(state.keystrokeIgnoredShortcuts, id: \.self) { shortcut in
                            HStack(spacing: 5) {
                                Text(shortcut.displayString)
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .monospaced()
                                    .lineLimit(1)

                                Button {
                                    state.removeIgnoredKeystroke(shortcut)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Stop ignoring \(shortcut.displayString)")
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .glassEffect(.regular, in: Capsule())
                        }
                    }
                    .padding(.vertical, 2)
                }

                HStack(spacing: 8) {
                    Button {
                        if isRecordingIgnoredKey {
                            stopRecordingIgnoredKeystroke()
                        } else {
                            startRecordingIgnoredKeystroke()
                        }
                    } label: {
                        Label(
                            isRecordingIgnoredKey ? "Press Any Key…" : "Record Keystroke…",
                            systemImage: isRecordingIgnoredKey ? "record.circle.fill" : "plus.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(isRecordingIgnoredKey ? .accentColor : nil)

                    Menu {
                        Button("Space (␣)") {
                            state.addIgnoredKeystroke(KeyShortcut(keyCode: UInt32(kVK_Space), carbonModifiers: 0))
                        }
                        Button("Delete (⌫)") {
                            state.addIgnoredKeystroke(KeyShortcut(keyCode: UInt32(kVK_Delete), carbonModifiers: 0))
                        }
                        Button("Return (↩)") {
                            state.addIgnoredKeystroke(KeyShortcut(keyCode: UInt32(kVK_Return), carbonModifiers: 0))
                        }
                        Button("Tab (⇥)") {
                            state.addIgnoredKeystroke(KeyShortcut(keyCode: UInt32(kVK_Tab), carbonModifiers: 0))
                        }
                        Button("Escape (⎋)") {
                            state.addIgnoredKeystroke(KeyShortcut(keyCode: UInt32(kVK_Escape), carbonModifiers: 0))
                        }
                        Divider()
                        Button("Arrow Keys (← ↑ ↓ →)") {
                            for code in [kVK_LeftArrow, kVK_UpArrow, kVK_DownArrow, kVK_RightArrow] {
                                state.addIgnoredKeystroke(KeyShortcut(keyCode: UInt32(code), carbonModifiers: 0))
                            }
                        }
                        Divider()
                        Button("Copy (⌘C)") {
                            state.addIgnoredKeystroke(KeyShortcut(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: UInt32(cmdKey)))
                        }
                        Button("Paste (⌘V)") {
                            state.addIgnoredKeystroke(KeyShortcut(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: UInt32(cmdKey)))
                        }
                    } label: {
                        Label("Add Common", systemImage: "keyboard.badge.ellipsis")
                    }
                    .fixedSize()

                    Spacer()

                    if !state.keystrokeIgnoredShortcuts.isEmpty {
                        Button {
                            state.clearIgnoredKeystrokes()
                        } label: {
                            Label("Clear All", systemImage: "trash")
                        }
                        .controlSize(.small)
                    }
                }

                Text("Pressed keys or modifier chords listed here will never appear in the Keystroke HUD.")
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
            refreshIconCache()
            refreshRunningApps()
        }
        .onChange(of: state.keystrokeIgnoredApps) { _, _ in
            refreshIconCache()
            refreshRunningApps()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            refreshRunningApps()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            refreshRunningApps()
        }
        .onDisappear {
            stopRecordingIgnoredKeystroke()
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

    private func startRecordingIgnoredKeystroke() {
        isRecordingIgnoredKey = true
        ignoredKeyCaptureToken = HotkeyCaptureSession.shared.begin(
            onSuspendGlobalHotkeys: { state.onSuspendGlobalHotkeys?($0) },
            onKeyDown: { event in
                let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
                let carbonMods = KeyShortcut.carbonModifiers(from: flags)
                let shortcut = KeyShortcut(keyCode: UInt32(event.keyCode), carbonModifiers: carbonMods)
                state.addIgnoredKeystroke(shortcut)
                ignoredKeyCaptureToken = nil
                isRecordingIgnoredKey = false
                return true
            },
            onCancel: {
                ignoredKeyCaptureToken = nil
                isRecordingIgnoredKey = false
            }
        )
    }

    private func stopRecordingIgnoredKeystroke() {
        if let token = ignoredKeyCaptureToken {
            ignoredKeyCaptureToken = nil
            HotkeyCaptureSession.shared.cancel(token: token)
        }
        isRecordingIgnoredKey = false
    }

    private func refreshIconCache() {
        let activeIDs = state.ignoredKeystrokeBundleIDs
        var updated = iconCache.filter { activeIDs.contains($0.key) }
        for app in state.keystrokeIgnoredApps where updated[app.bundleIdentifier] == nil {
            updated[app.bundleIdentifier] = resolveIconForIgnoredApp(app)
        }
        iconCache = updated
    }

    private func resolveIconForIgnoredApp(_ app: IgnoredKeystrokeApp) -> NSImage {
        if let path = app.bundlePath, FileManager.default.fileExists(atPath: path) {
            return NSWorkspace.shared.icon(forFile: path)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleIdentifier) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return Self.fallbackAppIcon
    }

    private func refreshRunningApps() {
        cachedRunningApps = availableRunningAppsToIgnore()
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

        Task { @MainActor in
            guard await presentOpenPanel(panel) == .OK else { return }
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
}

// MARK: - Camera Pane

private struct CameraSettingsPane: View {
    @Bindable var state: SessionState
    @Bindable var cameraCaptureManager: CameraCaptureManager

    private func resolvedEditingID(in devices: [CameraDeviceInfo]) -> String {
        if !state.editingCameraID.isEmpty,
           devices.contains(where: { $0.id == state.editingCameraID }) {
            return state.editingCameraID
        }
        if let firstEnabled = state.enabledCameraIDs.first(where: { id in
            devices.contains(where: { $0.id == id })
        }) {
            return firstEnabled
        }
        return devices.first?.id ?? SessionState.defaultCameraProfileKey
    }

    @State private var selectedOrientation: CameraOrientation = .landscape

    private func updateProfile(for id: String, _ mutate: (inout CameraDeviceProfile) -> Void) {
        var updated = state.profile(for: id)
        mutate(&updated)
        state.setProfile(updated, for: id)
    }

    var body: some View {
        let devices = cameraCaptureManager.availableDevices
        let editingID = resolvedEditingID(in: devices)
        let profile = state.profile(for: editingID)
        let editingName = devices.first(where: { $0.id == editingID })?.name ?? "Default Camera"
        let orientation: CameraOrientation = profile.aspectRatio == .ratio1x1
            ? selectedOrientation
            : profile.aspectRatio.orientation

        Form {
            Section("Floating Camera Overlays") {
                Toggle(isOn: $state.showCameraOverlay) {
                    SettingsRowLabel(
                        title: "Show Camera Overlays",
                        subtitle: "Float one or more live cameras above annotations. Toggle globally with \(state.shortcut(for: .toggleCamera).displayString).",
                        symbol: "video",
                        color: .blue
                    )
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        HStack(alignment: .top, spacing: 10) {
                            SettingsIconBadge(
                                symbol: "camera.aperture",
                                color: cameraCaptureManager.hasPermission ? .green : (cameraCaptureManager.isPermissionDenied ? .orange : .secondary)
                            )
                            .padding(.top, 1)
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

                    SettingsPermissionExplanation(
                        whyNeeded: "Lets ScreenScribble read live video from your Mac's webcam, USB camera, or iPhone (Continuity Camera) only while Camera Overlays are turned on.",
                        ifNotGranted: "Floating Camera Overlays will stay blank and cannot show your video feed. Annotations, Whiteboard, Keystrokes, Virtual Screen, and Screen Recording (without webcam PiP) still work normally."
                    )
                }

                if let error = cameraCaptureManager.lastErrorMessage, state.showCameraOverlay {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack {
                    SettingsRowLabel(
                        title: "macOS Video Effects",
                        subtitle: "Portrait, Studio Light, and Background Replacement in macOS Control Center (applies app-wide across active cameras).",
                        symbol: "wand.and.stars",
                        color: .purple
                    )
                    Spacer()
                    Button("Open Video Effects…") {
                        cameraCaptureManager.openSystemVideoEffects()
                    }
                    .buttonStyle(.bordered)
                    .disabled(!state.showCameraOverlay)
                }
            }

            Section("Active Cameras (Multi-Select)") {
                if devices.isEmpty {
                    Text("No cameras detected. Connect a webcam or iPhone (Continuity Camera) to configure it here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(devices) { device in
                        let isEnabled = state.isCameraEnabled(device.id)
                        let isSelectedForEdit = (editingID == device.id)
                        let deviceProfile = isSelectedForEdit ? profile : state.profile(for: device.id)
                        let isPhone = device.name.localizedCaseInsensitiveContains("iphone")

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
                                HStack(alignment: .top, spacing: 10) {
                                    SettingsIconBadge(
                                        symbol: isPhone ? "iphone" : (device.isExternal ? "web.camera" : "video.fill"),
                                        color: isEnabled ? .teal : .secondary
                                    )
                                    .padding(.top, 1)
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

            Section("Framing & Shape — \(editingName)") {
                Picker(selection: Binding(
                    get: { orientation },
                    set: { newOrientation in
                        selectedOrientation = newOrientation
                        updateProfile(for: editingID) { updated in
                            updated.aspectRatio = updated.aspectRatio.flipped(to: newOrientation)
                        }
                    }
                )) {
                    ForEach(CameraOrientation.allCases) { item in
                        Text(item.title).tag(item)
                    }
                } label: {
                    SettingsRowLabel(title: "Orientation", symbol: "rectangle.portrait.rotate", color: .blue)
                }
                .pickerStyle(.segmented)
                .disabled(profile.shape == .circle)

                Picker(selection: Binding(
                    get: { profile.aspectRatio },
                    set: { newValue in
                        if newValue != .ratio1x1 {
                            selectedOrientation = newValue.orientation
                        }
                        updateProfile(for: editingID) { $0.aspectRatio = newValue }
                    }
                )) {
                    ForEach(CameraAspectRatio.cases(for: orientation)) { ratio in
                        Text(ratio.title).tag(ratio)
                    }
                } label: {
                    SettingsRowLabel(title: "Aspect Ratio", symbol: "aspectratio", color: .indigo)
                }
                .pickerStyle(.segmented)
                .disabled(profile.shape == .circle)

                Picker(selection: Binding(
                    get: { profile.shape },
                    set: { newValue in updateProfile(for: editingID) { $0.shape = newValue } }
                )) {
                    ForEach(CameraShape.allCases) { shape in
                        Text(shape.title).tag(shape)
                    }
                } label: {
                    SettingsRowLabel(title: "Shape", symbol: "circle.square", color: .purple)
                }
                .pickerStyle(.segmented)

                HStack {
                    SettingsRowLabel(title: "Overlay Width", symbol: "arrow.left.and.right", color: .teal)
                    Slider(
                        value: Binding(
                            get: { Double(profile.width) },
                            set: { newValue in updateProfile(for: editingID) { $0.width = CGFloat(newValue) } }
                        ),
                        in: Double(CameraDeviceProfile.widthRange.lowerBound)...Double(CameraDeviceProfile.widthRange.upperBound),
                        step: 4
                    )
                    Text("\(Int(profile.width.rounded())) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                }

                HStack {
                    SettingsRowLabel(title: "Digital Zoom", symbol: "plus.magnifyingglass", color: .blue)
                    Slider(
                        value: Binding(
                            get: { profile.zoom },
                            set: { newValue in updateProfile(for: editingID) { $0.zoom = newValue } }
                        ),
                        in: CameraDeviceProfile.zoomRange,
                        step: 0.05
                    )
                    Text("\(profile.zoom, specifier: "%.2f")×")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                }

                Toggle(isOn: Binding(
                    get: { profile.isMirrored },
                    set: { newValue in updateProfile(for: editingID) { $0.isMirrored = newValue } }
                )) {
                    SettingsRowLabel(
                        title: "Mirror Horizontally",
                        symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                        color: .orange
                    )
                }

                HStack {
                    Text("All settings below apply only to \(editingName).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        state.resetProfile(for: editingID)
                    } label: {
                        Label("Reset Camera Preset", systemImage: "arrow.counterclockwise")
                    }
                    .controlSize(.small)
                }
            }

            Section("Background & Edge Style — \(editingName)") {
                Picker(selection: Binding(
                    get: { profile.backgroundMode },
                    set: { newValue in updateProfile(for: editingID) { $0.backgroundMode = newValue } }
                )) {
                    ForEach(CameraBackgroundMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    SettingsRowLabel(title: "Person Segmentation", symbol: "person.crop.rectangle", color: .purple)
                }
                .pickerStyle(.segmented)

                Text(profile.backgroundMode.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker(selection: Binding(
                    get: { profile.edgeStyle },
                    set: { newValue in updateProfile(for: editingID) { $0.edgeStyle = newValue } }
                )) {
                    ForEach(CameraEdgeStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                } label: {
                    SettingsRowLabel(title: "Edge Style", symbol: "square.dashed", color: .teal)
                }
                .pickerStyle(.segmented)

                Text(profile.edgeStyle.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if profile.edgeStyle == .feathered {
                    HStack {
                        SettingsRowLabel(title: "Edge Softness", symbol: "aqi.medium", color: .cyan)
                        Slider(
                            value: Binding(
                                get: { profile.edgeFeatherAmount },
                                set: { newValue in updateProfile(for: editingID) { $0.edgeFeatherAmount = newValue } }
                            ),
                            in: CameraDeviceProfile.edgeFeatherRange,
                            step: 0.01
                        )
                        Text("\(Int((profile.edgeFeatherAmount * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }

                if profile.shape == .roundedRect {
                    HStack {
                        SettingsRowLabel(title: "Corner Radius", symbol: "square.on.square", color: .indigo)
                        Slider(
                            value: Binding(
                                get: { Double(profile.cornerRadius) },
                                set: { newValue in updateProfile(for: editingID) { $0.cornerRadius = CGFloat(newValue) } }
                            ),
                            in: Double(CameraDeviceProfile.cornerRadiusRange.lowerBound)...Double(CameraDeviceProfile.cornerRadiusRange.upperBound),
                            step: 2
                        )
                        Text("\(Int(profile.cornerRadius.rounded())) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }

                if profile.edgeStyle == .clean && profile.backgroundMode != .transparentCutout {
                    HStack {
                        SettingsRowLabel(title: "Border Width", symbol: "square.inset.filled", color: .secondary)
                        Slider(
                            value: Binding(
                                get: { Double(profile.borderWidth) },
                                set: { newValue in updateProfile(for: editingID) { $0.borderWidth = CGFloat(newValue) } }
                            ),
                            in: Double(CameraDeviceProfile.borderWidthRange.lowerBound)...Double(CameraDeviceProfile.borderWidthRange.upperBound),
                            step: 0.5
                        )
                        Text("\(profile.borderWidth, specifier: "%.1f") pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }
            }

            Section("Position & Cursor Hover — \(editingName)") {
                HStack {
                    Picker(selection: Binding(
                        get: { profile.position },
                        set: { state.snapCamera(editingID, to: $0) }
                    )) {
                        ForEach(CameraSmartPosition.allCases) { pos in
                            Text(pos.title).tag(pos)
                        }
                    } label: {
                        SettingsRowLabel(title: "Smart Position", symbol: "pip", color: .blue)
                    }

                    Button {
                        state.cycleCameraPosition(for: editingID)
                    } label: {
                        Label("Cycle Corner", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered)
                }

                Toggle(isOn: Binding(
                    get: { profile.startTucked },
                    set: { newValue in updateProfile(for: editingID) { $0.startTucked = newValue } }
                )) {
                    SettingsRowLabel(
                        title: "Start Tucked to Edge",
                        subtitle: "Begin tucked at the nearest left/right screen edge with a clickable PiP handle when this camera turns on.",
                        symbol: "pip.enter",
                        color: .indigo
                    )
                }

                Text("Hold **⌥ Option** to drag or right-click any camera overlay (cameras stay click-through otherwise so you can draw and click behind them). Cycle all active camera corners globally with \(state.shortcut(for: .cycleCameraPosition).displayString).")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker(selection: Binding(
                    get: { profile.hoverBehavior },
                    set: { newValue in updateProfile(for: editingID) { $0.hoverBehavior = newValue } }
                )) {
                    ForEach(CameraHoverBehavior.allCases) { behavior in
                        Text(behavior.title).tag(behavior)
                    }
                } label: {
                    SettingsRowLabel(title: "Cursor Hover", symbol: "cursorarrow.motionlines", color: .orange)
                }
                .pickerStyle(.segmented)

                Text(profile.hoverBehavior.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if profile.hoverBehavior != .off {
                    HStack {
                        SettingsRowLabel(title: "Hover Opacity", symbol: "circle.lefthalf.filled", color: .secondary)
                        Slider(
                            value: Binding(
                                get: { profile.hoverOpacity },
                                set: { newValue in updateProfile(for: editingID) { $0.hoverOpacity = newValue } }
                            ),
                            in: CameraDeviceProfile.hoverOpacityRange,
                            step: 0.01
                        )
                        Text("\(Int((profile.hoverOpacity * 100).rounded()))%")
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

// MARK: - Recording Pane

private struct RecordingSettingsPane: View {
    @Bindable var state: SessionState
    @Bindable var recordingManager: ScreenRecordingManager
    @State private var isResettingTCC = false
    @State private var didCopyResetCommand = false

    private var isLocked: Bool {
        recordingManager.isRecording || recordingManager.isBusy
    }

    var body: some View {
        Form {
            Section("Recording Controls") {
                RecordingControlsHeaderView(state: state, recordingManager: recordingManager)

                if let error = recordingManager.lastError, !recordingManager.isRecording {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let lastURL = recordingManager.lastRecordingURL, !recordingManager.isRecording {
                    HStack {
                        SettingsRowLabel(
                            title: "Last Recording",
                            subtitle: lastURL.lastPathComponent,
                            symbol: "film",
                            color: .green
                        )
                        Spacer()
                        Button("Reveal in Finder") {
                            recordingManager.revealLastRecording()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            Section("Video & 2K Crispness") {
                Picker(selection: $state.recordingTargetDisplayID) {
                    Text("Auto (Virtual Screen / Active Display)").tag("")
                    ForEach(state.connectedDisplays) { display in
                        Text("\(display.name) (\(display.width) × \(display.height))").tag(display.id)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Target Display",
                        subtitle: "Auto automatically records your active Virtual Screen if enabled.",
                        symbol: "display",
                        color: .blue
                    )
                }
                .disabled(isLocked)

                Picker(selection: $state.recordingResolutionScale) {
                    ForEach(RecordingResolutionScale.allCases) { scale in
                        Text(scale.title).tag(scale)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Capture Resolution",
                        subtitle: "Native HiDPI captures 2× Retina backing pixels (2560 × 1440 / 2K on 720p HiDPI).",
                        symbol: "sparkles.tv",
                        color: .purple
                    )
                }
                .disabled(isLocked)

                Toggle(isOn: $state.recordingAutoEnable720pHiDPI) {
                    SettingsRowLabel(
                        title: "Auto-Enable 720p HiDPI (2K) Virtual Screen",
                        subtitle: "Switches to a crisp 16:9 720p layout with 2560 × 1440 backing when recording starts, and restores on stop.",
                        symbol: "aspectratio",
                        color: .indigo
                    )
                }
                .disabled(isLocked)

                Picker(selection: $state.recordingColorProfile) {
                    ForEach(RecordingColorProfile.allCases) { profile in
                        Text(profile.title).tag(profile)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Color Profile",
                        subtitle: state.recordingColorProfile.subtitle,
                        symbol: "paintpalette",
                        color: .pink
                    )
                }
                .disabled(isLocked)

                Picker(selection: $state.recordingQuality) {
                    ForEach(RecordingQuality.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Encoding Quality",
                        subtitle: state.recordingQuality.subtitle,
                        symbol: "dial.high",
                        color: .green
                    )
                }
                .disabled(isLocked)

                Picker(selection: $state.recordingFrameRate) {
                    ForEach(RecordingFrameRate.allCases) { fps in
                        Text(fps.title).tag(fps)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Frame Rate",
                        symbol: "speedometer",
                        color: .teal
                    )
                }
                .disabled(isLocked)

                Picker(selection: $state.recordingCodec) {
                    ForEach(RecordingCodec.allCases) { codec in
                        Text(codec.title).tag(codec)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Video Codec",
                        subtitle: state.recordingCodec.subtitle,
                        symbol: "cpu",
                        color: .orange
                    )
                }
                .disabled(isLocked)

                if state.recordingCodec == .hevc {
                    Toggle(isOn: $state.recording10BitHEVC) {
                        SettingsRowLabel(
                            title: "10-Bit Color Depth (HEVC Main10)",
                            subtitle: "Captures 10-bit RGB directly into hardware HEVC Main10 for richer gradients and zero banding.",
                            symbol: "circle.lefthalf.filled",
                            color: .purple
                        )
                    }
                    .disabled(isLocked)
                }

                Picker(selection: $state.recordingFileFormat) {
                    ForEach(RecordingFileFormat.allCases) { format in
                        Text(format.title).tag(format)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Container Format",
                        symbol: "doc.badge.gearshape",
                        color: .secondary
                    )
                }
                .disabled(isLocked)
            }

            Section("Audio & Overlays") {
                Toggle(isOn: $state.recordSystemAudio) {
                    SettingsRowLabel(
                        title: "Capture System Audio",
                        subtitle: "Records desktop audio (macOS excludes ScreenScribble's own process).",
                        symbol: "speaker.wave.2",
                        color: .blue
                    )
                }
                .disabled(isLocked)

                Toggle(isOn: $state.recordMicrophone) {
                    SettingsRowLabel(
                        title: "Capture Microphone",
                        subtitle: "Mixes your voice directly into the recording.",
                        symbol: "mic",
                        color: .pink
                    )
                }
                .disabled(isLocked)

                if state.recordMicrophone {
                    Picker(selection: $state.selectedMicrophoneID) {
                        Text("System Default").tag("")
                        ForEach(recordingManager.availableMicrophones) { mic in
                            Text(mic.isDefault ? "\(mic.name) (Default)" : mic.name).tag(mic.id)
                        }
                    } label: {
                        SettingsRowLabel(
                            title: "Microphone Input",
                            symbol: "waveform",
                            color: .pink
                        )
                    }
                    .disabled(isLocked)

                    Toggle(isOn: $state.recordingAutoBoostMicVolume) {
                        SettingsRowLabel(
                            title: "Set Input Volume to High",
                            subtitle: "Unmutes and raises the selected microphone input volume to 100% before recording starts.",
                            symbol: "speaker.wave.3",
                            color: .pink
                        )
                    }
                    .disabled(isLocked)

                    Toggle(isOn: $state.recordingMicrophoneVoiceIsolation) {
                        SettingsRowLabel(
                            title: "Voice Isolation",
                            subtitle: "Isolates your voice and suppresses background noise using Apple High Quality Voice Isolation.",
                            symbol: "person.wave.2",
                            color: .pink
                        )
                    }
                    .disabled(isLocked)

                    LabeledContent {
                        Button("Mic Mode…") {
                            AVCaptureDevice.showSystemUserInterface(.microphoneModes)
                        }
                        .controlSize(.small)
                    } label: {
                        SettingsRowLabel(
                            title: "macOS Control Center Mic Mode",
                            subtitle: "Currently \(Self.microphoneModeLabel(AVCaptureDevice.preferredMicrophoneMode)). Automatic double-isolation is prevented when active.",
                            symbol: "mic.badge.plus",
                            color: .secondary
                        )
                    }
                }

                Toggle(isOn: $state.recordingShowCursor) {
                    SettingsRowLabel(
                        title: "Show Mouse Cursor",
                        symbol: "cursorarrow",
                        color: .secondary
                    )
                }
                .disabled(isLocked)

                Toggle(isOn: $state.recordingHideToolbar) {
                    SettingsRowLabel(
                        title: "Hide Floating Toolbar in Recording",
                        subtitle: "Excludes the floating toolbar and Settings while keeping annotations, keystrokes, and cameras visible.",
                        symbol: "dock.rectangle",
                        color: .teal
                    )
                }
                .disabled(isLocked)

                Toggle(isOn: $state.recordingAutoHideMenuBar) {
                    SettingsRowLabel(
                        title: "Auto-Hide Menu Bar",
                        subtitle: "Hides the macOS menu bar when recording starts and restores your prior setting when recording stops.",
                        symbol: "menubar.arrow.up.rectangle",
                        color: .indigo
                    )
                }
                .disabled(isLocked)

                Toggle(isOn: $state.recordingAutoHideDock) {
                    SettingsRowLabel(
                        title: "Auto-Hide Dock",
                        subtitle: "Hides the macOS Dock when recording starts and restores your prior setting when recording stops.",
                        symbol: "dock.arrow.down.rectangle",
                        color: .indigo
                    )
                }
                .disabled(isLocked)
            }

            Section("Output Folder") {
                HStack(alignment: .center, spacing: 10) {
                    SettingsRowLabel(
                        title: "Save Recordings To",
                        subtitle: state.resolvedRecordingSaveDirectoryURL.path,
                        symbol: "folder",
                        color: .blue
                    )
                    Spacer()

                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = false
                        panel.canCreateDirectories = true
                        panel.directoryURL = state.resolvedRecordingSaveDirectoryURL
                        Task { @MainActor in
                            if await presentOpenPanel(panel) == .OK, let selected = panel.url {
                                state.recordingSaveDirectoryPath = selected.path
                            }
                        }
                    }
                    .controlSize(.small)

                    Button("Open") {
                        recordingManager.openRecordingsFolder(directoryURL: state.resolvedRecordingSaveDirectoryURL)
                    }
                    .controlSize(.small)
                }

                Toggle(isOn: $state.recordingRevealOnFinish) {
                    SettingsRowLabel(
                        title: "Reveal Recording in Finder When Finished",
                        symbol: "magnifyingglass",
                        color: .green
                    )
                }
            }

            Section("Permissions") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        HStack(alignment: .top, spacing: 10) {
                            SettingsIconBadge(
                                symbol: recordingManager.hasScreenRecordingPermission ? "checkmark.shield.fill" : "shield.lefthalf.filled",
                                color: recordingManager.hasScreenRecordingPermission ? .green : .orange
                            )
                            .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Screen & System Audio Recording")
                                Text(
                                    recordingManager.hasScreenRecordingPermission
                                        ? "Granted — ready to capture your display and desktop audio."
                                        : "Enable ScreenScribble in Screen & System Audio Recording to use built-in recording."
                                )
                                .font(.caption)
                                .foregroundStyle(recordingManager.hasScreenRecordingPermission ? Color.green : Color.orange)
                            }
                        }
                        Spacer()
                        if recordingManager.hasScreenRecordingPermission {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                        }
                    }

                    SettingsPermissionExplanation(
                        whyNeeded: "macOS requires this permission so ScreenScribble's built-in recorder can capture pixels from your screen (including annotations, keystrokes, and camera overlays) and save desktop/app audio to video.",
                        ifNotGranted: "Built-in Screen Recording cannot start. Annotations, Whiteboard, Keystrokes, Camera Overlays, and Virtual Screen (including recording with OBS) still work normally."
                    )

                    if !recordingManager.hasScreenRecordingPermission {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("1. Open **Screen & System Audio Recording…**.\n2. After an update, stale ad-hoc entries are cleared automatically — if toggling still does nothing, click **Reset Stale Permissions** below (or remove old entries with **-** and add via **+**).\n3. Toggle **ScreenScribble** ON, then click **Restart App**.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 8) {
                                Button("Screen & System Audio Recording…") {
                                    state.hasUsedScreenRecording = true
                                    recordingManager.openScreenRecordingSettings()
                                }
                                .buttonStyle(.borderedProminent)

                                Button("Reveal App") {
                                    recordingManager.revealAppInFinder()
                                }
                                .buttonStyle(.bordered)

                                Button("Restart App") {
                                    state.flushPendingPersistence()
                                    AppRelauncher.relaunch()
                                }
                                .buttonStyle(.bordered)
                            }

                            HStack(spacing: 10) {
                                Button(isResettingTCC ? "Resetting…" : "Reset Stale Permissions") {
                                    state.hasUsedScreenRecording = true
                                    isResettingTCC = true
                                    Task {
                                        await recordingManager.resetStaleScreenCapturePermissionAndRePrompt()
                                        isResettingTCC = false
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isResettingTCC)
                                .help("Removes stale macOS ScreenCapture TCC entries from previous ad-hoc builds and registers the current version.")

                                Button(didCopyResetCommand ? "Copied Command" : "Copy Terminal Reset Command") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(ScreenRecordingManager.tccResetTerminalCommand(), forType: .string)
                                    didCopyResetCommand = true
                                    Task { @MainActor in
                                        try? await Task.sleep(for: .seconds(1.8))
                                        didCopyResetCommand = false
                                    }
                                }
                                .buttonStyle(.link)
                                .font(.caption2)
                            }

                            if let resetMessage = recordingManager.lastTCCResetMessage {
                                Text(resetMessage)
                                    .font(.caption2)
                                    .foregroundStyle(recordingManager.lastTCCResetSucceeded ? Color.secondary : Color.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    let micGranted = recordingManager.microphoneAuthorizationStatus == .authorized
                    let micDenied = recordingManager.microphoneAuthorizationStatus == .denied || recordingManager.microphoneAuthorizationStatus == .restricted
                    HStack {
                        SettingsRowLabel(
                            title: "Microphone Access (Optional)",
                            subtitle: micGranted
                                ? "Granted — your voice will be recorded when Capture Microphone is enabled."
                                : (micDenied
                                   ? "Denied — enable ScreenScribble in System Settings → Privacy & Security → Microphone."
                                   : "Prompted only if you turn on Capture Microphone and start recording."),
                            symbol: micGranted ? "mic.fill" : "mic",
                            color: micGranted ? .green : (micDenied ? .orange : .secondary)
                        )
                        Spacer()
                        if micGranted {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                        } else {
                            Button("Open Settings…") {
                                recordingManager.openMicrophoneSettings()
                            }
                            .controlSize(.small)
                        }
                    }

                    SettingsPermissionExplanation(
                        whyNeeded: "Lets ScreenScribble record your voice narration alongside your screen video when Capture Microphone is turned on.",
                        ifNotGranted: "Screen video and system audio still record normally, but your microphone / voice narration will not be captured."
                    )
                }

                if recordingManager.hasScreenRecordingPermission {
                    HStack {
                        SettingsRowLabel(
                            title: "Ad-Hoc Update Permission Reset",
                            subtitle: "If recording still prompts or fails after updating, reset and re-grant Screen Recording.",
                            symbol: "arrow.counterclockwise",
                            color: .secondary
                        )
                        Spacer()
                        Button(didCopyResetCommand ? "Copied" : "Copy Command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(ScreenRecordingManager.tccResetTerminalCommand(), forType: .string)
                            didCopyResetCommand = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1.8))
                                didCopyResetCommand = false
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption2)

                        Button(isResettingTCC ? "Resetting…" : "Reset Stale Entry") {
                            isResettingTCC = true
                            Task {
                                await recordingManager.resetStaleScreenCapturePermissionAndRePrompt()
                                isResettingTCC = false
                            }
                        }
                        .controlSize(.small)
                        .disabled(isResettingTCC)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            recordingManager.refreshPermissionStatus()
            if recordingManager.hasScreenRecordingPermission && !state.hasUsedScreenRecording {
                state.hasUsedScreenRecording = true
            }
            recordingManager.refreshMicrophones()
            state.refreshConnectedDisplays()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            recordingManager.refreshPermissionStatus()
            if recordingManager.hasScreenRecordingPermission && !state.hasUsedScreenRecording {
                state.hasUsedScreenRecording = true
            }
        }
        .task(id: recordingManager.hasScreenRecordingPermission) {
            guard !recordingManager.hasScreenRecordingPermission else { return }
            while !Task.isCancelled && !recordingManager.hasScreenRecordingPermission {
                try? await Task.sleep(for: .seconds(1.2))
                recordingManager.refreshPermissionStatus()
                if recordingManager.hasScreenRecordingPermission && !state.hasUsedScreenRecording {
                    state.hasUsedScreenRecording = true
                }
            }
        }
    }

    private static func microphoneModeLabel(_ mode: AVCaptureDevice.MicrophoneMode) -> String {
        switch mode {
        case .standard: return "Standard"
        case .wideSpectrum: return "Wide Spectrum"
        case .voiceIsolation: return "Voice Isolation"
        @unknown default: return "Standard"
        }
    }
}

/// Isolated header view observing live elapsed time and file size so the 5-section Recording `Form`
/// does not re-diff at 2 Hz while a recording is in progress.
private struct RecordingControlsHeaderView: View {
    var state: SessionState
    var recordingManager: ScreenRecordingManager

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsRowLabel(
                title: recordingManager.isRecording ? "Recording in Progress" : "Screen Recorder",
                subtitle: statusSubtitle,
                symbol: recordingManager.isRecording ? "record.circle.fill" : "record.circle",
                color: recordingManager.isRecording ? .red : .accentColor
            )
            Spacer()

            if recordingManager.isRecording {
                Text(recordingManager.formattedElapsedTime)
                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.red)
            }

            Button {
                state.toggleRecording()
            } label: {
                Label(
                    recordingManager.isRecording ? "Stop" : "Start Recording",
                    systemImage: recordingManager.isRecording ? "stop.fill" : "record.circle"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(recordingManager.isRecording ? .red : .accentColor)
            .disabled(recordingManager.isBusy || !state.isAppEnabled)
        }
    }

    private var statusSubtitle: String {
        if recordingManager.isRecording {
            let display = recordingManager.activeDisplayName ?? "Display"
            let res = recordingManager.activeResolutionLabel ?? ""
            return "\(display) · \(res) · \(recordingManager.formattedFileSize)"
        }
        return "Toggle globally with \(state.shortcut(for: .toggleRecording).displayString). Zero CPU when idle."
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
        .toggleRecording,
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
        let duplicates = duplicateShortcuts
        Form {
            Section("Global & App") {
                ForEach(appActions) { action in
                    shortcutEditorRow(for: action, duplicates: duplicates)
                }
            }

            Section("Tools & Canvas") {
                ForEach(toolActions) { action in
                    shortcutEditorRow(for: action, duplicates: duplicates)
                }
            }

            Section("Built-In Controls") {
                readOnlyRow(action: "Select Pen Color (1–5) / Sharpie Color (1–4)", keys: "1 – 5", symbol: "paintpalette", color: .pink)
                readOnlyRow(action: "Increase / Decrease Pen Width", keys: "+ / -", symbol: "plus.forwardslash.minus", color: .blue)
                readOnlyRow(action: "Clear Canvas (Alternate)", keys: "⌫ / ⌦", symbol: "delete.left", color: .red)
                readOnlyRow(action: "Resize Focus Circle", keys: "Scroll or [ / ]", symbol: "scope", color: .indigo)
                readOnlyRow(action: "Previous / Next Whiteboard Scene", keys: ", / .", symbol: "rectangle.stack", color: .teal)
                readOnlyRow(action: "Undo / Redo", keys: "⌘Z / ⌘⇧Z", symbol: "arrow.uturn.backward", color: .orange)
                readOnlyRow(action: "Hide Overlay", keys: "Esc", symbol: "escape", color: .secondary)
            }

            if state.hasCustomShortcuts {
                Section {
                    HStack {
                        Spacer()
                        Button {
                            state.resetAllShortcuts()
                        } label: {
                            Label("Reset All Shortcuts to Defaults", systemImage: "arrow.counterclockwise")
                        }
                        Spacer()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func iconInfo(for action: ShortcutAction) -> (symbol: String, color: Color) {
        switch action {
        case .toggleOverlay: return ("pencil.and.outline", .blue)
        case .toggleKeystrokes: return ("command.square", .indigo)
        case .toggleCamera: return ("video", .teal)
        case .cycleCameraPosition: return ("pip.swap", .purple)
        case .toggleRecording: return ("record.circle", .red)
        case .openSettings: return ("gearshape", .secondary)
        case .quit: return ("power", .red)
        case .pen: return ("pencil.tip", .blue)
        case .sharpie: return ("highlighter", .orange)
        case .fill: return ("drop.fill", .cyan)
        case .eraser: return ("eraser", .pink)
        case .select: return ("lasso", .purple)
        case .focus: return ("scope", .indigo)
        case .toggleBoard: return ("rectangle.on.rectangle", .teal)
        case .cycleBoardPattern: return ("grid", .green)
        case .captureScene: return ("camera.viewfinder", .orange)
        case .toggleToolbar: return ("dock.rectangle", .blue)
        case .clearCanvas: return ("trash", .red)
        }
    }

    private func shortcutEditorRow(for action: ShortcutAction, duplicates: Set<KeyShortcut>) -> some View {
        let current = state.shortcut(for: action)
        let isDuplicate = duplicates.contains(current)
        let icon = iconInfo(for: action)

        return HStack {
            HStack(spacing: 10) {
                SettingsIconBadge(symbol: icon.symbol, color: icon.color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(action.title)
                    if isDuplicate {
                        Text("Conflicts with another shortcut")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
            Spacer()
            HotkeyRecorderView(
                shortcut: Binding(
                    get: { state.shortcut(for: action) },
                    set: { state.setShortcut($0, for: action) }
                ),
                defaultShortcut: action.defaultShortcut,
                requiresModifier: action.requiresModifier,
                onSuspendGlobalHotkeys: { state.onSuspendGlobalHotkeys?($0) }
            )
        }
    }

    private func readOnlyRow(action: String, keys: String, symbol: String, color: Color) -> some View {
        HStack {
            SettingsRowLabel(title: action, symbol: symbol, color: color)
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
                Toggle(isOn: $updateManager.checkAutomatically) {
                    SettingsRowLabel(
                        title: "Check for Updates Automatically",
                        symbol: "arrow.triangle.2.circlepath",
                        color: .blue
                    )
                }

                HStack(alignment: .center, spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        SettingsIconBadge(
                            symbol: "arrow.down.circle",
                            color: updateManager.availableRelease != nil ? .green : .blue
                        )
                        .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Software Updates")
                            updateStatusLabel
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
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
                    SettingsRowLabel(title: "Source Code", symbol: "chevron.left.forwardslash.chevron.right", color: .purple)
                    Spacer()
                    Link("github.com/pyjamacafe/ScreenScribble", destination: repositoryURL)
                }

                HStack {
                    SettingsRowLabel(title: "Releases & Changelog", symbol: "tag", color: .orange)
                    Spacer()
                    Button("Open GitHub Releases…") {
                        updateManager.openReleasesPage()
                    }
                    .buttonStyle(.link)
                }

                HStack {
                    SettingsRowLabel(title: "License", symbol: "doc.plaintext", color: .secondary)
                    Spacer()
                    Text("MIT License")
                        .foregroundStyle(.secondary)
                }

                HStack {
                    SettingsRowLabel(title: "Author", symbol: "person.crop.circle", color: .teal)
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
