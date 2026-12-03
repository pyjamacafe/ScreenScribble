import AppKit
import SwiftUI

@MainActor
final class AppController {
    let state: SessionState
    let windowManager: OverlayWindowManager
    let virtualDisplayManager = VirtualDisplayManager()
    let updateManager: UpdateManager
    let onboardingController = PermissionOnboardingWindowController()
    let updaterWindowController = UpdaterWindowController()

    init() {
        let session = SessionState()
        self.state = session
        self.windowManager = OverlayWindowManager(state: session)
        let updater = UpdateManager()
        self.updateManager = updater

        // Wire diagnostic logging toggle (skipped during automated XCTest host runs).
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            session.onDiagnosticLoggingChanged = { [weak session] enabled in
                DiagnosticLogger.shared.setEnabled(enabled, state: session)
            }
            if session.diagnosticLoggingEnabled {
                DiagnosticLogger.shared.setEnabled(true, state: session)
            }
        }

        updater.checkOnLaunchIfNeeded()
        presentOnboardingOnFirstLaunchIfNeeded()
    }

    /// Master power switch for ScreenScribble.
    /// - Disabling quietly auto-saves the whiteboard `.wb` session (no modal prompt), snapshots the active state
    ///   of Annotations, Keystrokes, Camera Overlay, and Virtual Display, then deactivates them all and suspends hotkeys.
    /// - Re-enabling restores each tool to its exact last saved state and re-arms global hotkeys.
    func setAppEnabled(_ enabled: Bool) {
        guard enabled != state.isAppEnabled else { return }

        if !enabled {
            windowManager.flushWhiteboardAutoSave(rotateSession: true)
            state.savedSubControlState = SavedSubControlState(
                annotations: state.isOverlayVisible,
                keystrokes: state.showKeystrokes,
                camera: state.showCameraOverlay,
                virtualDisplay: virtualDisplayManager.isActive
            )
            state.isAppEnabled = false
            windowManager.hideOverlay(suppressAutoClear: true)
            windowManager.clearWhiteboard(recordUndo: false, saveBeforeClearing: false)
            state.showKeystrokes = false
            state.showCameraOverlay = false
            if virtualDisplayManager.isActive {
                virtualDisplayManager.disable()
            }
        } else {
            state.isAppEnabled = true
            let saved = state.savedSubControlState
            if saved.virtualDisplay && !virtualDisplayManager.isActive {
                virtualDisplayManager.enable(
                    preset: state.virtualDisplayPreset,
                    autoMirror: state.virtualDisplayAutoMirror
                )
            }
            if saved.keystrokes {
                state.showKeystrokes = true
            }
            if saved.camera {
                state.showCameraOverlay = true
            }
            if saved.annotations && !state.isOverlayVisible {
                windowManager.showOverlay()
            }
        }
    }

    /// Auto-saves the current whiteboard `.wb` session before terminating ScreenScribble (no prompt).
    func quitApplication() {
        windowManager.flushWhiteboardAutoSave(rotateSession: true)
        virtualDisplayManager.disable()
        NSApplication.shared.terminate(nil)
    }

    func openWhiteboardsFolder() {
        let dir = state.resolvedWhiteboardSaveDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func presentOnboardingOnFirstLaunchIfNeeded() {
        // Never pop up onboarding windows during automated XCTest host runs.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

        let monitor = windowManager.keystrokeMonitor
        monitor.refreshPermissionStatus()

        // After an in-app update, stale ad-hoc Accessibility TCC entries were cleared during swap.
        // Always register the new binary in Accessibility so it's ready to toggle ON cleanly;
        // if Show Keystrokes is enabled and permission isn't granted yet, also show the onboarding sheet.
        if updateManager.didJustUpdate && !monitor.hasPermission {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self else { return }
                self.windowManager.keystrokeMonitor.requestAccessibilityAccess()
                if self.state.showKeystrokes && !self.windowManager.keystrokeMonitor.hasPermission {
                    self.onboardingController.present(state: self.state, keystrokeMonitor: self.windowManager.keystrokeMonitor)
                }
            }
            return
        }

        guard !state.hasCompletedOnboarding else { return }
        if monitor.hasAccessibility {
            state.hasCompletedOnboarding = true
            return
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !self.state.hasCompletedOnboarding else { return }
            self.onboardingController.present(state: self.state, keystrokeMonitor: self.windowManager.keystrokeMonitor)
        }
    }
}

@main
struct ScreenScribbleApp: App {
    @State private var controller = AppController()
    @Environment(\.openSettings) private var openSettings

    var body: some Scene {
        MenuBarExtra("ScreenScribble", systemImage: controller.state.menuBarSymbolName) {
            menuBarContent
                .onAppear {
                    wireSettingsAction()
                    controller.updateManager.checkIfStale()
                }
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView(
                state: controller.state,
                updateManager: controller.updateManager,
                keystrokeMonitor: controller.windowManager.keystrokeMonitor,
                cameraCaptureManager: controller.windowManager.cameraCaptureManager
            )
        }
    }

    private func wireSettingsAction() {
        controller.state.onOpenSettings = { [controller, openSettings] in
            controller.windowManager.hideOverlay(suppressAutoClear: true)
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                NSApplication.shared.setActivationPolicy(.regular)
            }
            NSApplication.shared.activate()
            openSettings()
        }
    }

    private func cameraMenuTitle(state: SessionState, cameraManager: CameraCaptureManager) -> String {
        let total = cameraManager.availableDevices.count
        guard total > 0 else { return "Cameras" }
        let enabledCount = cameraManager.availableDevices.filter { state.isCameraEnabled($0.id) }.count
        return "Cameras (\(enabledCount)/\(total))"
    }

    private func virtualDisplayMenuTitle(manager: VirtualDisplayManager) -> String {
        if manager.isActive {
            return "Virtual Screen (\(manager.activePreset.shortTitle))"
        }
        return "Virtual Screen"
    }

    @ViewBuilder
    private var menuBarContent: some View {
        let state = controller.state

        Toggle("Enable ScreenScribble", isOn: Binding(
            get: { state.isAppEnabled },
            set: { controller.setAppEnabled($0) }
        ))

        Divider()

        Group {
            Button(state.isOverlayVisible ? "Hide Annotations" : "Start Annotating") {
                state.toggleOverlay()
            }
            .menuKeyboardShortcut(state.shortcut(for: .toggleOverlay))

            Toggle("Show Keystrokes", isOn: Binding(
                get: { state.showKeystrokes },
                set: { state.showKeystrokes = $0 }
            ))
            .menuKeyboardShortcut(state.shortcut(for: .toggleKeystrokes))

            Toggle("Show Camera Overlay", isOn: Binding(
                get: { state.showCameraOverlay },
                set: { state.showCameraOverlay = $0 }
            ))
            .menuKeyboardShortcut(state.shortcut(for: .toggleCamera))
        }
        .disabled(!state.isAppEnabled)

        Menu(cameraMenuTitle(state: state, cameraManager: controller.windowManager.cameraCaptureManager)) {
            let cameraManager = controller.windowManager.cameraCaptureManager
            if cameraManager.availableDevices.isEmpty {
                Text("No Cameras Connected")
            } else {
                ForEach(cameraManager.availableDevices) { device in
                    Toggle(device.name, isOn: Binding(
                        get: { state.isCameraEnabled(device.id) },
                        set: { enabled in
                            state.setCameraEnabled(enabled, for: device.id)
                            if enabled && !state.showCameraOverlay {
                                state.showCameraOverlay = true
                            }
                        }
                    ))
                }

                Divider()

                ForEach(cameraManager.availableDevices) { device in
                    let deviceProfile = state.profile(for: device.id)
                    Menu(device.name) {
                        Button("Cycle Corner") {
                            state.cycleCameraPosition(for: device.id)
                        }

                        Menu("Smart Position: \(deviceProfile.customOrigin == nil ? deviceProfile.position.title : "Custom")") {
                            ForEach(CameraSmartPosition.allCases) { pos in
                                Button {
                                    state.snapCamera(device.id, to: pos)
                                } label: {
                                    HStack {
                                        Text(pos.title)
                                        if deviceProfile.customOrigin == nil && deviceProfile.position == pos {
                                            Spacer()
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }

                        Menu("Edge Style: \(deviceProfile.edgeStyle.title)") {
                            ForEach(CameraEdgeStyle.allCases) { style in
                                Button {
                                    var updated = state.profile(for: device.id)
                                    updated.edgeStyle = style
                                    state.setProfile(updated, for: device.id)
                                } label: {
                                    HStack {
                                        Text(style.title)
                                        if deviceProfile.edgeStyle == style {
                                            Spacer()
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }

                        Menu("Aspect Ratio: \(deviceProfile.aspectRatio.title)") {
                            ForEach(CameraAspectRatio.allCases) { ratio in
                                Button {
                                    var updated = state.profile(for: device.id)
                                    updated.aspectRatio = ratio
                                    state.setProfile(updated, for: device.id)
                                } label: {
                                    HStack {
                                        Text(ratio.title)
                                        if deviceProfile.aspectRatio == ratio {
                                            Spacer()
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }

                        Toggle("Mirror Horizontally", isOn: Binding(
                            get: { state.profile(for: device.id).isMirrored },
                            set: { newValue in
                                var updated = state.profile(for: device.id)
                                updated.isMirrored = newValue
                                state.setProfile(updated, for: device.id)
                            }
                        ))
                    }
                }
            }

            Divider()

            Button("Cycle All Camera Corners") {
                state.cycleAllCameraPositions()
            }
            .menuKeyboardShortcut(state.shortcut(for: .cycleCameraPosition))
        }
        .disabled(!state.isAppEnabled)

        Menu(virtualDisplayMenuTitle(manager: controller.virtualDisplayManager)) {
            let vdManager = controller.virtualDisplayManager

            Toggle("Enable Virtual Screen", isOn: Binding(
                get: { vdManager.isActive },
                set: { enabled in
                    if enabled {
                        vdManager.enable(
                            preset: state.virtualDisplayPreset,
                            autoMirror: state.virtualDisplayAutoMirror
                        )
                    } else {
                        vdManager.disable()
                    }
                }
            ))

            if let status = vdManager.statusSummary {
                Text(status)
            }

            if let error = vdManager.lastError {
                Text(error)
            }

            Divider()

            ForEach(VirtualDisplayPreset.allCases) { preset in
                Button {
                    state.virtualDisplayPreset = preset
                    if vdManager.isActive {
                        vdManager.updatePreset(preset, autoMirror: state.virtualDisplayAutoMirror)
                    }
                } label: {
                    HStack {
                        Text(preset.menuTitle)
                        if state.virtualDisplayPreset == preset {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            Divider()

            Toggle("Auto-Mirror Mac Display", isOn: Binding(
                get: { state.virtualDisplayAutoMirror },
                set: { enabled in
                    state.virtualDisplayAutoMirror = enabled
                    vdManager.setAutoMirror(enabled)
                }
            ))
        }
        .disabled(!state.isAppEnabled)

        Divider()

        Menu("Tool: \(state.activeTool.title)") {
            ForEach(AnnotationTool.allCases.filter { !(state.boardMode != .transparent && $0 == .focus) }) { tool in
                Button {
                    if tool == .focus {
                        state.toggleFocus(ensureVisible: true)
                    } else {
                        state.selectTool(tool, ensureVisible: true)
                    }
                } label: {
                    HStack {
                        Image(systemName: tool.symbolName)
                        Text(tool.title)
                        if state.activeTool == tool {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .menuKeyboardShortcut(state.shortcut(for: ShortcutAction.action(for: tool)))
            }
        }

        Menu(state.boardMode == .transparent
             ? "Pen Color: \(state.penColor.title)"
             : "Board Pen Color: \(state.activeBoardPenColor.name)") {
            if state.boardMode == .transparent {
                ForEach(Array(PenColor.allCases.enumerated()), id: \.element.id) { index, color in
                    Button {
                        state.penColor = color
                    } label: {
                        HStack {
                            Text(color.title)
                            if state.penColor == color {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [])
                }
            } else {
                ForEach(Array(state.boardPalette.enumerated()), id: \.element.id) { index, color in
                    Button {
                        state.selectedBoardPaletteIndex = index
                    } label: {
                        HStack {
                            Text(color.name)
                            if state.selectedBoardPaletteIndex == index {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [])
                }
            }
        }

        Menu("Pen Width: \(state.penWidth.title) (\(state.penWidth.displayPoints))") {
            ForEach(PenWidth.allCases) { width in
                Button {
                    state.penWidth = width
                } label: {
                    HStack {
                        Text("\(width.title) (\(width.displayPoints))")
                        if state.penWidth == width {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            Divider()

            Button("Increase Width") {
                state.increasePenWidth()
            }
            .disabled(state.penWidth == .thick)
            .keyboardShortcut("+", modifiers: [])

            Button("Decrease Width") {
                state.decreasePenWidth()
            }
            .disabled(state.penWidth == .thin)
            .keyboardShortcut("-", modifiers: [])
        }

        Menu("Board: \(state.boardMode.title)") {
            Button(state.boardMode == .transparent ? "Enable \(state.preferredBoardStyle.title)" : "Hide Board (Transparent)") {
                if !state.isOverlayVisible {
                    state.setBoardMode(state.preferredBoardStyle, ensureVisible: true)
                } else {
                    state.toggleBoardMode()
                }
            }
            .menuKeyboardShortcut(state.shortcut(for: .toggleBoard))

            Divider()

            ForEach(BoardMode.allCases) { mode in
                Button {
                    state.setBoardMode(mode, ensureVisible: true)
                } label: {
                    HStack {
                        Image(systemName: mode.symbolName)
                        Text(mode.title)
                        if state.boardMode == mode {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            Divider()

            Menu("Background Pattern: \(state.boardPattern.title)") {
                Button("Cycle Pattern") {
                    state.cycleBoardPattern()
                }
                .menuKeyboardShortcut(state.shortcut(for: .cycleBoardPattern))
                .disabled(state.boardMode == .transparent)

                Divider()

                ForEach(BoardPattern.allCases) { pattern in
                    Button {
                        state.boardPattern = pattern
                    } label: {
                        HStack {
                            Image(systemName: pattern.symbolName)
                            Text(pattern.title)
                            if state.boardPattern == pattern {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Divider()

            Button("Capture Scene") {
                state.captureBoardScene()
            }
            .menuKeyboardShortcut(state.shortcut(for: .captureScene))
            .disabled(state.boardMode == .transparent)

            if !state.boardScenes.isEmpty {
                Menu("Scenes (\(state.boardScenes.count))") {
                    ForEach(state.boardScenes) { scene in
                        Button(scene.name) {
                            state.navigateToBoardScene(id: scene.id)
                        }
                    }

                    Divider()

                    Menu("Delete Scene") {
                        ForEach(state.boardScenes) { scene in
                            Button(scene.name, role: .destructive) {
                                state.deleteBoardScene(id: scene.id)
                            }
                        }
                    }
                }
            }

            Divider()

            Button("Save Whiteboard As (.wb)…") {
                state.saveWhiteboardAsPDF()
            }
            .disabled(!state.hasBoardStrokes)

            Button("Open Whiteboards Folder…") {
                controller.openWhiteboardsFolder()
            }

            Button("Clear Whiteboard") {
                state.clearWhiteboard()
            }
            .disabled(!state.hasBoardStrokes)
        }

        Toggle("Show Floating Toolbar", isOn: Binding(
            get: { state.isToolbarVisible },
            set: { state.setToolbarVisible($0) }
        ))
        .menuKeyboardShortcut(state.shortcut(for: .toggleToolbar))

        Menu("Displays (\(state.enabledDisplayCount)/\(state.connectedDisplays.count))") {
            ForEach(state.connectedDisplays) { display in
                Toggle(display.name, isOn: Binding(
                    get: { state.isDisplayEnabled(display.id) },
                    set: { state.setDisplayEnabled($0, for: display.id) }
                ))
            }

            if !state.excludedDisplayIDs.isEmpty {
                Divider()
                Button("Enable All Displays") {
                    state.enableAllDisplays()
                }
            }
        }

        Button("Clear Canvas") {
            state.clearCanvas()
        }
        .disabled(!state.hasStrokes)
        .menuKeyboardShortcut(state.shortcut(for: .clearCanvas))

        Divider()

        Toggle("Sharpie: Persistent Strokes", isOn: Binding(
            get: { state.sharpiePersistent },
            set: { state.sharpiePersistent = $0 }
        ))

        Toggle("Auto-Clear on Hide", isOn: Binding(
            get: { state.autoClearOnHide },
            set: { state.autoClearOnHide = $0 }
        ))

        Toggle("Apple Pencil / Stylus Only", isOn: Binding(
            get: { state.pencilOnlyMode },
            set: { state.pencilOnlyMode = $0 }
        ))

        Toggle("Debug Mode", isOn: Binding(
            get: { state.diagnosticLoggingEnabled },
            set: { state.diagnosticLoggingEnabled = $0 }
        ))

        if state.diagnosticLoggingEnabled {
            Button("Reveal Debug Log…") {
                DiagnosticLogger.shared.revealLogInFinder()
            }
        }

        Button("Report an Issue…") {
            DiagnosticLogger.openNewGitHubIssue()
        }

        Divider()

        Button(controller.updateManager.menuItemTitle) {
            controller.updaterWindowController.present(updateManager: controller.updateManager)
            if let release = controller.updateManager.availableRelease {
                Task {
                    await controller.updateManager.installAndRelaunch(release)
                }
            } else {
                Task {
                    await controller.updateManager.checkForUpdates(userInitiated: true)
                }
            }
        }
        .disabled(controller.updateManager.isBusy)

        Button("Settings…") {
            wireSettingsAction()
            state.onOpenSettings?()
        }
        .menuKeyboardShortcut(state.shortcut(for: .openSettings))

        Button("Restart ScreenScribble") {
            controller.virtualDisplayManager.disable()
            AppRelauncher.relaunch()
        }

        Button("Quit ScreenScribble") {
            controller.quitApplication()
        }
        .menuKeyboardShortcut(state.shortcut(for: .quit))
    }
}
