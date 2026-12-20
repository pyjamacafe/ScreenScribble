import AppKit
import CoreGraphics
import Darwin
import Foundation
import Observation
import os

// MARK: - 16:9 HiDPI Presets

enum VirtualDisplayPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case hd720
    case hd900
    case fhd1080
    case qhd1440

    var id: String { rawValue }

    var logicalWidth: Int {
        switch self {
        case .hd720: return 1280
        case .hd900: return 1600
        case .fhd1080: return 1920
        case .qhd1440: return 2560
        }
    }

    var logicalHeight: Int {
        switch self {
        case .hd720: return 720
        case .hd900: return 900
        case .fhd1080: return 1080
        case .qhd1440: return 1440
        }
    }

    /// 2× Retina HiDPI backing pixel width.
    var backingWidth: Int { logicalWidth * 2 }

    /// 2× Retina HiDPI backing pixel height.
    var backingHeight: Int { logicalHeight * 2 }

    var refreshRate: Double { 60.0 }

    var aspectRatio: Double {
        Double(logicalWidth) / Double(logicalHeight)
    }

    var shortTitle: String {
        switch self {
        case .hd720: return "720p HiDPI"
        case .hd900: return "900p HiDPI"
        case .fhd1080: return "1080p HiDPI"
        case .qhd1440: return "1440p HiDPI"
        }
    }

    var backingLabel: String {
        switch self {
        case .hd720: return "2.5K backing"
        case .hd900: return "3.2K backing"
        case .fhd1080: return "4K backing"
        case .qhd1440: return "5K backing"
        }
    }

    var title: String {
        "\(logicalWidth) × \(logicalHeight) HiDPI"
    }

    var menuTitle: String {
        "\(logicalWidth) × \(logicalHeight) HiDPI (\(backingLabel))"
    }
}

// MARK: - Mode Candidate (Testable Value Type)

struct VirtualDisplayModeCandidate: Equatable, Sendable {
    let index: Int
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double

    var isHiDPI: Bool {
        pixelWidth >= width * 2 && pixelHeight >= height * 2
    }
}

// MARK: - Desktop Chrome Auto-Hide Controller (Menu Bar & Dock)

struct DesktopChromeMenuBarState: Equatable, Codable, Sendable {
    /// Live WindowServer menu bar auto-hide flag (`CGSGetMenuBarAutohideEnabled`).
    var isAutoHideEnabled: Bool
    /// Persisted `.GlobalPreferences` `_HIHideMenuBar` value (`nil` if key was absent).
    var hideMenuBarPreference: Bool?
    /// Persisted `.GlobalPreferences` `AppleMenuBarVisibleInFullscreen` value (`nil` if key was absent).
    var visibleInFullscreenPreference: Bool?
}

struct DesktopChromeRecoveryJournal: Equatable, Codable, Sendable {
    var previousMenuBarState: DesktopChromeMenuBarState?
    var previousDockAutoHide: Bool?

    var isEmpty: Bool {
        previousMenuBarState == nil && previousDockAutoHide == nil
    }
}

struct DesktopChromeSystemBackend: Sendable {
    var getDockAutoHide: @Sendable () -> Bool?
    var setDockAutoHide: @Sendable (Bool) -> Bool
    var getMenuBarState: @Sendable () -> DesktopChromeMenuBarState?
    var setMenuBarState: @Sendable (DesktopChromeMenuBarState) -> Bool

    private static let hideMenuBarPrefKey = "_HIHideMenuBar"
    private static let visibleInFullscreenPrefKey = "AppleMenuBarVisibleInFullscreen"
    private static let menuBarHidingChangedNotification = Notification.Name("AppleInterfaceMenuBarHidingChangedNotification")

    private enum DynamicSymbols {
        typealias CoreDockGetAutoHideFn = @convention(c) () -> DarwinBoolean
        typealias CoreDockSetAutoHideFn = @convention(c) (DarwinBoolean) -> Void
        typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
        typealias CGSGetMenuBarAutohideFn = @convention(c) (Int32, UnsafeMutablePointer<UInt8>) -> Int32
        typealias CGSSetMenuBarAutohideFn = @convention(c) (Int32, UInt32) -> Int32

        private static func openFramework(_ path: String) -> UnsafeMutableRawPointer? {
            dlopen(path, RTLD_LAZY | RTLD_NOLOAD) ?? dlopen(path, RTLD_LAZY)
        }

        private static func resolve<T>(_ symbolNames: [String], in paths: [String], as type: T.Type) -> T? {
            for path in paths {
                guard let handle = openFramework(path) else { continue }
                for name in symbolNames {
                    if let sym = dlsym(handle, name) {
                        return unsafeBitCast(sym, to: type)
                    }
                }
            }
            return nil
        }

        private static let appServicesPath = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        private static let skyLightPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"

        static let coreDockGetAutoHide: CoreDockGetAutoHideFn? = resolve(
            ["CoreDockGetAutoHideEnabled"],
            in: [appServicesPath],
            as: CoreDockGetAutoHideFn.self
        )
        static let coreDockSetAutoHide: CoreDockSetAutoHideFn? = resolve(
            ["CoreDockSetAutoHideEnabled"],
            in: [appServicesPath],
            as: CoreDockSetAutoHideFn.self
        )
        static let mainConnectionID: CGSMainConnectionIDFn? = resolve(
            ["CGSMainConnectionID", "SLSMainConnectionID"],
            in: [appServicesPath, skyLightPath],
            as: CGSMainConnectionIDFn.self
        )
        static let getMenuBarAutohide: CGSGetMenuBarAutohideFn? = resolve(
            ["CGSGetMenuBarAutohideEnabled", "SLSGetMenuBarAutohideEnabled"],
            in: [appServicesPath, skyLightPath],
            as: CGSGetMenuBarAutohideFn.self
        )
        static let setMenuBarAutohide: CGSSetMenuBarAutohideFn? = resolve(
            ["CGSSetMenuBarAutohideEnabled", "SLSSetMenuBarAutohideEnabled"],
            in: [appServicesPath, skyLightPath],
            as: CGSSetMenuBarAutohideFn.self
        )
    }

    private static func readGlobalBoolPreference(forKey key: String) -> Bool? {
        guard let raw = CFPreferencesCopyValue(
            key as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else {
            return nil
        }
        return (raw as? NSNumber)?.boolValue
    }

    private static func writeGlobalBoolPreference(_ value: Bool?, forKey key: String) {
        let cfValue: CFPropertyList? = value.map { $0 ? kCFBooleanTrue : kCFBooleanFalse }
        CFPreferencesSetValue(
            key as CFString,
            cfValue,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    static let live = DesktopChromeSystemBackend(
        getDockAutoHide: {
            DynamicSymbols.coreDockGetAutoHide?().boolValue
        },
        setDockAutoHide: { enabled in
            guard let setDock = DynamicSymbols.coreDockSetAutoHide else { return false }
            setDock(DarwinBoolean(enabled))
            return true
        },
        getMenuBarState: {
            guard let mainConn = DynamicSymbols.mainConnectionID,
                  let getMenuBar = DynamicSymbols.getMenuBarAutohide else {
                return nil
            }
            var enabledByte: UInt8 = 0
            guard getMenuBar(mainConn(), &enabledByte) == 0 else {
                return nil
            }
            return DesktopChromeMenuBarState(
                isAutoHideEnabled: enabledByte != 0,
                hideMenuBarPreference: readGlobalBoolPreference(forKey: hideMenuBarPrefKey),
                visibleInFullscreenPreference: readGlobalBoolPreference(forKey: visibleInFullscreenPrefKey)
            )
        },
        setMenuBarState: { target in
            guard let mainConn = DynamicSymbols.mainConnectionID,
                  let setMenuBar = DynamicSymbols.setMenuBarAutohide else {
                return false
            }
            let prevHidePref = readGlobalBoolPreference(forKey: hideMenuBarPrefKey)
            let prevFullscreenPref = readGlobalBoolPreference(forKey: visibleInFullscreenPrefKey)
            let didChangeHidePref = (prevHidePref != target.hideMenuBarPreference)
            let didChangeFullscreenPref = (prevFullscreenPref != target.visibleInFullscreenPreference)

            if didChangeHidePref {
                writeGlobalBoolPreference(target.hideMenuBarPreference, forKey: hideMenuBarPrefKey)
            }
            if didChangeFullscreenPref {
                writeGlobalBoolPreference(target.visibleInFullscreenPreference, forKey: visibleInFullscreenPrefKey)
            }
            if didChangeHidePref || didChangeFullscreenPref {
                CFPreferencesSynchronize(
                    kCFPreferencesAnyApplication,
                    kCFPreferencesCurrentUser,
                    kCFPreferencesAnyHost
                )
            }

            let status = setMenuBar(mainConn(), target.isAutoHideEnabled ? 1 : 0)
            guard status == 0 else {
                if didChangeHidePref {
                    writeGlobalBoolPreference(prevHidePref, forKey: hideMenuBarPrefKey)
                }
                if didChangeFullscreenPref {
                    writeGlobalBoolPreference(prevFullscreenPref, forKey: visibleInFullscreenPrefKey)
                }
                if didChangeHidePref || didChangeFullscreenPref {
                    CFPreferencesSynchronize(
                        kCFPreferencesAnyApplication,
                        kCFPreferencesCurrentUser,
                        kCFPreferencesAnyHost
                    )
                }
                return false
            }

            DistributedNotificationCenter.default().postNotificationName(
                menuBarHidingChangedNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            return true
        }
    )
}

/// Temporarily enables system-wide macOS menu bar and/or Dock auto-hide while the Virtual Screen
/// is active (so they stay hidden across multiple start/stop recording sessions and when switching apps),
/// and idempotently restores each to its exact prior state on deactivation, live toggle-off, or termination.
@MainActor
final class DesktopChromeAutoHideController {
    struct ApplyResult: Equatable, Sendable {
        let didHideMenuBar: Bool
        let didHideDock: Bool
        let didRestoreMenuBar: Bool
        let didRestoreDock: Bool

        init(
            didHideMenuBar: Bool,
            didHideDock: Bool,
            didRestoreMenuBar: Bool = false,
            didRestoreDock: Bool = false
        ) {
            self.didHideMenuBar = didHideMenuBar
            self.didHideDock = didHideDock
            self.didRestoreMenuBar = didRestoreMenuBar
            self.didRestoreDock = didRestoreDock
        }

        var didChangeAnything: Bool {
            didHideMenuBar || didHideDock || didRestoreMenuBar || didRestoreDock
        }
    }

    struct RestoreResult: Equatable, Sendable {
        let didRestoreMenuBar: Bool
        let didRestoreDock: Bool
    }

    static let recoveryJournalDefaultsKey = "virtualDisplayDesktopChromeRecoveryJournal"

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private let backend: DesktopChromeSystemBackend
    private let journalDefaults: UserDefaults?
    private var previousMenuBarState: DesktopChromeMenuBarState?
    private var previousDockAutoHide: Bool?
    private var unrestoredMenuBarState: DesktopChromeMenuBarState?
    private var unrestoredDockAutoHide: Bool?
    private var activeGeneration: UInt64?
    private(set) var lastCrashRecoveryResult = RestoreResult(didRestoreMenuBar: false, didRestoreDock: false)

    var hasPendingRestore: Bool {
        previousMenuBarState != nil || previousDockAutoHide != nil
    }

    init(
        backend: DesktopChromeSystemBackend = .live,
        journalDefaults: UserDefaults? = nil
    ) {
        self.backend = backend
        self.journalDefaults = journalDefaults ?? (Self.isRunningTests ? nil : .standard)
        self.lastCrashRecoveryResult = recoverOrphanedJournalIfNeeded()
    }

    private func persistRecoveryJournal() {
        guard let journalDefaults else { return }
        let journal = DesktopChromeRecoveryJournal(
            previousMenuBarState: previousMenuBarState ?? unrestoredMenuBarState,
            previousDockAutoHide: previousDockAutoHide ?? unrestoredDockAutoHide
        )
        if journal.isEmpty {
            journalDefaults.removeObject(forKey: Self.recoveryJournalDefaultsKey)
        } else if let encoded = try? JSONEncoder().encode(journal) {
            journalDefaults.set(encoded, forKey: Self.recoveryJournalDefaultsKey)
        }
        if journalDefaults === UserDefaults.standard {
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        } else {
            _ = journalDefaults.synchronize()
        }
    }

    private func recoverOrphanedJournalIfNeeded() -> RestoreResult {
        guard let journalDefaults,
              let rawData = journalDefaults.data(forKey: Self.recoveryJournalDefaultsKey) else {
            return RestoreResult(didRestoreMenuBar: false, didRestoreDock: false)
        }
        guard let journal = try? JSONDecoder().decode(DesktopChromeRecoveryJournal.self, from: rawData),
              !journal.isEmpty else {
            journalDefaults.removeObject(forKey: Self.recoveryJournalDefaultsKey)
            return RestoreResult(didRestoreMenuBar: false, didRestoreDock: false)
        }

        var didRestoreMenuBar = false
        var didRestoreDock = false

        if let orphanMenuBar = journal.previousMenuBarState {
            if backend.setMenuBarState(orphanMenuBar) {
                didRestoreMenuBar = true
                unrestoredMenuBarState = nil
            } else {
                unrestoredMenuBarState = orphanMenuBar
            }
        }
        if let orphanDock = journal.previousDockAutoHide {
            if backend.setDockAutoHide(orphanDock) {
                didRestoreDock = true
                unrestoredDockAutoHide = nil
            } else {
                unrestoredDockAutoHide = orphanDock
            }
        }

        persistRecoveryJournal()
        return RestoreResult(didRestoreMenuBar: didRestoreMenuBar, didRestoreDock: didRestoreDock)
    }

    @discardableResult
    func apply(
        autoHideMenuBar: Bool,
        autoHideDock: Bool,
        generation: UInt64
    ) -> ApplyResult {
        var didHideMenuBar = false
        var didHideDock = false
        var didRestoreMenuBar = false
        var didRestoreDock = false

        if autoHideMenuBar {
            if previousMenuBarState == nil, let current = backend.getMenuBarState() {
                let needsDesktopHide = !current.isAutoHideEnabled
                let needsFullscreenHide = (current.visibleInFullscreenPreference == true)
                if needsDesktopHide || needsFullscreenHide {
                    let target = DesktopChromeMenuBarState(
                        isAutoHideEnabled: true,
                        hideMenuBarPreference: needsDesktopHide ? true : current.hideMenuBarPreference,
                        visibleInFullscreenPreference: needsFullscreenHide ? false : current.visibleInFullscreenPreference
                    )
                    // H13: Persist recovery journal before mutating .GlobalPreferences / SkyLight.
                    previousMenuBarState = current
                    unrestoredMenuBarState = nil
                    persistRecoveryJournal()
                    if backend.setMenuBarState(target) {
                        didHideMenuBar = true
                    } else {
                        previousMenuBarState = nil
                        persistRecoveryJournal()
                    }
                }
            }
        } else if let prevMenuBar = previousMenuBarState {
            didRestoreMenuBar = backend.setMenuBarState(prevMenuBar)
            unrestoredMenuBarState = didRestoreMenuBar ? nil : prevMenuBar
            previousMenuBarState = nil
            persistRecoveryJournal()
        }

        if autoHideDock {
            if previousDockAutoHide == nil,
               let currentDock = backend.getDockAutoHide(),
               !currentDock {
                // H13: Persist recovery journal before mutating CoreDock / com.apple.dock.
                previousDockAutoHide = currentDock
                unrestoredDockAutoHide = nil
                persistRecoveryJournal()
                if backend.setDockAutoHide(true) {
                    didHideDock = true
                } else {
                    previousDockAutoHide = nil
                    persistRecoveryJournal()
                }
            }
        } else if let prevDock = previousDockAutoHide {
            didRestoreDock = backend.setDockAutoHide(prevDock)
            unrestoredDockAutoHide = didRestoreDock ? nil : prevDock
            previousDockAutoHide = nil
            persistRecoveryJournal()
        }

        activeGeneration = hasPendingRestore ? generation : nil
        return ApplyResult(
            didHideMenuBar: didHideMenuBar,
            didHideDock: didHideDock,
            didRestoreMenuBar: didRestoreMenuBar,
            didRestoreDock: didRestoreDock
        )
    }

    @discardableResult
    func restoreIfNeeded(forGeneration generation: UInt64? = nil) -> RestoreResult {
        if let generation, activeGeneration != generation {
            return RestoreResult(didRestoreMenuBar: false, didRestoreDock: false)
        }
        var didRestoreMenuBar = false
        var didRestoreDock = false
        let hadPendingState = hasPendingRestore

        if let prevMenuBar = previousMenuBarState {
            didRestoreMenuBar = backend.setMenuBarState(prevMenuBar)
            unrestoredMenuBarState = didRestoreMenuBar ? nil : prevMenuBar
            previousMenuBarState = nil
        }
        if let prevDock = previousDockAutoHide {
            didRestoreDock = backend.setDockAutoHide(prevDock)
            unrestoredDockAutoHide = didRestoreDock ? nil : prevDock
            previousDockAutoHide = nil
        }
        if hadPendingState {
            persistRecoveryJournal()
        }
        activeGeneration = nil
        return RestoreResult(didRestoreMenuBar: didRestoreMenuBar, didRestoreDock: didRestoreDock)
    }
}

// MARK: - Virtual Display Manager

/// Manages a 16:9 HiDPI virtual display backed by CoreGraphics' `CGVirtualDisplay` API
/// and optionally mirrors the Mac's primary/built-in display to it so the Mac screen
/// runs at a crisp 16:9 Retina resolution.
@MainActor
@Observable
final class VirtualDisplayManager {
    static let virtualDisplayName = "ScreenScribble 16:9 HiDPI"
    private static let maxBackingPixelsWide: UInt32 = 5120
    private static let maxBackingPixelsHigh: UInt32 = 2880
    private static let physicalSizeMM = CGSize(width: 597, height: 336) // 27" 16:9

    private(set) var isActive: Bool = false
    private(set) var isMirrored: Bool = false
    private(set) var activePreset: VirtualDisplayPreset = .fhd1080
    private(set) var virtualDisplayID: CGDirectDisplayID?
    private(set) var mirroredTargetDisplayID: CGDirectDisplayID?
    private(set) var mirroredTargetName: String?
    private(set) var lastError: String?

    private enum ModeApplyOutcome: Sendable {
        case stale
        case noModes
        case noMatch(Int)
        case applied(VirtualDisplayModeCandidate)
        case failed(VirtualDisplayModeCandidate, Int32)
    }

    private struct UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value
    }

    enum WakeReconciliationAction: Equatable, Sendable {
        case none
        case waitForOnlineOrDisable
        case reconcile(reassertMode: Bool, reassertMirror: Bool)
    }

    @ObservationIgnored private var virtualDisplay: AnyObject?
    @ObservationIgnored private let displayQueue = DispatchQueue(label: "com.screenscribble.virtualdisplay", qos: .userInitiated)
    @ObservationIgnored private var displayGeneration: UInt64 = 0
    @ObservationIgnored private let lockedDisplayGeneration = OSAllocatedUnfairLock(initialState: UInt64(0))
    @ObservationIgnored private let pendingTeardownCount = OSAllocatedUnfairLock(initialState: 0)
    @ObservationIgnored private var isWaitingForDisplayOnline: Bool = false
    @ObservationIgnored private let desktopChromeController: DesktopChromeAutoHideController
    @ObservationIgnored private var activeAutoMirror: Bool = false
    @ObservationIgnored private var activeAutoHideMenuBar: Bool = false
    @ObservationIgnored private var activeAutoHideDock: Bool = false
    @ObservationIgnored private var configureTask: Task<Void, Never>?
    @ObservationIgnored private var reconcileModeTask: Task<Void, Never>?
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?
    @ObservationIgnored private var screenParametersObserver: NSObjectProtocol?
    @ObservationIgnored private var didWakeObserver: NSObjectProtocol?

    var lastDesktopChromeCrashRecoveryResult: DesktopChromeAutoHideController.RestoreResult {
        desktopChromeController.lastCrashRecoveryResult
    }

    init(
        desktopChromeBackend: DesktopChromeSystemBackend = .live,
        journalDefaults: UserDefaults? = nil
    ) {
        let controller = DesktopChromeAutoHideController(
            backend: desktopChromeBackend,
            journalDefaults: journalDefaults
        )
        self.desktopChromeController = controller
        let recovered = controller.lastCrashRecoveryResult
        if recovered.didRestoreMenuBar || recovered.didRestoreDock {
            DiagnosticLogger.shared.log(
                "virtualDisplay",
                "desktopChromeRecoveredFromCrash",
                details: "menuBar=\(recovered.didRestoreMenuBar) dock=\(recovered.didRestoreDock)"
            )
        }

        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.disableForTermination()
            }
        }

        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileDisplayState(reassertMode: false)
            }
        }

        didWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileDisplayState(reassertMode: true)
            }
        }
    }

    isolated deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
        if let didWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(didWakeObserver)
        }
        configureTask?.cancel()
        reconcileModeTask?.cancel()
        disableForTermination()
    }

    @discardableResult
    private func bumpDisplayGeneration() -> UInt64 {
        displayGeneration &+= 1
        let next = displayGeneration
        lockedDisplayGeneration.withLock { $0 = next }
        return next
    }

    /// Awaits completion of any in-flight virtual display online-wait, HiDPI mode switch,
    /// and mirroring setup triggered by `enable` or `setAutoMirror`.
    func waitUntilReady() async {
        await configureTask?.value
    }

    var statusSummary: String? {
        guard isActive else { return nil }
        if isMirrored, let name = mirroredTargetName {
            return "Mirroring \(name) at \(activePreset.title)"
        }
        return "Active (Extended) at \(activePreset.title)"
    }

    // MARK: - Lifecycle

    func enable(
        preset: VirtualDisplayPreset,
        autoMirror: Bool,
        autoHideMenuBar: Bool = false,
        autoHideDock: Bool = false
    ) {
        configureTask?.cancel()
        reconcileModeTask?.cancel()
        lastError = nil

        // If already active, just switch resolution, mirror, and desktop chrome state without tearing down.
        if let existing = virtualDisplay, isActive {
            guard let settings = makeSettings(for: preset) else {
                lastError = "Virtual display API is unavailable on this version of macOS."
                DiagnosticLogger.shared.log("virtualDisplay", "updatePresetUnavailable", details: "preset=\(preset.rawValue)")
                return
            }
            let applied = SSVirtualDisplayApplySettings(existing, settings)
            DiagnosticLogger.shared.log(
                "virtualDisplay",
                "updatePreset",
                details: "preset=\(preset.rawValue) applied=\(applied) autoMirror=\(autoMirror)"
            )
            guard applied else {
                lastError = "Failed to apply \(preset.shortTitle) settings."
                return
            }
            activePreset = preset
            activeAutoMirror = autoMirror
            activeAutoHideMenuBar = autoHideMenuBar
            activeAutoHideDock = autoHideDock
            applyDesktopChromeIfNeeded(generation: displayGeneration)
            let vID = SSVirtualDisplayGetDisplayID(existing)
            guard vID != kCGNullDirectDisplay else {
                disable()
                lastError = "Virtual display reported an invalid display identifier."
                return
            }
            let expectedGen = displayGeneration
            configureTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled, self.displayGeneration == expectedGen, self.virtualDisplayID == vID else { return }
                await self.applyHiDPIModeAsync(preset: preset, on: vID, generation: expectedGen)
                guard !Task.isCancelled, self.displayGeneration == expectedGen, self.virtualDisplayID == vID else { return }
                await self.syncMirroringAsync(enabled: autoMirror, generation: expectedGen)
            }
            return
        }

        let expectedGen = bumpDisplayGeneration()

        // Capture the physical Mac display before creating the virtual display so we know
        // which display should mirror the new 16:9 virtual screen.
        let targetInfo = Self.findTargetPhysicalDisplay(excluding: nil)

        guard let descriptor = makeDescriptor(generation: expectedGen) else {
            lastError = "Virtual display API is unavailable on this version of macOS."
            DiagnosticLogger.shared.log("virtualDisplay", "apiUnavailable", details: "CGVirtualDisplayDescriptor missing")
            return
        }
        guard let display = SSCreateVirtualDisplay(descriptor) else {
            lastError = "macOS refused to create a virtual display."
            DiagnosticLogger.shared.log("virtualDisplay", "createFailed", details: "initWithDescriptor returned nil")
            return
        }

        guard let settings = makeSettings(for: preset) else {
            lastError = "Virtual display API is unavailable on this version of macOS."
            DiagnosticLogger.shared.log("virtualDisplay", "apiUnavailable", details: "CGVirtualDisplaySettings/Mode missing")
            return
        }
        guard SSVirtualDisplayApplySettings(display, settings) else {
            lastError = "Failed to apply 16:9 HiDPI settings."
            DiagnosticLogger.shared.log("virtualDisplay", "applySettingsFailed", details: "preset=\(preset.rawValue)")
            return
        }

        let vID = SSVirtualDisplayGetDisplayID(display)
        guard vID != kCGNullDirectDisplay else {
            bumpDisplayGeneration()
            lastError = "macOS assigned an invalid virtual display identifier."
            DiagnosticLogger.shared.log("virtualDisplay", "invalidDisplayID", details: "preset=\(preset.rawValue)")
            return
        }

        self.virtualDisplay = display
        self.virtualDisplayID = vID
        self.activePreset = preset
        self.isActive = true
        self.isMirrored = false
        self.mirroredTargetDisplayID = targetInfo?.id
        self.mirroredTargetName = targetInfo?.name
        self.isWaitingForDisplayOnline = true
        self.activeAutoMirror = autoMirror
        self.activeAutoHideMenuBar = autoHideMenuBar
        self.activeAutoHideDock = autoHideDock

        let chromeResult = applyDesktopChromeIfNeeded(generation: expectedGen)

        DiagnosticLogger.shared.log(
            "virtualDisplay",
            "created",
            details: "id=\(vID) preset=\(preset.rawValue) target=\(targetInfo?.id ?? 0) autoMirror=\(autoMirror) autoHideMenuBar=\(autoHideMenuBar)(applied=\(chromeResult.didHideMenuBar)) autoHideDock=\(autoHideDock)(applied=\(chromeResult.didHideDock))"
        )

        configureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let online = await self.waitForDisplayOnline(vID, timeout: .milliseconds(2500))
            guard !Task.isCancelled, self.displayGeneration == expectedGen, self.virtualDisplayID == vID else { return }
            self.isWaitingForDisplayOnline = false

            if !online {
                DiagnosticLogger.shared.log("virtualDisplay", "onlineTimeout", details: "id=\(vID)")
                self.disable()
                self.lastError = "Virtual display timed out waiting to come online."
                return
            }

            await self.applyHiDPIModeAsync(preset: preset, on: vID, generation: expectedGen)
            guard !Task.isCancelled, self.displayGeneration == expectedGen, self.virtualDisplayID == vID else { return }

            if autoMirror {
                await self.syncMirroringAsync(enabled: true, generation: expectedGen)
                // Re-assert HiDPI mode after mirroring transaction settles.
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, self.displayGeneration == expectedGen, self.virtualDisplayID == vID else { return }
                await self.applyHiDPIModeAsync(preset: preset, on: vID, generation: expectedGen)
            }
        }
    }

    func disable() {
        performDisable(waitForDisplayTeardown: false)
    }

    private func disableForTermination() {
        performDisable(waitForDisplayTeardown: true)
    }

    private func performDisable(waitForDisplayTeardown: Bool) {
        bumpDisplayGeneration()
        configureTask?.cancel()
        configureTask = nil
        reconcileModeTask?.cancel()
        reconcileModeTask = nil
        isWaitingForDisplayOnline = false

        let previousID = virtualDisplayID
        let previousTargetID = mirroredTargetDisplayID
        let displayBox = UncheckedSendableBox(value: virtualDisplay)

        virtualDisplay = nil
        virtualDisplayID = nil
        mirroredTargetDisplayID = nil
        mirroredTargetName = nil
        isMirrored = false
        isActive = false
        lastError = nil
        activeAutoMirror = false
        activeAutoHideMenuBar = false
        activeAutoHideDock = false
        restoreDesktopChromeIfNeeded()

        if previousID != nil || displayBox.value != nil {
            let teardownCount = pendingTeardownCount
            let teardownWork: @Sendable () -> Void = {
                withExtendedLifetime(displayBox.value) {
                    if let vID = previousID, vID != kCGNullDirectDisplay {
                        if let targetID = previousTargetID,
                           targetID != kCGNullDirectDisplay,
                           CGDisplayMirrorsDisplay(targetID) == vID {
                            _ = Self.unmirrorDisplay(targetID)
                        }
                        // Always sweep any display currently mirroring our virtual display.
                        Self.unmirrorAllMirrors(of: vID)
                    }
                }
            }

            if waitForDisplayTeardown {
                displayQueue.sync(execute: teardownWork)
            } else {
                teardownCount.withLock { $0 += 1 }
                displayQueue.async {
                    defer { teardownCount.withLock { $0 -= 1 } }
                    teardownWork()
                }
            }
        } else if waitForDisplayTeardown, pendingTeardownCount.withLock({ $0 > 0 }) {
            // Drain any in-flight asynchronous unmirror/destroy queued moments before termination.
            displayQueue.sync {}
        }

        if let previousID {
            DiagnosticLogger.shared.log("virtualDisplay", "disabled", details: "id=\(previousID)")
        }
    }

    func setAutoMirror(_ enabled: Bool) {
        guard isActive else { return }
        activeAutoMirror = enabled
        let expectedGen = displayGeneration
        configureTask?.cancel()
        configureTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.displayGeneration == expectedGen else { return }
            await self.syncMirroringAsync(enabled: enabled, generation: expectedGen)
        }
    }

    /// Updates menu bar / Dock auto-hide live when the Virtual Screen is active; no-ops while inactive.
    func setAutoHideDesktopChrome(menuBar: Bool, dock: Bool) {
        guard isActive else { return }
        activeAutoHideMenuBar = menuBar
        activeAutoHideDock = dock
        let result = applyDesktopChromeIfNeeded(generation: displayGeneration)
        if result.didChangeAnything {
            DiagnosticLogger.shared.log(
                "virtualDisplay",
                "desktopChromeUpdated",
                details: "hideMenuBar=\(result.didHideMenuBar) hideDock=\(result.didHideDock) restoreMenuBar=\(result.didRestoreMenuBar) restoreDock=\(result.didRestoreDock)"
            )
        }
    }

    func updatePreset(_ preset: VirtualDisplayPreset, autoMirror: Bool) {
        guard isActive else {
            activePreset = preset
            return
        }
        enable(
            preset: preset,
            autoMirror: autoMirror,
            autoHideMenuBar: activeAutoHideMenuBar,
            autoHideDock: activeAutoHideDock
        )
    }

    @discardableResult
    private func applyDesktopChromeIfNeeded(generation: UInt64) -> DesktopChromeAutoHideController.ApplyResult {
        guard activeAutoHideMenuBar || activeAutoHideDock || desktopChromeController.hasPendingRestore else {
            return .init(didHideMenuBar: false, didHideDock: false)
        }
        return desktopChromeController.apply(
            autoHideMenuBar: activeAutoHideMenuBar,
            autoHideDock: activeAutoHideDock,
            generation: generation
        )
    }

    private func restoreDesktopChromeIfNeeded() {
        let result = desktopChromeController.restoreIfNeeded()
        if result.didRestoreMenuBar || result.didRestoreDock {
            DiagnosticLogger.shared.log(
                "virtualDisplay",
                "desktopChromeRestored",
                details: "menuBar=\(result.didRestoreMenuBar) dock=\(result.didRestoreDock)"
            )
        }
    }

    // MARK: - Mirroring & Reconciliation

    private func runOnDisplayQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            displayQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private func syncMirroringAsync(enabled: Bool, generation expectedGen: UInt64) async {
        guard isActive,
              displayGeneration == expectedGen,
              let vID = virtualDisplayID,
              vID != kCGNullDirectDisplay else {
            return
        }

        let generationLock = lockedDisplayGeneration

        if enabled {
            let online = Self.onlineDisplayIDs()
            let target: (id: CGDirectDisplayID, name: String)?
            if let existingID = mirroredTargetDisplayID,
               existingID != vID,
               online.contains(existingID),
               CGDisplayIsAsleep(existingID) == 0 {
                target = (existingID, Self.displayName(for: existingID, fallback: mirroredTargetName))
            } else {
                target = Self.findTargetPhysicalDisplay(excluding: vID, onlineIDs: online)
            }

            guard let target else {
                lastError = "No physical Mac display found to mirror."
                isMirrored = false
                DiagnosticLogger.shared.log("virtualDisplay", "mirrorNoTarget", details: "virtualID=\(vID)")
                return
            }

            let targetID = target.id
            let outcome: Bool? = await runOnDisplayQueue {
                guard generationLock.withLock({ $0 }) == expectedGen else { return nil }
                return Self.mirrorDisplay(targetID, toMaster: vID)
            }
            guard let ok = outcome,
                  isActive,
                  displayGeneration == expectedGen,
                  virtualDisplayID == vID else {
                return
            }

            mirroredTargetDisplayID = target.id
            mirroredTargetName = target.name
            isMirrored = ok
            if !ok {
                lastError = "Could not mirror \(target.name) to virtual display."
            } else {
                lastError = nil
            }
            DiagnosticLogger.shared.log(
                "virtualDisplay",
                "mirrorResult",
                details: "target=\(target.id) master=\(vID) ok=\(ok)"
            )
        } else {
            let cachedTargetID = mirroredTargetDisplayID
            let performed: Bool = await runOnDisplayQueue {
                guard generationLock.withLock({ $0 }) == expectedGen else { return false }
                if let targetID = cachedTargetID,
                   targetID != kCGNullDirectDisplay,
                   CGDisplayMirrorsDisplay(targetID) == vID {
                    _ = Self.unmirrorDisplay(targetID)
                }
                Self.unmirrorAllMirrors(of: vID)
                return true
            }
            guard performed,
                  isActive,
                  displayGeneration == expectedGen,
                  virtualDisplayID == vID else {
                return
            }
            isMirrored = false
            lastError = nil
            DiagnosticLogger.shared.log("virtualDisplay", "unmirrored", details: "virtualID=\(vID)")
        }
    }

    nonisolated static func evaluateWakeReconciliation(
        isVirtualDisplayOnline: Bool,
        matchesPresetMode: Bool,
        activeAutoMirror: Bool,
        hasAwakeMirroredPhysicalDisplay: Bool
    ) -> WakeReconciliationAction {
        guard isVirtualDisplayOnline else {
            return .waitForOnlineOrDisable
        }
        let needsMode = !matchesPresetMode
        let needsMirror = activeAutoMirror && !hasAwakeMirroredPhysicalDisplay
        guard needsMode || needsMirror else {
            return .none
        }
        return .reconcile(reassertMode: needsMode, reassertMirror: needsMirror)
    }

    private nonisolated static func displayModeMatchesPreset(
        _ displayID: CGDirectDisplayID,
        preset: VirtualDisplayPreset
    ) -> Bool {
        guard let currentMode = CGDisplayCopyDisplayMode(displayID) else { return false }
        return currentMode.width == preset.logicalWidth
            && currentMode.height == preset.logicalHeight
            && currentMode.pixelWidth == preset.backingWidth
            && currentMode.pixelHeight == preset.backingHeight
    }

    private func reconcileDisplayState(reassertMode: Bool) {
        guard isActive,
              let vID = virtualDisplayID,
              vID != kCGNullDirectDisplay else {
            return
        }

        let online = Self.onlineDisplayIDs()
        if let activeMirrorID = online.first(where: {
            $0 != vID && CGDisplayIsAsleep($0) == 0 && CGDisplayMirrorsDisplay($0) == vID
        }) {
            isMirrored = true
            mirroredTargetDisplayID = activeMirrorID
            mirroredTargetName = Self.displayName(for: activeMirrorID, fallback: mirroredTargetName)
        } else {
            isMirrored = false
            if let cachedTargetID = mirroredTargetDisplayID,
               (!online.contains(cachedTargetID) || CGDisplayIsAsleep(cachedTargetID) != 0) {
                mirroredTargetDisplayID = nil
                mirroredTargetName = nil
            }
        }

        guard reassertMode, !isWaitingForDisplayOnline else { return }

        let isVirtualOnline = online.contains(vID)
        let matchesPreset = isVirtualOnline ? Self.displayModeMatchesPreset(vID, preset: activePreset) : false
        let action = Self.evaluateWakeReconciliation(
            isVirtualDisplayOnline: isVirtualOnline,
            matchesPresetMode: matchesPreset,
            activeAutoMirror: activeAutoMirror,
            hasAwakeMirroredPhysicalDisplay: isMirrored
        )
        guard action != .none else { return }

        let preset = activePreset
        let expectedGen = displayGeneration
        reconcileModeTask?.cancel()
        reconcileModeTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.displayGeneration == expectedGen, self.virtualDisplayID == vID else { return }

            if !Self.onlineDisplayIDs().contains(vID) {
                let backOnline = await self.waitForDisplayOnline(vID, timeout: .milliseconds(1500))
                guard !Task.isCancelled, self.displayGeneration == expectedGen, self.virtualDisplayID == vID else { return }
                if !backOnline {
                    DiagnosticLogger.shared.log("virtualDisplay", "offlineAfterWake", details: "id=\(vID)")
                    self.disable()
                    return
                }
            }

            if !Self.displayModeMatchesPreset(vID, preset: preset) {
                await self.applyHiDPIModeAsync(preset: preset, on: vID, generation: expectedGen)
                guard !Task.isCancelled, self.displayGeneration == expectedGen, self.virtualDisplayID == vID else { return }
            }

            let hasAwakeMirror = Self.onlineDisplayIDs().contains {
                $0 != vID && CGDisplayIsAsleep($0) == 0 && CGDisplayMirrorsDisplay($0) == vID
            }
            if self.activeAutoMirror && !hasAwakeMirror {
                await self.syncMirroringAsync(enabled: true, generation: expectedGen)
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, self.displayGeneration == expectedGen, self.virtualDisplayID == vID else { return }
                await self.applyHiDPIModeAsync(preset: preset, on: vID, generation: expectedGen)
            }
        }
    }

    // MARK: - Descriptor & Settings

    private func makeDescriptor(generation expectedGen: UInt64) -> (any SSVirtualDisplayDescriptorProtocol)? {
        guard let descriptor = SSCreateVirtualDisplayDescriptor() else {
            return nil
        }
        descriptor.queue = displayQueue
        descriptor.name = Self.virtualDisplayName
        descriptor.maxPixelsWide = Self.maxBackingPixelsWide
        descriptor.maxPixelsHigh = Self.maxBackingPixelsHigh
        descriptor.sizeInMillimeters = Self.physicalSizeMM
        descriptor.vendorID = 0x1E6D
        descriptor.productID = 0x5353 // "SS"
        descriptor.serialNum = 0x0001
        // Display P3 wide-gamut primaries (D65 white point) so mirroring MacBook / Retina displays
        // preserves vivid wide-gamut colors instead of clamping to sRGB.
        descriptor.redPrimary = CGPoint(x: 0.6800, y: 0.3200)
        descriptor.greenPrimary = CGPoint(x: 0.2650, y: 0.6900)
        descriptor.bluePrimary = CGPoint(x: 0.1500, y: 0.0600)
        descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        descriptor.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.displayGeneration == expectedGen, self.isActive else { return }
                DiagnosticLogger.shared.log("virtualDisplay", "terminatedBySystem", details: "")
                self.disable()
            }
        }
        return descriptor
    }

    private func makeSettings(for preset: VirtualDisplayPreset) -> (any SSVirtualDisplaySettingsProtocol)? {
        guard let settings = SSCreateVirtualDisplaySettings(),
              let logicalMode = SSCreateVirtualDisplayMode(
                  UInt32(preset.logicalWidth),
                  UInt32(preset.logicalHeight),
                  preset.refreshRate
              ),
              let backingMode = SSCreateVirtualDisplayMode(
                  UInt32(preset.backingWidth),
                  UInt32(preset.backingHeight),
                  preset.refreshRate
              ) else {
            return nil
        }
        settings.hiDPI = 1
        // Provide the requested logical 16:9 mode and its 2× backing mode so CoreGraphics
        // exposes the exact HiDPI (2×) Retina mode cleanly.
        settings.modes = [logicalMode, backingMode]
        return settings
    }

    // MARK: - CoreGraphics Mode & Display Helpers

    private struct ObserverBox: @unchecked Sendable {
        let token: NSObjectProtocol
    }

    private func waitForDisplayOnline(_ displayID: CGDirectDisplayID, timeout: Duration) async -> Bool {
        await Self.waitForDisplayOnline(displayID, timeout: timeout)
    }

    nonisolated static func waitForDisplayOnline(
        _ displayID: CGDirectDisplayID,
        timeout: Duration,
        onlineIDsProvider: @escaping @Sendable () -> [CGDirectDisplayID] = { VirtualDisplayManager.onlineDisplayIDs() }
    ) async -> Bool {
        if onlineIDsProvider().contains(displayID) {
            return true
        }

        final class WaitState: @unchecked Sendable {
            var continuation: CheckedContinuation<Bool, Never>?
            var observer: ObserverBox?
            var timeoutTask: Task<Void, Never>?
            var finished = false
        }
        let stateLock = OSAllocatedUnfairLock(initialState: WaitState())

        let finish: @Sendable (Bool) -> Void = { result in
            let cleanup = stateLock.withLock { st -> (CheckedContinuation<Bool, Never>?, ObserverBox?, Task<Void, Never>?) in
                guard !st.finished else { return (nil, nil, nil) }
                st.finished = true
                let cont = st.continuation
                let obs = st.observer
                let task = st.timeoutTask
                st.continuation = nil
                st.observer = nil
                st.timeoutTask = nil
                return (cont, obs, task)
            }
            if let obs = cleanup.1 {
                NotificationCenter.default.removeObserver(obs.token)
            }
            cleanup.2?.cancel()
            cleanup.0?.resume(returning: result)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let obsBox = ObserverBox(token: NotificationCenter.default.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification,
                    object: nil,
                    queue: nil
                ) { _ in
                    if onlineIDsProvider().contains(displayID) {
                        finish(true)
                    }
                })

                let timeoutTask = Task {
                    try? await Task.sleep(for: timeout)
                    finish(onlineIDsProvider().contains(displayID))
                }

                let shouldResolveImmediately = stateLock.withLock { st -> Bool in
                    if st.finished || Task.isCancelled {
                        return true
                    }
                    st.continuation = continuation
                    st.observer = obsBox
                    st.timeoutTask = timeoutTask
                    return false
                }

                if shouldResolveImmediately {
                    NotificationCenter.default.removeObserver(obsBox.token)
                    timeoutTask.cancel()
                    continuation.resume(returning: !Task.isCancelled && onlineIDsProvider().contains(displayID))
                } else if onlineIDsProvider().contains(displayID) {
                    finish(true)
                }
            }
        } onCancel: {
            finish(false)
        }
    }

    private func applyHiDPIModeAsync(
        preset: VirtualDisplayPreset,
        on displayID: CGDirectDisplayID,
        generation expectedGen: UInt64
    ) async {
        guard displayID != kCGNullDirectDisplay else { return }
        let generationLock = lockedDisplayGeneration

        let outcome: ModeApplyOutcome = await runOnDisplayQueue {
            guard generationLock.withLock({ $0 }) == expectedGen else { return .stale }
            let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            guard let cfModes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
                  !cfModes.isEmpty else {
                return .noModes
            }

            let candidates = cfModes.enumerated().map { index, mode in
                VirtualDisplayModeCandidate(
                    index: index,
                    width: mode.width,
                    height: mode.height,
                    pixelWidth: mode.pixelWidth,
                    pixelHeight: mode.pixelHeight,
                    refreshRate: mode.refreshRate
                )
            }

            guard let best = Self.selectBestMode(from: candidates, for: preset) else {
                return .noMatch(cfModes.count)
            }

            guard generationLock.withLock({ $0 }) == expectedGen else { return .stale }
            let chosen = cfModes[best.index]
            let err = CGDisplaySetDisplayMode(displayID, chosen, nil)
            if err == .success {
                return .applied(best)
            } else {
                return .failed(best, err.rawValue)
            }
        }

        guard isActive, displayGeneration == expectedGen, virtualDisplayID == displayID else { return }

        switch outcome {
        case .stale:
            break
        case .noModes:
            DiagnosticLogger.shared.log("virtualDisplay", "noModesFound", details: "id=\(displayID)")
        case .noMatch(let count):
            DiagnosticLogger.shared.log("virtualDisplay", "noMatchingMode", details: "id=\(displayID) count=\(count)")
        case .applied(let best):
            DiagnosticLogger.shared.log(
                "virtualDisplay",
                "setMode",
                details: "id=\(displayID) logical=\(best.width)x\(best.height) backing=\(best.pixelWidth)x\(best.pixelHeight) hz=\(best.refreshRate) err=0"
            )
        case .failed(let best, let errCode):
            lastError = "Failed to switch virtual display mode to \(preset.shortTitle) (error \(errCode))."
            DiagnosticLogger.shared.log(
                "virtualDisplay",
                "setMode",
                details: "id=\(displayID) logical=\(best.width)x\(best.height) backing=\(best.pixelWidth)x\(best.pixelHeight) hz=\(best.refreshRate) err=\(errCode)"
            )
        }
    }

    /// Pure selection logic: picks the exact 2× HiDPI mode matching `preset`, falling back
    /// gracefully to any HiDPI match or logical match if needed.
    nonisolated static func selectBestMode(
        from candidates: [VirtualDisplayModeCandidate],
        for preset: VirtualDisplayPreset
    ) -> VirtualDisplayModeCandidate? {
        guard !candidates.isEmpty else { return nil }

        // 1. Exact logical + exact 2× backing HiDPI match.
        let exactHiDPI = candidates.filter {
            $0.width == preset.logicalWidth
                && $0.height == preset.logicalHeight
                && $0.pixelWidth == preset.backingWidth
                && $0.pixelHeight == preset.backingHeight
        }
        if let best = preferredRefreshCandidate(from: exactHiDPI, targetHz: preset.refreshRate) {
            return best
        }

        // 2. Logical match with any HiDPI backing (>= 2×).
        let anyHiDPI = candidates.filter {
            $0.width == preset.logicalWidth
                && $0.height == preset.logicalHeight
                && $0.isHiDPI
        }
        if let best = preferredRefreshCandidate(from: anyHiDPI, targetHz: preset.refreshRate) {
            return best
        }

        // 3. Fallback: exact logical resolution regardless of HiDPI flag.
        let logicalMatches = candidates.filter {
            $0.width == preset.logicalWidth && $0.height == preset.logicalHeight
        }
        return preferredRefreshCandidate(from: logicalMatches, targetHz: preset.refreshRate)
    }

    private nonisolated static func preferredRefreshCandidate(
        from candidates: [VirtualDisplayModeCandidate],
        targetHz: Double
    ) -> VirtualDisplayModeCandidate? {
        candidates.min { lhs, rhs in
            let lDelta = lhs.refreshRate > 0 ? abs(lhs.refreshRate - targetHz) : 0.1
            let rDelta = rhs.refreshRate > 0 ? abs(rhs.refreshRate - targetHz) : 0.1
            return lDelta < rDelta
        }
    }

    nonisolated static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return []
        }
        return Array(ids.prefix(Int(count)))
    }

    /// Picks the best awake physical Mac display to mirror to the virtual display:
    /// prefers an awake built-in display (MacBook screen), then main display, then first awake physical display.
    nonisolated static func selectTargetDisplayID(
        onlineIDs: [CGDirectDisplayID],
        builtInPredicate: (CGDirectDisplayID) -> Bool,
        asleepPredicate: (CGDirectDisplayID) -> Bool = { _ in false },
        mainDisplayID: CGDirectDisplayID,
        excluding virtualID: CGDirectDisplayID?
    ) -> CGDirectDisplayID? {
        let physical = onlineIDs.filter { $0 != virtualID && !asleepPredicate($0) }
        if let builtIn = physical.first(where: builtInPredicate) {
            return builtIn
        }
        if physical.contains(mainDisplayID) {
            return mainDisplayID
        }
        return physical.first
    }

    private static func displayName(for displayID: CGDirectDisplayID, fallback: String? = nil) -> String {
        NSScreen.screens
            .first(where: { DisplayInfo.displayID(for: $0) == displayID })?
            .localizedName
            ?? fallback
            ?? (CGDisplayIsBuiltin(displayID) != 0 ? "Built-in Display" : "Mac Display")
    }

    private static func findTargetPhysicalDisplay(
        excluding virtualID: CGDirectDisplayID?,
        onlineIDs: [CGDirectDisplayID]? = nil
    ) -> (id: CGDirectDisplayID, name: String)? {
        let online = onlineIDs ?? onlineDisplayIDs()
        guard let targetID = selectTargetDisplayID(
            onlineIDs: online,
            builtInPredicate: { CGDisplayIsBuiltin($0) != 0 },
            asleepPredicate: { CGDisplayIsAsleep($0) != 0 },
            mainDisplayID: CGMainDisplayID(),
            excluding: virtualID
        ) else {
            return nil
        }

        return (targetID, displayName(for: targetID))
    }

    private nonisolated static func mirrorDisplay(_ targetID: CGDirectDisplayID, toMaster masterID: CGDirectDisplayID) -> Bool {
        guard targetID != kCGNullDirectDisplay, masterID != kCGNullDirectDisplay else {
            return false
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return false
        }
        let err = CGConfigureDisplayMirrorOfDisplay(config, targetID, masterID)
        guard err == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }

    private nonisolated static func unmirrorDisplay(_ targetID: CGDirectDisplayID) -> Bool {
        guard targetID != kCGNullDirectDisplay else {
            return false
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return false
        }
        let err = CGConfigureDisplayMirrorOfDisplay(config, targetID, kCGNullDirectDisplay)
        guard err == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }

    private nonisolated static func unmirrorAllMirrors(of masterID: CGDirectDisplayID) {
        guard masterID != kCGNullDirectDisplay else { return }
        let mirrors = onlineDisplayIDs().filter { id in
            id != masterID && CGDisplayMirrorsDisplay(id) == masterID
        }
        guard !mirrors.isEmpty else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        for id in mirrors {
            CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
        }
        _ = CGCompleteDisplayConfiguration(config, .forAppOnly)
    }
}
