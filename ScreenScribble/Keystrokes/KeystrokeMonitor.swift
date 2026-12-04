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
    @ObservationIgnored var ignoredBundleIdentifiers: Set<String> = []
    @ObservationIgnored var ignoredBundlePaths: Set<String> = []
    @ObservationIgnored var shouldIgnoreEvent: (@MainActor (NSEvent) -> Bool)?

    nonisolated static func shouldIgnoreKeystroke(
        frontmostBundleID: String?,
        frontmostBundlePath: String? = nil,
        ignoredBundleIDs: Set<String>,
        ignoredBundlePaths: Set<String> = []
    ) -> Bool {
        if let frontmostBundleID, !ignoredBundleIDs.isEmpty {
            let lowered = frontmostBundleID.lowercased()
            if ignoredBundleIDs.contains(where: { $0.lowercased() == lowered }) {
                return true
            }
        }
        if let frontmostBundlePath, !ignoredBundlePaths.isEmpty {
            for ignoredPath in ignoredBundlePaths where !ignoredPath.isEmpty {
                if frontmostBundlePath == ignoredPath || frontmostBundlePath.hasPrefix(ignoredPath + "/") {
                    return true
                }
            }
        }
        return false
    }

    /// Returns `true` if ScreenScribble's annotation overlay is currently active (all key presses ignored),
    /// or if the key event matches any ScreenScribble global shortcut (always ignored).
    nonisolated static func isScreenScribbleShortcut(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isOverlayVisible: Bool,
        shortcuts: [ShortcutAction: KeyShortcut]
    ) -> Bool {
        // When ScreenScribble's annotation/whiteboard screen is active, ignore ALL key presses.
        if isOverlayVisible {
            return true
        }

        let relevantFlags = modifiers.intersection([.command, .shift, .option, .control])
        var carbonMods: UInt32 = 0
        if relevantFlags.contains(.command) { carbonMods |= UInt32(cmdKey) }
        if relevantFlags.contains(.shift) { carbonMods |= UInt32(shiftKey) }
        if relevantFlags.contains(.option) { carbonMods |= UInt32(optionKey) }
        if relevantFlags.contains(.control) { carbonMods |= UInt32(controlKey) }

        let pressed = KeyShortcut(keyCode: UInt32(keyCode), carbonModifiers: carbonMods)

        // Global shortcuts are ALWAYS ignored regardless of overlay visibility.
        let globalActions: [ShortcutAction] = [
            .toggleOverlay,
            .toggleKeystrokes,
            .toggleCamera,
            .cycleCameraPosition,
            .toggleRecording
        ]
        for action in globalActions {
            let configured = shortcuts[action] ?? action.defaultShortcut
            if configured == pressed {
                return true
            }
        }

        return false
    }

    /// Returns `true` if the pressed key + modifier combination is in the user's Ignored Keystrokes list.
    nonisolated static func isIgnoredKeystroke(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        ignoredShortcuts: Set<KeyShortcut>
    ) -> Bool {
        guard !ignoredShortcuts.isEmpty else { return false }
        let relevantFlags = modifiers.intersection([.command, .shift, .option, .control])
        var carbonMods: UInt32 = 0
        if relevantFlags.contains(.command) { carbonMods |= UInt32(cmdKey) }
        if relevantFlags.contains(.shift) { carbonMods |= UInt32(shiftKey) }
        if relevantFlags.contains(.option) { carbonMods |= UInt32(optionKey) }
        if relevantFlags.contains(.control) { carbonMods |= UInt32(controlKey) }
        let pressed = KeyShortcut(keyCode: UInt32(keyCode), carbonModifiers: carbonMods)
        return ignoredShortcuts.contains(pressed)
    }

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
        let frontApp = NSWorkspace.shared.frontmostApplication
        if Self.shouldIgnoreKeystroke(
            frontmostBundleID: frontApp?.bundleIdentifier,
            frontmostBundlePath: frontApp?.bundleURL?.path,
            ignoredBundleIDs: ignoredBundleIdentifiers,
            ignoredBundlePaths: ignoredBundlePaths
        ) {
            return
        }
        if shouldIgnoreEvent?(event) == true {
            return
        }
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
