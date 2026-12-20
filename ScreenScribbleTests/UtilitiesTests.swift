import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Testing
@testable import ScreenScribble

@MainActor
private final class MockKeyboardEventTap: KeyboardEventTapHandle {
    private(set) var invalidateCount = 0
    var isTapEnabled: Bool = true
    var context: KeyboardEventTapContext?
    private var filter: KeyboardCleaningEventFilter

    init(context: KeyboardEventTapContext? = nil) {
        self.context = context
        self.filter = context?.initialFilter ?? KeyboardCleaningEventFilter()
    }

    func invalidate() {
        invalidateCount += 1
        isTapEnabled = false
    }

    func simulateEvent(
        type: CGEventType,
        keyCode: UInt16 = 0,
        flags: CGEventFlags = [],
        isAutoRepeat: Bool = false,
        timestampSeconds: TimeInterval = 0,
        systemDefinedSubtype: Int16? = nil
    ) -> KeyboardCleaningEventFilter.Decision {
        let decision = filter.evaluate(
            type: type,
            keyCode: keyCode,
            flags: flags,
            isAutoRepeat: isAutoRepeat,
            timestampSeconds: timestampSeconds,
            systemDefinedSubtype: systemDefinedSubtype
        )
        if decision == .swallowAndUnlock {
            isTapEnabled = false
            context?.onEmergencyUnlock()
        }
        return decision
    }
}

struct UtilitiesTests {
    @Test func `event mask and filter block keyboard, modifier, and media keys but never mouse or trackpad`() {
        let mask = KeyboardCleaningModeManager.interceptedEventMask

        // Blocked event types in mask
        #expect((mask & (1 << CGEventType.keyDown.rawValue)) != 0)
        #expect((mask & (1 << CGEventType.keyUp.rawValue)) != 0)
        #expect((mask & (1 << CGEventType.flagsChanged.rawValue)) != 0)
        #expect((mask & (1 << KeyboardCleaningModeManager.systemDefinedEventRawValue)) != 0)

        // Mouse & trackpad events are never masked
        #expect((mask & (1 << CGEventType.leftMouseDown.rawValue)) == 0)
        #expect((mask & (1 << CGEventType.leftMouseUp.rawValue)) == 0)
        #expect((mask & (1 << CGEventType.rightMouseDown.rawValue)) == 0)
        #expect((mask & (1 << CGEventType.mouseMoved.rawValue)) == 0)
        #expect((mask & (1 << CGEventType.scrollWheel.rawValue)) == 0)

        // Filter swallows keyDown, keyUp, flagsChanged, and media/brightness/volume keys (subtype 8)
        #expect(KeyboardCleaningModeManager.shouldSwallowEvent(type: .keyDown, systemDefinedSubtype: nil) == true)
        #expect(KeyboardCleaningModeManager.shouldSwallowEvent(type: .keyUp, systemDefinedSubtype: nil) == true)
        #expect(KeyboardCleaningModeManager.shouldSwallowEvent(type: .flagsChanged, systemDefinedSubtype: nil) == true)

        let sysDefined = CGEventType(rawValue: KeyboardCleaningModeManager.systemDefinedEventRawValue)!
        #expect(
            KeyboardCleaningModeManager.shouldSwallowEvent(
                type: sysDefined,
                systemDefinedSubtype: KeyboardCleaningModeManager.auxControlButtonsSubtype
            ) == true
        )
        // Aux mouse/trackpad buttons (subtype 7) and non-keyboard events pass through untouched
        #expect(KeyboardCleaningModeManager.shouldSwallowEvent(type: sysDefined, systemDefinedSubtype: 7) == false)
        #expect(KeyboardCleaningModeManager.shouldSwallowEvent(type: sysDefined, systemDefinedSubtype: nil) == false)
        #expect(KeyboardCleaningModeManager.shouldSwallowEvent(type: .leftMouseDown, systemDefinedSubtype: nil) == false)
        #expect(KeyboardCleaningModeManager.shouldSwallowEvent(type: .mouseMoved, systemDefinedSubtype: nil) == false)
    }

    @Test func `HUD pill frame positions cleanly at top-center and clamps within visible screen bounds`() {
        let visible = NSRect(x: 0, y: 40, width: 1440, height: 835)
        let size = NSSize(width: 340, height: 58)
        let frame = KeyboardCleaningHUDPanel.pillPanelFrame(size: size, in: visible)

        #expect(frame.width == 340)
        #expect(frame.height == 58)
        #expect(frame.midX == visible.midX)
        #expect(frame.maxY == visible.maxY - 18)
        #expect(visible.contains(frame))
    }

    @MainActor
    @Test func `KeyboardCleaningModeManager enforces Accessibility permission, tap failure, revocation, and deinit safety`() throws {
        @MainActor
        final class Harness {
            var trusted = false
            var promptCalls = 0
            var shouldCreateTap = false
            var createdTaps: [MockKeyboardEventTap] = []
            var activeCallbacks: [Bool] = []
        }

        let harness = Harness()

        var manager: KeyboardCleaningModeManager? = KeyboardCleaningModeManager(
            accessibilityChecker: { harness.trusted },
            accessibilityRequester: { harness.promptCalls += 1 },
            tapFactory: {
                guard harness.shouldCreateTap else { return nil }
                let tap = MockKeyboardEventTap()
                harness.createdTaps.append(tap)
                return tap
            },
            presentHUD: true,
            observeAppLifecycle: false
        )
        manager?.onActiveStateChanged = { harness.activeCallbacks.append($0) }

        #expect(manager?.isActive == false)
        #expect(manager?.hasAccessibilityPermission == false)

        // 1. Denied without Accessibility permission
        #expect(manager?.enable(promptIfNeeded: true) == false)
        #expect(manager?.isActive == false)
        #expect(harness.promptCalls == 1)
        #expect(harness.createdTaps.isEmpty)
        #expect(manager?.lastError?.contains("Accessibility") == true)

        // 2. Trusted but tapCreate returns nil (e.g. stale ad-hoc TCC entry)
        harness.trusted = true
        #expect(manager?.enable(promptIfNeeded: true) == false)
        #expect(manager?.isActive == false)
        #expect(harness.promptCalls == 2)
        #expect(manager?.lastError != nil)

        // 3. Trusted + tap succeeds: activates, shows clickable capture-excluded HUD pill, notifies callback
        harness.shouldCreateTap = true
        #expect(manager?.enable(promptIfNeeded: true) == true)
        #expect(manager?.isActive == true)
        #expect(manager?.lastError == nil)
        #expect(harness.createdTaps.count == 1)
        #expect(harness.activeCallbacks == [true])
        let panel = try #require(manager?.hudPanel)
        #expect(panel.ignoresMouseEvents == false)
        #expect(panel.sharingType == NSWindow.SharingType.none)
        #expect(panel.canBecomeKey == false)

        // 4. Revoking Accessibility auto-disarms cleanly
        harness.trusted = false
        manager?.refreshPermissionStatus()
        #expect(manager?.isActive == false)
        #expect(harness.createdTaps[0].invalidateCount == 1)
        #expect(manager?.hudPanel == nil)
        #expect(harness.activeCallbacks == [true, false])

        // 5. Re-enabling and releasing manager invalidates tap automatically in deinit
        harness.trusted = true
        #expect(manager?.enable(promptIfNeeded: false) == true)
        #expect(harness.createdTaps.count == 2)
        let secondTap = harness.createdTaps[1]
        manager = nil
        #expect(secondTap.invalidateCount == 1)
    }

    @MainActor
    @Test func `Utilities menu stays available when Tools are deactivated, isolates hotkey suspension, and disarms on termination`() async throws {
        let suiteName = "com.screenscribble.tests.utilities.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var createdTaps: [MockKeyboardEventTap] = []
        let cleaningManager = KeyboardCleaningModeManager(
            accessibilityChecker: { true },
            accessibilityRequester: {},
            tapFactory: {
                let tap = MockKeyboardEventTap()
                createdTaps.append(tap)
                return tap
            },
            presentHUD: true,
            observeAppLifecycle: false
        )

        let state = SessionState(defaults: defaults)
        let controller = AppController(state: state, keyboardCleaningManager: cleaningManager)
        let wm = controller.windowManager
        let statusBar = try #require(controller.statusBarMenuController)

        // Utilities Settings tab is present with valid SF Symbol
        #expect(SettingsView.SettingsTab.allCases.contains(.utilities))
        #expect(SettingsView.SettingsTab.utilities.title == "Utilities")
        #expect(NSImage(systemSymbolName: SettingsView.SettingsTab.utilities.symbolName, accessibilityDescription: nil) != nil)

        // Deactivate Tools — Utilities submenu must remain enabled and usable!
        controller.setAppEnabled(false)
        #expect(state.isAppEnabled == false)

        let menu = NSMenu()
        statusBar.rebuildMenu(menu)
        let utilitiesItem = try #require(menu.items.first(where: { $0.title == "Utilities" }))
        #expect(utilitiesItem.isEnabled == true)
        #expect(utilitiesItem.image != nil)
        let submenu = try #require(utilitiesItem.submenu)
        let toggleItem = try #require(submenu.items.first(where: { $0.title == "Keyboard Cleaning Mode" }))
        #expect(toggleItem.isEnabled == true)
        #expect(toggleItem.state == .off)

        // Re-enable Tools and turn ON Keyboard Cleaning Mode
        controller.setAppEnabled(true)
        #expect(wm.registeredGlobalHotkeyIDs.contains(OverlayWindowManager.HotkeyID.toggleAppEnabled))
        #expect(cleaningManager.enable(promptIfNeeded: false) == true)
        #expect(wm.registeredGlobalHotkeyIDs.isEmpty)

        // Interleaving shortcut recorder suspension must not re-enable hotkeys while cleaning mode is active
        state.onSuspendGlobalHotkeys?(true)
        state.onSuspendGlobalHotkeys?(false)
        #expect(wm.registeredGlobalHotkeyIDs.isEmpty)

        // Deactivating Tools while Keyboard Cleaning Mode is ON keeps Keyboard Cleaning Mode active
        controller.setAppEnabled(false)
        #expect(cleaningManager.isActive == true)

        statusBar.rebuildMenu(menu)
        let lockedUtilitiesItem = try #require(menu.items.first(where: { $0.title == "Utilities (Keyboard Locked)" }))
        #expect(lockedUtilitiesItem.isEnabled == true)
        let lockedToggle = try #require(lockedUtilitiesItem.submenu?.items.first(where: { $0.title == "Keyboard Cleaning Mode" }))
        #expect(lockedToggle.state == .on)

        // HUD pill is excluded from screen recordings
        let excluded = wm.recordingExcludedWindowNumbers().union(cleaningManager.excludedWindowNumbers())
        let pillWindowNum = try #require(cleaningManager.hudPanel?.windowNumber)
        #expect(excluded.contains(CGWindowID(pillWindowNum)))

        // Turning OFF Keyboard Cleaning Mode restores master hotkey cleanly
        cleaningManager.disable()
        #expect(wm.registeredGlobalHotkeyIDs == [OverlayWindowManager.HotkeyID.toggleAppEnabled])
        #expect(createdTaps.first?.invalidateCount == 1)

        // Termination preparation always disarms Keyboard Cleaning Mode
        #expect(cleaningManager.enable(promptIfNeeded: false) == true)
        #expect(cleaningManager.isActive == true)
        await controller.prepareForTermination()
        #expect(cleaningManager.isActive == false)
        #expect(createdTaps.last?.invalidateCount == 1)
    }

    // MARK: - C4 Regression Tests (Carbon Secure Event Input)

    @MainActor
    @Test func `C4 activates ScreenScribble to blur external password fields and refuses to arm if Secure Input remains asserted`() throws {
        @MainActor
        final class SecureInputHarness {
            var externalPasswordFieldFocused = true
            var persistentSecureKeyboardEntry = true
            var activationCount = 0
            var frontmostAppName: String? = "Terminal"
            var createdTaps: [MockKeyboardEventTap] = []
        }

        let harness = SecureInputHarness()
        let manager = KeyboardCleaningModeManager(
            accessibilityChecker: { true },
            accessibilityRequester: {},
            secureInputChecker: {
                harness.externalPasswordFieldFocused || harness.persistentSecureKeyboardEntry
            },
            appActivator: {
                harness.activationCount += 1
                // Activating ScreenScribble blurs focused password fields in external apps,
                // but does NOT clear background persistent Secure Keyboard Entry (e.g. Terminal).
                harness.externalPasswordFieldFocused = false
            },
            frontmostAppNameProvider: { harness.frontmostAppName },
            keyboardSnapshotProvider: { HeldKeyboardSnapshot() },
            secureInputPollInterval: 0,
            tapBuilder: { context in
                let tap = MockKeyboardEventTap(context: context)
                harness.createdTaps.append(tap)
                return tap
            },
            presentHUD: true,
            observeAppLifecycle: false
        )

        // 1. Refuses to enable when Secure Input stays asserted after activation (e.g. Terminal Secure Keyboard Entry)
        #expect(manager.enable(promptIfNeeded: false) == false)
        #expect(harness.activationCount == 1)
        #expect(manager.isActive == false)
        #expect(manager.hudPanel == nil)
        #expect(harness.createdTaps.isEmpty)
        let refusalError = try #require(manager.lastError)
        #expect(refusalError.contains("Secure Input"))
        #expect(refusalError.contains("Terminal"))

        // 2. When only an external password field was asserting Secure Input, app activation blurs it and arming succeeds
        harness.externalPasswordFieldFocused = true
        harness.persistentSecureKeyboardEntry = false
        harness.frontmostAppName = "Safari"
        #expect(manager.enable(promptIfNeeded: false) == true)
        #expect(harness.activationCount == 2)
        #expect(harness.externalPasswordFieldFocused == false)
        #expect(manager.isActive == true)
        #expect(manager.lastError == nil)
        #expect(manager.hudPanel != nil)
        #expect(harness.createdTaps.count == 1)

        manager.disable()
    }

    @MainActor
    @Test func `C4 active Secure Input monitor disarms mode and hides HUD when Secure Input becomes asserted while active`() async throws {
        @MainActor
        final class MonitorHarness {
            var secureInputAsserted = false
            var frontmostApp: String? = "1Password"
            var createdTaps: [MockKeyboardEventTap] = []
            var activeTransitions: [Bool] = []
        }

        let harness = MonitorHarness()

        let manager = KeyboardCleaningModeManager(
            accessibilityChecker: { true },
            accessibilityRequester: {},
            secureInputChecker: { harness.secureInputAsserted },
            appActivator: {},
            frontmostAppNameProvider: { harness.frontmostApp },
            keyboardSnapshotProvider: { HeldKeyboardSnapshot() },
            secureInputPollInterval: 0.025,
            tapBuilder: { context in
                let tap = MockKeyboardEventTap(context: context)
                harness.createdTaps.append(tap)
                return tap
            },
            presentHUD: true,
            observeAppLifecycle: false
        )
        manager.onActiveStateChanged = { harness.activeTransitions.append($0) }

        #expect(manager.enable(promptIfNeeded: false) == true)
        #expect(manager.isActive == true)
        #expect(manager.hudPanel != nil)
        #expect(harness.activeTransitions == [true])

        // Simulate Secure Input becoming asserted while cleaning mode is active (via injectable probe property too)
        harness.secureInputAsserted = true
        manager.secureInputChecker = { harness.secureInputAsserted }

        for _ in 0..<40 where manager.isActive {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(manager.isActive == false)
        #expect(manager.hudPanel == nil)
        #expect(harness.createdTaps.first?.invalidateCount == 1)
        #expect(harness.activeTransitions == [true, false])
        let activeError = try #require(manager.lastError)
        #expect(activeError.contains("Secure Input"))
        #expect(activeError.contains("1Password"))

        // Also verify deterministic synchronous poll path when frontmost app name is unavailable
        harness.secureInputAsserted = false
        harness.frontmostApp = nil
        #expect(manager.enable(promptIfNeeded: false) == true)
        #expect(manager.isActive == true)
        harness.secureInputAsserted = true
        manager.pollSecureInputStatus()
        #expect(manager.isActive == false)
        #expect(manager.hudPanel == nil)
        #expect(manager.lastError?.contains("Secure Input") == true)
    }

    // MARK: - H15 Regression Tests (Pre-Held Modifiers/Keys & 3s Esc Emergency Unlock)

    @Test func `H15 passes keyUp and modifier-clearing flagsChanged for keys held at activation without leaking newly wiped modifiers`() {
        let kKey = UInt16(kVK_ANSI_K)
        let spaceKey = UInt16(kVK_Space)
        let controlKey = UInt16(kVK_Control)
        let commandKey = UInt16(kVK_Command)
        let shiftKey = UInt16(kVK_Shift)
        let capsLockKey = UInt16(kVK_CapsLock)

        var filter = KeyboardCleaningEventFilter(
            preHeldKeyCodes: [kKey, spaceKey],
            initialModifierFlags: [.maskControl, .maskCommand]
        )

        // Pre-held key: auto-repeat keyDown is swallowed, initial release keyUp passes once, later wipe keyDown/keyUp are swallowed
        #expect(filter.evaluate(type: .keyDown, keyCode: kKey, isAutoRepeat: true, timestampSeconds: 0.1) == .swallow)
        #expect(filter.evaluate(type: .keyUp, keyCode: kKey, timestampSeconds: 0.15) == .pass())
        #expect(filter.evaluate(type: .keyDown, keyCode: kKey, isAutoRepeat: false, timestampSeconds: 1.0) == .swallow)
        #expect(filter.evaluate(type: .keyUp, keyCode: kKey, timestampSeconds: 1.1) == .swallow)

        // Non-pre-held regular key is swallowed on both keyDown and keyUp
        let aKey = UInt16(kVK_ANSI_A)
        #expect(filter.evaluate(type: .keyDown, keyCode: aKey, timestampSeconds: 1.2) == .swallow)
        #expect(filter.evaluate(type: .keyUp, keyCode: aKey, timestampSeconds: 1.3) == .swallow)

        // Pre-held Control released while pre-held Command is still held -> passes cleanly
        #expect(
            filter.evaluate(type: .flagsChanged, keyCode: controlKey, flags: [.maskCommand], timestampSeconds: 1.4)
                == .pass(sanitizedFlags: nil)
        )

        // Cloth presses Shift while pre-held Command is still held -> swallowed so Shift never leaks
        #expect(
            filter.evaluate(type: .flagsChanged, keyCode: shiftKey, flags: [.maskCommand, .maskShift], timestampSeconds: 1.5)
                == .swallow
        )

        // Pre-held Command released while cloth still depresses Shift -> passes with unexposed Shift stripped!
        #expect(
            filter.evaluate(type: .flagsChanged, keyCode: commandKey, flags: [.maskShift], timestampSeconds: 1.6)
                == .pass(sanitizedFlags: [])
        )

        // Cloth finally lifts Shift (all held modifier bits cleared) -> modifier-clearing flagsChanged passes
        #expect(
            filter.evaluate(type: .flagsChanged, keyCode: shiftKey, flags: [], timestampSeconds: 1.7)
                == .pass(sanitizedFlags: nil)
        )

        // Subsequent modifier press during cleaning is swallowed, and Caps Lock toggle is always swallowed
        #expect(
            filter.evaluate(type: .flagsChanged, keyCode: controlKey, flags: [.maskControl], timestampSeconds: 2.0)
                == .swallow
        )
        #expect(
            filter.evaluate(type: .flagsChanged, keyCode: capsLockKey, flags: [.maskAlphaShift], timestampSeconds: 2.1)
                == .swallow
        )
        #expect(
            filter.evaluate(type: .flagsChanged, keyCode: capsLockKey, flags: [], timestampSeconds: 2.2)
                == .swallow
        )

        // Remaining pre-held Space keyUp still passes once when finally released
        #expect(filter.evaluate(type: .keyUp, keyCode: spaceKey, timestampSeconds: 2.5) == .pass())
        #expect(filter.evaluate(type: .keyUp, keyCode: spaceKey, timestampSeconds: 2.6) == .swallow)
    }

    @MainActor
    @Test func `H15 holding Esc continuously for 3 seconds unlocks cleaning mode while brief taps or multi-key wipes do not`() throws {
        #expect(KeyboardCleaningModeManager.hudStatusSubtitle.contains("Hold Esc for 3 s to unlock"))

        let esc = UInt16(kVK_Escape)
        let fKey = UInt16(kVK_ANSI_F)
        let sysDefined = CGEventType(rawValue: KeyboardCleaningModeManager.systemDefinedEventRawValue)!

        var activeTap: MockKeyboardEventTap?
        var activeTransitions: [Bool] = []

        let manager = KeyboardCleaningModeManager(
            accessibilityChecker: { true },
            accessibilityRequester: {},
            secureInputChecker: { false },
            appActivator: {},
            frontmostAppNameProvider: { nil },
            keyboardSnapshotProvider: {
                HeldKeyboardSnapshot(heldKeyCodes: [fKey], modifierFlags: [.maskControl])
            },
            secureInputPollInterval: 0,
            tapBuilder: { context in
                let tap = MockKeyboardEventTap(context: context)
                activeTap = tap
                return tap
            },
            presentHUD: true,
            observeAppLifecycle: false
        )
        manager.onActiveStateChanged = { activeTransitions.append($0) }

        #expect(manager.enable(promptIfNeeded: false) == true)
        #expect(manager.isActive == true)
        #expect(manager.hudPanel != nil)
        let tap = try #require(activeTap)

        // Snapshot from manager flowed into tap filter: pre-held F keyUp and Control release pass
        #expect(tap.simulateEvent(type: .keyUp, keyCode: fKey, timestampSeconds: 0.1) == .pass())
        #expect(tap.simulateEvent(type: .flagsChanged, keyCode: UInt16(kVK_Control), flags: [], timestampSeconds: 0.2) == .pass())

        // 1. Brief Esc tap (0.3 s) followed by another Esc press > 3 s later does NOT unlock
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: false, timestampSeconds: 1.0) == .swallow)
        #expect(tap.simulateEvent(type: .keyUp, keyCode: esc, timestampSeconds: 1.3) == .swallow)
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: false, timestampSeconds: 5.0) == .swallow)
        #expect(tap.simulateEvent(type: .keyUp, keyCode: esc, timestampSeconds: 5.2) == .swallow)
        #expect(manager.isActive == true)

        // 2. Holding Esc for 2.8 s (< 3.0 s) then releasing does NOT unlock
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: false, timestampSeconds: 10.0) == .swallow)
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: true, timestampSeconds: 11.5) == .swallow)
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: true, timestampSeconds: 12.8) == .swallow)
        #expect(tap.simulateEvent(type: .keyUp, keyCode: esc, timestampSeconds: 12.85) == .swallow)
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: true, timestampSeconds: 13.5) == .swallow)
        #expect(manager.isActive == true)

        // 3. Cloth wipe hitting Esc and then brushing an adjacent key / media key cancels the 3 s hold
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: false, timestampSeconds: 20.0) == .swallow)
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: true, timestampSeconds: 21.0) == .swallow)
        #expect(
            tap.simulateEvent(
                type: sysDefined,
                timestampSeconds: 21.4,
                systemDefinedSubtype: KeyboardCleaningModeManager.auxControlButtonsSubtype
            ) == .swallow
        )
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: true, timestampSeconds: 23.5) == .swallow)
        #expect(manager.isActive == true)

        // 4. Holding Esc continuously for >= 3.0 s swallows the unlocking event and disarms cleaning mode
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: false, timestampSeconds: 30.0) == .swallow)
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: true, timestampSeconds: 31.2) == .swallow)
        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: true, timestampSeconds: 32.95) == .swallow)
        #expect(manager.isActive == true)

        #expect(tap.simulateEvent(type: .keyDown, keyCode: esc, isAutoRepeat: true, timestampSeconds: 33.0) == .swallowAndUnlock)
        #expect(manager.isActive == false)
        #expect(manager.hudPanel == nil)
        #expect(manager.lastError == nil)
        #expect(tap.invalidateCount == 1)
        #expect(activeTransitions == [true, false])
    }

    @MainActor
    @Test func `H15 unrecoverable system tap disablement turns off cleaning mode so user is never locked out`() throws {
        #expect(
            KeyboardCleaningEventFilter.shouldRemainActiveAfterSystemTapDisable(
                consecutiveDisables: 1,
                reenableSucceeded: true
            ) == true
        )
        #expect(
            KeyboardCleaningEventFilter.shouldRemainActiveAfterSystemTapDisable(
                consecutiveDisables: 1,
                reenableSucceeded: false
            ) == false
        )
        #expect(
            KeyboardCleaningEventFilter.shouldRemainActiveAfterSystemTapDisable(
                consecutiveDisables: KeyboardCleaningEventFilter.maxConsecutiveTapReenableAttempts + 1,
                reenableSucceeded: true
            ) == false
        )

        var activeTap: MockKeyboardEventTap?
        let manager = KeyboardCleaningModeManager(
            accessibilityChecker: { true },
            accessibilityRequester: {},
            secureInputChecker: { false },
            appActivator: {},
            frontmostAppNameProvider: { nil },
            keyboardSnapshotProvider: { HeldKeyboardSnapshot() },
            secureInputPollInterval: 0,
            tapBuilder: { context in
                let tap = MockKeyboardEventTap(context: context)
                activeTap = tap
                return tap
            },
            presentHUD: true,
            observeAppLifecycle: false
        )

        #expect(manager.enable(promptIfNeeded: false) == true)
        #expect(manager.isActive == true)
        let tap = try #require(activeTap)

        // Simulate unrecoverable tapDisabledByTimeout / tapDisabledByUserInput callback
        tap.context?.onTapDisabledUnrecoverably()
        #expect(manager.isActive == false)
        #expect(manager.hudPanel == nil)
        #expect(tap.invalidateCount == 1)
        #expect(manager.lastError?.contains("disabled") == true)

        // Also verify pollSecureInputStatus catches a silently disabled tap
        #expect(manager.enable(promptIfNeeded: false) == true)
        let secondTap = try #require(activeTap)
        secondTap.isTapEnabled = false
        manager.pollSecureInputStatus()
        #expect(manager.isActive == false)
        #expect(manager.hudPanel == nil)
        #expect(secondTap.invalidateCount == 1)
    }

    // MARK: - L7 Regression Test (Pooled NX_SYSDEFINED Subtype Extraction)

    @Test func `L7 pooled CGEvent filter handles keyboard and system-defined CGEvents cleanly`() throws {
        let keyDown = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true))
        #expect(KeyboardCleaningModeManager.shouldSwallowEvent(type: .keyDown, event: keyDown) == true)

        let auxMouseEvent = try #require(
            NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 7,
                data1: 0,
                data2: 0
            )?.cgEvent
        )
        let mediaKeyEvent = try #require(
            NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: KeyboardCleaningModeManager.auxControlButtonsSubtype,
                data1: 0,
                data2: 0
            )?.cgEvent
        )
        let sysDefined = CGEventType(rawValue: KeyboardCleaningModeManager.systemDefinedEventRawValue)!

        #expect(KeyboardCleaningModeManager.systemDefinedSubtype(for: auxMouseEvent) == 7)
        #expect(KeyboardCleaningModeManager.systemDefinedSubtype(for: mediaKeyEvent) == KeyboardCleaningModeManager.auxControlButtonsSubtype)

        var filter = KeyboardCleaningEventFilter()
        #expect(filter.evaluate(type: sysDefined, event: auxMouseEvent) == .pass())
        #expect(filter.evaluate(type: sysDefined, event: mediaKeyEvent) == .swallow)
    }
}
