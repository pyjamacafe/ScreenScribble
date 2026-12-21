import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin
import Observation

/// Snapshot of the currently focused Accessibility UI element used for secure-field and
/// non-activating panel suppression on the keystroke HUD path.
struct FocusedElementSnapshot: Equatable, Sendable {
    var pid: pid_t?
    var role: String?
    var subrole: String?

    var isSecureTextField: Bool {
        Self.matchesSecureTextField(role) || Self.matchesSecureTextField(subrole)
    }

    private static func matchesSecureTextField(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.caseInsensitiveCompare(kAXSecureTextFieldSubrole as String) == .orderedSame
    }
}

/// Bundle metadata resolved for a focused process ID.
struct ProcessBundleInfo: Equatable, Sendable {
    var bundleID: String?
    var bundlePath: String?
}

/// Passive, listen-only global keystroke monitor (KeyCastr-style) with multi-layer secret exclusion:
/// 1. Carbon Secure Event Input (`IsSecureEventInputEnabled()`),
/// 2. Focused `AXSecureTextField` role/subrole checks via a 15 ms-timeout system-wide `AXUIElement`,
/// 3. Cached frontmost-app and focused-PID checks against user Ignored Apps (covering `.nonactivatingPanel`
///    windows such as 1Password Quick Access, Bitwarden, Raycast, Alfred, and Spotlight), and
/// 4. No `localMonitor`, so DemoRig's own windows and modal sheets never broadcast onto the HUD.
///
/// Works across external apps when Accessibility permission is granted, and uses 0% CPU when disabled.
@MainActor
@Observable
final class KeystrokeMonitor {
    nonisolated static let axMessagingTimeoutSeconds: Float = 0.015
    private nonisolated static let maxCachedPIDEntries = 256

    private static let roleAndSubroleAttributes: CFArray = [
        kAXRoleAttribute as CFString,
        kAXSubroleAttribute as CFString
    ] as CFArray

    private(set) var hasAccessibility: Bool = PermissionsManager.isAccessibilityTrustedForAllApps()
    private(set) var isRunning: Bool = false

    var hasPermission: Bool {
        hasAccessibility
    }

    @ObservationIgnored private let systemWideAXElement: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        return element
    }()

    @ObservationIgnored private var globalMonitor: Any?
    @ObservationIgnored private var appActiveObserver: NSObjectProtocol?
    @ObservationIgnored private var workspaceActiveAppObserver: NSObjectProtocol?
    @ObservationIgnored private var workspaceTerminatedAppObserver: NSObjectProtocol?
    @ObservationIgnored var onKeystroke: (@MainActor (String) -> Void)?
    @ObservationIgnored private var lastEventTimestamp: TimeInterval = -1
    @ObservationIgnored private var lastEventKeyCode: UInt16?
    @ObservationIgnored private var lowercasedIgnoredBundleIDs: Set<String> = []
    @ObservationIgnored private var normalizedIgnoredBundlePaths: [(exact: String, prefix: String)] = []
    @ObservationIgnored private var ignoredDecisionByPID: [pid_t: Bool] = [:]
    @ObservationIgnored private(set) var isFrontmostAppIgnored: Bool = false

    @ObservationIgnored var ignoredBundleIdentifiers: Set<String> = [] {
        didSet {
            guard ignoredBundleIdentifiers != oldValue else { return }
            lowercasedIgnoredBundleIDs = Set(ignoredBundleIdentifiers.map { $0.lowercased() })
            ignoredDecisionByPID.removeAll()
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
            ignoredDecisionByPID.removeAll()
            refreshFrontmostAppIgnoredState()
        }
    }
    @ObservationIgnored var shouldIgnoreEvent: (@MainActor (NSEvent) -> Bool)?

    /// Injectable focus probe for unit testing secure text fields, non-activating panel PIDs, and AX failures.
    /// When `nil`, queries the reusable system-wide `AXUIElement` with a 15 ms timeout.
    @ObservationIgnored var focusedElementProbe: (@MainActor () -> FocusedElementSnapshot?)?

    /// Injectable PID -> bundle metadata resolver for unit testing focused-PID Ignored Apps filtering.
    /// When `nil`, resolves via `NSRunningApplication(processIdentifier:)` with `proc_pidpath` fallback.
    @ObservationIgnored var processInfoResolver: (@MainActor (pid_t) -> ProcessBundleInfo?)?

    /// Injectable Carbon Secure Event Input check (`IsSecureEventInputEnabled()`).
    @ObservationIgnored var isSecureEventInputActive: @MainActor () -> Bool = {
        IsSecureEventInputEnabled()
    }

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
                let trimmed = ignoredPath.hasSuffix("/") ? String(ignoredPath.dropLast()) : ignoredPath
                if frontmostBundlePath == trimmed || frontmostBundlePath.hasPrefix(trimmed + "/") {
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

    /// Evaluates both DemoRig global shortcuts and user-ignored keystrokes with a single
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

    /// Returns `true` if DemoRig's annotation overlay is currently active (all key presses ignored),
    /// or if the key event matches any DemoRig global shortcut (always ignored).
    nonisolated static func isDemoRigShortcut(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isOverlayVisible: Bool,
        shortcuts: [ShortcutAction: KeyShortcut]
    ) -> Bool {
        // When DemoRig's annotation/whiteboard screen is active, ignore ALL key presses.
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
        let trusted = PermissionsManager.isAccessibilityTrustedForAllApps()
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

    /// Triggers macOS native TCC registration/prompt for System & App Protection Override (Accessibility).
    func requestAccessibilityAccess() {
        PermissionsManager.requestAccessibilityTrustForAllApps()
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

    /// Reveals the running DemoRig.app in Finder so it can easily be added via `+` or drag-and-drop in System Settings.
    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    static let tccResetServices = ["Accessibility"]

    static func tccResetTerminalCommand(
        bundleID: String = Bundle.main.bundleIdentifier ?? "com.demorig.app"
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

    /// Removes stale ad-hoc Accessibility TCC entries for DemoRig and immediately re-registers
    /// the current binary so the user can toggle it ON cleanly.
    func resetStalePermissionsAndRePrompt() async {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.demorig.app"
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
        if !hasPermission && promptIfNeeded && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            requestPermissions()
        }

        // Global capture only (requires Accessibility permission). No local monitor is installed:
        // when CanvasPanel is key, `isOverlayVisible` suppresses all HUD output anyway, and omitting
        // local monitoring prevents DemoRig's own windows and non-titled modal sheets (e.g. NSOpenPanel)
        // from leaking typed text onto the HUD.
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
        let workspaceNC = NSWorkspace.shared.notificationCenter
        workspaceActiveAppObserver = workspaceNC.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                self?.updateFrontmostAppIgnoredState(for: app ?? NSWorkspace.shared.frontmostApplication)
            }
        }

        // Evict terminated PIDs so recycled process identifiers never hit stale cached decisions.
        workspaceTerminatedAppObserver = workspaceNC.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                if let pid {
                    self?.evictCachedPID(pid)
                }
            }
        }
    }

    func stop() {
        isRunning = false
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
            self.appActiveObserver = nil
        }
        let workspaceNC = NSWorkspace.shared.notificationCenter
        if let workspaceActiveAppObserver {
            workspaceNC.removeObserver(workspaceActiveAppObserver)
            self.workspaceActiveAppObserver = nil
        }
        if let workspaceTerminatedAppObserver {
            workspaceNC.removeObserver(workspaceTerminatedAppObserver)
            self.workspaceTerminatedAppObserver = nil
        }
        isFrontmostAppIgnored = false
        ignoredDecisionByPID.removeAll()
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
                    guard let self, self.isRunning else { return }
                    _ = self.processEvent(event)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isRunning else { return }
                    _ = self.processEvent(event)
                }
            }
        }
    }

    // MARK: - Ignored App & Focused Element Filtering

    private var hasIgnoredAppsConfigured: Bool {
        !lowercasedIgnoredBundleIDs.isEmpty || !normalizedIgnoredBundlePaths.isEmpty
    }

    private func matchesIgnoredApp(bundleID: String?, bundlePath: String?) -> Bool {
        if let bundleID, !lowercasedIgnoredBundleIDs.isEmpty,
           lowercasedIgnoredBundleIDs.contains(bundleID.lowercased()) {
            return true
        }
        if let bundlePath, !normalizedIgnoredBundlePaths.isEmpty,
           normalizedIgnoredBundlePaths.contains(where: { bundlePath == $0.exact || bundlePath.hasPrefix($0.prefix) }) {
            return true
        }
        return false
    }

    func updateFrontmostAppIgnoredState(bundleID: String?, bundlePath: String?) {
        isFrontmostAppIgnored = matchesIgnoredApp(bundleID: bundleID, bundlePath: bundlePath)
    }

    private func refreshFrontmostAppIgnoredState() {
        guard hasIgnoredAppsConfigured else {
            isFrontmostAppIgnored = false
            return
        }
        updateFrontmostAppIgnoredState(for: NSWorkspace.shared.frontmostApplication)
    }

    private func updateFrontmostAppIgnoredState(for app: NSRunningApplication?) {
        guard hasIgnoredAppsConfigured else {
            isFrontmostAppIgnored = false
            return
        }
        updateFrontmostAppIgnoredState(
            bundleID: app?.bundleIdentifier,
            bundlePath: app?.bundleURL?.path
        )
    }

    func evictCachedPID(_ pid: pid_t) {
        ignoredDecisionByPID.removeValue(forKey: pid)
    }

    func isProcessIgnored(pid: pid_t) -> Bool {
        guard pid > 0, hasIgnoredAppsConfigured else {
            return false
        }
        if let cached = ignoredDecisionByPID[pid] {
            return cached
        }
        let info: ProcessBundleInfo?
        if let processInfoResolver {
            info = processInfoResolver(pid)
        } else {
            info = Self.resolveSystemProcessInfo(for: pid)
        }
        guard let info else {
            return false
        }
        let decision = matchesIgnoredApp(bundleID: info.bundleID, bundlePath: info.bundlePath)
        if ignoredDecisionByPID.count >= Self.maxCachedPIDEntries {
            ignoredDecisionByPID.removeAll(keepingCapacity: true)
        }
        ignoredDecisionByPID[pid] = decision
        return decision
    }

    private static func resolveSystemProcessInfo(for pid: pid_t) -> ProcessBundleInfo? {
        guard pid > 0 else { return nil }
        if let app = NSRunningApplication(processIdentifier: pid) {
            return ProcessBundleInfo(
                bundleID: app.bundleIdentifier,
                bundlePath: app.bundleURL?.path ?? app.executableURL?.path
            )
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = buffer.withUnsafeBufferPointer { ptr -> String? in
            guard let base = ptr.baseAddress else { return nil }
            return String(cString: base)
        }
        guard let path, !path.isEmpty else { return nil }
        return ProcessBundleInfo(bundleID: nil, bundlePath: path)
    }

    /// Evaluates whether the currently focused UI element demands keystroke suppression.
    ///
    /// Fail-safe policy on AX error or 15 ms timeout (`snapshot == nil`):
    /// Returns `false` (fail-open for the AX layer) so transient AX timeouts or apps with incomplete
    /// Accessibility trees do not silently break normal typing, while `IsSecureEventInputEnabled()`
    /// and cached frontmost-app filtering remain enforced ahead of this check. Keystrokes are suppressed
    /// here whenever AX provides positive evidence of a password field (`AXSecureTextField` role/subrole)
    /// or a focused PID belonging to the user's Ignored Apps list.
    private func shouldSuppressForFocusedElement() -> Bool {
        let snapshot: FocusedElementSnapshot?
        if let focusedElementProbe {
            snapshot = focusedElementProbe()
        } else {
            snapshot = querySystemFocusedElementSnapshot()
        }
        guard let snapshot else {
            return false
        }
        if snapshot.isSecureTextField {
            return true
        }
        if let pid = snapshot.pid, isProcessIgnored(pid: pid) {
            return true
        }
        return false
    }

    private func querySystemFocusedElementSnapshot() -> FocusedElementSnapshot? {
        var focusedRef: CFTypeRef?
        let focusErr = AXUIElementCopyAttributeValue(
            systemWideAXElement,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        if focusErr == .success,
           let focusedRef,
           CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
            let element = unsafeDowncast(focusedRef, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(element, Self.axMessagingTimeoutSeconds)

            var rawPID: pid_t = 0
            let pid: pid_t? = (AXUIElementGetPid(element, &rawPID) == .success && rawPID > 0) ? rawPID : nil
            if let pid, isProcessIgnored(pid: pid) {
                // Short-circuit before fetching role/subrole IPC if the focused PID is already an ignored app.
                return FocusedElementSnapshot(pid: pid, role: nil, subrole: nil)
            }

            let (role, subrole) = Self.copyRoleAndSubrole(of: element)
            return FocusedElementSnapshot(pid: pid, role: role, subrole: subrole)
        }

        // If a non-activating panel holds keyboard focus without exposing a focused child element
        // (e.g. .noValue / .attributeUnsupported), still inspect kAXFocusedApplicationAttribute so
        // Ignored Apps suppression applies. Skip on timeout (.cannotComplete) to keep the path bounded.
        if focusErr != .cannotComplete && focusErr != .apiDisabled, hasIgnoredAppsConfigured {
            var appRef: CFTypeRef?
            let appErr = AXUIElementCopyAttributeValue(
                systemWideAXElement,
                kAXFocusedApplicationAttribute as CFString,
                &appRef
            )
            if appErr == .success,
               let appRef,
               CFGetTypeID(appRef) == AXUIElementGetTypeID() {
                let appElement = unsafeDowncast(appRef, to: AXUIElement.self)
                var rawPID: pid_t = 0
                if AXUIElementGetPid(appElement, &rawPID) == .success, rawPID > 0 {
                    return FocusedElementSnapshot(pid: rawPID, role: nil, subrole: nil)
                }
            }
        }

        return nil
    }

    private static func copyRoleAndSubrole(of element: AXUIElement) -> (role: String?, subrole: String?) {
        var rawValues: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            roleAndSubroleAttributes,
            [],
            &rawValues
        )
        if err == .success, let values = rawValues as? [Any], values.count == 2 {
            return (values[0] as? String, values[1] as? String)
        }
        if err == .cannotComplete || err == .invalidUIElement || err == .apiDisabled {
            return (nil, nil)
        }
        return (
            copyStringAttribute(kAXRoleAttribute as CFString, of: element),
            copyStringAttribute(kAXSubroleAttribute as CFString, of: element)
        )
    }

    private static func copyStringAttribute(_ attribute: CFString, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    // MARK: - Event Processing

    @discardableResult
    func processEvent(_ event: NSEvent) -> String? {
        guard !isSecureEventInputActive() else { return nil }
        if isFrontmostAppIgnored {
            return nil
        }
        if shouldIgnoreEvent?(event) == true {
            return nil
        }
        if shouldSuppressForFocusedElement() {
            return nil
        }
        return emitIfNotDuplicate(event: event)
    }

    private func emitIfNotDuplicate(event: NSEvent) -> String? {
        let timestamp = event.timestamp
        let keyCode = event.keyCode

        // Deduplicate identical HID events without dropping distinct simultaneous keys sharing a timestamp.
        if abs(timestamp - lastEventTimestamp) <= 0.0001 && lastEventKeyCode == keyCode {
            return nil
        }
        lastEventTimestamp = timestamp
        lastEventKeyCode = keyCode

        guard let formatted = KeystrokeFormatter.format(event: event) else {
            return nil
        }
        onKeystroke?(formatted)
        return formatted
    }
}
