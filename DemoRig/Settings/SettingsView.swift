import AppKit
import AVFoundation
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class SettingsNavigationState {
    var selectedTab: SettingsView.SettingsTab

    init(selectedTab: SettingsView.SettingsTab = .general) {
        self.selectedTab = selectedTab
    }
}

/// Native macOS Settings / Preferences window with a left sidebar, centered app identity header,
/// and bottom-left update controls. Unloaded completely when closed so idle memory and CPU remain minimal.
struct SettingsView: View {
    enum SettingsTab: String, CaseIterable, Identifiable {
        case general
        case annotations
        case whiteboard
        case keystrokes
        case camera
        case recording
        case utilities
        case permissions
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
            case .utilities: return "Utilities"
            case .permissions: return "Permissions"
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
            case .camera: return CameraDeviceInfo.featureSymbolName
            case .recording: return "record.circle"
            case .utilities: return "wrench.and.screwdriver"
            case .permissions: return "checkmark.shield"
            case .shortcuts: return "keyboard"
            case .about: return "info.circle"
            }
        }

        var summary: String {
            switch self {
            case .general:
                return "Control how DemoRig starts, choose which monitors allow overlays, and enable optional troubleshooting logs."
            case .annotations:
                return "Draw directly over any app, code editor, or slide deck using Pen, glowing Sharpie, Flood Fill, Eraser, and a cursor-following Focus Spotlight."
            case .whiteboard:
                return "Switch from transparent screen drawing to a full-screen Whiteboard or Blackboard with dot/grid/ruled patterns, custom Light & Dark palettes, saved scenes, and automatic .wb backups."
            case .keystrokes:
                return "Display the keys and shortcuts you press in a floating pill overlay—great for coding tutorials and live demos. Password fields are always hidden automatically."
            case .camera:
                return "Float one or more explicitly selected webcam or iPhone (Continuity Camera) feeds with tabbed per-camera setup, optional captions, shapes, corners, hover-fade, and edge tucking."
            case .recording:
                return "Record your screen, annotations, keystrokes, camera overlays, and audio natively at crisp 2K Retina quality using Apple hardware encoding (0% CPU when idle)."
            case .utilities:
                return "Everyday macOS utilities that run independently of DemoRig's annotation and presentation tools."
            case .permissions:
                return "Track all macOS privacy permissions, remove stale entries and cycle through re-adding them one by one, or reset app settings to factory defaults."
            case .shortcuts:
                return "Customize global hotkeys that work from any app and quick single-key tool shortcuts while the annotation canvas is active."
            case .about:
                return "Check for new releases, see your installed version, and access DemoRig's documentation and source repository."
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Bindable var state: SessionState
    @Bindable var updateManager: UpdateManager
    @Bindable var keystrokeMonitor: KeystrokeMonitor
    @Bindable var cameraCaptureManager: CameraCaptureManager
    @Bindable var virtualDisplayManager: VirtualDisplayManager
    @Bindable var recordingManager: ScreenRecordingManager
    @Bindable var keyboardCleaningManager: KeyboardCleaningModeManager
    @Bindable var permissionsManager: PermissionsManager
    @Bindable var navigation: SettingsNavigationState
    var onPresentPermissionWizard: ((PermissionWizardMode) -> Void)?
    var onResetAllSettings: (() -> Void)?
    var onRestartApp: (() -> Void)?

    init(
        state: SessionState,
        updateManager: UpdateManager,
        keystrokeMonitor: KeystrokeMonitor,
        cameraCaptureManager: CameraCaptureManager,
        virtualDisplayManager: VirtualDisplayManager,
        recordingManager: ScreenRecordingManager,
        keyboardCleaningManager: KeyboardCleaningModeManager = KeyboardCleaningModeManager(),
        permissionsManager: PermissionsManager,
        navigation: SettingsNavigationState? = nil,
        onPresentPermissionWizard: ((PermissionWizardMode) -> Void)? = nil,
        onResetAllSettings: (() -> Void)? = nil,
        onRestartApp: (() -> Void)? = nil
    ) {
        self.state = state
        self.updateManager = updateManager
        self.keystrokeMonitor = keystrokeMonitor
        self.cameraCaptureManager = cameraCaptureManager
        self.virtualDisplayManager = virtualDisplayManager
        self.recordingManager = recordingManager
        self.keyboardCleaningManager = keyboardCleaningManager
        self.permissionsManager = permissionsManager
        self.navigation = navigation ?? SettingsNavigationState()
        self.onPresentPermissionWizard = onPresentPermissionWizard
        self.onResetAllSettings = onResetAllSettings
        self.onRestartApp = onRestartApp
    }

    private var selectedTab: SettingsTab {
        navigation.selectedTab
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .zIndex(1)
            detailPane
        }
        .frame(width: 780, height: 620)
        .background(SettingsWindowConfigurator())
    }

    private var sidebar: some View {
        let sidebarShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(spacing: 0) {
            // Centered App Icon + App Name header below the titlebar safe area
            VStack(spacing: 7) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 48, height: 48)
                    .shadow(color: .black.opacity(0.14), radius: 4, y: 2)

                Text("DemoRig")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 14)
            .padding(.bottom, 12)

            // Vertical tab list (hover state isolated per row so hovering never redraws detailPane)
            VStack(spacing: 3) {
                ForEach(SettingsTab.allCases) { tab in
                    SettingsSidebarTabButton(
                        title: tab.title,
                        symbolName: tab.symbolName,
                        isSelected: selectedTab == tab,
                        badgeColor: sidebarBadgeColor(for: tab)
                    ) {
                        navigation.selectedTab = tab
                    }
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 8)

            // Bottom update action & version footer (isolated subview so download ticks never redraw detailPane)
            SettingsSidebarFooterView(updateManager: updateManager)
        }
        .frame(width: 196)
        .frame(maxHeight: .infinity)
        .glassEffect(.regular, in: sidebarShape)
        .overlay(
            sidebarShape
                .strokeBorder(
                    colorScheme == .dark
                        ? Color.white.opacity(0.14)
                        : Color.black.opacity(0.13),
                    lineWidth: 1
                )
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.13),
            radius: colorScheme == .dark ? 10 : 8,
            x: 0,
            y: 2
        )
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    private func sidebarBadgeColor(for tab: SettingsTab) -> Color? {
        switch tab {
        case .about:
            return updateManager.hasAvailableUpdate ? .accentColor : nil
        case .utilities:
            return keyboardCleaningManager.isActive ? .orange : nil
        case .permissions:
            return permissionsManager.allGranted ? nil : .orange
        default:
            return nil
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
                    GeneralSettingsPane(state: state, virtualDisplayManager: virtualDisplayManager)
                case .annotations:
                    AnnotationsSettingsPane(state: state)
                case .whiteboard:
                    WhiteboardSettingsPane(state: state)
                case .keystrokes:
                    KeystrokesSettingsPane(
                        state: state,
                        keystrokeMonitor: keystrokeMonitor,
                        onOpenPermissionsTab: { navigation.selectedTab = .permissions }
                    )
                case .camera:
                    CameraSettingsPane(
                        state: state,
                        cameraCaptureManager: cameraCaptureManager,
                        permissionsManager: permissionsManager,
                        onOpenPermissionsTab: { navigation.selectedTab = .permissions }
                    )
                case .recording:
                    RecordingSettingsPane(
                        state: state,
                        recordingManager: recordingManager,
                        onOpenPermissionsTab: { navigation.selectedTab = .permissions }
                    )
                case .utilities:
                    UtilitiesSettingsPane(
                        keyboardCleaningManager: keyboardCleaningManager,
                        onOpenPermissionsTab: { navigation.selectedTab = .permissions }
                    )
                case .permissions:
                    PermissionsSettingsPane(
                        state: state,
                        permissionsManager: permissionsManager,
                        onPresentPermissionWizard: onPresentPermissionWizard,
                        onResetAllSettings: onResetAllSettings,
                        onRestartApp: onRestartApp
                    )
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

private struct SettingsSidebarFooterView: View {
    @Bindable var updateManager: UpdateManager

    var body: some View {
        VStack(spacing: 8) {
            Divider()
                .opacity(0.45)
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
        } else if case .readyToInstallDMG(let release, let fileURL, _) = updateManager.status {
            Button {
                updateManager.openDownloadedInstaller(fileURL)
            } label: {
                Label("Open \(release.tagName)", systemImage: "externaldrive.badge.checkmark")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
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
}

/// Sidebar tab row isolating hover state so pointer movement only updates the hovered row.
private struct SettingsSidebarTabButton: View {
    let title: String
    let symbolName: String
    let isSelected: Bool
    let badgeColor: Color?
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
                if let badgeColor {
                    Circle()
                        .fill(badgeColor)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.17))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
                        )
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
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
        ?? NSApplication.shared.windows.first(where: { $0.isVisible && $0.title == "DemoRig Settings" }) {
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

        SettingsWindowController.configureWindowForMissionControl(window)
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
    @Bindable var virtualDisplayManager: VirtualDisplayManager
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
                        subtitle: "Keep DemoRig ready in the menu bar when you sign in.",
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
                            let isPencilLocked = isDisplayPencilOnly || state.pencilOnlyMode
                            let pillGlass: Glass = state.pencilOnlyMode
                                ? .regular.tint(.accentColor)
                                : (isDisplayPencilOnly ? .regular.tint(.accentColor).interactive() : .regular.interactive())
                            Button {
                                state.setPencilOnly(!isDisplayPencilOnly, for: display.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "applepencil")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text("Pencil Only")
                                        .font(.caption.weight(.medium))
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .foregroundStyle(isPencilLocked ? Color.white : Color.primary)
                                .opacity(state.pencilOnlyMode ? 0.72 : 1.0)
                                .glassEffect(pillGlass, in: Capsule())
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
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

            Section("Virtual Screen") {
                Toggle(isOn: Binding(
                    get: { virtualDisplayManager.isActive },
                    set: { enabled in
                        if enabled {
                            virtualDisplayManager.enable(
                                preset: state.virtualDisplayPreset,
                                autoMirror: state.virtualDisplayAutoMirror,
                                autoHideMenuBar: state.virtualDisplayAutoHideMenuBar,
                                autoHideDock: state.virtualDisplayAutoHideDock
                            )
                        } else {
                            virtualDisplayManager.disable()
                        }
                    }
                )) {
                    SettingsRowLabel(
                        title: "Enable Virtual Screen",
                        subtitle: virtualDisplayManager.statusSummary ?? "Creates a crisp 16:9 HiDPI virtual display for demos and recordings.",
                        symbol: "display",
                        color: virtualDisplayManager.isActive ? .green : .indigo
                    )
                }

                if let error = virtualDisplayManager.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Picker(selection: Binding(
                    get: { state.virtualDisplayPreset },
                    set: { preset in
                        state.virtualDisplayPreset = preset
                        if virtualDisplayManager.isActive {
                            virtualDisplayManager.updatePreset(preset, autoMirror: state.virtualDisplayAutoMirror)
                        }
                    }
                )) {
                    ForEach(VirtualDisplayPreset.allCases) { preset in
                        Text(preset.menuTitle).tag(preset)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Resolution Preset",
                        symbol: "sparkles.tv",
                        color: .purple
                    )
                }

                Toggle(isOn: Binding(
                    get: { state.virtualDisplayAutoMirror },
                    set: { newValue in
                        state.virtualDisplayAutoMirror = newValue
                        virtualDisplayManager.setAutoMirror(newValue)
                    }
                )) {
                    SettingsRowLabel(
                        title: "Auto-Mirror Mac Display",
                        subtitle: "Automatically mirrors your built-in or primary display to the 16:9 Virtual Screen.",
                        symbol: "rectangle.on.rectangle",
                        color: .blue
                    )
                }

                Toggle(isOn: Binding(
                    get: { state.virtualDisplayAutoHideMenuBar },
                    set: { newValue in
                        state.virtualDisplayAutoHideMenuBar = newValue
                        virtualDisplayManager.setAutoHideDesktopChrome(
                            menuBar: newValue,
                            dock: state.virtualDisplayAutoHideDock
                        )
                    }
                )) {
                    SettingsRowLabel(
                        title: "Auto-Hide Menu Bar",
                        subtitle: "Hides the macOS menu bar while the Virtual Screen is active and restores your prior setting when deactivated.",
                        symbol: "menubar.arrow.up.rectangle",
                        color: .indigo
                    )
                }

                Toggle(isOn: Binding(
                    get: { state.virtualDisplayAutoHideDock },
                    set: { newValue in
                        state.virtualDisplayAutoHideDock = newValue
                        virtualDisplayManager.setAutoHideDesktopChrome(
                            menuBar: state.virtualDisplayAutoHideMenuBar,
                            dock: newValue
                        )
                    }
                )) {
                    SettingsRowLabel(
                        title: "Auto-Hide Dock",
                        subtitle: "Hides the macOS Dock while the Virtual Screen is active and restores your prior setting when deactivated.",
                        symbol: "dock.arrow.down.rectangle",
                        color: .indigo
                    )
                }

                Text("Menu bar and Dock auto-hide follow Virtual Screen activation, so you can start and stop multiple recordings without them showing or hiding each time.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Debug Mode") {
                Toggle(isOn: $state.diagnosticLoggingEnabled) {
                    SettingsRowLabel(
                        title: "Debug Mode",
                        subtitle: state.diagnosticLoggingEnabled
                            ? "Recording pointer, stylus, touch, focus, and overlay events locally to ~/DemoRig-diagnostics.log."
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
                                Text("Tip: Turn on **Debug Mode**, reproduce the problem, then click **Reveal** and attach `~/DemoRig-diagnostics.log` to your GitHub issue.")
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
                            .accessibilityLabel("Pen color: \(color.title)")
                            .accessibilityAddTraits(state.penColor == color ? .isSelected : [])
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
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Click to cycle thickness: Fine → Medium → Bold")
                    .accessibilityLabel("Stroke width")
                    .accessibilityValue("\(state.penWidth.title), \(state.penWidth.displayPoints)")
                }

                HStack {
                    SettingsRowLabel(
                        title: "Stroke Smoothing",
                        subtitle: "Corner-preserving Taubin smoothing (Tissue-Box v3.2 curve).",
                        symbol: "waveform.path",
                        color: .indigo
                    )
                    Slider(value: $state.strokeSmoothing, in: SessionState.strokeSmoothingRange, step: 0.05)
                    Text("\(SessionState.strokeSmoothingDescriptor(for: state.strokeSmoothing)) · \(Int((state.strokeSmoothing * 100).rounded()))%")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .trailing)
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
                                    .shadow(color: color.swiftUIColor.opacity(0.25), radius: 1.0, y: 0)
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
                            .accessibilityLabel("Sharpie glow color: \(color.title)")
                            .accessibilityAddTraits(state.sharpieColor == color ? .isSelected : [])
                        }
                    }
                }

                if !state.sharpiePersistent {
                    HStack {
                        SettingsRowLabel(title: "Fade Timeout", symbol: "timer", color: .orange)
                        Slider(value: $state.sharpieFadeDuration, in: SessionState.sharpieFadeDurationRange, step: 0.05)
                        Text(
                            Int((state.sharpieFadeDuration * 100).rounded()) % 10 == 0
                                ? String(format: "%.1fs", state.sharpieFadeDuration)
                                : String(format: "%.2fs", state.sharpieFadeDuration)
                        )
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .trailing)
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
                    Slider(value: $state.focusDimOpacity, in: SessionState.focusDimOpacityRange, step: 0.05)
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

/// Coordinates `NSColorPanel.shared` for Whiteboard / Blackboard palette swatches so the picker opens
/// centered over the Settings window, stays synced by swatch UUID across edits, and detaches cleanly.
@MainActor
@Observable
final class SettingsColorPanelCoordinator {
    @MainActor
    private final class TargetRelay: NSObject {
        var onColorChanged: (@MainActor (NSColorPanel) -> Void)?

        @objc func colorChanged(_ sender: NSColorPanel) {
            onColorChanged?(sender)
        }
    }

    private(set) var activeColorID: UUID?

    @ObservationIgnored private var activeMode: BoardMode?
    @ObservationIgnored private weak var state: SessionState?
    @ObservationIgnored private var isAttachedToPanel: Bool = false
    @ObservationIgnored private let targetRelay = TargetRelay()
    @ObservationIgnored private var closeObserver: NSObjectProtocol?

    init() {
        targetRelay.onColorChanged = { [weak self] panel in
            self?.handleColorPanelChanged(panel)
        }
    }

    isolated deinit {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
        detach(closePanel: true)
    }

    nonisolated static func centeredPanelOrigin(
        panelSize: NSSize,
        over hostFrame: NSRect,
        visibleScreenFrame: NSRect,
        inset: CGFloat = 8
    ) -> NSPoint {
        let minX = visibleScreenFrame.minX + inset
        let maxX = visibleScreenFrame.maxX - panelSize.width - inset
        let rawX = round(hostFrame.midX - panelSize.width * 0.5)
        let clampedX: CGFloat = maxX >= minX
            ? min(max(rawX, minX), maxX)
            : round(visibleScreenFrame.midX - panelSize.width * 0.5)

        let minY = visibleScreenFrame.minY + inset
        let maxY = visibleScreenFrame.maxY - panelSize.height - inset
        let rawY = round(hostFrame.midY - panelSize.height * 0.5)
        let clampedY: CGFloat = maxY >= minY
            ? min(max(rawY, minY), maxY)
            : round(visibleScreenFrame.midY - panelSize.height * 0.5)

        return NSPoint(x: clampedX, y: clampedY)
    }

    func present(for entry: BoardPaletteColor, mode: BoardMode, state: SessionState) {
        let panel = NSColorPanel.shared
        ensureCloseObserver(for: panel)

        panel.showsAlpha = false
        panel.isContinuous = true

        // Detach before syncing the initial color so NSColorPanel doesn't bounce back a redundant write.
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.color = entry.nsColor

        self.state = state
        self.activeMode = mode
        self.activeColorID = entry.id
        self.isAttachedToPanel = true

        panel.setTarget(targetRelay)
        panel.setAction(#selector(TargetRelay.colorChanged(_:)))

        let hostWindow = NSApplication.shared.windows.first(where: {
            $0.isVisible && $0.title == "DemoRig Settings"
        }) ?? NSApplication.shared.keyWindow

        if let hostWindow {
            let visibleFrame = (hostWindow.screen ?? NSScreen.main)?.visibleFrame ?? hostWindow.frame
            let initialOrigin = Self.centeredPanelOrigin(
                panelSize: panel.frame.size,
                over: hostWindow.frame,
                visibleScreenFrame: visibleFrame
            )
            panel.setFrameOrigin(initialOrigin)
            panel.orderFront(nil)

            // Re-center once after orderFront in case AppKit resized NSColorPanel on first presentation.
            let settledOrigin = Self.centeredPanelOrigin(
                panelSize: panel.frame.size,
                over: hostWindow.frame,
                visibleScreenFrame: visibleFrame
            )
            if settledOrigin != panel.frame.origin {
                panel.setFrameOrigin(settledOrigin)
            }
        } else {
            panel.center()
            panel.orderFront(nil)
        }
    }

    func detachIfActive(colorID: UUID) {
        guard activeColorID == colorID else { return }
        detach(closePanel: false)
    }

    func detach(closePanel: Bool = false) {
        let wasAttached = isAttachedToPanel
        isAttachedToPanel = false
        activeColorID = nil
        activeMode = nil
        state = nil

        guard NSColorPanel.sharedColorPanelExists else { return }
        let panel = NSColorPanel.shared
        if wasAttached {
            panel.setTarget(nil)
            panel.setAction(nil)
        }
        if closePanel && panel.isVisible {
            panel.close()
        }
    }

    private func ensureCloseObserver(for panel: NSColorPanel) {
        guard closeObserver == nil else { return }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.detach(closePanel: false)
            }
        }
    }

    private func handleColorPanelChanged(_ sender: NSColorPanel) {
        guard let colorID = activeColorID,
              let mode = activeMode,
              let state else {
            return
        }
        let palette = state.palette(for: mode)
        guard let index = palette.firstIndex(where: { $0.id == colorID }) else {
            detach(closePanel: false)
            return
        }
        let srgbColor = sender.color.usingColorSpace(.sRGB) ?? sender.color
        state.updateBoardPaletteColor(at: index, color: Color(nsColor: srgbColor), for: mode)
    }
}

private struct WhiteboardSettingsPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var state: SessionState
    @State private var editingPaletteMode: BoardMode = .whiteboard
    @State private var colorPanelCoordinator = SettingsColorPanelCoordinator()

    private var isDarkTray: Bool {
        editingPaletteMode == .blackboard
    }

    private var boardThemeSubtitle: String {
        switch state.boardThemePreference {
        case .system:
            return "Match System (\(state.isSystemDarkMode ? "Dark" : "Light") right now)"
        case .light:
            return "Whiteboard (Light)"
        case .dark:
            return "Blackboard (Dark)"
        }
    }

    var body: some View {
        Form {
            Section("Backdrop & Pattern") {
                Picker(selection: $state.boardThemePreference) {
                    ForEach(BoardThemePreference.allCases) { theme in
                        Text(theme.shortTitle).tag(theme)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Board Theme",
                        subtitle: boardThemeSubtitle,
                        symbol: "rectangle.on.rectangle",
                        color: .blue
                    )
                }
                .pickerStyle(.segmented)

                Picker(selection: $state.boardPattern) {
                    ForEach(BoardPattern.allCases) { pattern in
                        Text(pattern.title).tag(pattern)
                    }
                } label: {
                    SettingsRowLabel(title: "Background Pattern", symbol: "grid", color: .teal)
                }
                .pickerStyle(.segmented)

                HStack {
                    SettingsRowLabel(title: "Pattern Size", symbol: "arrow.up.left.and.arrow.down.right", color: .teal)
                    Slider(value: $state.boardPatternSize, in: SessionState.boardPatternSizeRange, step: 2)
                        .disabled(state.boardPattern == .none)
                    Text("\(Int(state.boardPatternSize.rounded())) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                    if abs(state.boardPatternSize - SessionState.defaultBoardPatternSize) > 0.5 {
                        Button("Reset") {
                            state.boardPatternSize = SessionState.defaultBoardPatternSize
                        }
                        .controlSize(.small)
                    }
                }

                Toggle(isOn: $state.boardWarmPaper) {
                    SettingsRowLabel(
                        title: "Warm Paper",
                        subtitle: "Applies a soft warm paper tint and matching guide lines on Light Whiteboard.",
                        symbol: "cup.and.saucer",
                        color: .orange
                    )
                }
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
                            colorPanelCoordinator.detach(closePanel: false)
                            state.resetBoardPalette(for: editingPaletteMode)
                        } label: {
                            Label("Reset", systemImage: "arrow.counterclockwise")
                        }
                        .controlSize(.small)
                    }

                    HStack(alignment: .top, spacing: 10) {
                        ForEach(Array(palette.enumerated()), id: \.element.id) { index, entry in
                            let isSelectedOrEditing =
                                state.selectedBoardPaletteIndex == index ||
                                colorPanelCoordinator.activeColorID == entry.id

                            VStack(spacing: 5) {
                                Button {
                                    state.selectedBoardPaletteIndex = index
                                    colorPanelCoordinator.present(for: entry, mode: editingPaletteMode, state: state)
                                } label: {
                                    ZStack {
                                        Circle()
                                            .fill(entry.swiftUIColor)
                                            .frame(width: 26, height: 26)
                                            .overlay {
                                                Circle()
                                                    .strokeBorder(
                                                        isDarkTray ? Color.white.opacity(0.30) : Color.black.opacity(0.22),
                                                        lineWidth: 0.9
                                                    )
                                            }

                                        if isSelectedOrEditing {
                                            Circle()
                                                .strokeBorder(Color.accentColor, lineWidth: 2.2)
                                                .frame(width: 32, height: 32)
                                        }
                                    }
                                    .frame(width: 32, height: 32)
                                }
                                .buttonStyle(SettingsPressButtonStyle(pressedScale: 0.92))
                                .help("Edit \(entry.name)")
                                .accessibilityLabel("\(isDarkTray ? "Dark" : "Light") board color \(index + 1): \(entry.name)")
                                .accessibilityHint("Opens color picker")
                                .accessibilityAddTraits(isSelectedOrEditing ? .isSelected : [])

                                if palette.count > 1 {
                                    Button {
                                        colorPanelCoordinator.detachIfActive(colorID: entry.id)
                                        state.removeBoardPaletteColor(at: index, for: editingPaletteMode)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 13))
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(
                                                isDarkTray ? Color(red: 0.10, green: 0.11, blue: 0.13) : Color.white,
                                                isDarkTray ? Color.white.opacity(0.84) : Color.black.opacity(0.55)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove color")
                                    .accessibilityLabel("Remove \(entry.name)")
                                }
                            }
                        }

                        if palette.count < 9 {
                            Button {
                                state.addBoardPaletteColor(for: editingPaletteMode)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(
                                        isDarkTray ? Color.white.opacity(0.85) : Color.black.opacity(0.55)
                                    )
                            }
                            .buttonStyle(.plain)
                            .frame(width: 28, height: 32)
                            .help("Add custom color to \(isDarkTray ? "Blackboard" : "Whiteboard") palette")
                            .accessibilityLabel("Add custom color to \(isDarkTray ? "Blackboard" : "Whiteboard") palette")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isDarkTray
                                  ? Color(red: 0.10, green: 0.11, blue: 0.13)
                                  : Color(red: 0.97, green: 0.97, blue: 0.98))
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                isDarkTray ? Color.white.opacity(0.16) : Color.black.opacity(0.12),
                                lineWidth: 0.75
                            )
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
            state.refreshSystemAppearance(applyIfBoardActive: false)
            editingPaletteMode = state.preferredBoardStyle == .blackboard ? .blackboard : .whiteboard
        }
        .onChange(of: colorScheme) { _, _ in
            state.refreshSystemAppearance()
        }
        .onChange(of: state.boardThemePreference) { _, _ in
            editingPaletteMode = state.preferredBoardStyle == .blackboard ? .blackboard : .whiteboard
        }
        .onChange(of: editingPaletteMode) { _, _ in
            colorPanelCoordinator.detach(closePanel: false)
        }
        .onDisappear {
            colorPanelCoordinator.detach(closePanel: true)
        }
    }
}

// MARK: - Keystrokes Pane

private struct KeystrokesSettingsPane: View {
    @Bindable var state: SessionState
    @Bindable var keystrokeMonitor: KeystrokeMonitor
    var onOpenPermissionsTab: () -> Void = {}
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
                        subtitle: state.isAppEnabled
                            ? "Works independently of the drawing overlay. Toggle globally with \(state.shortcut(for: .toggleKeystrokes).displayString)."
                            : "DemoRig Tools are deactivated. Activate Tools (\(state.shortcut(for: .toggleAppEnabled).displayString)) to show keystrokes.",
                        symbol: "keyboard",
                        color: .blue
                    )
                }
                .disabled(!state.isAppEnabled)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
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
                                        : "Requires Accessibility access. Track, grant, or reset permissions in the Permissions tab."
                                )
                                .font(.caption)
                                .foregroundStyle(keystrokeMonitor.hasPermission ? Color.green : Color.orange)
                            }
                        }
                        Spacer()
                        if keystrokeMonitor.hasPermission {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                        } else {
                            Button("Open Settings…") {
                                keystrokeMonitor.openAccessibilitySettings()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        Button("Manage…") {
                            onOpenPermissionsTab()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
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
                    GlassEffectContainer(spacing: 8) {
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
                                        .foregroundStyle(.primary)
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
        .task(id: keystrokeMonitor.hasPermission) {
            guard !keystrokeMonitor.hasPermission else { return }
            // While this Settings tab is open and awaiting permission, re-check every 1.5s
            // so the badge flips to granted automatically (cancelled on disappear -> 0% idle CPU).
            while !Task.isCancelled && !keystrokeMonitor.hasPermission {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled, !keystrokeMonitor.hasPermission else { break }
                keystrokeMonitor.refreshPermissionStatus()
            }
        }
    }

    private func previewPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .monospaced()
            .foregroundStyle(.primary)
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

private enum CameraPaneTab: Hashable {
    case overview
    case camera(String)
}

private struct CameraConfigTabButton: View {
    let tabID: CameraPaneTab
    let namespace: Namespace.ID
    let title: String
    let symbolName: String
    let statusDotColor: Color?
    let badgeText: String?
    let isSelected: Bool
    let helpText: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let statusDotColor {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                }
                Image(systemName: symbolName)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let badgeText {
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Color.white : Color.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            (isSelected ? Color.white.opacity(0.24) : Color.primary.opacity(0.08)),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .frame(maxWidth: 196)
            .glassEffect(
                isSelected ? .regular.tint(.accentColor).interactive() : .regular.interactive(),
                in: Capsule()
            )
            .glassEffectID(tabID, in: namespace)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(helpText)
    }
}

private struct CameraCaptionPillPreview: NSViewRepresentable {
    let style: CameraCaptionStyle
    let previewLayout: CameraCaptionLayout

    func makeNSView(context: Context) -> CameraCaptionPillView {
        CameraCaptionPillView(frame: .zero)
    }

    func updateNSView(_ nsView: CameraCaptionPillView, context: Context) {
        nsView.update(style: style, layout: previewLayout)
    }
}

private struct CameraSettingsPane: View {
    @Bindable var state: SessionState
    @Bindable var cameraCaptureManager: CameraCaptureManager
    @Bindable var permissionsManager: PermissionsManager
    var onOpenPermissionsTab: () -> Void = {}

    @State private var activeSubTab: CameraPaneTab = .overview
    @State private var selectedOrientation: CameraOrientation = .landscape

    private var resolvedSubTab: CameraPaneTab {
        if case .camera(let id) = activeSubTab, state.isCameraSelected(id) {
            return .camera(id)
        }
        return .overview
    }

    private func disconnectCamera(_ cameraID: String) {
        let currentIndex = state.selectedCameraIDs.firstIndex(of: cameraID)
        let wasViewingThisTab = (activeSubTab == .camera(cameraID))
        state.setCameraSelected(false, for: cameraID)
        if wasViewingThisTab {
            if let currentIndex, !state.selectedCameraIDs.isEmpty {
                let nextIndex = min(currentIndex, state.selectedCameraIDs.count - 1)
                let nextID = state.selectedCameraIDs[nextIndex]
                activeSubTab = .camera(nextID)
                state.editingCameraID = nextID
            } else {
                activeSubTab = .overview
            }
        }
    }

    var body: some View {
        let currentTab = resolvedSubTab

        VStack(spacing: 0) {
            CameraTabStripView(
                state: state,
                cameraCaptureManager: cameraCaptureManager,
                currentTab: currentTab,
                onSelectTab: { tab in
                    if case .camera(let cameraID) = tab {
                        state.editingCameraID = cameraID
                    }
                    activeSubTab = tab
                }
            )

            Form {
                switch currentTab {
                case .overview:
                    CameraOverviewSectionsView(
                        state: state,
                        cameraCaptureManager: cameraCaptureManager,
                        permissionsManager: permissionsManager,
                        onOpenPermissionsTab: onOpenPermissionsTab,
                        onConfigureCamera: { cameraID in
                            state.editingCameraID = cameraID
                            activeSubTab = .camera(cameraID)
                        },
                        onDisconnectCamera: disconnectCamera
                    )
                case .camera(let cameraID):
                    CameraConfigSectionsView(
                        state: state,
                        cameraCaptureManager: cameraCaptureManager,
                        cameraID: cameraID,
                        selectedOrientation: $selectedOrientation,
                        onDisconnectCamera: disconnectCamera
                    )
                }
            }
            .formStyle(.grouped)
        }
        .onAppear {
            cameraCaptureManager.refreshAuthorizationStatus()
            cameraCaptureManager.refreshDevices()
            state.rememberCameraNames(cameraCaptureManager.availableDevices)
            if case .camera(let id) = activeSubTab, !state.isCameraSelected(id) {
                activeSubTab = .overview
            }
        }
        .onChange(of: cameraCaptureManager.availableDevices) { _, updated in
            state.rememberCameraNames(updated)
        }
        .onChange(of: state.selectedCameraIDs) { _, updated in
            if case .camera(let id) = activeSubTab, !updated.contains(id) {
                activeSubTab = .overview
            }
        }
    }
}

private struct CameraTabStripView: View {
    @Bindable var state: SessionState
    @Bindable var cameraCaptureManager: CameraCaptureManager
    let currentTab: CameraPaneTab
    let onSelectTab: (CameraPaneTab) -> Void
    @Namespace private var tabGlassNamespace

    private func statusDotColor(for cameraID: String, isConnected: Bool) -> Color {
        guard isConnected else { return .secondary.opacity(0.45) }
        guard state.isCameraEnabled(cameraID) else { return .orange }
        if state.showCameraOverlay && cameraCaptureManager.activeDeviceIDs.contains(cameraID) {
            return .green
        }
        return .teal
    }

    var body: some View {
        let devices = cameraCaptureManager.availableDevices
        let deviceByID = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0) })

        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    CameraConfigTabButton(
                        tabID: .overview,
                        namespace: tabGlassNamespace,
                        title: "Cameras",
                        symbolName: CameraDeviceInfo.featureSymbolName,
                        statusDotColor: nil,
                        badgeText: state.selectedCameraIDs.isEmpty ? nil : "\(state.selectedCameraIDs.count)",
                        isSelected: currentTab == .overview,
                        helpText: "Manage active/connected and available cameras"
                    ) {
                        onSelectTab(.overview)
                    }

                    if !state.selectedCameraIDs.isEmpty {
                        Divider()
                            .frame(height: 16)
                            .padding(.horizontal, 2)

                        ForEach(state.selectedCameraIDs, id: \.self) { cameraID in
                            let live = deviceByID[cameraID]
                            let name = state.displayName(forCameraID: cameraID, connectedDevices: devices)
                            let symbol = live?.symbolName ?? CameraDeviceInfo.symbolName(forName: name, isExternal: false)
                            let dotColor = statusDotColor(for: cameraID, isConnected: live != nil)
                            let layerIndex = state.profile(for: cameraID).layerIndex
                            let statusText: String = {
                                guard live != nil else { return "\(name) (Offline)" }
                                if !state.isCameraEnabled(cameraID) { return "\(name) (Hidden)" }
                                if state.showCameraOverlay && cameraCaptureManager.activeDeviceIDs.contains(cameraID) {
                                    return "\(name) (Live)"
                                }
                                return "\(name) (Connected)"
                            }()

                            CameraConfigTabButton(
                                tabID: .camera(cameraID),
                                namespace: tabGlassNamespace,
                                title: name,
                                symbolName: symbol,
                                statusDotColor: dotColor,
                                badgeText: "#\(layerIndex)",
                                isSelected: currentTab == .camera(cameraID),
                                helpText: "\(statusText) · Layer #\(layerIndex) (lower stays on top)"
                            ) {
                                onSelectTab(.camera(cameraID))
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
    }
}

private struct CameraOverviewSectionsView: View {
    @Bindable var state: SessionState
    @Bindable var cameraCaptureManager: CameraCaptureManager
    @Bindable var permissionsManager: PermissionsManager
    let onOpenPermissionsTab: () -> Void
    let onConfigureCamera: (String) -> Void
    let onDisconnectCamera: (String) -> Void

    private func updateProfile(for id: String, _ mutate: (inout CameraDeviceProfile) -> Void) {
        var updated = state.profile(for: id)
        mutate(&updated)
        state.setProfile(updated, for: id)
    }

    var body: some View {
        let devices = cameraCaptureManager.availableDevices
        let deviceByID = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0) })
        let selectedIDs = state.selectedCameraIDs
        let unselectedDevices = devices.filter { !state.isCameraSelected($0.id) }

        Section("Floating Camera Overlays") {
            Toggle(isOn: $state.showCameraOverlay) {
                SettingsRowLabel(
                    title: "Show Camera Overlays",
                    subtitle: state.isAppEnabled
                        ? "Float your selected live cameras above annotations. Toggle globally with \(state.shortcut(for: .toggleCamera).displayString)."
                        : "DemoRig Tools are deactivated. Activate Tools (\(state.shortcut(for: .toggleAppEnabled).displayString)) to show camera overlays.",
                    symbol: CameraDeviceInfo.featureSymbolName,
                    color: .blue
                )
            }
            .disabled(!state.isAppEnabled)

            if state.showCameraOverlay && selectedIDs.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.orange)
                    Text("No cameras are selected yet. Click **Connect** on a camera under Available Cameras below to start displaying it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
                                Text("Granted — only selected cameras connect, and shut off completely when hidden (0% idle CPU).")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else if cameraCaptureManager.isPermissionDenied {
                                Text("Denied — enable DemoRig in System Settings → Privacy & Security → Camera.")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            } else {
                                Text("Prompted only when you enable Camera Overlays with a selected camera.")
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
                        Button("Open Settings…") {
                            cameraCaptureManager.openCameraPrivacySettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button("Grant Access") {
                            Task {
                                let granted = await cameraCaptureManager.requestAccessIfNeeded()
                                permissionsManager.recordExternalPermissionCheck(for: .camera, granted: granted)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button("Manage…") {
                        onOpenPermissionsTab()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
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

        Section(selectedIDs.isEmpty ? "Active / Connected Cameras" : "Active / Connected Cameras (\(selectedIDs.count))") {
            if selectedIDs.isEmpty {
                HStack(spacing: 10) {
                    SettingsIconBadge(symbol: CameraDeviceInfo.emptySelectionSymbolName, color: .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No Cameras Selected")
                            .fontWeight(.medium)
                        Text("Only cameras you explicitly connect appear in the menu bar and get a configuration tab above.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            } else {
                ForEach(selectedIDs, id: \.self) { cameraID in
                    let live = deviceByID[cameraID]
                    let name = state.displayName(forCameraID: cameraID, connectedDevices: devices)
                    let isConnected = (live != nil)
                    let isEnabled = state.isCameraEnabled(cameraID)
                    let isLiveCapturing = isConnected && isEnabled && state.showCameraOverlay && cameraCaptureManager.activeDeviceIDs.contains(cameraID)
                    let deviceProfile = state.profile(for: cameraID)
                    let symbol = live?.symbolName ?? CameraDeviceInfo.symbolName(forName: name, isExternal: false)
                    let badgeColor: Color = !isConnected ? .secondary : (isLiveCapturing ? .green : (isEnabled ? .teal : .orange))

                    HStack(spacing: 10) {
                        HStack(alignment: .top, spacing: 10) {
                            SettingsIconBadge(symbol: symbol, color: badgeColor)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(name)
                                        .fontWeight(.medium)
                                        .lineLimit(1)
                                    if live?.isExternal == true {
                                        CameraStatusPill(text: "External", tint: .secondary)
                                    }
                                    if !isConnected {
                                        CameraStatusPill(text: "Offline", tint: .secondary)
                                    } else if isLiveCapturing {
                                        CameraStatusPill(text: "Live", tint: .green)
                                    } else if !isEnabled {
                                        CameraStatusPill(text: "Hidden", tint: .orange)
                                    }
                                }
                                let captionNote = deviceProfile.caption.hasVisibleText ? " · “\(deviceProfile.caption.trimmedText)”" : ""
                                Text("\(deviceProfile.aspectRatio.title) · \(deviceProfile.shape.title) · \(deviceProfile.edgeStyle.title) · \(deviceProfile.customOrigin == nil ? deviceProfile.position.title : "Custom")\(captionNote)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 4) {
                            Text("#\(deviceProfile.layerIndex)")
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 24, alignment: .trailing)
                            Stepper(
                                "",
                                value: Binding(
                                    get: { state.profile(for: cameraID).layerIndex },
                                    set: { newValue in updateProfile(for: cameraID) { $0.layerIndex = newValue } }
                                ),
                                in: CameraDeviceProfile.layerIndexRange
                            )
                            .labelsHidden()
                            .controlSize(.small)
                        }
                        .help("Layer Order (#\(deviceProfile.layerIndex)) — lower numbers stay on top of higher numbers when cameras overlap")

                        Toggle(isOn: Binding(
                            get: { state.isCameraEnabled(cameraID) },
                            set: { state.setCameraEnabled($0, for: cameraID) }
                        )) {
                            EmptyView()
                        }
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .help(isEnabled ? "Hide overlay (stays in menu bar & tabs)" : "Show overlay when Camera Overlays are active")

                        Button("Configure") {
                            onConfigureCamera(cameraID)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            onDisconnectCamera(cameraID)
                        } label: {
                            Image(systemName: "minus.circle")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Disconnect and remove from Active list & menu bar")
                    }
                }

                Text("Only these cameras can connect and appear in the menu bar. Click a camera's tab above or **Configure** to customize it. Lower layer numbers (**#0**, **#1**, …) stay on top of higher numbers when overlays overlap.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            if devices.isEmpty {
                Text("No cameras detected. Plug in a webcam or enable iPhone (Continuity Camera), then click Refresh.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if unselectedDevices.isEmpty {
                Text("All detected cameras are currently in your Active / Connected list.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(unselectedDevices) { device in
                    HStack(spacing: 10) {
                        SettingsIconBadge(symbol: device.symbolName, color: .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(device.name)
                                    .lineLimit(1)
                                if device.isExternal {
                                    CameraStatusPill(text: "External", tint: .secondary)
                                }
                            }
                            Text("Available — not connected and hidden from menu bar")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button {
                            state.setCameraSelected(true, for: device.id, name: device.name)
                        } label: {
                            Label("Connect", systemImage: "plus.circle")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Text("Newly discovered and unselected cameras stay here and are never activated automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text(unselectedDevices.isEmpty ? "Available Cameras" : "Available Cameras (\(unselectedDevices.count))")
                Spacer()
                Button {
                    cameraCaptureManager.refreshDevices()
                    state.rememberCameraNames(cameraCaptureManager.availableDevices)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Re-scan connected cameras")
            }
        }
    }
}

private struct CameraConfigSectionsView: View {
    @Bindable var state: SessionState
    @Bindable var cameraCaptureManager: CameraCaptureManager
    let cameraID: String
    @Binding var selectedOrientation: CameraOrientation
    let onDisconnectCamera: (String) -> Void

    var body: some View {
        CameraHeaderSettingsSection(
            state: state,
            cameraCaptureManager: cameraCaptureManager,
            cameraID: cameraID,
            onDisconnectCamera: onDisconnectCamera
        )
        CameraFramingSettingsSection(
            state: state,
            cameraID: cameraID,
            selectedOrientation: $selectedOrientation
        )
        CameraCaptionSettingsSection(state: state, cameraID: cameraID)
        CameraEdgeStyleSettingsSection(state: state, cameraID: cameraID)
        CameraPositionHoverSettingsSection(state: state, cameraID: cameraID)
    }
}

private struct CameraHeaderSettingsSection: View {
    @Bindable var state: SessionState
    @Bindable var cameraCaptureManager: CameraCaptureManager
    let cameraID: String
    let onDisconnectCamera: (String) -> Void

    var body: some View {
        let connectedDevices = cameraCaptureManager.availableDevices
        let liveDevice = connectedDevices.first(where: { $0.id == cameraID })
        let profile = state.profile(for: cameraID)
        let cameraName = state.displayName(forCameraID: cameraID, connectedDevices: connectedDevices)
        let isConnected = (liveDevice != nil)
        let isEnabled = state.isCameraEnabled(cameraID)
        let isLiveCapturing = isConnected && isEnabled && state.showCameraOverlay && cameraCaptureManager.activeDeviceIDs.contains(cameraID)
        let symbol = liveDevice?.symbolName ?? CameraDeviceInfo.symbolName(forName: cameraName, isExternal: false)
        let badgeColor: Color = !isConnected ? .secondary : (isLiveCapturing ? .green : (isEnabled ? .teal : .orange))
        let videoSize = profile.videoSize
        let totalSize = profile.overlaySize
        let statusLine: String = {
            let sizeDesc = "\(Int(videoSize.width)) × \(Int(videoSize.height)) pt"
                + (totalSize.height > videoSize.height ? " (+\(Int((totalSize.height - videoSize.height).rounded())) pt caption)" : "")
            if !isConnected {
                return "Offline (disconnected) · settings are saved · \(sizeDesc)"
            }
            if isLiveCapturing {
                return "Live · \(sizeDesc)"
            }
            if isEnabled {
                return "Connected · ready when overlays are turned on · \(sizeDesc)"
            }
            return "Connected · hidden in overlay · \(sizeDesc)"
        }()

        Section {
            HStack(spacing: 10) {
                SettingsIconBadge(symbol: symbol, color: badgeColor)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(cameraName)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                        if liveDevice?.isExternal == true {
                            CameraStatusPill(text: "External", tint: .secondary)
                        }
                        if !isConnected {
                            CameraStatusPill(text: "Offline", tint: .secondary)
                        } else if isLiveCapturing {
                            CameraStatusPill(text: "Live", tint: .green)
                        }
                    }
                    Text(statusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Toggle(isOn: Binding(
                    get: { state.isCameraEnabled(cameraID) },
                    set: { state.setCameraEnabled($0, for: cameraID) }
                )) {
                    Text("Show")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Button {
                    state.resetProfile(for: cameraID)
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Reset framing, caption, edge style, and position to defaults")

                Button(role: .destructive) {
                    onDisconnectCamera(cameraID)
                } label: {
                    Label("Disconnect", systemImage: "minus.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Disconnect and move back to Available Cameras")
            }
        }
    }
}

private struct CameraFramingSettingsSection: View {
    @Bindable var state: SessionState
    let cameraID: String
    @Binding var selectedOrientation: CameraOrientation

    private func updateProfile(_ mutate: (inout CameraDeviceProfile) -> Void) {
        var updated = state.profile(for: cameraID)
        mutate(&updated)
        state.setProfile(updated, for: cameraID)
    }

    var body: some View {
        let profile = state.profile(for: cameraID)
        let orientation: CameraOrientation = profile.aspectRatio == .ratio1x1
            ? selectedOrientation
            : profile.aspectRatio.orientation

        Section("Framing & Shape") {
            Picker(selection: Binding(
                get: { orientation },
                set: { newOrientation in
                    selectedOrientation = newOrientation
                    updateProfile { updated in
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
                    updateProfile { $0.aspectRatio = newValue }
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
                set: { newValue in updateProfile { $0.shape = newValue } }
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
                        set: { newValue in updateProfile { $0.width = CGFloat(newValue) } }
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
                        set: { newValue in updateProfile { $0.zoom = newValue } }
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
                set: { newValue in updateProfile { $0.isMirrored = newValue } }
            )) {
                SettingsRowLabel(
                    title: "Mirror Horizontally",
                    subtitle: "Flips only the video feed; caption text always stays readable.",
                    symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                    color: .orange
                )
            }
        }
    }
}

private struct CameraCaptionSettingsSection: View {
    @Bindable var state: SessionState
    let cameraID: String

    private func updateProfile(_ mutate: (inout CameraDeviceProfile) -> Void) {
        var updated = state.profile(for: cameraID)
        mutate(&updated)
        state.setProfile(updated, for: cameraID)
    }

    var body: some View {
        let profile = state.profile(for: cameraID)

        Section("Caption Text") {
            HStack(spacing: 8) {
                SettingsRowLabel(
                    title: "Label Below Camera",
                    symbol: "captions.bubble",
                    color: .blue
                )
                Spacer(minLength: 12)
                HStack(spacing: 4) {
                    TextField(
                        "Leave empty to show nothing",
                        text: Binding(
                            get: { profile.caption.text },
                            set: { newValue in
                                let bounded = newValue.count > CameraCaptionStyle.maxTextLength
                                    ? String(newValue.prefix(CameraCaptionStyle.maxTextLength))
                                    : newValue
                                updateProfile { $0.caption.text = bounded }
                            }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)

                    if !profile.caption.text.isEmpty {
                        Button {
                            updateProfile { $0.caption.text = "" }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear caption text")
                    }
                }
            }

            CameraCaptionFontPicker(
                selectedFontFamily: profile.caption.fontFamily,
                onSelectFontFamily: { newFamily in
                    updateProfile { $0.caption.fontFamily = newFamily }
                }
            )

            HStack {
                SettingsRowLabel(title: "Style", symbol: "character.textbox", color: .purple)
                Spacer()
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        CameraCaptionFormatToggle(
                            symbol: "bold",
                            help: "Bold",
                            isOn: profile.caption.isBold
                        ) {
                            updateProfile { $0.caption.isBold.toggle() }
                        }
                        CameraCaptionFormatToggle(
                            symbol: "italic",
                            help: "Italic",
                            isOn: profile.caption.isItalic
                        ) {
                            updateProfile { $0.caption.isItalic.toggle() }
                        }
                        CameraCaptionFormatToggle(
                            symbol: "underline",
                            help: "Underline",
                            isOn: profile.caption.isUnderlined
                        ) {
                            updateProfile { $0.caption.isUnderlined.toggle() }
                        }
                    }
                }
            }

            HStack {
                SettingsRowLabel(title: "Font Size", symbol: "textformat.size", color: .teal)
                Slider(
                    value: Binding(
                        get: { Double(profile.caption.fontSize) },
                        set: { newSize in updateProfile { $0.caption.fontSize = CGFloat(newSize) } }
                    ),
                    in: Double(CameraCaptionStyle.fontSizeRange.lowerBound)...Double(CameraCaptionStyle.fontSizeRange.upperBound),
                    step: 1
                )
                Text("\(Int(profile.caption.fontSize.rounded())) pt")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }

            if profile.caption.hasVisibleText {
                let previewMaxWidth = min(profile.videoSize.width, 460)
                let previewLayout = profile.caption.measuredLayout(forVideoWidth: previewMaxWidth, edgeStyle: profile.edgeStyle)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Preview")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.secondary.opacity(0.14), Color.secondary.opacity(0.06)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        CameraCaptionPillPreview(
                            style: profile.caption,
                            previewLayout: previewLayout
                        )
                        .frame(width: previewLayout.pillSize.width, height: previewLayout.pillSize.height)
                        .padding(.vertical, 10)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: previewLayout.pillSize.height + 20)
                }
            } else {
                Text("Shown centered underneath this camera overlay only when text is entered.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct CameraCaptionFontPicker: View {
    private static let installedFontFamilies: [String] = {
        NSFontManager.shared.availableFontFamilies
            .filter { !$0.isEmpty && !$0.hasPrefix(".") }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }()

    let selectedFontFamily: String
    let onSelectFontFamily: (String) -> Void

    var body: some View {
        Picker(selection: Binding(
            get: { selectedFontFamily },
            set: { onSelectFontFamily($0) }
        )) {
            ForEach(CameraCaptionFontPreset.allCases) { preset in
                Text(preset.title).tag(preset.rawValue)
            }
            if !Self.installedFontFamilies.isEmpty {
                Divider()
                ForEach(Self.installedFontFamilies, id: \.self) { family in
                    Text(family).tag(family)
                }
            }
            if !selectedFontFamily.isEmpty,
               CameraCaptionFontPreset(rawValue: selectedFontFamily) == nil,
               !Self.installedFontFamilies.contains(selectedFontFamily) {
                Divider()
                Text(selectedFontFamily).tag(selectedFontFamily)
            }
        } label: {
            SettingsRowLabel(title: "Font", symbol: "textformat", color: .indigo)
        }
    }
}

private struct CameraEdgeStyleSettingsSection: View {
    @Bindable var state: SessionState
    let cameraID: String

    private func updateProfile(_ mutate: (inout CameraDeviceProfile) -> Void) {
        var updated = state.profile(for: cameraID)
        mutate(&updated)
        state.setProfile(updated, for: cameraID)
    }

    var body: some View {
        let profile = state.profile(for: cameraID)

        Section("Edge Style") {
            Picker(selection: Binding(
                get: { profile.edgeStyle },
                set: { newValue in updateProfile { $0.edgeStyle = newValue } }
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
                            set: { newValue in updateProfile { $0.edgeFeatherAmount = newValue } }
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
                            set: { newValue in updateProfile { $0.cornerRadius = CGFloat(newValue) } }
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

            if profile.edgeStyle == .clean {
                HStack {
                    SettingsRowLabel(title: "Border Width", symbol: "square.inset.filled", color: .secondary)
                    Slider(
                        value: Binding(
                            get: { Double(profile.borderWidth) },
                            set: { newValue in updateProfile { $0.borderWidth = CGFloat(newValue) } }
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
    }
}

private struct CameraPositionHoverSettingsSection: View {
    @Bindable var state: SessionState
    let cameraID: String

    private func updateProfile(_ mutate: (inout CameraDeviceProfile) -> Void) {
        var updated = state.profile(for: cameraID)
        mutate(&updated)
        state.setProfile(updated, for: cameraID)
    }

    var body: some View {
        let profile = state.profile(for: cameraID)

        Section("Position & Cursor Hover") {
            HStack {
                Picker(selection: Binding(
                    get: { profile.position },
                    set: { state.snapCamera(cameraID, to: $0) }
                )) {
                    ForEach(CameraSmartPosition.allCases) { pos in
                        Text(pos.title).tag(pos)
                    }
                } label: {
                    SettingsRowLabel(title: "Smart Position", symbol: "pip", color: .blue)
                }

                Button {
                    state.cycleCameraPosition(for: cameraID)
                } label: {
                    Label("Cycle Corner", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.bordered)
            }

            Stepper(
                value: Binding(
                    get: { profile.layerIndex },
                    set: { newValue in updateProfile { $0.layerIndex = newValue } }
                ),
                in: CameraDeviceProfile.layerIndexRange
            ) {
                HStack {
                    SettingsRowLabel(
                        title: "Layer Order",
                        subtitle: "Lower numbers stay on top of higher numbers when camera overlays overlap.",
                        symbol: "square.3.layers.3d.top.filled",
                        color: .purple
                    )
                    Spacer()
                    Text("#\(profile.layerIndex)")
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(isOn: Binding(
                get: { profile.startTucked },
                set: { newValue in updateProfile { $0.startTucked = newValue } }
            )) {
                SettingsRowLabel(
                    title: "Start Tucked to Edge",
                    subtitle: "Begin tucked at the nearest left/right screen edge with a clickable PiP handle when this camera turns on.",
                    symbol: "pip.enter",
                    color: .indigo
                )
            }

            Toggle(isOn: Binding(
                get: { profile.optionDoubleClickFullScreen },
                set: { newValue in updateProfile { $0.optionDoubleClickFullScreen = newValue } }
            )) {
                SettingsRowLabel(
                    title: "Option + Double-Click for Full Screen",
                    subtitle: "Hold ⌥ Option and double-click this camera overlay to expand it to full screen; Option + double-click again to restore.",
                    symbol: "arrow.up.left.and.arrow.down.right",
                    color: .teal
                )
            }

            Toggle(isOn: Binding(
                get: { profile.shiftOptionClickToTuck },
                set: { newValue in updateProfile { $0.shiftOptionClickToTuck = newValue } }
            )) {
                SettingsRowLabel(
                    title: "Shift + Option + Click to Tuck",
                    subtitle: "Hold ⇧ Shift + ⌥ Option and click this camera overlay to tuck it to the nearest screen edge.",
                    symbol: "arrow.right.to.line",
                    color: .mint
                )
            }

            Text("Hold **⌥ Option** to drag, right-click, double-click for full screen, or **⇧ Shift + ⌥ Option + click** to tuck (when enabled). Cameras stay click-through otherwise so you can draw and click behind them. Cycle all active camera corners globally with \(state.shortcut(for: .cycleCameraPosition).displayString).")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker(selection: Binding(
                get: { profile.hoverBehavior },
                set: { newValue in updateProfile { $0.hoverBehavior = newValue } }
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
                            set: { newValue in updateProfile { $0.hoverOpacity = newValue } }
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
}

private struct CameraStatusPill: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

private struct CameraCaptionFormatToggle: View {
    let symbol: String
    let help: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isOn ? Color.white : Color.primary)
                .frame(width: 30, height: 26)
                .glassEffect(
                    isOn ? .regular.tint(.accentColor).interactive() : .regular.interactive(),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - Recording Pane

private struct RecordingSettingsPane: View {
    @Bindable var state: SessionState
    @Bindable var recordingManager: ScreenRecordingManager
    var onOpenPermissionsTab: () -> Void = {}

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
                        subtitle: "Records desktop audio (macOS excludes DemoRig's own process).",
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

                    if state.recordSystemAudio {
                        Toggle(isOn: $state.recordingSeparateAudioTracks) {
                            SettingsRowLabel(
                                title: "Keep Separate Audio Tracks",
                                subtitle: "Off (recommended): mixes System Audio and Microphone into one stereo track so VLC, browsers, and QuickTime play all audio. Turn on for multi-track editing.",
                                symbol: "slider.vertical.3",
                                color: .indigo
                            )
                        }
                        .disabled(isLocked)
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
                HStack(spacing: 8) {
                    SettingsRowLabel(
                        title: "Screen & System Audio Recording",
                        subtitle: recordingManager.hasScreenRecordingPermission
                            ? "Granted — ready to capture your display and desktop audio."
                            : "Required for built-in recording. Grant or reset entries in the Permissions tab.",
                        symbol: recordingManager.hasScreenRecordingPermission ? "checkmark.shield.fill" : "shield.lefthalf.filled",
                        color: recordingManager.hasScreenRecordingPermission ? .green : .orange
                    )
                    Spacer()
                    if recordingManager.hasScreenRecordingPermission {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Open Settings…") {
                            state.hasUsedScreenRecording = true
                            recordingManager.openScreenRecordingSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Button("Manage…") {
                        onOpenPermissionsTab()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                let micGranted = recordingManager.microphoneAuthorizationStatus == .authorized
                let micDenied = recordingManager.microphoneAuthorizationStatus == .denied || recordingManager.microphoneAuthorizationStatus == .restricted
                HStack(spacing: 8) {
                    SettingsRowLabel(
                        title: "Microphone Access (Optional)",
                        subtitle: micGranted
                            ? "Granted — your voice will be recorded when Capture Microphone is enabled."
                            : (micDenied
                               ? "Denied — manage or reset in the Permissions tab."
                               : "Prompted when Capture Microphone is enabled or from the Permissions tab."),
                        symbol: micGranted ? "mic.fill" : "mic",
                        color: micGranted ? .green : (micDenied ? .orange : .secondary)
                    )
                    Spacer()
                    if micGranted {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Manage…") {
                            onOpenPermissionsTab()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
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

// MARK: - Utilities Pane

private struct UtilitiesSettingsPane: View {
    @Bindable var keyboardCleaningManager: KeyboardCleaningModeManager
    var onOpenPermissionsTab: () -> Void

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { keyboardCleaningManager.isActive },
                    set: { keyboardCleaningManager.setEnabled($0, promptIfNeeded: true) }
                )) {
                    SettingsRowLabel(
                        title: "Keyboard Cleaning Mode",
                        subtitle: "Disables all typing, modifier, and media/function keys so you can wipe your keyboard safely. Mouse and trackpad remain active.",
                        symbol: keyboardCleaningManager.isActive ? "lock.fill" : "keyboard",
                        color: .orange
                    )
                }

                if keyboardCleaningManager.isActive {
                    HStack(spacing: 10) {
                        SettingsIconBadge(symbol: "lock.shield.fill", color: .orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Keyboard Locked")
                                .font(.callout.weight(.semibold))
                            Text("Use the floating Turn Off pill, the menu bar Utilities menu, or this switch to re-enable your keyboard.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Turn Off") {
                            keyboardCleaningManager.disable()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 10) {
                    SettingsIconBadge(
                        symbol: keyboardCleaningManager.hasAccessibilityPermission ? "checkmark.shield.fill" : "exclamationmark.triangle.fill",
                        color: keyboardCleaningManager.hasAccessibilityPermission ? .green : .orange
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(keyboardCleaningManager.hasAccessibilityPermission ? "Accessibility Access Granted" : "Accessibility Access Required")
                            .font(.callout.weight(.medium))
                        Text(
                            keyboardCleaningManager.hasAccessibilityPermission
                                ? "Ready to intercept and ignore keyboard, modifier, and media key presses."
                                : "macOS requires Accessibility permission to disable keyboard input system-wide."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !keyboardCleaningManager.hasAccessibilityPermission {
                        Button("Open Settings…") {
                            keyboardCleaningManager.openAccessibilitySettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Button("Manage…") {
                        onOpenPermissionsTab()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let error = keyboardCleaningManager.lastError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Keyboard Cleaning Mode")
            } footer: {
                Text("Utilities stay available even when DemoRig Tools are deactivated. Note: macOS hardware does not allow apps to block the physical Power / Touch ID button, and cleaning mode automatically turns off if DemoRig quits.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            keyboardCleaningManager.refreshPermissionStatus()
        }
    }
}

// MARK: - Permissions & Reset Pane

private struct PermissionsSettingsPane: View {
    @Bindable var state: SessionState
    @Bindable var permissionsManager: PermissionsManager
    var onPresentPermissionWizard: ((PermissionWizardMode) -> Void)?
    var onResetAllSettings: (() -> Void)?
    var onRestartApp: (() -> Void)?

    @State private var resettingKind: AppPermissionKind?
    @State private var didCopyAllCommand = false
    @State private var showResetSettingsAlert = false
    @State private var showResetPermissionsAlert = false
    @State private var didResetSettingsBanner = false

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private func formattedDate(_ date: Date?) -> String {
        guard let date else { return "Never" }
        return Self.dateFormatter.string(from: date)
    }

    var body: some View {
        Form {
            Section("Status Overview") {
                HStack(alignment: .center, spacing: 12) {
                    SettingsRowLabel(
                        title: "\(permissionsManager.grantedCount) of \(permissionsManager.totalCount) Permissions Granted",
                        subtitle: permissionsManager.allGranted
                            ? "All macOS privacy permissions are granted and ready."
                            : "Grant missing permissions below or run the one-by-one guided setup wizard.",
                        symbol: permissionsManager.allGranted ? "checkmark.shield.fill" : "shield.lefthalf.filled",
                        color: permissionsManager.allGranted ? .green : .orange
                    )
                    Spacer()
                    Button {
                        permissionsManager.refreshAllStatuses()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                LabeledContent {
                    Text(permissionsManager.isAdHocSigned ? "Ad-hoc (resets on update)" : "Developer signed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } label: {
                    SettingsRowLabel(
                        title: "App Signature",
                        symbol: "signature",
                        color: .secondary
                    )
                }

                LabeledContent {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(formattedDate(permissionsManager.lastPermissionResetDate))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let reason = permissionsManager.lastPermissionResetReason {
                            Text(reason)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Last Permission Reset",
                        symbol: "clock.arrow.circlepath",
                        color: .indigo
                    )
                }

                LabeledContent {
                    Text(formattedDate(permissionsManager.lastSettingsResetDate))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } label: {
                    SettingsRowLabel(
                        title: "Last Settings Reset",
                        symbol: "arrow.counterclockwise.circle",
                        color: .secondary
                    )
                }

                HStack(spacing: 8) {
                    Button {
                        showResetPermissionsAlert = true
                    } label: {
                        Label("Reset & Re-Add All…", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(permissionsManager.isBusy)

                    Button {
                        if let onPresentPermissionWizard {
                            onPresentPermissionWizard(.manualReview)
                        }
                    } label: {
                        Label("Open Setup Popup…", systemImage: "play.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(onPresentPermissionWizard == nil)

                    Spacer()

                    Button("Reveal App") {
                        permissionsManager.revealAppInFinder()
                    }
                    .buttonStyle(.bordered)

                    Button("Restart App") {
                        state.flushPendingPersistence()
                        if let onRestartApp {
                            onRestartApp()
                        } else {
                            AppRelauncher.relaunch()
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }

            Section("Tracked Permissions") {
                ForEach(Array(AppPermissionKind.cycleOrder.enumerated()), id: \.element.id) { index, kind in
                    trackedPermissionRow(step: index + 1, kind: kind)
                }

                if let summary = permissionsManager.lastResetSummary {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: permissionsManager.lastResetSucceeded ? "info.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(permissionsManager.lastResetSucceeded ? Color.secondary : Color.orange)
                            .padding(.top, 1)
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(permissionsManager.lastResetSucceeded ? Color.secondary : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack {
                    Text("On every update, all four entries are automatically removed and re-added one by one in an always-on-top window.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 10)
                    Button(didCopyAllCommand ? "Copied Command" : "Copy Terminal Reset All") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(PermissionsManager.tccResetTerminalCommand(), forType: .string)
                        didCopyAllCommand = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.8))
                            didCopyAllCommand = false
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                }
            }

            Section("Reset App Settings") {
                HStack(alignment: .center, spacing: 12) {
                    SettingsRowLabel(
                        title: "Reset All Settings to Defaults",
                        subtitle: "Restores drawing tools, whiteboard palettes, keystroke HUD, camera selections & captions, virtual screen, recording, display, and shortcut preferences. Saved .wb files and recordings are untouched.",
                        symbol: "trash",
                        color: .red
                    )
                    Spacer()
                    Button("Reset Settings…", role: .destructive) {
                        showResetSettingsAlert = true
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }

                if didResetSettingsBanner {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("All app settings have been restored to factory defaults.")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .alert("Reset & Re-Add All Permissions?", isPresented: $showResetPermissionsAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Reset & Cycle All", role: .destructive) {
                if let onPresentPermissionWizard {
                    onPresentPermissionWizard(.manualResetAndCycle)
                } else {
                    Task {
                        await permissionsManager.resetAllAndCyclePermissions(reason: "Manual reset from Settings")
                    }
                }
            }
        } message: {
            Text("This removes DemoRig's existing entries for Accessibility, Screen Recording, Camera, and Microphone, then cycles through adding each one back in an always-on-top window. You will need to restart DemoRig after re-granting Screen Recording.")
        }
        .alert("Reset All Settings to Defaults?", isPresented: $showResetSettingsAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Reset Settings", role: .destructive) {
                if let onResetAllSettings {
                    onResetAllSettings()
                } else {
                    state.resetAllSettingsToDefaults()
                    permissionsManager.recordSettingsReset()
                }
                didResetSettingsBanner = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3.0))
                    didResetSettingsBanner = false
                }
            }
        } message: {
            Text("All DemoRig preferences, camera selections/captions, palettes, and custom shortcuts will revert to defaults. Your saved whiteboards and recorded videos will not be deleted.")
        }
        .onAppear {
            permissionsManager.refreshAllStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissionsManager.refreshAllStatuses()
        }
        .task(id: permissionsManager.allGranted) {
            guard !permissionsManager.allGranted else { return }
            while !Task.isCancelled && !permissionsManager.allGranted {
                try? await Task.sleep(for: .seconds(1.0))
                permissionsManager.refreshAllStatuses()
            }
        }
    }

    private func trackedPermissionRow(step: Int, kind: AppPermissionKind) -> some View {
        let status = permissionsManager.status(for: kind)
        let isResettingThis = (resettingKind == kind)
        let statusColor: Color = status.isGranted ? .green : (status == .notDetermined ? .secondary : .orange)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                SettingsIconBadge(
                    symbol: kind.symbolName,
                    color: status.isGranted ? .green : kind.accentColor
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("\(step). \(kind.title)")
                            .fontWeight(.medium)
                        Text(status.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(statusColor.opacity(0.14), in: Capsule())
                        if kind.requiresRestartAfterGrant && !status.isGranted {
                            Text("Restart required")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                    }
                    Text(kind.featureSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if !status.isGranted {
                    if !kind.requiresSystemSettingsToggle && status == .notDetermined {
                        Button("Allow…") {
                            Task {
                                _ = await permissionsManager.requestPermission(kind)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(permissionsManager.isBusy || isResettingThis)
                    } else {
                        Button("Open Settings…") {
                            if kind == .screenRecording {
                                state.hasUsedScreenRecording = true
                            }
                            permissionsManager.openSystemSettings(for: kind, triggerRegistration: kind.requiresSystemSettingsToggle)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                }

                Button(isResettingThis ? "Resetting…" : "Reset") {
                    resettingKind = kind
                    Task {
                        _ = await permissionsManager.resetPermission(kind, rePrompt: true)
                        resettingKind = nil
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(permissionsManager.isBusy || isResettingThis)
                .help("Removes DemoRig's \(kind.shortTitle) entry and re-registers the current build.")
            }

            SettingsPermissionExplanation(
                whyNeeded: kind.whyNeeded,
                ifNotGranted: kind.ifNotGranted
            )

            if !status.isGranted, let setupTip = kind.setupTip {
                Text(setupTip)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Shortcuts Pane

private struct ShortcutsSettingsPane: View {
    @Bindable var state: SessionState

    private let appActions: [ShortcutAction] = [
        .toggleAppEnabled,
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
        case .toggleAppEnabled: return ("power.circle", .green)
        case .toggleOverlay: return ("pencil.and.outline", .blue)
        case .toggleKeystrokes: return ("command.square", .indigo)
        case .toggleCamera: return (CameraDeviceInfo.featureSymbolName, .teal)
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
                actionTitle: action.title,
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
                .foregroundStyle(.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .glassEffect(.regular, in: Capsule())
        }
    }
}

// MARK: - About Pane

private struct AboutSettingsPane: View {
    @Bindable var updateManager: UpdateManager
    private let repositoryURL = URL(string: "https://github.com/pyjamacafe/DemoRig")!

    var body: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 72, height: 72)

                    VStack(spacing: 4) {
                        Text("DemoRig")
                            .font(.title2.weight(.bold))

                        Text("Version v\(updateManager.currentVersionString) (build \(updateManager.currentBuildString))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    Text("A native, zero-idle-CPU macOS 27 screencasting and presentation suite — 120Hz screen annotation, infinite whiteboard, multi-camera PiP, HiDPI virtual display, keystroke HUD, and 2K Retina recording.")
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
                        Button("Skip") {
                            updateManager.skipVersion(release)
                        }
                        .buttonStyle(.bordered)

                        Button("View") {
                            updateManager.openReleasesPage()
                        }
                        .buttonStyle(.bordered)

                        Button(updateManager.canSelfReplaceApp ? "Install \(release.tagName)" : "Download \(release.tagName)") {
                            Task {
                                await updateManager.installAndRelaunch(release)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(updateManager.isBusy)
                    } else if case .readyToInstallDMG(_, let fileURL, _) = updateManager.status {
                        Button("Copy Fix") {
                            updateManager.copyManualQuarantineCommand()
                        }
                        .buttonStyle(.bordered)
                        .help(UpdateManager.manualQuarantineCommand)

                        Button("Open Installer") {
                            updateManager.openDownloadedInstaller(fileURL)
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button(updateManager.isInstalling ? "Installing…" : (updateManager.isChecking ? "Checking…" : "Check Now")) {
                            Task {
                                await updateManager.checkForUpdates(userInitiated: true)
                            }
                        }
                        .disabled(updateManager.isBusy)
                    }
                }

                if case .readyToInstallDMG = updateManager.status {
                    HStack(spacing: 8) {
                        Text(UpdateManager.manualQuarantineCommand)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Copy") {
                            updateManager.copyManualQuarantineCommand()
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("Links & License") {
                HStack {
                    SettingsRowLabel(title: "Source Code", symbol: "chevron.left.forwardslash.chevron.right", color: .purple)
                    Spacer()
                    Link("github.com/pyjamacafe/DemoRig", destination: repositoryURL)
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
            Text("Automatically checks GitHub Releases on launch and in the background.")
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
        case .readyToInstallDMG(let release, _, let verified):
            Text(verified
                 ? "\(release.tagName) verified and opened. Drag to Applications and run the command below."
                 : "\(release.tagName) downloaded. Drag to Applications and run the command below.")
                .foregroundStyle(.green)
        case .installing(let step):
            Text(step)
                .monospacedDigit()
        case .failed(let message):
            Text(message)
                .foregroundStyle(.orange)
        }
    }
}
