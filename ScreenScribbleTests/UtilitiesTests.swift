import AppKit
import CoreGraphics
import Testing
@testable import ScreenScribble

@MainActor
private final class MockKeyboardEventTap: KeyboardEventTapHandle {
    private(set) var invalidateCount = 0

    func invalidate() {
        invalidateCount += 1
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
}
