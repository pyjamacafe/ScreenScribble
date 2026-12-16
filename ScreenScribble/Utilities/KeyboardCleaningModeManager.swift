import AppKit
import CoreGraphics
import Foundation
import Observation
import SwiftUI

/// Lifecycle handle for an active global keyboard event tap, abstracted for deterministic unit testing.
@MainActor
protocol KeyboardEventTapHandle: AnyObject {
    func invalidate()
}

/// Active session-level `CGEventTap` that swallows all keyboard, modifier, and hardware media/function
/// key events while leaving mouse and trackpad input untouched.
@MainActor
final class LiveKeyboardEventTap: KeyboardEventTapHandle {
    private final class TapBox: @unchecked Sendable {
        var tapPort: CFMachPort?
        var isActive: Bool = true
    }

    private let box = TapBox()
    private var tapPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    init?() {
        let userInfo = Unmanaged.passUnretained(box).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let userInfo {
                    let tapBox = Unmanaged<TapBox>.fromOpaque(userInfo).takeUnretainedValue()
                    if tapBox.isActive, let port = tapBox.tapPort {
                        CGEvent.tapEnable(tap: port, enable: true)
                    }
                }
                return Unmanaged.passUnretained(event)
            }

            if KeyboardCleaningModeManager.shouldSwallowEvent(type: type, event: event) {
                return nil
            }
            return Unmanaged.passUnretained(event)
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
    nonisolated static let panelLevel = NSWindow.Level(rawValue: CanvasPanel.floatingOverlayLevel.rawValue + 1)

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

                        Text("Keyboard disabled • Mouse & trackpad active")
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
/// - Automatically disarms on app termination, manager deallocation, or Accessibility revocation.
/// - Works independently of `SessionState.isAppEnabled` ("Deactivate Tools").
@MainActor
@Observable
final class KeyboardCleaningModeManager {
    /// Raw CoreGraphics event type for `NX_SYSDEFINED` (hardware media, volume, brightness, keyboard backlight, eject).
    nonisolated static let systemDefinedEventRawValue: UInt32 = 14
    /// `NX_SUBTYPE_AUX_CONTROL_BUTTONS` — media/brightness/volume/keyboard-backlight/eject keys (excludes aux mouse buttons subtype 7).
    nonisolated static let auxControlButtonsSubtype: Int16 = 8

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
    }

    private(set) var isActive: Bool = false
    private(set) var hasAccessibilityPermission: Bool = false
    private(set) var lastError: String?
    private(set) var hudPanel: KeyboardCleaningHUDPanel?
    private var lastErrorReason: ErrorReason?

    @ObservationIgnored var onActiveStateChanged: ((Bool) -> Void)?

    private let accessibilityChecker: @MainActor () -> Bool
    private let accessibilityRequester: @MainActor () -> Void
    private let tapFactory: @MainActor () -> KeyboardEventTapHandle?
    private let presentHUD: Bool

    private var activeTap: KeyboardEventTapHandle?
    private var localKeyMonitor: Any?
    private var appActiveObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    init(
        accessibilityChecker: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() },
        accessibilityRequester: @escaping @MainActor () -> Void = {
            PermissionsManager.activateAppForPermissionPrompt()
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        },
        tapFactory: @escaping @MainActor () -> KeyboardEventTapHandle? = { LiveKeyboardEventTap() },
        presentHUD: Bool = true,
        observeAppLifecycle: Bool = true
    ) {
        self.accessibilityChecker = accessibilityChecker
        self.accessibilityRequester = accessibilityRequester
        self.tapFactory = tapFactory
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

    isolated deinit {
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        disable()
    }

    /// Pure event filter for the `CGEventTap` callback (tested directly by unit tests).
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

    /// Runtime filter invoked by the live `CGEventTap` callback.
    /// Avoids AppKit allocations for standard `.keyDown`/`.keyUp`/`.flagsChanged` events.
    nonisolated static func shouldSwallowEvent(type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            return true
        default:
            guard type.rawValue == systemDefinedEventRawValue else { return false }
            let subtype = NSEvent(cgEvent: event)?.subtype.rawValue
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

        guard let tap = tapFactory() else {
            lastError = "Unable to lock keyboard. Grant or reset Accessibility permission in Settings → Permissions."
            lastErrorReason = .tapCreationFailed
            DiagnosticLogger.shared.log("utilities", "keyboardCleaningDenied", details: "reason=tapCreateFailed")
            if promptIfNeeded {
                requestAccessibilityAccess()
            }
            return false
        }

        activeTap = tap
        installLocalKeySwallowMonitor()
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

    // MARK: - Defense-in-Depth Local Monitor

    private func installLocalKeySwallowMonitor() {
        removeLocalKeySwallowMonitor()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged, .systemDefined]
        ) { event in
            if event.type == .systemDefined {
                return event.subtype.rawValue == Self.auxControlButtonsSubtype ? nil : event
            }
            return nil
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
