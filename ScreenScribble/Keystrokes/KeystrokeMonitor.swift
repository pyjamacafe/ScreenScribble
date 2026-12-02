import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Observation

/// Passive, listen-only global keystroke monitor (KeyCastr-style) with automatic password exclusion
/// via `IsSecureEventInputEnabled()`. Works across ALL apps (independent of annotations) when
/// Device Control & Data Access (Accessibility) permission is granted, and uses 0% CPU when disabled.
@MainActor
@Observable
final class KeystrokeMonitor {
    private(set) var hasAccessibility: Bool = AXIsProcessTrusted()
    private(set) var isRunning: Bool = false

    var hasPermission: Bool {
        hasAccessibility
    }

    @ObservationIgnored private var globalMonitor: Any?
    @ObservationIgnored private var localMonitor: Any?
    @ObservationIgnored private var appActiveObserver: NSObjectProtocol?
    @ObservationIgnored private var onKeystroke: (@MainActor (String) -> Void)?
    @ObservationIgnored private var lastEventTimestamp: TimeInterval = -1

    func refreshPermissionStatus() {
        hasAccessibility = AXIsProcessTrusted()

        if isRunning && hasAccessibility && globalMonitor == nil {
            installGlobalNSEventMonitor()
        }
    }

    /// Triggers macOS native TCC registration/prompt for Device Control & Data Access (Accessibility).
    func requestAccessibilityAccess() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshPermissionStatus()
    }

    func requestPermissions() {
        requestAccessibilityAccess()
    }

    func openAccessibilitySettings() {
        requestAccessibilityAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Reveals the running ScreenScribble.app in Finder so it can easily be added via `+` or drag-and-drop in System Settings.
    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    static let tccResetServices = ["Accessibility"]

    static func tccResetTerminalCommand(
        bundleID: String = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
    ) -> String {
        tccResetServices
            .map { "tccutil reset \($0) \(bundleID)" }
            .joined(separator: " && ")
    }

    /// Removes stale ad-hoc Accessibility TCC entries for ScreenScribble and immediately re-registers
    /// the current binary so the user can toggle it ON cleanly.
    func resetStalePermissionsAndRePrompt() async {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
        let services = Self.tccResetServices
        await Task.detached(priority: .userInitiated) {
            for service in services {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                proc.arguments = ["reset", service, bundleID]
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try? proc.run()
                proc.waitUntilExit()
            }
        }.value

        requestPermissions()
    }

    func start(promptIfNeeded: Bool, onKeystroke: @escaping @MainActor (String) -> Void) {
        stop()
        self.onKeystroke = onKeystroke
        self.isRunning = true

        refreshPermissionStatus()
        if !hasPermission && promptIfNeeded {
            requestPermissions()
        }

        // Local monitor captures keystrokes while ScreenScribble windows are active.
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.processNSEvent(event)
            return event
        }

        // Global capture via NSEvent global monitor (requires Accessibility permission).
        installGlobalNSEventMonitor()

        // Re-check permissions automatically whenever the user returns from System Settings.
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissionStatus()
            }
        }
    }

    func stop() {
        isRunning = false
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
            self.appActiveObserver = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        onKeystroke = nil
        lastEventTimestamp = -1
    }

    // MARK: - Global Capture Backend

    private func installGlobalNSEventMonitor() {
        guard globalMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.processNSEvent(event)
            }
        }
    }

    // MARK: - Event Processing

    private func processNSEvent(_ event: NSEvent) {
        guard !IsSecureEventInputEnabled() else { return }
        emitIfNotDuplicate(
            timestamp: event.timestamp,
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            characters: event.characters,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers
        )
    }

    private func emitIfNotDuplicate(
        timestamp: TimeInterval,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String?,
        charactersIgnoringModifiers: String?
    ) {
        // Deduplicate identical events delivered by multiple active monitors (local / global NSEvent / CGEventTap).
        guard abs(timestamp - lastEventTimestamp) > 0.0001 else { return }
        lastEventTimestamp = timestamp

        guard !IsSecureEventInputEnabled() else { return }
        guard let formatted = KeystrokeFormatter.format(
            keyCode: keyCode,
            modifiers: modifiers,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers
        ) else {
            return
        }
        onKeystroke?(formatted)
    }
}
