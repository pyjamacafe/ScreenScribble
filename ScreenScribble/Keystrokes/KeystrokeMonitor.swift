import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import IOKit.hid
import Observation

/// Passive, listen-only global keystroke monitor (KeyCastr-style) with automatic password exclusion
/// via `IsSecureEventInputEnabled()`. Works across ALL apps (independent of annotations) when either
/// Input Monitoring OR Accessibility permission is granted, and uses 0% CPU when disabled.
@MainActor
@Observable
final class KeystrokeMonitor {
    private(set) var hasInputMonitoring: Bool = KeystrokeMonitor.checkInputMonitoringAccess()
    private(set) var hasAccessibility: Bool = AXIsProcessTrusted()
    private(set) var isRunning: Bool = false

    var hasPermission: Bool {
        hasInputMonitoring || hasAccessibility
    }

    private static func checkInputMonitoringAccess() -> Bool {
        CGPreflightListenEventAccess() || IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    @ObservationIgnored private var eventTap: CFMachPort?
    @ObservationIgnored private var runLoopSource: CFRunLoopSource?
    @ObservationIgnored private var globalMonitor: Any?
    @ObservationIgnored private var localMonitor: Any?
    @ObservationIgnored private var appActiveObserver: NSObjectProtocol?
    @ObservationIgnored private var onKeystroke: (@MainActor (String) -> Void)?
    @ObservationIgnored private var lastEventTimestamp: TimeInterval = -1

    private static weak var activeInstance: KeystrokeMonitor?

    func refreshPermissionStatus() {
        hasInputMonitoring = Self.checkInputMonitoringAccess()
        hasAccessibility = AXIsProcessTrusted()

        if isRunning {
            if hasInputMonitoring && eventTap == nil {
                installGlobalEventTap()
            }
            if hasAccessibility && globalMonitor == nil {
                installGlobalNSEventMonitor()
            }
        }
    }

    /// Triggers macOS native TCC registration for Input Monitoring via both IOHID and CoreGraphics
    /// so macOS reliably adds ScreenScribble to Privacy & Security -> Input Monitoring.
    func requestInputMonitoringAccess() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        _ = CGRequestListenEventAccess()
        refreshPermissionStatus()
    }

    /// Triggers macOS native TCC registration/prompt for Device Control & Data Access (Accessibility).
    func requestAccessibilityAccess() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshPermissionStatus()
    }

    /// Prioritizes Input Monitoring (the lighter read-only permission) without firing an overlapping
    /// Accessibility dialog in the same tick that can cause macOS to suppress Input Monitoring registration.
    func requestPermissions() {
        requestInputMonitoringAccess()
    }

    func openInputMonitoringSettings() {
        requestInputMonitoringAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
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

    static let tccResetServices = ["Accessibility", "ListenEvent"]

    static func tccResetTerminalCommand(
        bundleID: String = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
    ) -> String {
        tccResetServices
            .map { "tccutil reset \($0) \(bundleID)" }
            .joined(separator: " && ")
    }

    /// Removes stale ad-hoc TCC entries (Device Control and Data Access / Accessibility and Input Monitoring)
    /// for ScreenScribble and immediately re-registers the current binary so the user can toggle it ON cleanly.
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
        Self.activeInstance = self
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

        // Global capture: install BOTH listen-only CGEventTap (Input Monitoring) and
        // NSEvent global monitor (Accessibility) — deduplicated by timestamp so either permission works!
        installGlobalEventTap()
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
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            self.runLoopSource = nil
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
            self.eventTap = nil
        }
        onKeystroke = nil
        lastEventTimestamp = -1
    }

    // MARK: - Global Capture Backends

    private func installGlobalNSEventMonitor() {
        guard globalMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.processNSEvent(event)
            }
        }
    }

    private func installGlobalEventTap() {
        guard eventTap == nil else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, cgEvent, _ -> Unmanaged<CGEvent>? in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    Task { @MainActor in
                        if let activeTap = KeystrokeMonitor.activeInstance?.eventTap {
                            CGEvent.tapEnable(tap: activeTap, enable: true)
                        }
                    }
                    return Unmanaged.passUnretained(cgEvent)
                }

                guard type == .keyDown else {
                    return Unmanaged.passUnretained(cgEvent)
                }

                // Never capture or display keystrokes while macOS Secure Input (password fields, sudo, Keychain) is active.
                if IsSecureEventInputEnabled() {
                    return Unmanaged.passUnretained(cgEvent)
                }

                if let nsEvent = NSEvent(cgEvent: cgEvent) {
                    let keyCode = nsEvent.keyCode
                    let modifiers = nsEvent.modifierFlags
                    let chars = nsEvent.characters
                    let charsNoMods = nsEvent.charactersIgnoringModifiers
                    let timestamp = nsEvent.timestamp

                    Task { @MainActor in
                        KeystrokeMonitor.activeInstance?.emitIfNotDuplicate(
                            timestamp: timestamp,
                            keyCode: keyCode,
                            modifiers: modifiers,
                            characters: chars,
                            charactersIgnoringModifiers: charsNoMods
                        )
                    }
                }

                return Unmanaged.passUnretained(cgEvent)
            },
            userInfo: nil
        )

        if let tap {
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.eventTap = tap
            self.runLoopSource = source
            self.hasInputMonitoring = true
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
