import AppKit
import Carbon.HIToolbox
import os
import XCTest
@testable import DemoRig

final class KeystrokeAndDisplayTests: XCTestCase {
    func testKeystrokeFormatterHandlesChordsPlainTextAndSpecialKeys() {
        // Modifier chord
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ANSI_P),
                modifiers: [.command, .shift],
                characters: "P",
                charactersIgnoringModifiers: "p"
            ),
            "⇧⌘P"
        )

        // Plain typing with and without Shift (no redundant ⇧ prefix)
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ANSI_A),
                modifiers: [],
                characters: "a",
                charactersIgnoringModifiers: "a"
            ),
            "a"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ANSI_A),
                modifiers: [.shift],
                characters: "A",
                charactersIgnoringModifiers: "a"
            ),
            "A"
        )

        // Special keys retain modifiers cleanly
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_Tab),
                modifiers: [.shift],
                characters: "\t",
                charactersIgnoringModifiers: "\t"
            ),
            "⇧⇥"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_Return),
                modifiers: [],
                characters: "\r",
                charactersIgnoringModifiers: "\r"
            ),
            "↩"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_Delete),
                modifiers: [],
                characters: "\u{7F}",
                charactersIgnoringModifiers: "\u{7F}"
            ),
            "⌫"
        )
    }

    @MainActor
    func testKeystrokeHUDStoreStackLimitAndRepeats() {
        let store = KeystrokeHUDStore()
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Stack retains at most maxCount entries
        store.record(label: "a", maxCount: 3, duration: 2.0, now: t0, scheduleExpiry: false)
        store.record(label: "b", maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.1), scheduleExpiry: false)
        store.record(label: "c", maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.2), scheduleExpiry: false)
        store.record(label: "d", maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.3), scheduleExpiry: false)
        XCTAssertEqual(store.entries.map(\.displayText), ["b", "c", "d"])

        // Rapid identical repeats display each repeated keystroke directly without a ×N count
        store.record(label: "d", maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.4), scheduleExpiry: false)
        store.record(label: "d", maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.5), scheduleExpiry: false)
        XCTAssertEqual(store.entries.map(\.displayText), ["d", "d", "d"])

        // Lowering maxCount trims oldest entries
        store.applyLimit(maxCount: 1)
        XCTAssertEqual(store.entries.map(\.displayText), ["d"])

        store.clear()
        XCTAssertTrue(store.entries.isEmpty)
    }

    @MainActor
    func testDisplayExclusionAndKeystrokeSettingsPersistAndClamp() {
        let suiteName = "com.demorig.tests.displays.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)

        // All displays enabled by default; keystrokes disabled by default on fresh install; onboarding not yet completed
        XCTAssertTrue(state.isDisplayEnabled("display-A"))
        XCTAssertTrue(state.isDisplayEnabled("display-B"))
        XCTAssertFalse(state.showKeystrokes)
        XCTAssertFalse(state.hasCompletedOnboarding)

        // Exclude display-B and mark onboarding complete
        state.setDisplayEnabled(false, for: "display-B")
        state.hasCompletedOnboarding = true
        XCTAssertTrue(state.isDisplayEnabled("display-A"))
        XCTAssertFalse(state.isDisplayEnabled("display-B"))

        // Configure keystroke preferences with out-of-range values to verify clamping
        state.showKeystrokes = true
        state.keystrokeMaxCount = 99
        state.keystrokeDuration = 20.0
        state.keystrokePosition = .bottomRight

        XCTAssertEqual(state.keystrokeMaxCount, 10)
        XCTAssertEqual(state.keystrokeDuration, 5.0, accuracy: 0.001)

        // Reload from UserDefaults (simulates app relaunch / macOS reboot)
        let reloaded = SessionState(defaults: defaults)
        XCTAssertTrue(reloaded.hasCompletedOnboarding)
        XCTAssertTrue(reloaded.isDisplayEnabled("display-A"))
        XCTAssertFalse(reloaded.isDisplayEnabled("display-B"))
        XCTAssertTrue(reloaded.showKeystrokes)
        XCTAssertEqual(reloaded.keystrokeMaxCount, 10)
        XCTAssertEqual(reloaded.keystrokePosition, .bottomRight)

        reloaded.enableAllDisplays()
        XCTAssertTrue(reloaded.isDisplayEnabled("display-B"))

        // Show Keystrokes toggles strictly independently of annotation overlay visibility
        reloaded.isOverlayVisible = false
        reloaded.showKeystrokes = true
        XCTAssertFalse(reloaded.isOverlayVisible)
        XCTAssertTrue(reloaded.showKeystrokes)

        reloaded.isOverlayVisible = true
        reloaded.showKeystrokes = false
        XCTAssertTrue(reloaded.isOverlayVisible)
        XCTAssertFalse(reloaded.showKeystrokes)
    }

    @MainActor
    func testIgnoredKeystrokeAppsPersistDeduplicateAndFilter() {
        let suiteName = "com.demorig.tests.ignoredApps.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        XCTAssertTrue(state.keystrokeIgnoredApps.isEmpty)

        let onePassword = IgnoredKeystrokeApp(
            bundleIdentifier: "com.1password.1password",
            name: "1Password",
            bundlePath: "/Applications/1Password.app"
        )
        let slack = IgnoredKeystrokeApp(
            bundleIdentifier: "com.tinyspeck.slackmacgap",
            name: "Slack",
            bundlePath: "/Applications/Slack.app"
        )

        state.addIgnoredKeystrokeApp(slack)
        state.addIgnoredKeystrokeApp(onePassword)
        // Duplicate bundle ID is ignored cleanly
        state.addIgnoredKeystrokeApp(onePassword)

        XCTAssertEqual(state.keystrokeIgnoredApps.map(\.name), ["1Password", "Slack"])
        XCTAssertEqual(state.ignoredKeystrokeBundleIDs, ["com.1password.1password", "com.tinyspeck.slackmacgap"])

        // Verify filter logic
        XCTAssertTrue(
            KeystrokeMonitor.shouldIgnoreKeystroke(
                frontmostBundleID: "com.1password.1password",
                ignoredBundleIDs: state.ignoredKeystrokeBundleIDs
            )
        )
        XCTAssertFalse(
            KeystrokeMonitor.shouldIgnoreKeystroke(
                frontmostBundleID: "com.apple.Terminal",
                ignoredBundleIDs: state.ignoredKeystrokeBundleIDs
            )
        )
        XCTAssertFalse(
            KeystrokeMonitor.shouldIgnoreKeystroke(
                frontmostBundleID: nil,
                ignoredBundleIDs: state.ignoredKeystrokeBundleIDs
            )
        )

        // Reload from UserDefaults
        let reloaded = SessionState(defaults: defaults)
        XCTAssertEqual(reloaded.keystrokeIgnoredApps, [onePassword, slack])

        reloaded.removeIgnoredKeystrokeApp(bundleIdentifier: "com.1password.1password")
        XCTAssertEqual(reloaded.keystrokeIgnoredApps, [slack])

        reloaded.clearIgnoredKeystrokeApps()
        XCTAssertTrue(reloaded.keystrokeIgnoredApps.isEmpty)
    }

    @MainActor
    func testDemoRigShortcutsAreIgnoredByKeystrokes() {
        let suiteName = "com.demorig.tests.ignoredShortcuts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)

        // Global shortcuts are ALWAYS ignored even when overlay is hidden
        XCTAssertTrue(
            KeystrokeMonitor.isDemoRigShortcut(
                keyCode: UInt16(kVK_ANSI_A),
                modifiers: [.command, .shift],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )
        XCTAssertTrue(
            KeystrokeMonitor.isDemoRigShortcut(
                keyCode: UInt16(kVK_ANSI_V),
                modifiers: [.command, .shift],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )
        XCTAssertTrue(
            KeystrokeMonitor.isDemoRigShortcut(
                keyCode: UInt16(kVK_ANSI_K),
                modifiers: [.command, .shift],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )

        // Single-key tool shortcuts (like 'P' for Pen) are NOT ignored in other apps while overlay is hidden
        XCTAssertFalse(
            KeystrokeMonitor.isDemoRigShortcut(
                keyCode: UInt16(kVK_ANSI_P),
                modifiers: [],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )

        // While overlay is visible, tool & canvas shortcuts ARE ignored
        XCTAssertTrue(
            KeystrokeMonitor.isDemoRigShortcut(
                keyCode: UInt16(kVK_ANSI_P),
                modifiers: [],
                isOverlayVisible: true,
                shortcuts: state.shortcuts
            )
        )
        XCTAssertTrue(
            KeystrokeMonitor.isDemoRigShortcut(
                keyCode: UInt16(kVK_ANSI_W),
                modifiers: [],
                isOverlayVisible: true,
                shortcuts: state.shortcuts
            )
        )
        XCTAssertTrue(
            KeystrokeMonitor.isDemoRigShortcut(
                keyCode: UInt16(kVK_Escape),
                modifiers: [],
                isOverlayVisible: true,
                shortcuts: state.shortcuts
            )
        )

        // Unrelated shortcuts in other apps still pass through
        XCTAssertFalse(
            KeystrokeMonitor.isDemoRigShortcut(
                keyCode: UInt16(kVK_ANSI_S),
                modifiers: [.command],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )
    }

    @MainActor
    func testIgnoredKeystrokesPersistAndFilterExactKeyCombos() {
        let suiteName = "com.demorig.tests.ignoredKeystrokes.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        XCTAssertTrue(state.keystrokeIgnoredShortcuts.isEmpty)

        let space = KeyShortcut(keyCode: UInt32(kVK_Space), carbonModifiers: 0)
        let cmdC = KeyShortcut(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: UInt32(cmdKey))
        state.addIgnoredKeystroke(space)
        state.addIgnoredKeystroke(cmdC)
        state.addIgnoredKeystroke(cmdC) // duplicate ignored

        XCTAssertEqual(state.keystrokeIgnoredShortcuts, [space, cmdC])

        // Exact matches are ignored
        XCTAssertTrue(
            KeystrokeMonitor.isIgnoredKeystroke(
                keyCode: UInt16(kVK_Space),
                modifiers: [],
                ignoredShortcuts: state.ignoredKeystrokeShortcuts
            )
        )
        XCTAssertTrue(
            KeystrokeMonitor.isIgnoredKeystroke(
                keyCode: UInt16(kVK_ANSI_C),
                modifiers: [.command],
                ignoredShortcuts: state.ignoredKeystrokeShortcuts
            )
        )

        // Different modifier combinations still pass through
        XCTAssertFalse(
            KeystrokeMonitor.isIgnoredKeystroke(
                keyCode: UInt16(kVK_ANSI_C),
                modifiers: [],
                ignoredShortcuts: state.ignoredKeystrokeShortcuts
            )
        )
        XCTAssertFalse(
            KeystrokeMonitor.isIgnoredKeystroke(
                keyCode: UInt16(kVK_Space),
                modifiers: [.command],
                ignoredShortcuts: state.ignoredKeystrokeShortcuts
            )
        )

        // Persists across reload, and supports remove & clear
        let reloaded = SessionState(defaults: defaults)
        XCTAssertEqual(reloaded.keystrokeIgnoredShortcuts, [space, cmdC])

        reloaded.removeIgnoredKeystroke(space)
        XCTAssertEqual(reloaded.keystrokeIgnoredShortcuts, [cmdC])

        reloaded.clearIgnoredKeystrokes()
        XCTAssertTrue(reloaded.keystrokeIgnoredShortcuts.isEmpty)
    }

    @MainActor
    func testToggleAppEnabledShortcutLifecycleMenuMigrationAndSuppression() throws {
        let suiteName = "com.demorig.tests.toggleAppEnabled.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        let defaultShortcut = ShortcutAction.toggleAppEnabled.defaultShortcut
        XCTAssertEqual(
            defaultShortcut,
            KeyShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(controlKey | optionKey | cmdKey))
        )
        XCTAssertEqual(defaultShortcut.displayString, "⌃⌥⌘A")
        XCTAssertEqual(defaultShortcut.keyEquivalent, "a")
        XCTAssertTrue(ShortcutAction.toggleAppEnabled.requiresModifier)
        XCTAssertTrue(KeyShortcut.isFunctionKey(UInt32(kVK_F8)))
        XCTAssertFalse(KeyShortcut.isFunctionKey(UInt32(kVK_ANSI_A)))

        // KeystrokeMonitor suppresses ⌃⌥⌘A even when overlay is hidden, while allowing other modifiers on A.
        XCTAssertTrue(
            KeystrokeMonitor.shouldIgnoreShortcut(
                keyCode: UInt16(kVK_ANSI_A),
                modifiers: [.control, .option, .command],
                isOverlayVisible: false,
                shortcuts: state.shortcuts,
                ignoredShortcuts: []
            )
        )
        XCTAssertFalse(
            KeystrokeMonitor.shouldIgnoreShortcut(
                keyCode: UInt16(kVK_ANSI_A),
                modifiers: [.command],
                isOverlayVisible: false,
                shortcuts: state.shortcuts,
                ignoredShortcuts: []
            )
        )

        // AppController wires state.toggleAppEnabled() and keeps the toggleAppEnabled hotkey registered while tools are disabled.
        let controller = AppController(state: state)
        let wm = controller.windowManager
        XCTAssertTrue(state.isAppEnabled)
        XCTAssertTrue(wm.registeredGlobalHotkeyIDs.contains(OverlayWindowManager.HotkeyID.toggleAppEnabled))
        for toolID in OverlayWindowManager.HotkeyID.toolIDs {
            XCTAssertTrue(wm.registeredGlobalHotkeyIDs.contains(toolID))
        }

        // Menu bar shows ⌃⌥⌘A shortcut on Deactivate Tools.
        let statusBarController = try XCTUnwrap(controller.statusBarMenuController)
        let menu = NSMenu()
        statusBarController.rebuildMenu(menu)
        XCTAssertEqual(menu.items.first?.title, "Deactivate Tools")
        XCTAssertEqual(menu.items.first?.keyEquivalent, "a")
        XCTAssertEqual(menu.items.first?.keyEquivalentModifierMask, [.control, .option, .command])

        // Triggering toggleAppEnabled deactivates tools, unregisters tool hotkeys, and keeps toggleAppEnabled registered.
        state.toggleAppEnabled()
        XCTAssertFalse(state.isAppEnabled)
        XCTAssertEqual(wm.registeredGlobalHotkeyIDs, [OverlayWindowManager.HotkeyID.toggleAppEnabled])

        statusBarController.rebuildMenu(menu)
        XCTAssertEqual(menu.items.first?.title, "Activate Tools")
        XCTAssertEqual(menu.items.first?.keyEquivalent, "a")
        XCTAssertEqual(menu.items.first?.keyEquivalentModifierMask, [.control, .option, .command])

        // Suspending global hotkeys (while recording a new shortcut) temporarily unregisters everything,
        // and resuming while deactivated restores ONLY toggleAppEnabled.
        state.onSuspendGlobalHotkeys?(true)
        XCTAssertTrue(wm.registeredGlobalHotkeyIDs.isEmpty)
        state.onSuspendGlobalHotkeys?(false)
        XCTAssertEqual(wm.registeredGlobalHotkeyIDs, [OverlayWindowManager.HotkeyID.toggleAppEnabled])

        // Triggering toggleAppEnabled again re-activates tools and re-arms all tool hotkeys.
        state.toggleAppEnabled()
        XCTAssertTrue(state.isAppEnabled)
        XCTAssertTrue(wm.registeredGlobalHotkeyIDs.contains(OverlayWindowManager.HotkeyID.toggleAppEnabled))
        for toolID in OverlayWindowManager.HotkeyID.toolIDs {
            XCTAssertTrue(wm.registeredGlobalHotkeyIDs.contains(toolID))
        }

        // Explicitly customizing to F8 after migration is respected across reload, and reset restores ⌃⌥⌘A.
        let explicitF8 = KeyShortcut(keyCode: UInt32(kVK_F8), carbonModifiers: 0)
        state.setShortcut(explicitF8, for: .toggleAppEnabled)
        let reloaded = SessionState(defaults: defaults)
        XCTAssertEqual(reloaded.shortcut(for: .toggleAppEnabled), explicitF8)
        XCTAssertEqual(reloaded.shortcut(for: .toggleAppEnabled).displayString, "F8")

        reloaded.resetAllShortcuts()
        XCTAssertEqual(reloaded.shortcut(for: .toggleAppEnabled), defaultShortcut)

        // Legacy v1.11.18 persisted F8 default migrates once to ⌃⌥⌘A.
        let legacySuite = "com.demorig.tests.toggleAppEnabledLegacyF8.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        let legacyMap: [String: KeyShortcut] = [
            ShortcutAction.toggleAppEnabled.rawValue: explicitF8,
            ShortcutAction.pen.rawValue: KeyShortcut(keyCode: UInt32(kVK_ANSI_B), carbonModifiers: 0)
        ]
        legacyDefaults.set(try JSONEncoder().encode(legacyMap), forKey: "customShortcuts")

        let migrated = SessionState(defaults: legacyDefaults)
        XCTAssertEqual(migrated.shortcut(for: .toggleAppEnabled), defaultShortcut)
        XCTAssertEqual(migrated.shortcut(for: .pen), KeyShortcut(keyCode: UInt32(kVK_ANSI_B), carbonModifiers: 0))
    }

    @MainActor
    func testRefreshConnectedDisplaysIsNoOpWhenUnchanged() {
        let suiteName = "com.demorig.tests.displayNoOp.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults, debouncePersistence: false)
        let didMutateDisplays = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = state.connectedDisplays
        } onChange: {
            didMutateDisplays.withLock { $0 = true }
        }

        state.refreshConnectedDisplays()
        XCTAssertFalse(didMutateDisplays.withLock { $0 })
    }

    @MainActor
    func testResetAllSettingsToDefaultsSuppressesIntermediateWritesAndFiresSummaryCallbacks() {
        let suiteName = "com.demorig.tests.resetDefaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults, debouncePersistence: false)
        state.penColor = .blue
        state.penWidth = .thick
        state.boardPattern = .grid
        state.excludedDisplayIDs = ["ext-1"]
        state.pencilOnlyDisplayIDs = ["ipad-1"]
        state.showKeystrokes = true
        state.diagnosticLoggingEnabled = true
        state.isAppEnabled = false
        state.setShortcut(KeyShortcut(keyCode: UInt32(kVK_ANSI_Z), carbonModifiers: UInt32(cmdKey | shiftKey)), for: .toggleOverlay)
        state.addIgnoredKeystrokeApp(IgnoredKeystrokeApp(bundleIdentifier: "com.1password.1password", name: "1Password", bundlePath: nil))

        var visualCount = 0
        var focusCount = 0
        var displayCount = 0
        var keystrokesCount = 0
        var cameraCount = 0
        var toolOrBoardCount = 0
        var diagValues: [Bool] = []
        var appEnabledValues: [Bool] = []
        var overlayHotkeys: [KeyShortcut] = []

        state.onVisualConfigChanged = { visualCount += 1 }
        state.onFocusConfigChanged = { focusCount += 1 }
        state.onDisplaySelectionChanged = { displayCount += 1 }
        state.onKeystrokesConfigChanged = { keystrokesCount += 1 }
        state.onCameraConfigChanged = { cameraCount += 1 }
        state.onToolOrBoardChanged = { toolOrBoardCount += 1 }
        state.onDiagnosticLoggingChanged = { diagValues.append($0) }
        state.onAppEnabledChanged = { appEnabledValues.append($0) }
        state.onHotkeyChanged = { overlayHotkeys.append($0) }

        state.resetAllSettingsToDefaults()

        XCTAssertEqual(state.penColor, .red)
        XCTAssertEqual(state.penWidth, .medium)
        XCTAssertEqual(state.boardPattern, .dots)
        XCTAssertTrue(state.excludedDisplayIDs.isEmpty)
        XCTAssertTrue(state.pencilOnlyDisplayIDs.isEmpty)
        XCTAssertFalse(state.showKeystrokes)
        XCTAssertFalse(state.diagnosticLoggingEnabled)
        XCTAssertTrue(state.isAppEnabled)
        XCTAssertTrue(state.hasCompletedOnboarding)
        XCTAssertEqual(state.shortcut(for: .toggleOverlay), ShortcutAction.toggleOverlay.defaultShortcut)

        // Persisted keys were cleared cleanly (not re-written by intermediate property didSets).
        XCTAssertNil(defaults.object(forKey: "penColor"))
        XCTAssertNil(defaults.object(forKey: "penWidth"))
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))
        XCTAssertNil(defaults.object(forKey: "keystrokeIgnoredApps"))
        XCTAssertTrue(defaults.bool(forKey: "hasCompletedOnboarding"))

        XCTAssertEqual(visualCount, 1)
        XCTAssertEqual(focusCount, 1)
        XCTAssertEqual(displayCount, 1)
        XCTAssertEqual(keystrokesCount, 1)
        XCTAssertEqual(cameraCount, 1)
        XCTAssertEqual(toolOrBoardCount, 1)
        XCTAssertEqual(diagValues, [false])
        XCTAssertEqual(appEnabledValues, [true])
        XCTAssertEqual(overlayHotkeys, [ShortcutAction.toggleOverlay.defaultShortcut])

        // Equality guards skip redundant work on no-op writes.
        visualCount = 0
        displayCount = 0
        toolOrBoardCount = 0
        state.penColor = .red
        state.penWidth = .medium
        state.boardPattern = .dots
        state.excludedDisplayIDs = []
        state.pencilOnlyDisplayIDs = []
        state.activeTool = .pen
        state.boardMode = .transparent
        XCTAssertEqual(visualCount, 0)
        XCTAssertEqual(displayCount, 0)
        XCTAssertEqual(toolOrBoardCount, 0)
    }

    @MainActor
    func testKeystrokeMonitorCachedFrontmostAppFiltering() {
        let monitor = KeystrokeMonitor()
        monitor.ignoredBundleIdentifiers = ["com.1password.1password"]
        monitor.ignoredBundlePaths = ["/Applications/Utilities/Keychain Access.app"]

        monitor.updateFrontmostAppIgnoredState(bundleID: "COM.1PASSWORD.1PASSWORD", bundlePath: nil)
        XCTAssertTrue(monitor.isFrontmostAppIgnored)

        monitor.updateFrontmostAppIgnoredState(
            bundleID: "com.apple.Terminal",
            bundlePath: "/System/Applications/Utilities/Terminal.app"
        )
        XCTAssertFalse(monitor.isFrontmostAppIgnored)

        monitor.updateFrontmostAppIgnoredState(
            bundleID: "com.apple.keychainaccess",
            bundlePath: "/Applications/Utilities/Keychain Access.app/Contents/MacOS/Keychain Access"
        )
        XCTAssertTrue(monitor.isFrontmostAppIgnored)

        monitor.ignoredBundleIdentifiers = []
        monitor.ignoredBundlePaths = []
        XCTAssertFalse(monitor.isFrontmostAppIgnored)
    }

    // MARK: - Audit C5: AXSecureTextField & Focused-PID Non-Activating Panel Suppression

    @MainActor
    func testKeystrokeMonitorSuppressesAXSecureTextFieldAndFailsSafeOnAXError() throws {
        let monitor = KeystrokeMonitor()
        var emitted: [String] = []
        monitor.onKeystroke = { emitted.append($0) }
        monitor.isSecureEventInputActive = { false }

        func makeKeyDown(chars: String, keyCode: Int, timestamp: TimeInterval) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: timestamp,
                    windowNumber: 0,
                    context: nil,
                    characters: chars,
                    charactersIgnoringModifiers: chars,
                    isARepeat: false,
                    keyCode: UInt16(keyCode)
                )
            )
        }

        // 1. Subrole == AXSecureTextField (AppKit/WebKit/Chromium/Electron password inputs) -> suppressed.
        monitor.focusedElementProbe = {
            FocusedElementSnapshot(pid: 5001, role: "AXTextField", subrole: "AXSecureTextField")
        }
        XCTAssertNil(monitor.processEvent(try makeKeyDown(chars: "s", keyCode: kVK_ANSI_S, timestamp: 1.0)))
        XCTAssertTrue(emitted.isEmpty)

        // 2. Role == AXSecureTextField (cross-platform toolkits setting role directly) -> suppressed.
        monitor.focusedElementProbe = {
            FocusedElementSnapshot(pid: 5001, role: "AXSecureTextField", subrole: nil)
        }
        XCTAssertNil(monitor.processEvent(try makeKeyDown(chars: "e", keyCode: kVK_ANSI_E, timestamp: 2.0)))
        XCTAssertTrue(emitted.isEmpty)

        // 3. Normal text field -> passes through.
        monitor.focusedElementProbe = {
            FocusedElementSnapshot(pid: 5001, role: "AXTextField", subrole: nil)
        }
        XCTAssertEqual(monitor.processEvent(try makeKeyDown(chars: "a", keyCode: kVK_ANSI_A, timestamp: 3.0)), "a")
        XCTAssertEqual(emitted, ["a"])

        // 4. AX timeout / unsupported tree (nil snapshot) -> fails open so normal typing works,
        //    unless Carbon Secure Event Input is active.
        monitor.focusedElementProbe = { nil }
        XCTAssertEqual(monitor.processEvent(try makeKeyDown(chars: "b", keyCode: kVK_ANSI_B, timestamp: 4.0)), "b")
        XCTAssertEqual(emitted, ["a", "b"])

        monitor.isSecureEventInputActive = { true }
        XCTAssertNil(monitor.processEvent(try makeKeyDown(chars: "c", keyCode: kVK_ANSI_C, timestamp: 5.0)))
        XCTAssertEqual(emitted, ["a", "b"])
    }

    @MainActor
    func testKeystrokeMonitorSuppressesIgnoredAppFocusedPIDWhenFrontmostAppIsNotIgnored() throws {
        let monitor = KeystrokeMonitor()
        monitor.ignoredBundleIdentifiers = ["com.1password.1password"]
        monitor.ignoredBundlePaths = ["/Applications/Raycast.app"]
        monitor.isSecureEventInputActive = { false }

        // Frontmost app is Safari (NOT ignored), simulating a .nonactivatingPanel overlay such as
        // 1Password Quick Access or Raycast receiving keyboard focus without activating.
        monitor.updateFrontmostAppIgnoredState(
            bundleID: "com.apple.Safari",
            bundlePath: "/Applications/Safari.app"
        )
        XCTAssertFalse(monitor.isFrontmostAppIgnored)

        var lookupCounts: [pid_t: Int] = [:]
        monitor.processInfoResolver = { pid in
            lookupCounts[pid, default: 0] += 1
            switch pid {
            case 101:
                return ProcessBundleInfo(bundleID: "com.apple.Safari", bundlePath: "/Applications/Safari.app")
            case 202:
                return ProcessBundleInfo(bundleID: "com.1password.1password", bundlePath: "/Applications/1Password.app")
            case 303:
                return ProcessBundleInfo(bundleID: nil, bundlePath: "/Applications/Raycast.app/Contents/MacOS/Raycast")
            default:
                return nil
            }
        }

        var emitted: [String] = []
        monitor.onKeystroke = { emitted.append($0) }

        func makeKeyDown(chars: String, keyCode: Int, timestamp: TimeInterval) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: timestamp,
                    windowNumber: 0,
                    context: nil,
                    characters: chars,
                    charactersIgnoringModifiers: chars,
                    isARepeat: false,
                    keyCode: UInt16(keyCode)
                )
            )
        }

        // Focused element belongs to 1Password Quick Access (bundle ID match) -> suppressed & cached.
        monitor.focusedElementProbe = {
            FocusedElementSnapshot(pid: 202, role: "AXTextField", subrole: "AXSearchField")
        }
        XCTAssertNil(monitor.processEvent(try makeKeyDown(chars: "v", keyCode: kVK_ANSI_V, timestamp: 10.0)))
        XCTAssertNil(monitor.processEvent(try makeKeyDown(chars: "a", keyCode: kVK_ANSI_A, timestamp: 11.0)))
        XCTAssertTrue(emitted.isEmpty)
        XCTAssertEqual(lookupCounts[202], 1, "PID -> ignored decision must be cached on the hot event path")

        // Focused element belongs to Raycast panel helper (bundle path prefix match) -> suppressed.
        monitor.focusedElementProbe = {
            FocusedElementSnapshot(pid: 303, role: "AXTextField", subrole: "AXSearchField")
        }
        XCTAssertNil(monitor.processEvent(try makeKeyDown(chars: "r", keyCode: kVK_ANSI_R, timestamp: 12.0)))
        XCTAssertTrue(emitted.isEmpty)
        XCTAssertEqual(lookupCounts[303], 1)

        // Focus returns to Safari -> passes through & caches non-ignored PID decision.
        monitor.focusedElementProbe = {
            FocusedElementSnapshot(pid: 101, role: "AXTextField", subrole: "AXSearchField")
        }
        XCTAssertEqual(monitor.processEvent(try makeKeyDown(chars: "h", keyCode: kVK_ANSI_H, timestamp: 13.0)), "h")
        XCTAssertEqual(monitor.processEvent(try makeKeyDown(chars: "i", keyCode: kVK_ANSI_I, timestamp: 14.0)), "i")
        XCTAssertEqual(emitted, ["h", "i"])
        XCTAssertEqual(lookupCounts[101], 1)

        // Evicting a terminated PID forces re-resolution on next focus.
        monitor.evictCachedPID(101)
        XCTAssertEqual(monitor.processEvent(try makeKeyDown(chars: "j", keyCode: kVK_ANSI_J, timestamp: 15.0)), "j")
        XCTAssertEqual(lookupCounts[101], 2)
    }

    // MARK: - Audit L6: Unmodified Base Chord Characters, Keypad, ISO Section, JIS & Dead Keys

    @MainActor
    func testKeystrokeFormatterShiftedCommandChordsRenderBaseKeycapsInsteadOfShiftedSymbols() throws {
        // Pure formatter: ⇧⌘3 and ⇧⌘/ must use unmodified base characters ("3", "/"), not "#" or "?".
        let shiftCmd3 = KeystrokeFormatter.format(
            keyCode: UInt16(kVK_ANSI_3),
            modifiers: [.shift, .command],
            characters: "#",
            unmodifiedCharacters: "3",
            charactersIgnoringModifiers: "#"
        )
        XCTAssertEqual(shiftCmd3, "⇧⌘3")
        XCTAssertFalse(shiftCmd3?.contains("#") ?? true)

        let shiftCmdSlash = KeystrokeFormatter.format(
            keyCode: UInt16(kVK_ANSI_Slash),
            modifiers: [.shift, .command],
            characters: "?",
            unmodifiedCharacters: "/",
            charactersIgnoringModifiers: "?"
        )
        XCTAssertEqual(shiftCmdSlash, "⇧⌘/")
        XCTAssertFalse(shiftCmdSlash?.contains("?") ?? true)

        // Legacy 4-argument callers passing Shift-tainted charactersIgnoringModifiers also stay clean.
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ANSI_3),
                modifiers: [.shift, .command],
                characters: "#",
                charactersIgnoringModifiers: "#"
            ),
            "⇧⌘3"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ANSI_Slash),
                modifiers: [.shift, .command],
                characters: "?",
                charactersIgnoringModifiers: "?"
            ),
            "⇧⌘/"
        )

        // Live NSEvent path (`characters(byApplyingModifiers: [])` + UCKeyTranslate fallback).
        let eventShiftCmd3 = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.shift, .command],
                timestamp: 1.0,
                windowNumber: 0,
                context: nil,
                characters: "#",
                charactersIgnoringModifiers: "#",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_3)
            )
        )
        let formattedEvent3 = try XCTUnwrap(KeystrokeFormatter.format(event: eventShiftCmd3))
        XCTAssertFalse(formattedEvent3.contains("#"))
        XCTAssertTrue(formattedEvent3.hasPrefix("⇧⌘"))

        // Layout-aware non-US base characters (e.g. QWERTZ physical Y producing "z", and German "ß").
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ANSI_Y),
                modifiers: [.command],
                characters: "z",
                unmodifiedCharacters: "z"
            ),
            "⌘Z"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ANSI_Minus),
                modifiers: [.command],
                characters: "ß",
                unmodifiedCharacters: "ß"
            ),
            "⌘ß"
        )
    }

    func testKeystrokeFormatterKeypadISOSectionJISAndDeadKeyLabels() {
        // Numeric keypad keys render distinct, consistent "Num ..." labels and never "Key(N)".
        let keypadExpectations: [(Int, String)] = [
            (kVK_ANSI_Keypad0, "Num 0"),
            (kVK_ANSI_Keypad1, "Num 1"),
            (kVK_ANSI_Keypad2, "Num 2"),
            (kVK_ANSI_Keypad3, "Num 3"),
            (kVK_ANSI_Keypad4, "Num 4"),
            (kVK_ANSI_Keypad5, "Num 5"),
            (kVK_ANSI_Keypad6, "Num 6"),
            (kVK_ANSI_Keypad7, "Num 7"),
            (kVK_ANSI_Keypad8, "Num 8"),
            (kVK_ANSI_Keypad9, "Num 9"),
            (kVK_ANSI_KeypadDecimal, "Num ."),
            (kVK_ANSI_KeypadPlus, "Num +"),
            (kVK_ANSI_KeypadMinus, "Num -"),
            (kVK_ANSI_KeypadMultiply, "Num *"),
            (kVK_ANSI_KeypadDivide, "Num /"),
            (kVK_ANSI_KeypadEquals, "Num ="),
            (kVK_ANSI_KeypadEnter, "Num Enter"),
            (kVK_ANSI_KeypadClear, "Num Clear"),
            (kVK_JIS_KeypadComma, "Num ,")
        ]
        for (code, expected) in keypadExpectations {
            XCTAssertEqual(
                KeystrokeFormatter.format(
                    keyCode: UInt16(code),
                    modifiers: [],
                    characters: nil,
                    unmodifiedCharacters: nil
                ),
                expected
            )
        }
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ANSI_Keypad1),
                modifiers: [.command],
                characters: "1",
                unmodifiedCharacters: "1"
            ),
            "⌘Num 1"
        )

        // ISO Section key (`kVK_ISO_Section`) renders layout character when supplied and falls back to "§".
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ISO_Section),
                modifiers: [],
                characters: nil,
                unmodifiedCharacters: nil
            ),
            "§"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ISO_Section),
                modifiers: [.command],
                characters: nil,
                unmodifiedCharacters: nil
            ),
            "⌘§"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ISO_Section),
                modifiers: [],
                characters: "<",
                unmodifiedCharacters: "<"
            ),
            "<"
        )

        // JIS keys never emit "Key(N)".
        XCTAssertEqual(
            KeystrokeFormatter.format(keyCode: UInt16(kVK_JIS_Yen), modifiers: [], characters: nil),
            "¥"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(keyCode: UInt16(kVK_JIS_Underscore), modifiers: [], characters: nil),
            "_"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(keyCode: UInt16(kVK_JIS_Eisu), modifiers: [], characters: ""),
            "Eisu"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(keyCode: UInt16(kVK_JIS_Kana), modifiers: [], characters: ""),
            "Kana"
        )

        // Dead keys (`characters == ""`) gracefully render their resolved spacing accent glyph instead of "Key(N)".
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ISO_Section),
                modifiers: [],
                characters: "",
                unmodifiedCharacters: "^"
            ),
            "^"
        )
        XCTAssertEqual(
            KeystrokeFormatter.format(
                keyCode: UInt16(kVK_ANSI_Equal),
                modifiers: [.command],
                characters: "",
                unmodifiedCharacters: "´"
            ),
            "⌘´"
        )
    }
}

// MARK: - v2.0.0 Windows / Hotkeys / Toolbar Regression Tests (fix-windows)

@MainActor
final class OverlayWindowManagerRegressionTests: XCTestCase {
    private func makeState() -> SessionState {
        let suiteName = "com.demorig.tests.windows.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return SessionState(defaults: UserDefaults(suiteName: suiteName)!, debouncePersistence: false)
    }

    private func makeTemporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ss-wb-tests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func drawStroke(on canvas: AnnotationCanvasView, y: CGFloat) {
        canvas.handlePointerDown(at: CGPoint(x: 40, y: y))
        canvas.handlePointerDragged(at: CGPoint(x: 120, y: y + 10))
        canvas.handlePointerDragged(at: CGPoint(x: 200, y: y + 20))
        canvas.handlePointerUp()
    }

    private func decodeWB(at url: URL) throws -> WhiteboardWBExporter.WBDocument {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(WhiteboardWBExporter.WBDocument.self, from: data)
    }

    // M5: swapping two global shortcuts in ONE change must leave every hotkey registered
    // (one-by-one registration hit `eventHotKeyExistsErr` against the not-yet-unregistered old binding).
    func testSwappedGlobalShortcutsReconcileAtomically() throws {
        let state = makeState()
        let wm = OverlayWindowManager(state: state)
        let expected = Set(OverlayWindowManager.HotkeyID.toolIDs + [OverlayWindowManager.HotkeyID.toggleAppEnabled])
        try XCTSkipUnless(
            wm.registeredGlobalHotkeyIDs == expected,
            "Default global hotkeys are held by another process on this host"
        )

        let overlay = state.shortcut(for: .toggleOverlay)
        let keystrokes = state.shortcut(for: .toggleKeystrokes)
        var swapped = state.shortcuts
        swapped[.toggleOverlay] = keystrokes
        swapped[.toggleKeystrokes] = overlay
        state.shortcuts = swapped

        XCTAssertEqual(state.shortcut(for: .toggleOverlay), keystrokes)
        XCTAssertEqual(wm.registeredGlobalHotkeyIDs, expected)

        // Per-row reset after the swap (restores the original binding while the other still holds it
        // until its own reset) must also converge to a fully registered set.
        state.setShortcut(overlay, for: .toggleOverlay)
        state.setShortcut(keystrokes, for: .toggleKeystrokes)
        XCTAssertEqual(wm.registeredGlobalHotkeyIDs, expected)

        // Suspension unregisters everything; resuming restores the complete set.
        wm.setUtilityGlobalHotkeysSuspended(true)
        XCTAssertTrue(wm.registeredGlobalHotkeyIDs.isEmpty)
        wm.setUtilityGlobalHotkeysSuspended(false)
        XCTAssertEqual(wm.registeredGlobalHotkeyIDs, expected)
    }

    // H1: hiding from Whiteboard mode must never retire a panel that still holds SCREEN annotations.
    func testRetireEmptyPanelsKeepsScreenAnnotationsWhileBoardIsActive() {
        let state = makeState()
        state.activeTool = .pen
        let wm = OverlayWindowManager(state: state)
        let displayID: CGDirectDisplayID = 9_001
        let canvas = wm.installCanvasPanelForTesting(displayID: displayID, frame: NSRect(x: 0, y: 0, width: 800, height: 600))

        drawStroke(on: canvas, y: 60)
        XCTAssertTrue(canvas.hasStrokes)

        state.boardMode = .whiteboard
        canvas.syncBoardMode()
        XCTAssertFalse(canvas.hasStrokes, "Active (board) surface is empty")
        XCTAssertFalse(canvas.hasBoardStrokes)
        XCTAssertTrue(canvas.hasAnyRetainedContent)

        wm.retireEmptyPanels()
        XCTAssertTrue(wm.canvasViewsByDisplayID[displayID] === canvas, "Screen annotations were destroyed")

        // A panel with genuinely nothing retained is still released.
        state.boardMode = .transparent
        canvas.syncBoardMode()
        XCTAssertTrue(canvas.hasStrokes)
        canvas.clearAll(recordUndo: false)
        XCTAssertFalse(canvas.hasAnyRetainedContent)
        wm.retireEmptyPanels()
        XCTAssertNil(wm.canvasViewsByDisplayID[displayID])
    }

    // H4: board strokes from EVERY display are collected, even when the active display has strokes.
    func testCollectBoardStrokesIncludesEveryDisplay() {
        let state = makeState()
        state.activeTool = .pen
        state.boardMode = .whiteboard
        let wm = OverlayWindowManager(state: state)
        let primary = wm.installCanvasPanelForTesting(displayID: 9_101, frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let secondary = wm.installCanvasPanelForTesting(displayID: 9_102, frame: NSRect(x: 800, y: 0, width: 800, height: 600))
        primary.syncBoardMode()
        secondary.syncBoardMode()

        drawStroke(on: secondary, y: 80)
        drawStroke(on: primary, y: 80)
        drawStroke(on: primary, y: 200)
        XCTAssertEqual(primary.boardStrokes.count, 2)
        XCTAssertEqual(secondary.boardStrokes.count, 1)

        // `primary` is now the active display (last history change) and has board strokes.
        let collected = wm.collectBoardStrokes()
        XCTAssertEqual(collected.count, 3, "Secondary-display board strokes were dropped")
        XCTAssertEqual(
            Set(collected.map(\.id)),
            Set((primary.boardStrokes + secondary.boardStrokes).map(\.id))
        )
        XCTAssertEqual(wm.collectBoardFills().count, primary.boardFills.count + secondary.boardFills.count)
    }

    // H5: (1) a board stroke committed AFTER switching to transparent still dirties the board;
    // (2) a FAILED async write never marks the board persisted, so a racing flush+rotate rewrites it.
    func testWhiteboardAutoSaveGenerationSurvivesModeSwitchAndFailedAsyncWrite() throws {
        let state = makeState()
        let directory = makeTemporaryDirectory()
        state.whiteboardSaveDirectoryPath = directory.path
        state.whiteboardAutoSaveEnabled = true
        state.activeTool = .pen
        state.boardMode = .whiteboard

        let wm = OverlayWindowManager(state: state)
        let canvas = wm.installCanvasPanelForTesting(displayID: 9_201, frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        canvas.syncBoardMode()

        drawStroke(on: canvas, y: 60)
        XCTAssertTrue(wm.hasUnsavedBoardChanges)
        let fileURL = try XCTUnwrap(wm.flushWhiteboardAutoSave(rotateSession: false))
        XCTAssertFalse(wm.hasUnsavedBoardChanges)
        XCTAssertEqual(try decodeWB(at: fileURL).strokes.count, 1)

        // In-flight board stroke is committed by `syncBoardMode()` after `boardMode` already flipped.
        canvas.handlePointerDown(at: CGPoint(x: 40, y: 300))
        canvas.handlePointerDragged(at: CGPoint(x: 140, y: 320))
        canvas.handlePointerDragged(at: CGPoint(x: 240, y: 340))
        state.boardMode = .transparent
        canvas.syncBoardMode()
        XCTAssertEqual(canvas.boardStrokes.count, 2)
        XCTAssertTrue(wm.hasUnsavedBoardChanges, "Board edit committed after leaving board mode was not tracked")

        // Async write fails: the board must stay dirty.
        wm.whiteboardSnapshotWriter = { _, _ in false }
        wm.performAsyncWhiteboardAutoSave()
        XCTAssertTrue(wm.hasUnsavedBoardChanges)

        // Flush + rotate races the failed write's (not yet delivered) main-thread completion.
        wm.whiteboardSnapshotWriter = { snapshot, url in
            WhiteboardWBExporter.writeWBFile(snapshot: snapshot, to: url)
        }
        let flushed = try XCTUnwrap(wm.flushWhiteboardAutoSave(rotateSession: true))
        XCTAssertEqual(flushed, fileURL)
        XCTAssertEqual(try decodeWB(at: fileURL).strokes.count, 2, "Latest board edits were not written before rotation")

        // Let the stale failure completion run; it must not resurrect anything for the rotated session.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(wm.hasUnsavedBoardChanges)
    }

    // H14: presenter chrome sits above cameras; the Keyboard Cleaning HUD above all presenter chrome.
    func testPresenterChromeWindowLevelHierarchy() {
        let state = makeState()
        XCTAssertGreaterThan(CanvasPanel.presenterChromeLevel.rawValue, CanvasPanel.floatingOverlayLevel.rawValue)
        XCTAssertGreaterThan(CanvasPanel.keyboardCleaningHUDLevel.rawValue, CanvasPanel.presenterChromeLevel.rawValue)
        XCTAssertEqual(ToolbarPanel(state: state).level, CanvasPanel.presenterChromeLevel)
        XCTAssertEqual(KeystrokeHUDPanel(state: state, store: KeystrokeHUDStore()).level, CanvasPanel.presenterChromeLevel)
        XCTAssertEqual(KeyboardCleaningHUDPanel.panelLevel, CanvasPanel.keyboardCleaningHUDLevel)
        // Cameras (any state) never reach presenter chrome.
        for optionHeld in [false, true] {
            for tucked in [false, true] {
                let level = CameraOverlayPanel.targetWindowLevel(
                    hoverBehavior: .off,
                    isOverlayVisible: true,
                    boardMode: .transparent,
                    optionKeyHeld: optionHeld,
                    isTucked: tucked
                )
                XCTAssertLessThan(level.rawValue, CanvasPanel.presenterChromeLevel.rawValue)
            }
        }
    }

    // M7: programmatic / click tucks never land on a seam shared with another display.
    func testSafeTuckEdgeRefusesSharedDisplaySeams() {
        let left = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let right = NSRect(x: 1440, y: 0, width: 1920, height: 1080)
        let all = [left, right]
        let panelOnLeft = NSRect(x: 1100, y: 300, width: 280, height: 210)

        XCTAssertTrue(OverlayWindowManager.tuckEdgeHasNeighbor(.right, panelFrame: panelOnLeft, screenFrame: left, allScreenFrames: all))
        XCTAssertFalse(OverlayWindowManager.tuckEdgeHasNeighbor(.left, panelFrame: panelOnLeft, screenFrame: left, allScreenFrames: all))
        XCTAssertEqual(
            OverlayWindowManager.safeTuckEdge(preferred: .right, allowOpposite: true, panelFrame: panelOnLeft, screenFrame: left, allScreenFrames: all),
            .left
        )
        XCTAssertNil(
            OverlayWindowManager.safeTuckEdge(preferred: .right, allowOpposite: false, panelFrame: panelOnLeft, screenFrame: left, allScreenFrames: all)
        )
        let panelOnRight = NSRect(x: 3000, y: 300, width: 280, height: 210)
        XCTAssertEqual(
            OverlayWindowManager.safeTuckEdge(preferred: .right, allowOpposite: false, panelFrame: panelOnRight, screenFrame: right, allScreenFrames: all),
            .right
        )
        // A display that only touches the seam outside the panel's vertical span is not a neighbour.
        let stacked = NSRect(x: 1440, y: 2000, width: 1920, height: 1080)
        XCTAssertFalse(OverlayWindowManager.tuckEdgeHasNeighbor(.right, panelFrame: panelOnLeft, screenFrame: left, allScreenFrames: [left, stacked]))
        // Both edges shared → refuse.
        let third = NSRect(x: -1440, y: 0, width: 1440, height: 900)
        XCTAssertNil(
            OverlayWindowManager.safeTuckEdge(preferred: .right, allowOpposite: true, panelFrame: panelOnLeft, screenFrame: left, allScreenFrames: all + [third])
        )
    }

    // L5: opening/closing a wide drawer near a screen edge returns the toolbar to its preferred center.
    func testToolbarResizeKeepsPreferredHorizontalCenter() {
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let preferredCenter: CGFloat = 1240
        let closed = NSRect(x: preferredCenter - 190, y: 28, width: 380, height: 64)

        let opened = ToolbarPanel.resizedFrame(
            currentFrame: closed,
            targetSize: CGSize(width: 820, height: 140),
            preferredCenterX: preferredCenter,
            visible: visible
        )
        XCTAssertLessThanOrEqual(opened.maxX, visible.maxX)
        XCTAssertLessThan(opened.midX, preferredCenter, "Wide drawer is clamped on-screen")

        let reclosed = ToolbarPanel.resizedFrame(
            currentFrame: opened,
            targetSize: CGSize(width: 380, height: 64),
            preferredCenterX: preferredCenter,
            visible: visible
        )
        XCTAssertEqual(reclosed.midX, preferredCenter, accuracy: 1, "Toolbar drifted inward after closing the drawer")
        XCTAssertEqual(reclosed.minY, closed.minY)
    }

    // M16: the keystroke HUD is no longer capped at 780 pt and overflow drops the OLDEST pills.
    func testKeystrokeHUDWidthAndNewestFirstOverflow() {
        XCTAssertEqual(KeystrokeHUDPanel.panelWidth(forVisibleWidth: 2560), 2512)
        XCTAssertEqual(KeystrokeHUDPanel.panelWidth(forVisibleWidth: 300), 300)
        XCTAssertEqual(NewestFirstHStack.visibleTrailingCount(widths: [100, 100, 100], spacing: 8, maxWidth: 210), 2)
        XCTAssertEqual(NewestFirstHStack.visibleTrailingCount(widths: [100, 100, 100], spacing: 8, maxWidth: 1000), 3)
        XCTAssertEqual(NewestFirstHStack.visibleTrailingCount(widths: [100, 900], spacing: 8, maxWidth: 500), 1, "Newest pill always shown")
    }

    // Toolbar stays hidden unless explicitly toggled (including on Whiteboard/Blackboard) + H2 capture exclusion policy.
    func testToolbarHiddenUnlessToggledAndCaptureExclusionPolicy() {
        let state = makeState()
        let wm = OverlayWindowManager(state: state)
        state.isOverlayVisible = true
        state.setToolbarVisible(false)
        state.boardMode = .transparent
        XCTAssertFalse(wm.shouldShowToolbarPanel)
        state.boardMode = .whiteboard
        XCTAssertFalse(wm.shouldShowToolbarPanel, "Whiteboard must not show any toolbar options unless toggled on")
        state.boardMode = .blackboard
        XCTAssertFalse(wm.shouldShowToolbarPanel, "Blackboard must not show any toolbar options unless toggled on")
        state.setToolbarVisible(true)
        XCTAssertTrue(wm.shouldShowToolbarPanel)
        state.boardMode = .whiteboard
        XCTAssertTrue(wm.shouldShowToolbarPanel)
        state.isOverlayVisible = false
        XCTAssertFalse(wm.shouldShowToolbarPanel)

        state.recordingHideToolbar = true
        XCTAssertFalse(wm.shouldExcludeToolbarFromCapture)
        wm.excludeChromeFromCapture = true
        XCTAssertTrue(wm.shouldExcludeToolbarFromCapture)
        state.recordingHideToolbar = false
        XCTAssertFalse(wm.shouldExcludeToolbarFromCapture)
        wm.excludeChromeFromCapture = false
    }

    func testPointerOverNonCanvasChromeRespectsMenuBarInTransparentVsBoardModes() {
        let state = makeState()
        let wm = OverlayWindowManager(state: state)
        guard let screen = NSScreen.screens.first(where: { $0.frame.maxY > $0.visibleFrame.maxY }) else {
            return
        }
        let menuBarPoint = NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 2)
        let canvasPoint = NSPoint(x: screen.frame.midX, y: screen.visibleFrame.midY)

        state.boardMode = .transparent
        XCTAssertTrue(wm.isPointerOverNonCanvasChrome(at: menuBarPoint))
        XCTAssertFalse(wm.isPointerOverNonCanvasChrome(at: canvasPoint))

        state.boardMode = .whiteboard
        XCTAssertFalse(wm.isPointerOverNonCanvasChrome(at: menuBarPoint), "Whiteboard covers the menu bar")
        XCTAssertFalse(wm.isPointerOverNonCanvasChrome(at: canvasPoint))
    }

    // L7: ⌃/⌥-modified `-` / `=` must not change pen width; plain keys still do.
    func testPenWidthKeysRequirePlainOrShiftModifiers() throws {
        let state = makeState()
        let wm = OverlayWindowManager(state: state)
        let canvas = wm.installCanvasPanelForTesting(displayID: 9_301, frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let panel = try XCTUnwrap(canvas.window as? CanvasPanel)
        let handler = try XCTUnwrap(panel.onKeyDown)

        func key(_ code: Int, _ chars: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: UInt16(code)
            ))
        }

        state.penWidth = .medium
        let before = state.penWidth
        _ = handler(try key(kVK_ANSI_Equal, "=", [.control]))
        _ = handler(try key(kVK_ANSI_Minus, "-", [.option]))
        XCTAssertEqual(state.penWidth, before, "Modified -/= chords changed the pen width")

        XCTAssertTrue(handler(try key(kVK_ANSI_Equal, "=", [])))
        XCTAssertNotEqual(state.penWidth, before)
    }

    @MainActor
    func testKeystrokesNeverRunOrDisplayWhileToolsDeactivated() {
        let suiteName = "com.demorig.tests.keystrokesDeactivated.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        let controller = AppController(state: state)
        let wm = controller.windowManager

        // 1. Enabling keystrokes while tools are active starts the monitor.
        state.showKeystrokes = true
        XCTAssertTrue(wm.keystrokeMonitor.isRunning)

        // 2. Deactivating tools stops the monitor, clears entries, and turns showKeystrokes off.
        controller.setAppEnabled(false)
        XCTAssertFalse(state.isAppEnabled)
        XCTAssertFalse(state.showKeystrokes)
        XCTAssertFalse(wm.keystrokeMonitor.isRunning)
        XCTAssertTrue(wm.keystrokeStore.entries.isEmpty)

        // 3. While deactivated, toggles/pref changes/resyncs never start the monitor or show entries.
        state.toggleKeystrokes()
        XCTAssertFalse(state.showKeystrokes)
        XCTAssertFalse(wm.keystrokeMonitor.isRunning)

        state.showKeystrokes = true
        state.keystrokePosition = .topRight
        wm.resyncPermissionDependentFeatures()
        XCTAssertFalse(wm.keystrokeMonitor.isRunning)
        XCTAssertTrue(wm.keystrokeStore.entries.isEmpty)

        // 4. Reactivating tools restores keystrokes cleanly.
        controller.setAppEnabled(true)
        XCTAssertTrue(state.isAppEnabled)
        XCTAssertTrue(state.showKeystrokes)
        XCTAssertTrue(wm.keystrokeMonitor.isRunning)

        // 5. Directly setting isAppEnabled = false immediately stops keystrokes and clears entries.
        wm.keystrokeStore.record(label: "⌘K", maxCount: 5, duration: 2.0)
        XCTAssertFalse(wm.keystrokeStore.entries.isEmpty)
        state.isAppEnabled = false
        XCTAssertFalse(wm.keystrokeMonitor.isRunning)
        XCTAssertTrue(wm.keystrokeStore.entries.isEmpty)
    }
}
