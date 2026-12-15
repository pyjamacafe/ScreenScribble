import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let navigation = SettingsNavigationState()

    /// Ensures the Settings window behaves as a standard Mission Control-managed window so it
    /// appears in the four-finger window spread / App Exposé and never covers system permission alerts.
    static func configureWindowForMissionControl(_ window: NSWindow) {
        if window.level != .normal {
            window.level = .normal
        }
        let desiredBehavior: NSWindow.CollectionBehavior = [.managed, .participatesInCycle, .moveToActiveSpace]
        if window.collectionBehavior != desiredBehavior {
            window.collectionBehavior = desiredBehavior
        }
        if window.isExcludedFromWindowsMenu {
            window.isExcludedFromWindowsMenu = false
        }
        if window.hidesOnDeactivate {
            window.hidesOnDeactivate = false
        }
    }

    func present(controller: AppController, tab: SettingsView.SettingsTab? = nil) {
        if let tab {
            navigation.selectedTab = tab
        }
        if let existing = window {
            Self.configureWindowForMissionControl(existing)
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                NSApplication.shared.setActivationPolicy(.regular)
                NSRunningApplication.current.activate(options: [.activateAllWindows])
            }
            NSApplication.shared.activate()
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let rootView = SettingsView(
            state: controller.state,
            updateManager: controller.updateManager,
            keystrokeMonitor: controller.windowManager.keystrokeMonitor,
            cameraCaptureManager: controller.windowManager.cameraCaptureManager,
            virtualDisplayManager: controller.virtualDisplayManager,
            recordingManager: controller.recordingManager,
            keyboardCleaningManager: controller.keyboardCleaningManager,
            permissionsManager: controller.permissionsManager,
            navigation: navigation,
            onPresentPermissionWizard: { [weak controller] mode in
                controller?.presentPermissionWizard(mode: mode)
            },
            onResetAllSettings: { [weak controller] in
                controller?.resetAllSettings()
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "ScreenScribble Settings"
        win.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.delegate = self
        Self.configureWindowForMissionControl(win)
        win.center()
        self.window = win

        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            NSApplication.shared.setActivationPolicy(.regular)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
        }
        NSApplication.shared.activate()
        win.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        let closingWindow = notification.object as? NSWindow ?? window
        window = nil
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            let hasOtherVisibleStandardWindow = NSApplication.shared.windows.contains {
                $0 !== closingWindow && $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel)
            }
            if !hasOtherVisibleStandardWindow {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
        }
    }
}

@MainActor
final class AppController {
    let state: SessionState
    let windowManager: OverlayWindowManager
    let virtualDisplayManager = VirtualDisplayManager()
    let recordingManager = ScreenRecordingManager()
    let keyboardCleaningManager: KeyboardCleaningModeManager
    let updateManager: UpdateManager
    let permissionsManager: PermissionsManager
    let onboardingController = PermissionOnboardingWindowController()
    let updaterWindowController = UpdaterWindowController()
    let settingsWindowController = SettingsWindowController()
    private(set) var statusBarMenuController: StatusBarMenuController?
    private(set) var hasCompletedTerminationPreparation = false
    private var terminationPreparationTask: Task<Void, Never>?

    init(
        state: SessionState = SessionState(),
        keyboardCleaningManager: KeyboardCleaningModeManager = KeyboardCleaningModeManager()
    ) {
        let session = state
        self.state = session
        self.keyboardCleaningManager = keyboardCleaningManager
        let winManager = OverlayWindowManager(state: session)
        self.windowManager = winManager
        let updater = UpdateManager()
        self.updateManager = updater
        let perms = PermissionsManager(
            keystrokeMonitor: winManager.keystrokeMonitor,
            cameraCaptureManager: winManager.cameraCaptureManager,
            recordingManager: recordingManager
        )
        self.permissionsManager = perms

        keyboardCleaningManager.onActiveStateChanged = { [weak winManager] active in
            winManager?.setUtilityGlobalHotkeysSuspended(active)
        }

        perms.onPrepareForPrompt = { [weak self] in
            self?.windowManager.hideOverlay(suppressAutoClear: true)
        }

        session.onToggleAppEnabled = { [weak self] in
            guard let self else { return }
            self.setAppEnabled(!self.state.isAppEnabled)
        }
        session.onToggleRecording = { [weak self] in
            self?.toggleRecording()
        }
        session.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
        }
        updater.onBeforeTerminate = { [weak self] in
            await self?.prepareForTermination()
        }

        self.statusBarMenuController = StatusBarMenuController(controller: self)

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

    func openSettingsWindow(tab: SettingsView.SettingsTab? = nil) {
        windowManager.hideOverlay(suppressAutoClear: true)
        settingsWindowController.present(controller: self, tab: tab)
    }

    func presentPermissionWizard(mode: PermissionWizardMode) {
        windowManager.hideOverlay(suppressAutoClear: true)
        onboardingController.present(
            state: state,
            permissionsManager: permissionsManager,
            mode: mode,
            onOpenPermissionsTab: { [weak self] in
                self?.openSettingsWindow(tab: .permissions)
            }
        )
    }

    func resetAllSettings() {
        windowManager.hideOverlay(suppressAutoClear: true)
        if virtualDisplayManager.isActive {
            virtualDisplayManager.disable()
        }
        windowManager.cameraCaptureManager.stopAll()
        state.resetAllSettingsToDefaults()
        permissionsManager.recordSettingsReset()
        DiagnosticLogger.shared.log("settings", "resetAllDefaults")
    }

    /// Master power switch for ScreenScribble.
    /// - Disabling quietly auto-saves the whiteboard `.wb` session (no modal prompt), snapshots the active state
    ///   of Annotations, Keystrokes, Camera Overlay, and Virtual Display, then deactivates them all and suspends hotkeys.
    /// - Re-enabling restores each tool to its exact last saved state and re-arms global hotkeys.
    func setAppEnabled(_ enabled: Bool) {
        guard enabled != state.isAppEnabled else { return }

        if !enabled {
            let savedWhiteboardURL = windowManager.flushWhiteboardAutoSave(rotateSession: true)
            state.savedSubControlState = SavedSubControlState(
                annotations: state.isOverlayVisible,
                keystrokes: state.showKeystrokes,
                camera: state.showCameraOverlay,
                virtualDisplay: virtualDisplayManager.isActive
            )
            state.isAppEnabled = false
            let shouldStopRecording = recordingManager.isRecording || recordingManager.isBusy
            if shouldStopRecording {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.recordingManager.stopRecording()
                    guard !self.state.isAppEnabled else { return }
                    if self.virtualDisplayManager.isActive {
                        self.virtualDisplayManager.disable()
                    }
                }
            }
            windowManager.hideOverlay(suppressAutoClear: true)
            if state.whiteboardAutoSaveEnabled, savedWhiteboardURL != nil {
                windowManager.clearWhiteboard(recordUndo: false, saveBeforeClearing: false)
            }
            windowManager.retireEmptyPanels()
            state.showKeystrokes = false
            state.showCameraOverlay = false
            windowManager.cameraCaptureManager.stopAll()
            if !shouldStopRecording && virtualDisplayManager.isActive {
                virtualDisplayManager.disable()
            }
        } else {
            state.isAppEnabled = true
            let saved = state.savedSubControlState
            if saved.virtualDisplay && !virtualDisplayManager.isActive {
                virtualDisplayManager.enable(
                    preset: state.virtualDisplayPreset,
                    autoMirror: state.virtualDisplayAutoMirror,
                    autoHideMenuBar: state.virtualDisplayAutoHideMenuBar,
                    autoHideDock: state.virtualDisplayAutoHideDock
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

    private func performSynchronousTerminationTeardown() {
        keyboardCleaningManager.disable()
        state.flushPendingPersistence()
        windowManager.flushWhiteboardAutoSave(rotateSession: true)
        windowManager.cameraCaptureManager.stopAll()
    }

    /// Idempotently flushes persistence and whiteboard auto-saves, stops cameras, finalizes any active
    /// recording, and disables the virtual display prior to termination, relaunch, or in-app update swap.
    func prepareForTermination() async {
        if hasCompletedTerminationPreparation { return }
        if let existing = terminationPreparationTask {
            await existing.value
            return
        }

        performSynchronousTerminationTeardown()
        if recordingManager.isRecording || recordingManager.isBusy {
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.recordingManager.stopRecording(showFeedbackPill: false)
                self.virtualDisplayManager.disable()
                self.hasCompletedTerminationPreparation = true
                self.terminationPreparationTask = nil
            }
            terminationPreparationTask = task
            await task.value
        } else {
            virtualDisplayManager.disable()
            hasCompletedTerminationPreparation = true
        }
    }

    func handleApplicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if hasCompletedTerminationPreparation {
            return .terminateNow
        }
        if let existing = terminationPreparationTask {
            Task { @MainActor in
                await existing.value
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }

        performSynchronousTerminationTeardown()
        if recordingManager.isRecording || recordingManager.isBusy {
            let task = Task { @MainActor [weak self] in
                guard let self else {
                    sender.reply(toApplicationShouldTerminate: true)
                    return
                }
                await self.recordingManager.stopRecording(showFeedbackPill: false)
                self.virtualDisplayManager.disable()
                self.hasCompletedTerminationPreparation = true
                self.terminationPreparationTask = nil
                sender.reply(toApplicationShouldTerminate: true)
            }
            terminationPreparationTask = task
            return .terminateLater
        }

        virtualDisplayManager.disable()
        hasCompletedTerminationPreparation = true
        return .terminateNow
    }

    /// Initiates graceful termination; `ScreenScribbleAppDelegate.applicationShouldTerminate(_:)`
    /// handles persistence flush, whiteboard auto-save, camera stop, recording finalization, and teardown.
    func quitApplication() {
        NSApplication.shared.terminate(nil)
    }

    /// Gracefully prepares all subsystems for shutdown (finalizing any active recording asynchronously)
    /// and relaunches the application bundle.
    func restartApplication() {
        if hasCompletedTerminationPreparation {
            AppRelauncher.relaunch()
            return
        }
        if recordingManager.isRecording || recordingManager.isBusy || terminationPreparationTask != nil {
            Task { @MainActor [weak self] in
                await self?.prepareForTermination()
                AppRelauncher.relaunch()
            }
            return
        }
        performSynchronousTerminationTeardown()
        virtualDisplayManager.disable()
        hasCompletedTerminationPreparation = true
        AppRelauncher.relaunch()
    }

    func toggleRecording() {
        guard state.isAppEnabled else { return }
        if !state.hasUsedScreenRecording {
            state.hasUsedScreenRecording = true
        }
        let snapshot = state.recordingConfigurationSnapshot()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.recordingManager.toggleRecording(
                configuration: snapshot,
                virtualDisplayManager: self.virtualDisplayManager,
                excludedWindowNumbers: { [weak self] in
                    guard let self else { return [] }
                    return self.windowManager.recordingExcludedWindowNumbers()
                        .union(self.keyboardCleaningManager.excludedWindowNumbers())
                }
            )
        }
    }

    func openRecordingsFolder() {
        recordingManager.openRecordingsFolder(directoryURL: state.resolvedRecordingSaveDirectoryURL)
    }

    func openWhiteboardsFolder() {
        let dir = state.resolvedWhiteboardSaveDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func presentOnboardingOnFirstLaunchIfNeeded() {
        // Never pop up onboarding windows or reset host TCC entries during automated XCTest host runs.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

        permissionsManager.refreshAllStatuses()
        if recordingManager.hasScreenRecordingPermission && !state.hasUsedScreenRecording {
            state.hasUsedScreenRecording = true
        }

        // On any app update, remove all existing app TCC entries and cycle through every permission
        // one by one in an always-on-top guided popup so fresh entries are cleanly registered.
        if updateManager.didJustUpdate {
            let version = updateManager.currentVersionString
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self else { return }
                self.presentPermissionWizard(mode: .postUpdate(version: version))
            }
            return
        }

        guard !state.hasCompletedOnboarding else { return }
        if permissionsManager.allGranted {
            state.hasCompletedOnboarding = true
            return
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !self.state.hasCompletedOnboarding else { return }
            self.presentPermissionWizard(mode: .firstInstall)
        }
    }
}

@MainActor
final class ScreenScribbleAppDelegate: NSObject, NSApplicationDelegate {
    private(set) var controller: AppController?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        controller = AppController()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }
        if isTerminating {
            return controller.hasCompletedTerminationPreparation ? .terminateNow : .terminateLater
        }
        isTerminating = true
        return controller.handleApplicationShouldTerminate(sender)
    }
}

@main
struct ScreenScribbleApp: App {
    @NSApplicationDelegateAdaptor(ScreenScribbleAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appDelegate.controller?.openSettingsWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
