import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Observation
import SwiftUI

/// Snapshot of physical keys and momentary modifiers held down at the instant Keyboard Cleaning Mode arms.
struct HeldKeyboardSnapshot: Equatable, Sendable {
    var heldKeyCodes: Set<UInt16>
    var modifierFlags: CGEventFlags

    nonisolated init(heldKeyCodes: Set<UInt16> = [], modifierFlags: CGEventFlags = []) {
        self.heldKeyCodes = heldKeyCodes
        self.modifierFlags = modifierFlags
    }

    nonisolated static func captureCurrentSessionState() -> HeldKeyboardSnapshot {
        var heldKeys = Set<UInt16>()
        for keyCode: CGKeyCode in 0...127 where CGEventSource.keyState(.combinedSessionState, key: keyCode) {
            heldKeys.insert(keyCode)
        }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        return HeldKeyboardSnapshot(heldKeyCodes: heldKeys, modifierFlags: flags)
    }
}

/// Pure, deterministic state machine for Keyboard Cleaning Mode's `CGEventTap`.
///
/// Responsibilities (H15):
/// - Swallows all new `.keyDown`, `.keyUp`, `.flagsChanged`, and auxiliary media/brightness/volume events
///   while passing mouse/trackpad and auxiliary mouse button events untouched.
/// - Lets `.keyUp` for keys physically depressed at activation pass through once, and lets modifier-clearing
///   `.flagsChanged` events pass through (stripping any newly pressed modifiers) so pre-held modifiers such
///   as `⌃` or `⌘` never become stuck down and corrupt left-clicks on `"Turn Off"`.
/// - Implements a wipe-proof emergency keyboard escape hatch: holding `Esc` continuously for 3 seconds
///   (initial `.keyDown` followed by uninterrupted key-repeat `.keyDown` events without an intervening
///   `.keyUp` or other key press) swallows the event and triggers emergency unlock.
struct KeyboardCleaningEventFilter: Sendable {
    enum Decision: Equatable, Sendable {
        case pass(sanitizedFlags: CGEventFlags? = nil)
        case swallow
        case swallowAndUnlock
    }

    nonisolated static let escapeKeyCode: UInt16 = UInt16(kVK_Escape)
    nonisolated static let capsLockKeyCode: UInt16 = UInt16(kVK_CapsLock)
    nonisolated static let defaultEscapeUnlockHoldDuration: TimeInterval = 3.0
    nonisolated static let maxConsecutiveTapReenableAttempts: Int = 3

    /// Momentary modifier bits that can corrupt mouse clicks if trapped down across activation.
    nonisolated static let heldModifierFlagsMask: CGEventFlags = [
        .maskShift,
        .maskControl,
        .maskAlternate,
        .maskCommand,
        .maskSecondaryFn
    ]

    private(set) var remainingPreHeldKeyCodes: Set<UInt16>
    private(set) var exposedModifierFlags: CGEventFlags
    let escapeUnlockHoldDuration: TimeInterval
    private(set) var escapeHoldStartTimestamp: TimeInterval?

    nonisolated init(
        preHeldKeyCodes: Set<UInt16> = [],
        initialModifierFlags: CGEventFlags = [],
        escapeUnlockHoldDuration: TimeInterval = KeyboardCleaningEventFilter.defaultEscapeUnlockHoldDuration
    ) {
        self.remainingPreHeldKeyCodes = preHeldKeyCodes
        self.exposedModifierFlags = initialModifierFlags.intersection(Self.heldModifierFlagsMask)
        self.escapeUnlockHoldDuration = escapeUnlockHoldDuration
        self.escapeHoldStartTimestamp = nil
    }

    nonisolated init(
        snapshot: HeldKeyboardSnapshot,
        escapeUnlockHoldDuration: TimeInterval = KeyboardCleaningEventFilter.defaultEscapeUnlockHoldDuration
    ) {
        self.init(
            preHeldKeyCodes: snapshot.heldKeyCodes,
            initialModifierFlags: snapshot.modifierFlags,
            escapeUnlockHoldDuration: escapeUnlockHoldDuration
        )
    }

    nonisolated static func shouldRemainActiveAfterSystemTapDisable(
        consecutiveDisables: Int,
        maxAttempts: Int = maxConsecutiveTapReenableAttempts,
        reenableSucceeded: Bool
    ) -> Bool {
        guard consecutiveDisables <= maxAttempts else { return false }
        return reenableSucceeded
    }

    nonisolated mutating func evaluate(
        type: CGEventType,
        keyCode: UInt16 = 0,
        flags: CGEventFlags = [],
        isAutoRepeat: Bool = false,
        timestampSeconds: TimeInterval = 0,
        systemDefinedSubtype: Int16? = nil
    ) -> Decision {
        switch type {
        case .keyDown:
            if keyCode == Self.escapeKeyCode {
                if !isAutoRepeat {
                    remainingPreHeldKeyCodes.remove(Self.escapeKeyCode)
                    escapeHoldStartTimestamp = timestampSeconds
                    return .swallow
                }
                if let start = escapeHoldStartTimestamp {
                    if timestampSeconds < start {
                        escapeHoldStartTimestamp = timestampSeconds
                    } else if (timestampSeconds - start) >= escapeUnlockHoldDuration {
                        escapeHoldStartTimestamp = nil
                        return .swallowAndUnlock
                    }
                }
                return .swallow
            }

            // Any other key press cancels an in-progress Esc hold so multi-key cloth wipes cannot unlock.
            escapeHoldStartTimestamp = nil
            return .swallow

        case .keyUp:
            if keyCode == Self.escapeKeyCode {
                escapeHoldStartTimestamp = nil
            }
            if remainingPreHeldKeyCodes.remove(keyCode) != nil {
                return .pass()
            }
            return .swallow

        case .flagsChanged:
            if keyCode == Self.capsLockKeyCode {
                escapeHoldStartTimestamp = nil
                return .swallow
            }

            let relevantFlags = flags.intersection(Self.heldModifierFlagsMask)
            let clearedExposed = exposedModifierFlags.subtracting(relevantFlags)
            exposedModifierFlags.formIntersection(relevantFlags)

            if !clearedExposed.isEmpty || relevantFlags.isEmpty {
                let nonHeldBits = flags.subtracting(Self.heldModifierFlagsMask)
                let cleanFlags = nonHeldBits.union(exposedModifierFlags)
                let sanitized = (cleanFlags == flags) ? nil : cleanFlags
                return .pass(sanitizedFlags: sanitized)
            }

            escapeHoldStartTimestamp = nil
            return .swallow

        default:
            if type.rawValue == KeyboardCleaningModeManager.systemDefinedEventRawValue {
                if systemDefinedSubtype == KeyboardCleaningModeManager.auxControlButtonsSubtype {
                    escapeHoldStartTimestamp = nil
                    return .swallow
                }
                return .pass()
            }
            return .pass()
        }
    }

    nonisolated mutating func evaluate(type: CGEventType, event: CGEvent) -> Decision {
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            let rawKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let keyCode = (0...Int64(UInt16.max)).contains(rawKeyCode) ? UInt16(rawKeyCode) : UInt16.max
            let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let timestampSeconds: TimeInterval = event.timestamp > 0
                ? (Double(event.timestamp) / 1_000_000_000.0)
                : ProcessInfo.processInfo.systemUptime
            return evaluate(
                type: type,
                keyCode: keyCode,
                flags: event.flags,
                isAutoRepeat: isAutoRepeat,
                timestampSeconds: timestampSeconds
            )
        default:
            guard type.rawValue == KeyboardCleaningModeManager.systemDefinedEventRawValue else {
                return .pass()
            }
            let subtype = KeyboardCleaningModeManager.systemDefinedSubtype(for: event)
            return evaluate(type: type, systemDefinedSubtype: subtype)
        }
    }
}

/// Configuration passed when arming a keyboard event tap.
struct KeyboardEventTapContext: Sendable {
    let initialFilter: KeyboardCleaningEventFilter
    let onEmergencyUnlock: @MainActor @Sendable () -> Void
    let onTapDisabledUnrecoverably: @MainActor @Sendable () -> Void
}

/// Lifecycle handle for an active global keyboard event tap, abstracted for deterministic unit testing.
@MainActor
protocol KeyboardEventTapHandle: AnyObject {
    var isTapEnabled: Bool { get }
    func invalidate()
}

extension KeyboardEventTapHandle {
    var isTapEnabled: Bool { true }
}

/// Active session-level `CGEventTap` that swallows keyboard, modifier, and hardware media/function
/// key events while leaving mouse and trackpad input untouched.
@MainActor
final class LiveKeyboardEventTap: KeyboardEventTapHandle {
    private final class TapBox: @unchecked Sendable {
        var tapPort: CFMachPort?
        var isActive: Bool = true
        var consecutiveSystemDisables: Int = 0
        var filter: KeyboardCleaningEventFilter
        var onEmergencyUnlock: (@MainActor @Sendable () -> Void)?
        var onTapDisabledUnrecoverably: (@MainActor @Sendable () -> Void)?

        nonisolated init(context: KeyboardEventTapContext) {
            self.filter = context.initialFilter
            self.onEmergencyUnlock = context.onEmergencyUnlock
            self.onTapDisabledUnrecoverably = context.onTapDisabledUnrecoverably
        }
    }

    private let box: TapBox
    private var tapPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    var isTapEnabled: Bool {
        guard box.isActive, let port = tapPort, CFMachPortIsValid(port) else {
            return false
        }
        return CGEvent.tapIsEnabled(tap: port)
    }

    convenience init?() {
        self.init(
            context: KeyboardEventTapContext(
                initialFilter: KeyboardCleaningEventFilter(
                    snapshot: HeldKeyboardSnapshot.captureCurrentSessionState()
                ),
                onEmergencyUnlock: {},
                onTapDisabledUnrecoverably: {}
            )
        )
    }

    init?(context: KeyboardEventTapContext) {
        let tapBox = TapBox(context: context)
        self.box = tapBox
        let userInfo = Unmanaged.passUnretained(tapBox).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let tapBox = Unmanaged<TapBox>.fromOpaque(userInfo).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if tapBox.isActive {
                    tapBox.consecutiveSystemDisables += 1
                    var reenabled = false
                    if let port = tapBox.tapPort,
                       CFMachPortIsValid(port),
                       tapBox.consecutiveSystemDisables <= KeyboardCleaningEventFilter.maxConsecutiveTapReenableAttempts {
                        CGEvent.tapEnable(tap: port, enable: true)
                        reenabled = CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
                    }

                    let keepActive = KeyboardCleaningEventFilter.shouldRemainActiveAfterSystemTapDisable(
                        consecutiveDisables: tapBox.consecutiveSystemDisables,
                        reenableSucceeded: reenabled
                    )
                    if !keepActive {
                        tapBox.isActive = false
                        if let port = tapBox.tapPort {
                            CGEvent.tapEnable(tap: port, enable: false)
                        }
                        let failureHandler = tapBox.onTapDisabledUnrecoverably
                        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                            MainActor.assumeIsolated {
                                failureHandler?()
                            }
                        }
                        CFRunLoopWakeUp(CFRunLoopGetMain())
                    }
                }
                return Unmanaged.passUnretained(event)
            }

            guard tapBox.isActive else {
                return Unmanaged.passUnretained(event)
            }
            tapBox.consecutiveSystemDisables = 0

            switch tapBox.filter.evaluate(type: type, event: event) {
            case .pass(let sanitizedFlags):
                if let sanitizedFlags {
                    event.flags = sanitizedFlags
                }
                return Unmanaged.passUnretained(event)

            case .swallow:
                return nil

            case .swallowAndUnlock:
                tapBox.isActive = false
                if let port = tapBox.tapPort {
                    CGEvent.tapEnable(tap: port, enable: false)
                }
                let unlockHandler = tapBox.onEmergencyUnlock
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    MainActor.assumeIsolated {
                        unlockHandler?()
                    }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
                return nil
            }
        }

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: KeyboardCleaningModeManager.interceptedEventMask,
            callback: callback,
            userInfo: userInfo
        ) else {
            return nil
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }

        self.tapPort = port
        self.runLoopSource = source
        self.box.tapPort = port
        self.box.isActive = true

        // Use `.commonModes` so keys stay blocked even while a menu bar dropdown or sheet is tracking.
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    isolated deinit {
        invalidate()
    }

    func invalidate() {
        box.isActive = false
        box.tapPort = nil
        box.onEmergencyUnlock = nil
        box.onTapDisabledUnrecoverably = nil
        if let port = tapPort {
            CGEvent.tapEnable(tap: port, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let port = tapPort {
            CFMachPortInvalidate(port)
            tapPort = nil
        }
    }
}

/// Interactive non-activating Liquid Glass pill displayed while Keyboard Cleaning Mode is active.
/// Always stays clickable with mouse/trackpad so cleaning mode can be turned off in one click,
/// and is explicitly excluded from screen recordings (`sharingType = .none`).
final class KeyboardCleaningHUDPanel: NSPanel {
    nonisolated static let panelLevel = CanvasPanel.keyboardCleaningHUDLevel

    init(onTurnOff: @escaping @MainActor () -> Void) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = Self.panelLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        sharingType = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        ignoresMouseEvents = false

        contentView = NSHostingView(rootView: KeyboardCleaningHUDView(onTurnOff: onTurnOff))
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func positionAtTopCenter(of screen: NSScreen) {
        contentView?.layoutSubtreeIfNeeded()
        let fitting = contentView?.fittingSize ?? frame.size
        let size = NSSize(
            width: max(ceil(fitting.width), 280),
            height: max(ceil(fitting.height), 52)
        )
        let target = Self.pillPanelFrame(size: size, in: screen.visibleFrame)
        if frame != target {
            setFrame(target, display: true)
        }
    }

    func clampToVisibleFrame(fallbackScreen: NSScreen) {
        let visible = (screen ?? fallbackScreen).visibleFrame
        let clamped = ToolbarPanel.clampedFrame(frame, within: visible, inset: 12)
        if clamped != frame {
            setFrame(clamped, display: true)
        }
    }

    nonisolated static func pillPanelFrame(size: NSSize, in visibleFrame: NSRect, topMargin: CGFloat = 18) -> NSRect {
        let x = round(visibleFrame.midX - size.width * 0.5)
        let y = round(visibleFrame.maxY - size.height - topMargin)
        let minX = visibleFrame.minX + 12
        let maxX = max(minX, visibleFrame.maxX - size.width - 12)
        let minY = visibleFrame.minY + 12
        let maxY = max(minY, visibleFrame.maxY - size.height - 12)
        return NSRect(
            x: min(max(x, minX), maxX),
            y: min(max(y, minY), maxY),
            width: size.width,
            height: size.height
        )
    }
}

private struct KeyboardCleaningHUDView: View {
    let onTurnOff: @MainActor () -> Void
    @Namespace private var glassNamespace

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.orange)

                    VStack(alignment: .leading, spacing: 0.5) {
                        Text("Keyboard Cleaning Mode")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        Text(KeyboardCleaningModeManager.hudStatusSubtitle)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: Capsule())
                .glassEffectID("cleaning-status", in: glassNamespace)

                Button {
                    onTurnOff()
                } label: {
                    Text("Turn Off")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .tint(.orange)
                .controlSize(.regular)
                .glassEffectID("cleaning-turn-off", in: glassNamespace)
            }
            .padding(8)
        }
    }
}

/// Manages Keyboard Cleaning Mode: disables all keyboard, modifier, and hardware media/function keys
/// while keeping mouse/trackpad active and presenting a one-click Liquid Glass unlock pill.
///
/// Safety invariants:
/// - Never persisted across app restarts (always starts `false`).
/// - Automatically disarms on app termination, manager deallocation, Accessibility revocation,
///   Carbon Secure Event Input assertion, unrecoverable system tap disablement, or holding `Esc` for 3 s.
/// - Works independently of `SessionState.isAppEnabled` ("Deactivate Tools").
@MainActor
@Observable
final class KeyboardCleaningModeManager {
    /// Raw CoreGraphics event type for `NX_SYSDEFINED` (hardware media, volume, brightness, keyboard backlight, eject).
    nonisolated static let systemDefinedEventRawValue: UInt32 = 14
    /// `NX_SUBTYPE_AUX_CONTROL_BUTTONS` — media/brightness/volume/keyboard-backlight/eject keys (excludes aux mouse buttons subtype 7).
    nonisolated static let auxControlButtonsSubtype: Int16 = 8
    /// Subtitle displayed in `KeyboardCleaningHUDPanel`, including the keyboard-only emergency unlock hint.
    nonisolated static let hudStatusSubtitle = "Keyboard disabled • Mouse & trackpad active • Hold Esc for 3 s to unlock"

    /// Event mask covering standard keyboard keys, modifier keys (`Fn`/Shift/Ctrl/Opt/Cmd/CapsLock),
    /// and hardware media/brightness/volume/function keys. Mouse and trackpad events are never masked.
    nonisolated static let interceptedEventMask: CGEventMask =
        (1 << CGEventType.keyDown.rawValue) |
        (1 << CGEventType.keyUp.rawValue) |
        (1 << CGEventType.flagsChanged.rawValue) |
        (1 << systemDefinedEventRawValue)

    private enum ErrorReason {
        case missingAccessibility
        case tapCreationFailed
        case permissionRevoked
        case secureInputActive
        case tapDisabledBySystem
    }

    private(set) var isActive: Bool = false
    private(set) var hasAccessibilityPermission: Bool = false
    private(set) var lastError: String?
    private(set) var hudPanel: KeyboardCleaningHUDPanel?
    private var lastErrorReason: ErrorReason?

    @ObservationIgnored var onActiveStateChanged: ((Bool) -> Void)?

    /// Injectable Carbon Secure Event Input probe (`IsSecureEventInputEnabled()` in production).
    @ObservationIgnored var secureInputChecker: @MainActor () -> Bool
    /// Injectable app activator used to blur external focused password fields before arming.
    @ObservationIgnored var appActivator: @MainActor () -> Void
    /// Injectable external frontmost app name lookup for actionable Secure Input refusal diagnostics.
    @ObservationIgnored var frontmostAppNameProvider: @MainActor () -> String?
    /// Injectable snapshot provider for keys/modifiers physically held down at activation time.
    @ObservationIgnored var keyboardSnapshotProvider: @MainActor () -> HeldKeyboardSnapshot

    private let accessibilityChecker: @MainActor () -> Bool
    private let accessibilityRequester: @MainActor () -> Void
    private let tapBuilder: @MainActor (KeyboardEventTapContext) -> KeyboardEventTapHandle?
    private let secureInputPollInterval: TimeInterval
    private let presentHUD: Bool

    private var activeTap: KeyboardEventTapHandle?
    private var localKeyMonitor: Any?
    private var secureInputMonitorTimer: Timer?
    private var appActiveObserver: NSObjectProtocol?
    private var workspaceAppObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    init(
        accessibilityChecker: @escaping @MainActor () -> Bool = { PermissionsManager.isAccessibilityTrustedForAllApps() },
        accessibilityRequester: @escaping @MainActor () -> Void = { PermissionsManager.requestAccessibilityTrustForAllApps() },
        secureInputChecker: @escaping @MainActor () -> Bool = { IsSecureEventInputEnabled() },
        appActivator: @escaping @MainActor () -> Void = { KeyboardCleaningModeManager.activateCurrentApplicationForCleaning() },
        frontmostAppNameProvider: @escaping @MainActor () -> String? = { KeyboardCleaningModeManager.currentExternalFrontmostAppName() },
        keyboardSnapshotProvider: @escaping @MainActor () -> HeldKeyboardSnapshot = { HeldKeyboardSnapshot.captureCurrentSessionState() },
        secureInputPollInterval: TimeInterval = 0.5,
        tapBuilder: @escaping @MainActor (KeyboardEventTapContext) -> KeyboardEventTapHandle? = { context in
            LiveKeyboardEventTap(context: context)
        },
        presentHUD: Bool = true,
        observeAppLifecycle: Bool = true
    ) {
        self.accessibilityChecker = accessibilityChecker
        self.accessibilityRequester = accessibilityRequester
        self.secureInputChecker = secureInputChecker
        self.appActivator = appActivator
        self.frontmostAppNameProvider = frontmostAppNameProvider
        self.keyboardSnapshotProvider = keyboardSnapshotProvider
        self.secureInputPollInterval = secureInputPollInterval
        self.tapBuilder = tapBuilder
        self.presentHUD = presentHUD
        self.hasAccessibilityPermission = accessibilityChecker()

        if observeAppLifecycle {
            appActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshPermissionStatus()
                    self?.pollSecureInputStatus()
                }
            }
            workspaceAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.pollSecureInputStatus()
                }
            }
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.repositionHUDIfNeeded()
                }
            }
        }
    }

    convenience init(
        accessibilityChecker: @escaping @MainActor () -> Bool,
        accessibilityRequester: @escaping @MainActor () -> Void,
        tapFactory: @escaping @MainActor () -> KeyboardEventTapHandle?,
        presentHUD: Bool = true,
        observeAppLifecycle: Bool = true
    ) {
        self.init(
            accessibilityChecker: accessibilityChecker,
            accessibilityRequester: accessibilityRequester,
            secureInputChecker: { false },
            appActivator: {},
            frontmostAppNameProvider: { nil },
            keyboardSnapshotProvider: { HeldKeyboardSnapshot() },
            tapBuilder: { _ in tapFactory() },
            presentHUD: presentHUD,
            observeAppLifecycle: observeAppLifecycle
        )
    }

    isolated deinit {
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
        }
        if let workspaceAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceAppObserver)
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        disable()
    }

    @MainActor
    private static func activateCurrentApplicationForCleaning() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp?.activate()
    }

    @MainActor
    private static func currentExternalFrontmostAppName() -> String? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        let trimmed = frontmost.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// Formats a clear diagnostic explaining why Keyboard Cleaning Mode cannot arm or had to disarm
    /// while macOS Carbon Secure Event Input is asserted (C4).
    nonisolated static func secureInputRefusalMessage(
        frontmostAppName: String?,
        whileActive: Bool = false
    ) -> String {
        let trimmedApp = frontmostAppName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let appSuffix: String
        if let trimmedApp, !trimmedApp.isEmpty {
            appSuffix = " in \(trimmedApp)"
        } else {
            appSuffix = ""
        }

        if whileActive {
            return "Keyboard Cleaning Mode turned off because Secure Input became active\(appSuffix) (macOS bypasses keyboard blocking while a password field or Secure Keyboard Entry is active)."
        } else {
            return "Cannot enable Keyboard Cleaning Mode while Secure Input is active\(appSuffix) (for example, a focused password field or Secure Keyboard Entry). Leave any password field or turn off Secure Keyboard Entry and try again."
        }
    }

    /// Extracts the `NX_SYSDEFINED` subtype inside an explicit `autoreleasepool` so `CFRunLoop`
    /// tap callbacks do not accumulate autoreleased `NSEvent` wrappers on auxiliary mouse clicks (L7).
    nonisolated static func systemDefinedSubtype(for event: CGEvent) -> Int16? {
        autoreleasepool {
            NSEvent(cgEvent: event)?.subtype.rawValue
        }
    }

    /// Pure category-level event filter for stateless unit tests.
    nonisolated static func shouldSwallowEvent(
        type: CGEventType,
        systemDefinedSubtype: Int16?
    ) -> Bool {
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            return true
        default:
            if type.rawValue == systemDefinedEventRawValue {
                return systemDefinedSubtype == auxControlButtonsSubtype
            }
            return false
        }
    }

    /// Stateless convenience filter for a `CGEvent`, pooling any `NSEvent` conversion for `NX_SYSDEFINED`.
    nonisolated static func shouldSwallowEvent(type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            return true
        default:
            guard type.rawValue == systemDefinedEventRawValue else { return false }
            let subtype = systemDefinedSubtype(for: event)
            return shouldSwallowEvent(type: type, systemDefinedSubtype: subtype)
        }
    }

    func refreshPermissionStatus() {
        let trusted = accessibilityChecker()
        if hasAccessibilityPermission != trusted {
            hasAccessibilityPermission = trusted
        }
        if trusted, lastErrorReason == .missingAccessibility {
            lastError = nil
            lastErrorReason = nil
        }
        if isActive && !trusted {
            disable()
            lastError = "Accessibility permission was revoked; Keyboard Cleaning Mode turned off."
            lastErrorReason = .permissionRevoked
        }
    }

    /// Checks whether Carbon Secure Event Input has become asserted (or the event tap was disabled)
    /// while Keyboard Cleaning Mode is active, immediately disarming so the HUD never falsely claims
    /// the keyboard is disabled.
    func pollSecureInputStatus() {
        guard isActive else { return }

        if secureInputChecker() {
            let appName = frontmostAppNameProvider()
            disable()
            lastError = Self.secureInputRefusalMessage(frontmostAppName: appName, whileActive: true)
            lastErrorReason = .secureInputActive
            DiagnosticLogger.shared.log(
                "utilities",
                "keyboardCleaningDisabledBySecureInput",
                details: "app=\(appName ?? "unknown")"
            )
            return
        }

        if let tap = activeTap, !tap.isTapEnabled {
            handleUnrecoverableTapDisable()
        }
    }

    func handleEmergencyEscapeUnlock() {
        guard isActive else { return }
        DiagnosticLogger.shared.log("utilities", "keyboardCleaningEmergencyUnlock", details: "trigger=holdEscape3s")
        disable()
    }

    func handleUnrecoverableTapDisable() {
        guard isActive else { return }
        disable()
        lastError = "Keyboard Cleaning Mode turned off because macOS disabled the keyboard event tap."
        lastErrorReason = .tapDisabledBySystem
        DiagnosticLogger.shared.log("utilities", "keyboardCleaningDisabledBySystemTap")
    }

    func requestAccessibilityAccess() {
        accessibilityRequester()
        refreshPermissionStatus()
    }

    func openAccessibilitySettings() {
        requestAccessibilityAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @discardableResult
    func enable(promptIfNeeded: Bool = true) -> Bool {
        if isActive {
            pollSecureInputStatus()
            guard isActive else { return false }
            if presentHUD {
                showHUD()
            }
            return true
        }

        refreshPermissionStatus()
        guard hasAccessibilityPermission else {
            lastError = "Accessibility permission is required to disable the keyboard."
            lastErrorReason = .missingAccessibility
            DiagnosticLogger.shared.log("utilities", "keyboardCleaningDenied", details: "reason=noAccessibility")
            if promptIfNeeded {
                requestAccessibilityAccess()
            }
            return false
        }

        // C4: Activate ScreenScribble first to blur external focused password fields, then verify
        // Carbon Secure Event Input is not still asserted (e.g. Terminal Secure Keyboard Entry).
        let preActivationFrontmostApp = frontmostAppNameProvider()
        appActivator()
        if secureInputChecker() {
            let culpritApp = frontmostAppNameProvider() ?? preActivationFrontmostApp
            lastError = Self.secureInputRefusalMessage(frontmostAppName: culpritApp, whileActive: false)
            lastErrorReason = .secureInputActive
            DiagnosticLogger.shared.log(
                "utilities",
                "keyboardCleaningDenied",
                details: "reason=secureInput app=\(culpritApp ?? "unknown")"
            )
            return false
        }

        let heldSnapshot = keyboardSnapshotProvider()
        let tapContext = KeyboardEventTapContext(
            initialFilter: KeyboardCleaningEventFilter(snapshot: heldSnapshot),
            onEmergencyUnlock: { [weak self] in
                self?.handleEmergencyEscapeUnlock()
            },
            onTapDisabledUnrecoverably: { [weak self] in
                self?.handleUnrecoverableTapDisable()
            }
        )

        guard let tap = tapBuilder(tapContext) else {
            lastError = "Unable to lock keyboard. Grant or reset Accessibility permission in Settings → Permissions."
            lastErrorReason = .tapCreationFailed
            DiagnosticLogger.shared.log("utilities", "keyboardCleaningDenied", details: "reason=tapCreateFailed")
            if promptIfNeeded {
                requestAccessibilityAccess()
            }
            return false
        }

        activeTap = tap
        installLocalKeySwallowMonitor(snapshot: heldSnapshot)
        startSecureInputMonitor()
        lastError = nil
        lastErrorReason = nil
        isActive = true
        onActiveStateChanged?(true)
        if presentHUD {
            showHUD()
        }
        DiagnosticLogger.shared.log("utilities", "keyboardCleaningEnabled")
        return true
    }

    func disable() {
        stopSecureInputMonitor()
        if let tap = activeTap {
            tap.invalidate()
            activeTap = nil
        }
        removeLocalKeySwallowMonitor()
        hideHUD()

        guard isActive else { return }
        isActive = false
        onActiveStateChanged?(false)
        DiagnosticLogger.shared.log("utilities", "keyboardCleaningDisabled")
    }

    func setEnabled(_ enabled: Bool, promptIfNeeded: Bool = true) {
        if enabled {
            _ = enable(promptIfNeeded: promptIfNeeded)
        } else {
            disable()
        }
    }

    func toggle(promptIfNeeded: Bool = true) {
        setEnabled(!isActive, promptIfNeeded: promptIfNeeded)
    }

    func excludedWindowNumbers() -> Set<CGWindowID> {
        guard let num = hudPanel?.windowNumber, num > 0 else { return [] }
        return [CGWindowID(num)]
    }

    // MARK: - Active Secure Input Monitor

    private func startSecureInputMonitor() {
        stopSecureInputMonitor()
        guard secureInputPollInterval > 0 else { return }
        let timer = Timer(timeInterval: secureInputPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollSecureInputStatus()
            }
        }
        timer.tolerance = min(0.1, secureInputPollInterval * 0.2)
        RunLoop.main.add(timer, forMode: .common)
        secureInputMonitorTimer = timer
    }

    private func stopSecureInputMonitor() {
        secureInputMonitorTimer?.invalidate()
        secureInputMonitorTimer = nil
    }

    // MARK: - Defense-in-Depth Local Monitor

    private func installLocalKeySwallowMonitor(snapshot: HeldKeyboardSnapshot) {
        removeLocalKeySwallowMonitor()
        var remainingPreHeldKeys = snapshot.heldKeyCodes
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged, .systemDefined]
        ) { event in
            switch event.type {
            case .systemDefined:
                return event.subtype.rawValue == Self.auxControlButtonsSubtype ? nil : event
            case .keyUp:
                if remainingPreHeldKeys.remove(event.keyCode) != nil {
                    return event
                }
                return nil
            case .flagsChanged:
                if event.keyCode == KeyboardCleaningEventFilter.capsLockKeyCode {
                    return nil
                }
                let heldMask: NSEvent.ModifierFlags = [.shift, .control, .option, .command, .function]
                if event.modifierFlags.intersection(heldMask).isEmpty {
                    return event
                }
                return nil
            default:
                return nil
            }
        }
    }

    private func removeLocalKeySwallowMonitor() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    // MARK: - Floating Pill HUD

    private func showHUD() {
        let panel: KeyboardCleaningHUDPanel
        if let existing = hudPanel {
            panel = existing
        } else {
            let created = KeyboardCleaningHUDPanel { [weak self] in
                self?.disable()
            }
            hudPanel = created
            panel = created
        }

        panel.sharingType = .none
        if let targetScreen = resolveTargetScreen() {
            panel.positionAtTopCenter(of: targetScreen)
        }
        panel.orderFrontRegardless()
    }

    private func hideHUD() {
        guard let panel = hudPanel else { return }
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
        hudPanel = nil
    }

    private func repositionHUDIfNeeded() {
        guard isActive, let panel = hudPanel, let fallback = resolveTargetScreen() else { return }
        panel.clampToVisibleFrame(fallbackScreen: fallback)
    }

    private func resolveTargetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let underMouse = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return underMouse
        }
        return NSScreen.main ?? NSScreen.screens.first
    }
}
