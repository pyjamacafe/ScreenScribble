import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func present(controller: AppController) {
        if let existing = window {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                NSApplication.shared.setActivationPolicy(.regular)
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
            recordingManager: controller.recordingManager
        )
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "ScreenScribble Settings"
        win.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        self.window = win

        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        NSApplication.shared.activate()
        win.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }
}

@MainActor
final class AppController {
    let state: SessionState
    let windowManager: OverlayWindowManager
    let virtualDisplayManager = VirtualDisplayManager()
    let recordingManager = ScreenRecordingManager()
    let updateManager: UpdateManager
    let onboardingController = PermissionOnboardingWindowController()
    let updaterWindowController = UpdaterWindowController()
    let settingsWindowController = SettingsWindowController()
    private(set) var statusBarMenuController: StatusBarMenuController?

    init() {
        let session = SessionState()
        self.state = session
        self.windowManager = OverlayWindowManager(state: session)
        let updater = UpdateManager()
        self.updateManager = updater

        session.onToggleRecording = { [weak self] in
            self?.toggleRecording()
        }
        session.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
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

    func openSettingsWindow() {
        windowManager.hideOverlay(suppressAutoClear: true)
        settingsWindowController.present(controller: self)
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
            if recordingManager.isRecording || recordingManager.isBusy {
                Task { @MainActor [weak self] in
                    await self?.recordingManager.stopRecording()
                }
            }
            windowManager.hideOverlay(suppressAutoClear: true)
            windowManager.clearWhiteboard(recordUndo: false, saveBeforeClearing: false)
            state.showKeystrokes = false
            state.showCameraOverlay = false
            windowManager.cameraCaptureManager.stopAll()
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

    /// Auto-saves the current whiteboard `.wb` session and finalizes any active recording before terminating.
    func quitApplication() {
        windowManager.flushWhiteboardAutoSave(rotateSession: true)
        windowManager.cameraCaptureManager.stopAll()
        if recordingManager.isRecording || recordingManager.isBusy {
            Task { @MainActor [weak self] in
                await self?.recordingManager.stopRecording()
                self?.virtualDisplayManager.disable()
                NSApplication.shared.terminate(nil)
            }
            return
        }
        virtualDisplayManager.disable()
        NSApplication.shared.terminate(nil)
    }

    func toggleRecording() {
        guard state.isAppEnabled else { return }
        let snapshot = state.recordingConfigurationSnapshot()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.recordingManager.toggleRecording(
                configuration: snapshot,
                virtualDisplayManager: self.virtualDisplayManager,
                excludedWindowNumbers: { [weak self] in
                    self?.windowManager.recordingExcludedWindowNumbers() ?? []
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

@MainActor
final class ScreenScribbleAppDelegate: NSObject, NSApplicationDelegate {
    private(set) var controller: AppController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = AppController()
    }
}

@main
struct ScreenScribbleApp: App {
    @NSApplicationDelegateAdaptor(ScreenScribbleAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            if let controller = appDelegate.controller {
                SettingsView(
                    state: controller.state,
                    updateManager: controller.updateManager,
                    keystrokeMonitor: controller.windowManager.keystrokeMonitor,
                    cameraCaptureManager: controller.windowManager.cameraCaptureManager,
                    recordingManager: controller.recordingManager
                )
            }
        }
    }
}
