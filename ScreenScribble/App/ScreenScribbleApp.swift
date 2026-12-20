import AppKit
import Darwin
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    private let navigation = SettingsNavigationState()
    private var lastAppliedActivationPolicy: NSApplication.ActivationPolicy = .accessory
    var isSettingsWindowOpen: Bool { window?.isVisible == true }
    var applyActivationPolicy: @MainActor (NSApplication.ActivationPolicy) -> Void = { policy in
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        if NSApplication.shared.activationPolicy() != policy {
            NSApplication.shared.setActivationPolicy(policy)
        }
    }

    private func setActivationPolicyIfNeeded(_ policy: NSApplication.ActivationPolicy) {
        guard lastAppliedActivationPolicy != policy else { return }
        lastAppliedActivationPolicy = policy
        applyActivationPolicy(policy)
    }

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
            setActivationPolicyIfNeeded(.regular)
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                NSRunningApplication.current.activate(options: [.activateAllWindows])
                NSApplication.shared.activate()
            }
            existing.makeKeyAndOrderFront(nil)
            Task { @MainActor [weak controller] in
                await controller?.recordingManager.refreshContentFilterIfRecording()
            }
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
            },
            onRestartApp: { [weak controller] in
                controller?.restartApplication()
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

        setActivationPolicyIfNeeded(.regular)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            NSApplication.shared.activate()
        }
        win.makeKeyAndOrderFront(nil)
        Task { @MainActor [weak controller] in
            await controller?.recordingManager.refreshContentFilterIfRecording()
        }
    }

    func close() {
        guard let current = window else {
            setActivationPolicyIfNeeded(.accessory)
            return
        }
        if let sheet = current.attachedSheet {
            current.endSheet(sheet)
        }
        window = nil
        current.close()
        setActivationPolicyIfNeeded(.accessory)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        setActivationPolicyIfNeeded(.accessory)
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
        keyboardCleaningManager: KeyboardCleaningModeManager = KeyboardCleaningModeManager(),
        isAdHocSignedOverride: Bool? = nil
    ) {
        let session = state
        self.state = session
        self.keyboardCleaningManager = keyboardCleaningManager
        let winManager = OverlayWindowManager(state: session)
        self.windowManager = winManager
        let updater = UpdateManager(
            defaults: session.defaults,
            isAdHocSigned: isAdHocSignedOverride
        )
        self.updateManager = updater
        let perms = PermissionsManager(
            defaults: session.defaults,
            keystrokeMonitor: winManager.keystrokeMonitor,
            cameraCaptureManager: winManager.cameraCaptureManager,
            recordingManager: recordingManager,
            isAdHocSignedOverride: isAdHocSignedOverride
        )
        self.permissionsManager = perms

        keyboardCleaningManager.onActiveStateChanged = { [weak winManager] active in
            winManager?.setUtilityGlobalHotkeysSuspended(active)
        }

        recordingManager.onRecordingActiveChanged = { [weak winManager] active in
            winManager?.excludeChromeFromCapture = active
        }
        winManager.onChromeWindowsChanged = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.recordingManager.refreshContentFilterIfRecording()
            }
        }

        perms.onPrepareForPrompt = { [weak self] in
            self?.windowManager.hideOverlay(suppressAutoClear: true)
        }
        perms.onBeforeTCCReset = { [weak self] in
            guard let self else { return }
            self.windowManager.cameraCaptureManager.stopAll()
            if self.recordingManager.isRecording || self.recordingManager.isBusy {
                await self.recordingManager.stopRecording(showFeedbackPill: false)
            }
        }
        perms.onPermissionGranted = { [weak winManager] _ in
            winManager?.resyncPermissionDependentFeatures()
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
        updater.onCancelTermination = { [weak self] in
            self?.cancelTerminationPreparation()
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
            },
            onRestartApp: { [weak self] in
                self?.restartApplication()
            }
        )
        Task { @MainActor [weak self] in
            await self?.recordingManager.refreshContentFilterIfRecording()
        }
    }

    func resetAllSettings() {
        windowManager.hideOverlay(suppressAutoClear: true)
        let shouldStopRecording = recordingManager.isRecording || recordingManager.isBusy
        if shouldStopRecording {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.recordingManager.stopRecording()
                if self.virtualDisplayManager.isActive {
                    self.virtualDisplayManager.disable()
                }
            }
        } else if virtualDisplayManager.isActive {
            virtualDisplayManager.disable()
        }
        windowManager.cameraCaptureManager.stopAll()
        state.resetAllSettingsToDefaults()
        permissionsManager.recordSettingsReset()
        DiagnosticLogger.shared.log("settings", "resetAllDefaults")
    }

    static func makeSavedSubControlState(
        annotations: Bool,
        keystrokes: Bool,
        camera: Bool,
        virtualDisplayActive: Bool,
        isUsingTemporaryAutoVirtualDisplay: Bool
    ) -> SavedSubControlState {
        SavedSubControlState(
            annotations: annotations,
            keystrokes: keystrokes,
            camera: camera,
            virtualDisplay: virtualDisplayActive && !isUsingTemporaryAutoVirtualDisplay
        )
    }

    /// Master power switch for ScreenScribble.
    /// - Disabling quietly auto-saves the whiteboard `.wb` session (no modal prompt), snapshots the active state
    ///   of Annotations, Keystrokes, Camera Overlay, and user-enabled Virtual Display, then deactivates them all and suspends hotkeys.
    /// - Re-enabling restores each tool to its exact last saved state and re-arms global hotkeys.
    func setAppEnabled(_ enabled: Bool) {
        guard enabled != state.isAppEnabled else { return }

        if !enabled {
            let savedWhiteboardURL = windowManager.flushWhiteboardAutoSave(rotateSession: true)
            state.savedSubControlState = Self.makeSavedSubControlState(
                annotations: state.isOverlayVisible,
                keystrokes: state.showKeystrokes,
                camera: state.showCameraOverlay,
                virtualDisplayActive: virtualDisplayManager.isActive,
                isUsingTemporaryAutoVirtualDisplay: recordingManager.isUsingTemporaryAutoVirtualDisplay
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
        DiagnosticLogger.shared.flush()
    }

    /// Resets the latched termination-preparation flag and re-syncs live overlays if a restart or privileged
    /// update was cancelled after teardown ran, ensuring a subsequent quit still executes full cleanup.
    func cancelTerminationPreparation() {
        hasCompletedTerminationPreparation = false
        windowManager.resyncPermissionDependentFeatures()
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
                DiagnosticLogger.shared.flush()
                self.hasCompletedTerminationPreparation = true
                self.terminationPreparationTask = nil
            }
            terminationPreparationTask = task
            await task.value
        } else {
            virtualDisplayManager.disable()
            DiagnosticLogger.shared.flush()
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
                DiagnosticLogger.shared.flush()
                self.hasCompletedTerminationPreparation = true
                self.terminationPreparationTask = nil
                sender.reply(toApplicationShouldTerminate: true)
            }
            terminationPreparationTask = task
            return .terminateLater
        }

        virtualDisplayManager.disable()
        DiagnosticLogger.shared.flush()
        hasCompletedTerminationPreparation = true
        return .terminateNow
    }

    /// Initiates graceful termination; `ScreenScribbleAppDelegate.applicationShouldTerminate(_:)`
    /// handles persistence flush, whiteboard auto-save, camera stop, recording finalization, and teardown.
    func quitApplication() {
        NSApplication.shared.terminate(nil)
    }

    /// Gracefully prepares all subsystems for shutdown (finalizing any active recording asynchronously),
    /// flushes defaults and logs, dismisses auxiliary windows/sheets, and relaunches the application bundle.
    func restartApplication() {
        Task { @MainActor [weak self] in
            await self?.performRestartApplication()
        }
    }

    func performRestartApplication(
        spawnHelper: AppRelauncher.HelperSpawner? = nil,
        terminateApp: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
    ) async {
        onboardingController.close()
        settingsWindowController.close()
        if !updateManager.isInstalling {
            updaterWindowController.dismiss()
        }
        await prepareForTermination()
        state.flushPendingPersistence()
        state.defaults.synchronize()
        DiagnosticLogger.shared.flush()
        AppRelauncher.relaunch(
            spawnHelper: spawnHelper,
            terminateApp: terminateApp,
            isDeferredTerminationPending: { [weak self] in
                self?.terminationPreparationTask != nil
            },
            onCancelled: { [weak self] in
                self?.cancelTerminationPreparation()
            }
        )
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

    static func initialPermissionWizardModeOnLaunch(
        didJustUpdate: Bool,
        currentVersion: String,
        isAdHocSigned: Bool,
        hasCompletedOnboarding: Bool,
        allPermissionsGranted: Bool
    ) -> PermissionWizardMode? {
        if didJustUpdate && isAdHocSigned {
            return .postUpdate(version: currentVersion)
        }
        guard !hasCompletedOnboarding else { return nil }
        guard !allPermissionsGranted else { return nil }
        return .firstInstall
    }

    private func presentOnboardingOnFirstLaunchIfNeeded() {
        // Never pop up onboarding windows or reset host TCC entries during automated XCTest host runs.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

        permissionsManager.refreshAllStatuses()
        if recordingManager.hasScreenRecordingPermission && !state.hasUsedScreenRecording {
            state.hasUsedScreenRecording = true
        }

        if !state.hasCompletedOnboarding && permissionsManager.allGranted && !(updateManager.didJustUpdate && permissionsManager.isAdHocSigned) {
            state.hasCompletedOnboarding = true
            return
        }

        guard let mode = Self.initialPermissionWizardModeOnLaunch(
            didJustUpdate: updateManager.didJustUpdate,
            currentVersion: updateManager.currentVersionString,
            isAdHocSigned: permissionsManager.isAdHocSigned,
            hasCompletedOnboarding: state.hasCompletedOnboarding,
            allPermissionsGranted: permissionsManager.allGranted
        ) else {
            return
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self else { return }
            if case .firstInstall = mode, self.state.hasCompletedOnboarding {
                return
            }
            self.presentPermissionWizard(mode: mode)
        }
    }
}

@MainActor
@Observable
final class AppCommandBridge {
    static let shared = AppCommandBridge()
    var controller: AppController?

    var openSettingsShortcut: KeyShortcut {
        controller?.state.shortcut(for: .openSettings) ?? ShortcutAction.openSettings.defaultShortcut
    }

    var quitShortcut: KeyShortcut {
        controller?.state.shortcut(for: .quit) ?? ShortcutAction.quit.defaultShortcut
    }
}

@MainActor
final class ScreenScribbleAppDelegate: NSObject, NSApplicationDelegate {
    private(set) var controller: AppController?
    private(set) var sigtermSource: (any DispatchSourceSignal)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        if NSApplication.shared.activationPolicy() != .accessory {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
        installSIGTERMHandler()
        let appController = AppController()
        controller = appController
        AppCommandBridge.shared.controller = appController
    }

    private func installSIGTERMHandler() {
        guard sigtermSource == nil else { return }
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                NSApplication.shared.terminate(nil)
            }
        }
        source.resume()
        sigtermSource = source
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }
        return controller.handleApplicationShouldTerminate(sender)
    }
}

@main
struct ScreenScribbleApp: App {
    @NSApplicationDelegateAdaptor(ScreenScribbleAppDelegate.self) private var appDelegate
    @State private var commandBridge = AppCommandBridge.shared

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    (commandBridge.controller ?? appDelegate.controller)?.openSettingsWindow()
                }
                .menuKeyboardShortcut(commandBridge.openSettingsShortcut)
            }
            CommandGroup(replacing: .appTermination) {
                Button("Quit ScreenScribble") {
                    if let controller = commandBridge.controller ?? appDelegate.controller {
                        controller.quitApplication()
                    } else {
                        NSApplication.shared.terminate(nil)
                    }
                }
                .menuKeyboardShortcut(commandBridge.quitShortcut)
            }
        }
    }
}
