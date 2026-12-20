import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import Observation
import os
import SwiftUI

// MARK: - Permission Metadata & Status

enum AppPermissionKind: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Modal-awaited AVFoundation prompts run before non-blocking System Settings toggles
    /// so macOS never stacks overlapping permission dialogs on top of one another.
    case camera
    case microphone
    case accessibility
    case screenRecording

    var id: String { rawValue }

    /// Ordered sequence used when cycling through permissions one by one.
    static let cycleOrder: [AppPermissionKind] = [.camera, .microphone, .accessibility, .screenRecording]

    /// Ordered `tccutil reset` service names (matches updater swap script order).
    static let resetOrder: [AppPermissionKind] = [.accessibility, .screenRecording, .camera, .microphone]

    var tccServiceName: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .screenRecording: return "ScreenCapture"
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        }
    }

    var title: String {
        switch self {
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        case .accessibility:
            if #available(macOS 27.3, *) {
                return "System & App Protection Override"
            }
            return "Accessibility (Device Control & Data Access)"
        case .screenRecording: return "Screen & System Audio Recording"
        }
    }

    var shortTitle: String {
        switch self {
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        case .accessibility:
            if #available(macOS 27.3, *) {
                return "System Protection"
            }
            return "Accessibility"
        case .screenRecording: return "Screen Recording"
        }
    }

    var featureSummary: String {
        switch self {
        case .camera: return "Floating Camera Overlays (PiP)"
        case .microphone: return "Voice narration during Screen Recording"
        case .accessibility: return "Global Keystrokes HUD & Keyboard Cleaning Mode"
        case .screenRecording: return "Built-in Screen & Desktop Audio Recording"
        }
    }

    var whyNeeded: String {
        switch self {
        case .camera:
            return "Reads live video only from cameras you explicitly select while Camera Overlays are turned on."
        case .microphone:
            return "Captures your voice narration alongside screen video when Capture Microphone is enabled."
        case .accessibility:
            return "Reads keys in other apps for the floating Keystrokes HUD and temporarily disables keyboard input during Keyboard Cleaning Mode. Password fields are always hidden automatically."
        case .screenRecording:
            return "Captures your display (including annotations, keystrokes, and camera overlays) and desktop audio to video."
        }
    }

    var ifNotGranted: String {
        switch self {
        case .camera:
            return "Camera Overlays stay blank; drawing, whiteboard, keystrokes, and recording still work."
        case .microphone:
            return "Screen video and system audio still record normally without microphone narration."
        case .accessibility:
            return "Global Keystrokes HUD and Keyboard Cleaning Mode won't work; all other tools work normally."
        case .screenRecording:
            return "Built-in Screen Recording cannot start; all overlay tools and OBS recording still work."
        }
    }

    var symbolName: String {
        switch self {
        case .camera: return CameraDeviceInfo.featureSymbolName
        case .microphone: return "mic"
        case .accessibility: return "accessibility"
        case .screenRecording: return "record.circle"
        }
    }

    var accentColor: Color {
        switch self {
        case .camera: return .teal
        case .microphone: return .pink
        case .accessibility: return .blue
        case .screenRecording: return .red
        }
    }

    var settingsURL: URL? {
        let string: String
        switch self {
        case .camera:
            string = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        case .microphone:
            string = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .accessibility:
            string = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .screenRecording:
            string = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        }
        return URL(string: string)
    }

    /// `true` when macOS expects the user to toggle a switch inside System Settings (non-blocking API).
    var requiresSystemSettingsToggle: Bool {
        switch self {
        case .accessibility, .screenRecording:
            return true
        case .camera, .microphone:
            return false
        }
    }

    var requiresRestartAfterGrant: Bool {
        self == .screenRecording
    }

    var setupTip: String? {
        guard self == .accessibility else { return nil }
        if #available(macOS 27.3, *) {
            return "macOS 27.3 tip: In Privacy & Security → System & App Protection Override, approve All Applications / Override System Protections. If ScreenScribble isn't listed yet, click Reveal App and add it with +."
        }
        return nil
    }
}

enum AppPermissionStatus: String, Equatable, Sendable {
    case granted
    case notDetermined
    case denied

    var isGranted: Bool { self == .granted }

    var label: String {
        switch self {
        case .granted: return "Granted"
        case .notDetermined: return "Not Requested"
        case .denied: return "Needs Access"
        }
    }
}

struct TCCResetResult: Equatable, Sendable {
    let kind: AppPermissionKind
    let exitCode: Int32
    let stderr: String

    var succeeded: Bool { exitCode == 0 }
}

enum PermissionCycleStepStatus: Equatable, Sendable {
    case pending
    case resetting
    case prompting
    case awaitingToggle
    case granted
    case skipped
    case failed(String)

    var label: String {
        switch self {
        case .pending: return "Waiting"
        case .resetting: return "Removing old entry…"
        case .prompting: return "Waiting for response…"
        case .awaitingToggle: return "Enable in System Settings"
        case .granted: return "Granted"
        case .skipped: return "Skipped"
        case .failed(let msg): return msg
        }
    }
}

enum PermissionWizardMode: Equatable, Sendable {
    case firstInstall
    case postUpdate(version: String)
    case manualResetAndCycle
    case manualReview

    var title: String {
        switch self {
        case .firstInstall:
            return "Welcome to ScreenScribble"
        case .postUpdate(let version):
            return "Updated to v\(version)"
        case .manualResetAndCycle:
            return "Reset & Re-Add Permissions"
        case .manualReview:
            return "ScreenScribble Permissions"
        }
    }

    var subtitle: String {
        switch self {
        case .firstInstall:
            return "Grant optional macOS permissions one by one for Camera, Microphone, Keystrokes, and Screen Recording."
        case .postUpdate:
            return "All old privacy entries are removed after an update so macOS can cleanly register the new build one permission at a time."
        case .manualResetAndCycle:
            return "Clearing all existing entries and cycling through each permission one by one."
        case .manualReview:
            return "Review or re-request macOS privacy permissions from one always-on-top window."
        }
    }

    var shouldAutoResetAndCycle: Bool {
        switch self {
        case .postUpdate, .manualResetAndCycle:
            return true
        case .firstInstall, .manualReview:
            return false
        }
    }
}

// MARK: - Centralized Permissions Manager

/// Tracks all macOS TCC privacy permissions, executes safe `tccutil reset` sweeps, coordinates
/// one-by-one post-update / manual permission cycles, and records permission & settings reset history.
@MainActor
@Observable
final class PermissionsManager {
    private enum DefaultsKey {
        static let lastPermissionResetDate = "permissions.lastPermissionResetDate"
        static let lastPermissionResetVersion = "permissions.lastPermissionResetVersion"
        static let lastPermissionResetReason = "permissions.lastPermissionResetReason"
        static let lastSettingsResetDate = "permissions.lastSettingsResetDate"
    }

    typealias TCCResetRunner = @Sendable (_ service: String, _ bundleID: String) async -> (exitCode: Int32, stderr: String)
    typealias StatusReader = @MainActor (_ kind: AppPermissionKind) -> AppPermissionStatus
    typealias PromptRequester = @MainActor (_ kind: AppPermissionKind) async -> AppPermissionStatus
    typealias URLOpener = @MainActor (_ url: URL) -> Void

    nonisolated static let allTCCServices: [String] = AppPermissionKind.resetOrder.map(\.tccServiceName)

    private static let isRunningTests: Bool = {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }()

    private let defaults: UserDefaults
    private let keystrokeMonitor: KeystrokeMonitor?
    private let cameraCaptureManager: CameraCaptureManager?
    private let recordingManager: ScreenRecordingManager?
    private let tccResetRunner: TCCResetRunner
    private let customStatusReader: StatusReader?
    private let customPromptRequester: PromptRequester?
    private let urlOpener: URLOpener
    private let settleDelay: Duration
    private let isAdHocSignedOverride: Bool?

    private(set) var statuses: [AppPermissionKind: AppPermissionStatus] = [
        .camera: .notDetermined,
        .microphone: .notDetermined,
        .accessibility: .denied,
        .screenRecording: .denied
    ]
    private(set) var stepStates: [AppPermissionKind: PermissionCycleStepStatus] = [:]
    private(set) var activeCycleKind: AppPermissionKind?
    private(set) var activeCycleIndex: Int = 0
    private(set) var isResetting: Bool = false
    private(set) var isCycling: Bool = false
    private var isRunningCombinedFlow: Bool = false
    private(set) var isSystemPromptActive: Bool = false
    private(set) var lastResetSummary: String?
    private(set) var lastResetSucceeded: Bool = true
    private(set) var lastResetResults: [TCCResetResult] = []
    private(set) var needsRestartAfterGrant: Bool = false

    private(set) var lastPermissionResetDate: Date?
    private(set) var lastPermissionResetVersion: String?
    private(set) var lastPermissionResetReason: String?
    private(set) var lastSettingsResetDate: Date?

    @ObservationIgnored var onPrepareForPrompt: (@MainActor () -> Void)?
    @ObservationIgnored var onSystemPromptActiveChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored var onBeforeTCCReset: (@MainActor () async -> Void)?
    @ObservationIgnored var onPermissionGranted: (@MainActor (AppPermissionKind) -> Void)?
    @ObservationIgnored private var stepAdvanceContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var idleWaitContinuations: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var cycleCancelled: Bool = false
    @ObservationIgnored private var hasLoadedInitialStatuses: Bool = false
    @ObservationIgnored private var holdingLoweredForAsyncSystemUI: Bool = false
    @ObservationIgnored private var didResignActiveSinceLowering: Bool = false
    @ObservationIgnored private var isAwaitingModalAVPrompt: Bool = false
    @ObservationIgnored private var lastAsyncLoweringTime: ContinuousClock.Instant = .now
    @ObservationIgnored private var appActivityObservers: [NSObjectProtocol] = []

    var grantedCount: Int {
        AppPermissionKind.cycleOrder.filter { status(for: $0).isGranted }.count
    }

    var totalCount: Int {
        AppPermissionKind.cycleOrder.count
    }

    var allGranted: Bool {
        grantedCount == totalCount
    }

    var missingCount: Int {
        totalCount - grantedCount
    }

    var isBusy: Bool {
        isResetting || isCycling || isRunningCombinedFlow
    }

    var isAdHocSigned: Bool {
        isAdHocSignedOverride ?? UpdateManager.cachedBundleSigningIdentity.isAdHocSigned
    }

    init(
        defaults: UserDefaults = .standard,
        keystrokeMonitor: KeystrokeMonitor? = nil,
        cameraCaptureManager: CameraCaptureManager? = nil,
        recordingManager: ScreenRecordingManager? = nil,
        tccResetRunner: TCCResetRunner? = nil,
        statusReader: StatusReader? = nil,
        promptRequester: PromptRequester? = nil,
        urlOpener: URLOpener? = nil,
        settleDelay: Duration = .milliseconds(200),
        isAdHocSignedOverride: Bool? = nil
    ) {
        self.defaults = defaults
        self.keystrokeMonitor = keystrokeMonitor
        self.cameraCaptureManager = cameraCaptureManager
        self.recordingManager = recordingManager
        self.tccResetRunner = tccResetRunner ?? Self.liveTCCResetRunner
        self.customStatusReader = statusReader
        self.customPromptRequester = promptRequester
        self.urlOpener = urlOpener ?? { url in
            guard !PermissionsManager.isRunningTests else { return }
            NSWorkspace.shared.open(url)
        }
        self.settleDelay = settleDelay
        self.isAdHocSignedOverride = isAdHocSignedOverride

        self.lastPermissionResetDate = defaults.object(forKey: DefaultsKey.lastPermissionResetDate) as? Date
        self.lastPermissionResetVersion = defaults.string(forKey: DefaultsKey.lastPermissionResetVersion)
        self.lastPermissionResetReason = defaults.string(forKey: DefaultsKey.lastPermissionResetReason)
        self.lastSettingsResetDate = defaults.object(forKey: DefaultsKey.lastSettingsResetDate) as? Date

        if !Self.isRunningTests || statusReader != nil {
            refreshAllStatuses()
        }
        if !Self.isRunningTests {
            installAppActivityObservers()
        }
    }

    isolated deinit {
        let nc = NotificationCenter.default
        for observer in appActivityObservers {
            nc.removeObserver(observer)
        }
        appActivityObservers.removeAll()
        resumeStepContinuation(skipped: true)
        let waiters = idleWaitContinuations
        idleWaitContinuations.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func installAppActivityObservers() {
        let nc = NotificationCenter.default
        let resign = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleApplicationDidResignActive()
            }
        }
        let active = nc.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleApplicationDidBecomeActive()
            }
        }
        appActivityObservers = [resign, active]
    }

    func handleApplicationDidResignActive() {
        if holdingLoweredForAsyncSystemUI {
            didResignActiveSinceLowering = true
        }
    }

    func handleApplicationDidBecomeActive(bypassDebounceForTesting: Bool = false) {
        refreshAllStatuses()
        guard holdingLoweredForAsyncSystemUI, !isAwaitingModalAVPrompt else { return }
        let elapsed = ContinuousClock.now - lastAsyncLoweringTime
        if bypassDebounceForTesting || didResignActiveSinceLowering || elapsed >= .milliseconds(350) {
            holdingLoweredForAsyncSystemUI = false
            didResignActiveSinceLowering = false
            setSystemPromptActive(false)
        }
    }

    private func setSystemPromptActive(_ active: Bool) {
        guard isSystemPromptActive != active else { return }
        isSystemPromptActive = active
        onSystemPromptActiveChanged?(active)
    }

    private func holdWindowLoweredForAsyncSystemUI() {
        holdingLoweredForAsyncSystemUI = true
        didResignActiveSinceLowering = false
        lastAsyncLoweringTime = .now
        setSystemPromptActive(true)
    }

    func status(for kind: AppPermissionKind) -> AppPermissionStatus {
        statuses[kind] ?? .notDetermined
    }

    @discardableResult
    func refreshAllStatuses() -> Set<AppPermissionKind> {
        let previous = statuses
        let hadLoaded = hasLoadedInitialStatuses
        keystrokeMonitor?.refreshPermissionStatus()
        cameraCaptureManager?.refreshAuthorizationStatus()
        recordingManager?.refreshPermissionStatus()

        var updated: [AppPermissionKind: AppPermissionStatus] = [:]
        for kind in AppPermissionKind.cycleOrder {
            updated[kind] = readStatus(for: kind)
        }
        hasLoadedInitialStatuses = true
        if statuses != updated {
            statuses = updated
        }

        var newlyGranted = Set<AppPermissionKind>()
        if hadLoaded {
            for kind in AppPermissionKind.cycleOrder {
                if previous[kind]?.isGranted != true && updated[kind]?.isGranted == true {
                    newlyGranted.insert(kind)
                    if kind == .camera {
                        cameraCaptureManager?.refreshDevices()
                    }
                    onPermissionGranted?(kind)
                }
            }
        }

        // Auto-advance the active manual System Settings step the instant the user grants it.
        if isCycling, let active = activeCycleKind,
           updated[active]?.isGranted == true,
           stepStates[active] == .awaitingToggle {
            stepStates[active] = .granted
            resumeStepContinuation(skipped: false)
        }

        return newlyGranted
    }

    /// Notifies `PermissionsManager` after an external component (such as Settings Camera `"Grant Access"`)
    /// finishes requesting a macOS permission so status badges and permission-dependent features resync.
    func recordExternalPermissionCheck(for kind: AppPermissionKind, granted: Bool) {
        let wasGranted = hasLoadedInitialStatuses ? status(for: kind).isGranted : false
        let notified = refreshAllStatuses()
        if !wasGranted && (granted || status(for: kind).isGranted) && !notified.contains(kind) {
            if kind == .camera {
                cameraCaptureManager?.refreshDevices()
            }
            onPermissionGranted?(kind)
        }
    }

    private func readStatus(for kind: AppPermissionKind) -> AppPermissionStatus {
        if let customStatusReader {
            return customStatusReader(kind)
        }
        switch kind {
        case .accessibility:
            let granted = keystrokeMonitor?.hasAccessibility ?? Self.isAccessibilityTrustedForAllApps()
            return granted ? .granted : .denied
        case .screenRecording:
            let granted = recordingManager?.hasScreenRecordingPermission ?? CGPreflightScreenCaptureAccess()
            return granted ? .granted : .denied
        case .camera:
            let auth = cameraCaptureManager?.authorizationStatus ?? AVCaptureDevice.authorizationStatus(for: .video)
            return Self.mapAVAuthorizationStatus(auth)
        case .microphone:
            let auth = recordingManager?.microphoneAuthorizationStatus ?? AVCaptureDevice.authorizationStatus(for: .audio)
            return Self.mapAVAuthorizationStatus(auth)
        }
    }

    private static func mapAVAuthorizationStatus(_ status: AVAuthorizationStatus) -> AppPermissionStatus {
        switch status {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    private nonisolated static let accessibilityPromptOptionKey = "AXTrustedCheckOptionPrompt"

    private nonisolated static let cachedTargetBundleIdentifierKey: String? = resolveExportedCFStringSymbol(
        "kAXTrustedCheckOptionTargetBundleIdentifier"
    )
    private nonisolated static let cachedTargetAllApplicationsValue: String? = resolveExportedCFStringSymbol(
        "kAXTrustedCheckTargetAllApplications"
    )

    private nonisolated static func resolveExportedCFStringSymbol(_ symbolName: String) -> String? {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(rtldDefault, symbolName) else { return nil }
        return sym.assumingMemoryBound(to: Unmanaged<CFString>.self).pointee.takeUnretainedValue() as String
    }

    /// Builds Accessibility / System & App Protection Override trust options, adding
    /// `kAXTrustedCheckOptionTargetBundleIdentifier = kAXTrustedCheckTargetAllApplications` on macOS 27.3+.
    nonisolated static func accessibilityOptions(prompt: Bool) -> [String: Any] {
        var options: [String: Any] = [:]
        if prompt {
            options[accessibilityPromptOptionKey] = true
        }
        if #available(macOS 27.3, *),
           let targetKey = cachedTargetBundleIdentifierKey,
           let allAppsValue = cachedTargetAllApplicationsValue {
            options[targetKey] = allAppsValue
        }
        return options
    }

    nonisolated static func isAccessibilityTrustedForAllApps() -> Bool {
        let options = accessibilityOptions(prompt: false)
        if options.isEmpty {
            return AXIsProcessTrusted()
        }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    static func requestAccessibilityTrustForAllApps() {
        activateAppForPermissionPrompt()
        let options = accessibilityOptions(prompt: true)
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// Promotes ScreenScribble so native macOS TCC permission dialogs surface on top of other apps' windows.
    static func activateAppForPermissionPrompt() {
        guard !isRunningTests else { return }
        if NSApplication.shared.activationPolicy() != .regular {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApplication.shared.activate()
    }

    private func prepareForSystemPrompt() {
        onPrepareForPrompt?()
        Self.activateAppForPermissionPrompt()
    }

    /// Opens the corresponding System Settings → Privacy & Security pane while keeping the onboarding popup lowered.
    func openSystemSettings(for kind: AppPermissionKind, triggerRegistration: Bool = true) {
        if triggerRegistration {
            prepareForSystemPrompt()
        }
        holdWindowLoweredForAsyncSystemUI()
        if triggerRegistration {
            switch kind {
            case .accessibility:
                keystrokeMonitor?.requestAccessibilityAccess()
            case .screenRecording:
                _ = recordingManager?.requestScreenRecordingPermission()
            case .camera, .microphone:
                break
            }
        }
        if let url = kind.settingsURL {
            urlOpener(url)
        }
        refreshAllStatuses()
    }

    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func recordSettingsReset(date: Date = Date()) {
        lastSettingsResetDate = date
        defaults.set(date, forKey: DefaultsKey.lastSettingsResetDate)
    }

    private func prepareForTCCReset() async {
        if let onBeforeTCCReset {
            await onBeforeTCCReset()
        } else {
            cameraCaptureManager?.stopAll()
            if let recordingManager, recordingManager.isRecording || recordingManager.isBusy {
                await recordingManager.stopRecording(showFeedbackPill: false)
            }
        }
    }

    /// Requests/registers a single macOS privacy permission while ensuring the prompt renders on top.
    @discardableResult
    func requestPermission(_ kind: AppPermissionKind) async -> AppPermissionStatus {
        let wasGranted = status(for: kind).isGranted

        if let customPromptRequester {
            if kind.requiresSystemSettingsToggle {
                holdWindowLoweredForAsyncSystemUI()
            } else {
                holdingLoweredForAsyncSystemUI = false
                didResignActiveSinceLowering = false
                isAwaitingModalAVPrompt = true
                setSystemPromptActive(true)
            }
            let result = await customPromptRequester(kind)
            isAwaitingModalAVPrompt = false
            statuses[kind] = result
            hasLoadedInitialStatuses = true
            if !wasGranted && result.isGranted {
                if kind == .camera {
                    cameraCaptureManager?.refreshDevices()
                }
                onPermissionGranted?(kind)
            }
            if kind.requiresSystemSettingsToggle && !result.isGranted {
                // Keep lowered throughout .prompting / .awaitingToggle until didBecomeActive or an AV step starts.
                holdWindowLoweredForAsyncSystemUI()
            } else {
                holdingLoweredForAsyncSystemUI = false
                didResignActiveSinceLowering = false
                setSystemPromptActive(false)
            }
            return result
        }

        prepareForSystemPrompt()
        if kind.requiresSystemSettingsToggle {
            holdWindowLoweredForAsyncSystemUI()
        } else {
            holdingLoweredForAsyncSystemUI = false
            didResignActiveSinceLowering = false
            setSystemPromptActive(true)
        }

        var keepLoweredAfterReturn = kind.requiresSystemSettingsToggle

        switch kind {
        case .camera:
            let auth = AVCaptureDevice.authorizationStatus(for: .video)
            if auth == .notDetermined {
                isAwaitingModalAVPrompt = true
                defer { isAwaitingModalAVPrompt = false }
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                if granted {
                    cameraCaptureManager?.refreshAuthorizationStatus()
                    cameraCaptureManager?.refreshDevices()
                }
            } else if auth == .denied || auth == .restricted, let url = kind.settingsURL {
                keepLoweredAfterReturn = true
                urlOpener(url)
            }
        case .microphone:
            let auth = AVCaptureDevice.authorizationStatus(for: .audio)
            if auth == .notDetermined {
                isAwaitingModalAVPrompt = true
                defer { isAwaitingModalAVPrompt = false }
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            } else if auth == .denied || auth == .restricted, let url = kind.settingsURL {
                keepLoweredAfterReturn = true
                urlOpener(url)
            }
        case .accessibility:
            if let monitor = keystrokeMonitor {
                monitor.requestAccessibilityAccess()
            } else {
                Self.requestAccessibilityTrustForAllApps()
            }
        case .screenRecording:
            if let recorder = recordingManager {
                _ = recorder.requestScreenRecordingPermission()
            } else {
                _ = CGRequestScreenCaptureAccess()
            }
        }

        let notified = refreshAllStatuses()
        let updatedStatus = status(for: kind)
        if !wasGranted && updatedStatus.isGranted && !notified.contains(kind) {
            if kind == .camera {
                cameraCaptureManager?.refreshDevices()
            }
            onPermissionGranted?(kind)
        }

        if keepLoweredAfterReturn && !updatedStatus.isGranted {
            holdWindowLoweredForAsyncSystemUI()
        } else {
            holdingLoweredForAsyncSystemUI = false
            didResignActiveSinceLowering = false
            setSystemPromptActive(false)
        }
        return updatedStatus
    }

    /// Resets a single TCC permission entry via `tccutil reset`, waits for `tccd` to commit,
    /// and optionally re-prompts/registers the current binary.
    @discardableResult
    func resetPermission(
        _ kind: AppPermissionKind,
        rePrompt: Bool,
        reason: String? = nil
    ) async -> TCCResetResult {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
        isResetting = true
        defer {
            isResetting = false
            notifyIdleWaitersIfNeeded()
        }
        stepStates[kind] = .resetting

        await prepareForTCCReset()
        let outcome = await tccResetRunner(kind.tccServiceName, bundleID)
        let result = TCCResetResult(kind: kind, exitCode: outcome.exitCode, stderr: outcome.stderr)

        DiagnosticLogger.shared.log(
            "permissions",
            "tccResetSingle",
            details: "service=\(kind.tccServiceName) exit=\(result.exitCode) stderr=\(result.stderr)"
        )

        if settleDelay > .zero && !cycleCancelled && !Task.isCancelled {
            try? await Task.sleep(for: settleDelay)
        }

        recordPermissionResetMetadata(reason: reason ?? "Reset \(kind.shortTitle)")
        lastResetResults = [result]
        lastResetSucceeded = result.succeeded
        if kind.requiresRestartAfterGrant {
            needsRestartAfterGrant = true
        }
        refreshAllStatuses()

        if result.succeeded {
            lastResetSummary = "Removed old \(kind.shortTitle) entry and refreshed status."
        } else {
            let detail = result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr
            lastResetSummary = "Could not reset \(kind.shortTitle) automatically (\(detail)). Use Copy Terminal Reset Command below."
        }

        if rePrompt {
            stepStates[kind] = .prompting
            let updated = await requestPermission(kind)
            if updated.isGranted {
                stepStates[kind] = .granted
            } else if kind.requiresSystemSettingsToggle {
                stepStates[kind] = .awaitingToggle
            } else {
                stepStates[kind] = .pending
            }
        } else {
            stepStates[kind] = status(for: kind).isGranted ? .granted : .pending
        }

        return result
    }

    /// Removes ScreenScribble's entry from ALL tracked macOS TCC services (`Accessibility`,
    /// `ScreenCapture`, `Camera`, `Microphone`).
    @discardableResult
    func resetAllPermissions(reason: String) async -> [TCCResetResult] {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
        isResetting = true
        defer {
            isResetting = false
            notifyIdleWaitersIfNeeded()
        }
        for kind in AppPermissionKind.cycleOrder {
            stepStates[kind] = .resetting
        }

        await prepareForTCCReset()

        var results: [TCCResetResult] = []
        results.reserveCapacity(AppPermissionKind.resetOrder.count)

        for kind in AppPermissionKind.resetOrder {
            let outcome = await tccResetRunner(kind.tccServiceName, bundleID)
            let result = TCCResetResult(kind: kind, exitCode: outcome.exitCode, stderr: outcome.stderr)
            results.append(result)
            DiagnosticLogger.shared.log(
                "permissions",
                "tccReset",
                details: "service=\(kind.tccServiceName) exit=\(result.exitCode) stderr=\(result.stderr)"
            )
        }

        if settleDelay > .zero && !cycleCancelled && !Task.isCancelled {
            try? await Task.sleep(for: settleDelay)
        }

        lastResetResults = results
        let failed = results.filter { !$0.succeeded }
        lastResetSucceeded = failed.isEmpty
        needsRestartAfterGrant = true
        recordPermissionResetMetadata(reason: reason)
        refreshAllStatuses()

        if failed.isEmpty {
            lastResetSummary = "Cleared all \(results.count) permission entries. Follow each step below to add ScreenScribble back."
        } else {
            let names = failed.map { $0.kind.shortTitle }.joined(separator: ", ")
            lastResetSummary = "Cleared \(results.count - failed.count)/\(results.count) entries (manual reset may be needed for: \(names))."
        }

        for kind in AppPermissionKind.cycleOrder {
            stepStates[kind] = status(for: kind).isGranted ? .granted : .pending
        }

        return results
    }

    /// Runs the post-update permission workflow: resets stale ad-hoc TCC entries and cycles on ad-hoc builds,
    /// while preserving existing macOS TCC grants untouched on Developer-signed builds.
    func runPostUpdatePermissionsFlow(
        version: String,
        waitForManualToggles: Bool = true
    ) async {
        guard isAdHocSigned else {
            refreshAllStatuses()
            if !allGranted {
                await cyclePermissions(
                    kinds: AppPermissionKind.cycleOrder,
                    waitForManualToggles: waitForManualToggles
                )
            }
            return
        }
        await resetAllAndCyclePermissions(
            reason: "App update to v\(version)",
            waitForManualToggles: waitForManualToggles
        )
    }

    /// Resets all TCC entries so stale app entries are removed, then cycles through every permission
    /// one by one (awaiting modal Camera/Microphone responses, and registering then waiting for toggle
    /// or user Next/Skip on Accessibility and Screen Recording).
    func resetAllAndCyclePermissions(
        reason: String,
        waitForManualToggles: Bool = true
    ) async {
        if cycleCancelled && isBusy {
            await waitUntilIdle()
        }
        guard !isBusy else { return }
        cycleCancelled = false
        isRunningCombinedFlow = true
        defer {
            isRunningCombinedFlow = false
            notifyIdleWaitersIfNeeded()
        }
        _ = await resetAllPermissions(reason: reason)
        guard !cycleCancelled, !Task.isCancelled else { return }
        await runCyclePermissions(
            kinds: AppPermissionKind.cycleOrder,
            waitForManualToggles: waitForManualToggles,
            withinCombinedFlow: true
        )
    }

    /// Walks through the specified permissions one by one without resetting existing entries first.
    func cyclePermissions(
        kinds: [AppPermissionKind] = AppPermissionKind.cycleOrder,
        waitForManualToggles: Bool = true
    ) async {
        await runCyclePermissions(
            kinds: kinds,
            waitForManualToggles: waitForManualToggles,
            withinCombinedFlow: false
        )
    }

    private func runCyclePermissions(
        kinds: [AppPermissionKind],
        waitForManualToggles: Bool,
        withinCombinedFlow: Bool
    ) async {
        if !withinCombinedFlow && cycleCancelled && isBusy {
            await waitUntilIdle()
        }
        guard !isCycling && (withinCombinedFlow || !isBusy) else { return }
        cycleCancelled = false
        isCycling = true
        defer {
            isCycling = false
            activeCycleKind = nil
            resumeStepContinuation(skipped: true)
            notifyIdleWaitersIfNeeded()
        }

        for kind in AppPermissionKind.cycleOrder {
            if stepStates[kind] == nil || stepStates[kind] == .resetting {
                stepStates[kind] = status(for: kind).isGranted ? .granted : .pending
            }
        }

        for (index, kind) in kinds.enumerated() {
            guard !cycleCancelled, !Task.isCancelled else { break }
            activeCycleIndex = index + 1
            activeCycleKind = kind

            refreshAllStatuses()
            if status(for: kind).isGranted {
                stepStates[kind] = .granted
                continue
            }

            if !kind.requiresSystemSettingsToggle && holdingLoweredForAsyncSystemUI {
                holdingLoweredForAsyncSystemUI = false
                didResignActiveSinceLowering = false
                setSystemPromptActive(false)
            }

            stepStates[kind] = .prompting
            let updatedStatus = await requestPermission(kind)
            guard !cycleCancelled, !Task.isCancelled else { break }

            if updatedStatus.isGranted {
                stepStates[kind] = .granted
                continue
            }

            if kind.requiresSystemSettingsToggle {
                stepStates[kind] = .awaitingToggle
                if kind.requiresRestartAfterGrant {
                    needsRestartAfterGrant = true
                }
                if waitForManualToggles {
                    let wasSkipped = await waitForManualStepCompletion()
                    guard !cycleCancelled, !Task.isCancelled else { break }
                    refreshAllStatuses()
                    if status(for: kind).isGranted {
                        stepStates[kind] = .granted
                    } else if wasSkipped {
                        stepStates[kind] = .skipped
                    }
                }
            } else {
                stepStates[kind] = .skipped
            }

            if settleDelay > .zero && index + 1 < kinds.count && !cycleCancelled && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    /// Advances the active manual permission step (Accessibility / Screen Recording) to the next one.
    func advanceCycleStep(markSkipped: Bool = true) {
        if let active = activeCycleKind, !status(for: active).isGranted, markSkipped {
            stepStates[active] = .skipped
        }
        resumeStepContinuation(skipped: markSkipped)
    }

    /// Cancels any active permission cycle without leaking pending continuations.
    func cancelCycle() {
        cycleCancelled = true
        resumeStepContinuation(skipped: true)
    }

    /// Cancels any active permission reset/cycle and awaits completion so a replacement flow never hits `!isBusy`.
    func cancelCycleAndWait() async {
        cancelCycle()
        await waitUntilIdle()
    }

    private func waitUntilIdle() async {
        while isBusy {
            await withCheckedContinuation { continuation in
                idleWaitContinuations.append(continuation)
            }
        }
    }

    private func notifyIdleWaitersIfNeeded() {
        guard !isBusy, !idleWaitContinuations.isEmpty else { return }
        let waiters = idleWaitContinuations
        idleWaitContinuations.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForManualStepCompletion() async -> Bool {
        await withCheckedContinuation { continuation in
            resumeStepContinuation(skipped: true)
            stepAdvanceContinuation = continuation
        }
    }

    private func resumeStepContinuation(skipped: Bool) {
        guard let continuation = stepAdvanceContinuation else { return }
        stepAdvanceContinuation = nil
        continuation.resume(returning: skipped)
    }

    private func recordPermissionResetMetadata(reason: String, date: Date = Date()) {
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "unknown"
        lastPermissionResetDate = date
        lastPermissionResetVersion = version
        lastPermissionResetReason = reason
        defaults.set(date, forKey: DefaultsKey.lastPermissionResetDate)
        defaults.set(version, forKey: DefaultsKey.lastPermissionResetVersion)
        defaults.set(reason, forKey: DefaultsKey.lastPermissionResetReason)
    }

    // MARK: - POSIX-Safe Terminal Command & Live tccutil Runner

    private nonisolated static func shellQuoteBundleID(_ bundleID: String) -> String {
        if !bundleID.isEmpty,
           bundleID.unicodeScalars.allSatisfy({
               ($0.value >= 0x30 && $0.value <= 0x39)
               || ($0.value >= 0x41 && $0.value <= 0x5A)
               || ($0.value >= 0x61 && $0.value <= 0x7A)
               || $0 == "." || $0 == "_" || $0 == "-"
           }) {
            return bundleID
        }
        return "'\(bundleID.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    nonisolated static func tccResetTerminalCommand(
        for services: [String] = allTCCServices,
        bundleID: String = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
    ) -> String {
        let safeArg = shellQuoteBundleID(bundleID)
        return services
            .map { "tccutil reset \($0) \(safeArg)" }
            .joined(separator: " && ")
    }

    /// Creates a race-free subprocess runner for `tccutil reset` (or a test executable).
    /// Avoids `FileHandle.readabilityHandler` (`availableData` raises uncatchable `NSFileHandleOperationException`
    /// if raced with `close()`) and closes the parent pipe write end immediately after `run()` / inside `catch`
    /// so `read(upToCount:)` can never deadlock on an open local FD when spawning fails.
    nonisolated static func makeTCCResetRunner(
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/tccutil")
    ) -> TCCResetRunner {
        { service, bundleID in
            await withCheckedContinuation { continuation in
                let proc = Process()
                proc.executableURL = executableURL
                proc.arguments = ["reset", service, bundleID]
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                let errPipe = Pipe()
                proc.standardError = errPipe

                let resumedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

                proc.terminationHandler = { finished in
                    let shouldResume = resumedLock.withLock { resumed -> Bool in
                        guard !resumed else { return false }
                        resumed = true
                        return true
                    }
                    guard shouldResume else { return }
                    let errData = (try? errPipe.fileHandleForReading.read(upToCount: 4096)) ?? Data()
                    try? errPipe.fileHandleForReading.close()
                    let trimmed = String(data: errData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(returning: (finished.terminationStatus, trimmed))
                }

                do {
                    try proc.run()
                    try? errPipe.fileHandleForWriting.close()
                } catch {
                    proc.terminationHandler = nil
                    try? errPipe.fileHandleForWriting.close()
                    let shouldResume = resumedLock.withLock { resumed -> Bool in
                        guard !resumed else { return false }
                        resumed = true
                        return true
                    }
                    if shouldResume {
                        try? errPipe.fileHandleForReading.close()
                        continuation.resume(returning: (-1, ""))
                    }
                }
            }
        }
    }

    nonisolated static let liveTCCResetRunner: TCCResetRunner = makeTCCResetRunner()
}

// MARK: - Always-On-Top Permission Setup & Cycle View

/// Guided, always-on-top Liquid Glass window that tracks all four macOS privacy permissions,
/// removes stale entries on update/manual reset, and cycles through adding each permission one by one.
struct PermissionOnboardingView: View {
    @Bindable var state: SessionState
    @Bindable var permissionsManager: PermissionsManager
    let mode: PermissionWizardMode
    var onOpenPermissionsTab: (() -> Void)?
    var onRestartApp: (() -> Void)? = nil
    var onDismiss: () -> Void

    @State private var didCopyAllCommand = false
    @State private var didStartInitialFlow = false

    private var progressValue: Double {
        if permissionsManager.isResetting {
            return 0.1
        }
        if permissionsManager.isCycling {
            let idx = Double(max(1, permissionsManager.activeCycleIndex))
            return min(1.0, idx / Double(permissionsManager.totalCount))
        }
        return Double(permissionsManager.grantedCount) / Double(max(1, permissionsManager.totalCount))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(systemName: mode.shouldAutoResetAndCycle ? "arrow.triangle.2.circlepath" : "checkmark.shield")
                    .font(.system(size: 24, weight: .semibold))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.white)
                    .frame(width: 50, height: 50)
                    .glassEffect(
                        permissionsManager.allGranted ? .regular.tint(.green) : .regular.tint(.accentColor),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(mode.title)
                            .font(.title3.weight(.semibold))
                        Text("\(permissionsManager.grantedCount)/\(permissionsManager.totalCount) Granted")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(permissionsManager.allGranted ? .green : .orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                (permissionsManager.allGranted ? Color.green : Color.orange).opacity(0.14),
                                in: Capsule()
                            )
                    }
                    Text(mode.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Progress banner when resetting or stepping through permissions one by one
            if permissionsManager.isResetting || permissionsManager.isCycling {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        ProgressView()
                            .controlSize(.small)
                        if permissionsManager.isResetting {
                            Text("Removing stale app entries from macOS Privacy & Security…")
                                .font(.caption.weight(.medium))
                        } else if let active = permissionsManager.activeCycleKind {
                            Text("Step \(permissionsManager.activeCycleIndex) of \(permissionsManager.totalCount): \(active.shortTitle)")
                                .font(.caption.weight(.semibold))
                        }
                        Spacer()
                        if permissionsManager.isCycling, let active = permissionsManager.activeCycleKind,
                           permissionsManager.stepStates[active] == .awaitingToggle {
                            Button(permissionsManager.activeCycleIndex < permissionsManager.totalCount ? "Next →" : "Finish Cycle") {
                                permissionsManager.advanceCycleStep(markSkipped: true)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                        }
                    }
                    ProgressView(value: progressValue, total: 1.0)
                        .progressViewStyle(.linear)
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            VStack(spacing: 8) {
                ForEach(Array(AppPermissionKind.cycleOrder.enumerated()), id: \.element.id) { index, kind in
                    permissionRow(stepNumber: index + 1, kind: kind)
                }
            }

            if let summary = permissionsManager.lastResetSummary {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: permissionsManager.lastResetSucceeded ? "info.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(permissionsManager.lastResetSucceeded ? Color.secondary : Color.orange)
                        .font(.caption)
                        .padding(.top, 1)
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(permissionsManager.lastResetSucceeded ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 10) {
                Button(permissionsManager.isBusy ? "Running…" : "Reset & Cycle All") {
                    Task {
                        await permissionsManager.resetAllAndCyclePermissions(
                            reason: "Manual reset from popup"
                        )
                    }
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .disabled(permissionsManager.isBusy)

                Button(didCopyAllCommand ? "Copied Reset Command" : "Copy Terminal Reset Command") {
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

                Spacer()

                if let onOpenPermissionsTab {
                    Button("Open Permissions Tab…") {
                        state.hasCompletedOnboarding = true
                        permissionsManager.cancelCycle()
                        onDismiss()
                        onOpenPermissionsTab()
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                }
            }

            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button("Reveal App") {
                        permissionsManager.revealAppInFinder()
                    }
                    .buttonStyle(.glass)

                    Button("Restart App") {
                        state.hasCompletedOnboarding = true
                        state.flushPendingPersistence()
                        permissionsManager.cancelCycle()
                        if let onRestartApp {
                            onRestartApp()
                        } else {
                            AppRelauncher.relaunch()
                        }
                    }
                    .buttonStyle(.glass)
                    .tint(permissionsManager.needsRestartAfterGrant ? .accentColor : nil)
                    .help("macOS requires restarting ScreenScribble after granting Screen Recording.")

                    Spacer()

                    Button(permissionsManager.allGranted ? "Done" : (permissionsManager.isCycling ? "Skip Remaining" : "Done for Now")) {
                        state.hasCompletedOnboarding = true
                        permissionsManager.cancelCycle()
                        onDismiss()
                    }
                    .buttonStyle(.glassProminent)
                }
            }
            .padding(.top, 2)
        }
        .padding(20)
        .frame(width: 540)
        .onAppear {
            permissionsManager.refreshAllStatuses()
            guard !didStartInitialFlow else { return }
            didStartInitialFlow = true
            Task { @MainActor in
                switch mode {
                case .postUpdate(let version):
                    await permissionsManager.runPostUpdatePermissionsFlow(version: version)
                case .manualResetAndCycle:
                    await permissionsManager.resetAllAndCyclePermissions(
                        reason: "Manual reset from Settings"
                    )
                case .firstInstall:
                    await permissionsManager.cyclePermissions(
                        kinds: AppPermissionKind.cycleOrder
                    )
                case .manualReview:
                    break
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissionsManager.handleApplicationDidBecomeActive()
        }
        .task(id: permissionsManager.allGranted) {
            guard !permissionsManager.allGranted else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled, !permissionsManager.allGranted else { break }
                permissionsManager.refreshAllStatuses()
            }
        }
    }

    private func permissionRow(stepNumber: Int, kind: AppPermissionKind) -> some View {
        let status = permissionsManager.status(for: kind)
        let stepState = permissionsManager.stepStates[kind]
        let isActiveStep = (permissionsManager.activeCycleKind == kind)

        return HStack(spacing: 11) {
            ZStack {
                Circle()
                    .fill(status.isGranted ? Color.green.opacity(0.16) : (isActiveStep ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.08)))
                    .frame(width: 28, height: 28)
                if status.isGranted {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.green)
                } else if stepState == .resetting || stepState == .prompting {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Text("\(stepNumber)")
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(isActiveStep ? Color.accentColor : Color.secondary)
                }
            }

            Image(systemName: kind.symbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(status.isGranted ? .green : kind.accentColor)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(kind.shortTitle)
                        .font(.subheadline.weight(.semibold))
                    if kind.requiresRestartAfterGrant && !status.isGranted {
                        Text("Restart after")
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
                    .lineLimit(1)
                if isActiveStep, let stepState {
                    Text(stepState.label)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(stepState == .awaitingToggle ? Color.orange : Color.accentColor)
                }
                if !status.isGranted && isActiveStep, let setupTip = kind.setupTip {
                    Text(setupTip)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            if status.isGranted {
                Text("Granted")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
            } else if kind.requiresSystemSettingsToggle {
                if isActiveStep {
                    Button("Open Settings…") {
                        permissionsManager.openSystemSettings(for: kind, triggerRegistration: true)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                } else {
                    Button("Open Settings…") {
                        permissionsManager.openSystemSettings(for: kind, triggerRegistration: true)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            } else if status == .notDetermined {
                if isActiveStep {
                    Button("Allow…") {
                        Task {
                            _ = await permissionsManager.requestPermission(kind)
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(permissionsManager.isResetting)
                } else {
                    Button("Allow…") {
                        Task {
                            _ = await permissionsManager.requestPermission(kind)
                        }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(permissionsManager.isResetting)
                }
            } else {
                Button("Open Settings…") {
                    permissionsManager.openSystemSettings(for: kind, triggerRegistration: false)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isActiveStep ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    isActiveStep ? Color.accentColor.opacity(0.45) : (status.isGranted ? Color.green.opacity(0.28) : Color.primary.opacity(0.08)),
                    lineWidth: isActiveStep ? 1.5 : 1
                )
        )
    }
}

// MARK: - Always-On-Top Permissions Window Controller

/// Presents the guided Permissions setup/update window strictly above other apps' windows,
/// dropping temporarily from `.modalPanel` to `.floating` whenever macOS shows a native system TCC alert
/// so the OS prompt is never trapped behind ScreenScribble's window.
@MainActor
final class PermissionOnboardingWindowController: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    private weak var activePermissionsManager: PermissionsManager?

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    static func configurePopupWindow(_ window: NSWindow, systemPromptActive: Bool = false) {
        window.level = systemPromptActive ? .floating : .modalPanel
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
    }

    func setSystemPromptActive(_ active: Bool) {
        guard let window else { return }
        Self.configurePopupWindow(window, systemPromptActive: active)
        if !active && !Self.isRunningTests && NSApplication.shared.isActive {
            window.orderFrontRegardless()
        }
    }

    func present(
        state: SessionState,
        permissionsManager: PermissionsManager,
        mode: PermissionWizardMode,
        onOpenPermissionsTab: (() -> Void)? = nil,
        onRestartApp: (() -> Void)? = nil
    ) {
        activePermissionsManager = permissionsManager
        permissionsManager.onSystemPromptActiveChanged = { [weak self] active in
            self?.setSystemPromptActive(active)
        }

        // Recreate if already open in a different mode (e.g. upgrading review -> manual reset cycle).
        if let existing = window {
            permissionsManager.cancelCycle()
            existing.delegate = nil
            existing.close()
            window = nil
        }

        let contentView = PermissionOnboardingView(
            state: state,
            permissionsManager: permissionsManager,
            mode: mode,
            onOpenPermissionsTab: onOpenPermissionsTab,
            onRestartApp: onRestartApp
        ) { [weak self] in
            self?.close()
        }

        let hosting = NSHostingController(rootView: contentView)
        let win = NSWindow(contentViewController: hosting)
        win.title = mode.title
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.delegate = self
        Self.configurePopupWindow(win, systemPromptActive: permissionsManager.isSystemPromptActive)
        win.center()
        self.window = win

        if !Self.isRunningTests {
            NSApplication.shared.setActivationPolicy(.regular)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            NSApplication.shared.activate()
        }
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
    }

    func close() {
        activePermissionsManager?.cancelCycle()
        let current = window
        window = nil
        current?.close()
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        activePermissionsManager?.cancelCycle()
        if closing == nil || closing === window {
            window = nil
        }
        if !Self.isRunningTests {
            let hasOtherVisibleStandardWindow = NSApplication.shared.windows.contains {
                $0 !== closing && $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel)
            }
            if !hasOtherVisibleStandardWindow {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
        }
    }
}
