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
    @ObservationIgnored private var workspaceActiveAppObserver: NSObjectProtocol?
    @ObservationIgnored private var onKeystroke: (@MainActor (String) -> Void)?
    @ObservationIgnored private var lastEventTimestamp: TimeInterval = -1
    @ObservationIgnored private var lastEventKeyCode: UInt16?
    @ObservationIgnored private var lowercasedIgnoredBundleIDs: Set<String> = []
    @ObservationIgnored private var normalizedIgnoredBundlePaths: [(exact: String, prefix: String)] = []
    @ObservationIgnored private(set) var isFrontmostAppIgnored: Bool = false

    @ObservationIgnored var ignoredBundleIdentifiers: Set<String> = [] {
        didSet {
            guard ignoredBundleIdentifiers != oldValue else { return }
            lowercasedIgnoredBundleIDs = Set(ignoredBundleIdentifiers.map { $0.lowercased() })
            refreshFrontmostAppIgnoredState()
        }
    }
    @ObservationIgnored var ignoredBundlePaths: Set<String> = [] {
        didSet {
            guard ignoredBundlePaths != oldValue else { return }
            normalizedIgnoredBundlePaths = ignoredBundlePaths.compactMap { path in
                guard !path.isEmpty else { return nil }
                let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
                return (exact: trimmed, prefix: trimmed + "/")
            }
            refreshFrontmostAppIgnoredState()
        }
    }
    @ObservationIgnored var shouldIgnoreEvent: (@MainActor (NSEvent) -> Bool)?

    private nonisolated static let globalActions: [ShortcutAction] = [
        .toggleAppEnabled,
        .toggleOverlay,
        .toggleKeystrokes,
        .toggleCamera,
        .cycleCameraPosition,
        .toggleRecording
    ]

    private static let safeShellBundleIDCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"
    )

    isolated deinit {
        stop()
    }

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

    nonisolated static func carbonModifiers(from modifiers: NSEvent.ModifierFlags) -> UInt32 {
        let relevantFlags = modifiers.intersection([.command, .shift, .option, .control])
        var carbonMods: UInt32 = 0
        if relevantFlags.contains(.command) { carbonMods |= UInt32(cmdKey) }
        if relevantFlags.contains(.shift) { carbonMods |= UInt32(shiftKey) }
        if relevantFlags.contains(.option) { carbonMods |= UInt32(optionKey) }
        if relevantFlags.contains(.control) { carbonMods |= UInt32(controlKey) }
        return carbonMods
    }

    /// Evaluates both ScreenScribble global shortcuts and user-ignored keystrokes with a single
    /// modifier-mask conversion per key event.
    nonisolated static func shouldIgnoreShortcut(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isOverlayVisible: Bool,
        shortcuts: [ShortcutAction: KeyShortcut],
        ignoredShortcuts: Set<KeyShortcut>
    ) -> Bool {
        if isOverlayVisible {
            return true
        }
        let pressed = KeyShortcut(keyCode: UInt32(keyCode), carbonModifiers: carbonModifiers(from: modifiers))
        for action in globalActions {
            let configured = shortcuts[action] ?? action.defaultShortcut
            if configured == pressed {
                return true
            }
        }
        return !ignoredShortcuts.isEmpty && ignoredShortcuts.contains(pressed)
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

        let pressed = KeyShortcut(keyCode: UInt32(keyCode), carbonModifiers: carbonModifiers(from: modifiers))

        // Global shortcuts are ALWAYS ignored regardless of overlay visibility.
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
        let pressed = KeyShortcut(keyCode: UInt32(keyCode), carbonModifiers: carbonModifiers(from: modifiers))
        return ignoredShortcuts.contains(pressed)
    }

    func refreshPermissionStatus() {
        let trusted = AXIsProcessTrusted()
        if hasAccessibility != trusted {
            hasAccessibility = trusted
        }

        if !hasAccessibility {
            if let gm = globalMonitor {
                NSEvent.removeMonitor(gm)
                globalMonitor = nil
            }
        } else if isRunning && globalMonitor == nil {
            installGlobalNSEventMonitor()
        }
    }

    /// Triggers macOS native TCC registration/prompt for Device Control & Data Access (Accessibility).
    func requestAccessibilityAccess() {
        PermissionsManager.activateAppForPermissionPrompt()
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
        let arg: String
        if !bundleID.isEmpty,
           bundleID.unicodeScalars.allSatisfy({ safeShellBundleIDCharacters.contains($0) }) {
            arg = bundleID
        } else {
            let escaped = bundleID.replacingOccurrences(of: "'", with: "'\\''")
            arg = "'\(escaped)'"
        }
        return tccResetServices
            .map { "tccutil reset \($0) \(arg)" }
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
                do {
                    try proc.run()
                    proc.waitUntilExit()
                } catch {
                    continue
                }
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

        // Local monitor captures keystrokes while ScreenScribble windows are active
        // (ignoring titled utility windows like Settings, Updater, and Onboarding).
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let window = event.window, window.styleMask.contains(.titled), !(window is CanvasPanel) {
                return event
            }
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
            MainActor.assumeIsolated {
                self?.refreshPermissionStatus()
            }
        }

        // Cache whether the frontmost app is ignored on app switches instead of querying NSWorkspace per keystroke.
        refreshFrontmostAppIgnoredState()
        workspaceActiveAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                self?.updateFrontmostAppIgnoredState(for: app ?? NSWorkspace.shared.frontmostApplication)
            }
        }
    }

    func stop() {
        isRunning = false
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
            self.appActiveObserver = nil
        }
        if let workspaceActiveAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActiveAppObserver)
            self.workspaceActiveAppObserver = nil
        }
        isFrontmostAppIgnored = false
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
        lastEventKeyCode = nil
    }

    // MARK: - Global Capture Backend

    private func installGlobalNSEventMonitor() {
        guard hasAccessibility, globalMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.processNSEvent(event)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.processNSEvent(event)
                }
            }
        }
    }

    // MARK: - Event Processing

    func updateFrontmostAppIgnoredState(bundleID: String?, bundlePath: String?) {
        if let bundleID, !lowercasedIgnoredBundleIDs.isEmpty,
           lowercasedIgnoredBundleIDs.contains(bundleID.lowercased()) {
            isFrontmostAppIgnored = true
            return
        }
        if let bundlePath, !normalizedIgnoredBundlePaths.isEmpty,
           normalizedIgnoredBundlePaths.contains(where: { bundlePath == $0.exact || bundlePath.hasPrefix($0.prefix) }) {
            isFrontmostAppIgnored = true
            return
        }
        isFrontmostAppIgnored = false
    }

    private func refreshFrontmostAppIgnoredState() {
        guard !lowercasedIgnoredBundleIDs.isEmpty || !normalizedIgnoredBundlePaths.isEmpty else {
            isFrontmostAppIgnored = false
            return
        }
        updateFrontmostAppIgnoredState(for: NSWorkspace.shared.frontmostApplication)
    }

    private func updateFrontmostAppIgnoredState(for app: NSRunningApplication?) {
        guard !lowercasedIgnoredBundleIDs.isEmpty || !normalizedIgnoredBundlePaths.isEmpty else {
            isFrontmostAppIgnored = false
            return
        }
        updateFrontmostAppIgnoredState(
            bundleID: app?.bundleIdentifier,
            bundlePath: app?.bundleURL?.path
        )
    }

    private func processNSEvent(_ event: NSEvent) {
        guard !IsSecureEventInputEnabled() else { return }
        if isFrontmostAppIgnored {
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
        // Deduplicate identical events delivered by multiple active monitors (local / global NSEvent)
        // without dropping distinct simultaneous keys sharing a HID timestamp.
        if abs(timestamp - lastEventTimestamp) <= 0.0001 && lastEventKeyCode == keyCode {
            return
        }
        lastEventTimestamp = timestamp
        lastEventKeyCode = keyCode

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
