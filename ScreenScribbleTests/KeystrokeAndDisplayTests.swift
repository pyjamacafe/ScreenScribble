import AppKit
import Carbon.HIToolbox
import os
import XCTest
@testable import ScreenScribble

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
        let suiteName = "com.screenscribble.tests.displays.\(UUID().uuidString)"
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
        let suiteName = "com.screenscribble.tests.ignoredApps.\(UUID().uuidString)"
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
    func testScreenScribbleShortcutsAreIgnoredByKeystrokes() {
        let suiteName = "com.screenscribble.tests.ignoredShortcuts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)

        // Global shortcuts are ALWAYS ignored even when overlay is hidden
        XCTAssertTrue(
            KeystrokeMonitor.isScreenScribbleShortcut(
                keyCode: UInt16(kVK_ANSI_A),
                modifiers: [.command, .shift],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )
        XCTAssertTrue(
            KeystrokeMonitor.isScreenScribbleShortcut(
                keyCode: UInt16(kVK_ANSI_V),
                modifiers: [.command, .shift],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )
        XCTAssertTrue(
            KeystrokeMonitor.isScreenScribbleShortcut(
                keyCode: UInt16(kVK_ANSI_K),
                modifiers: [.command, .shift],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )

        // Single-key tool shortcuts (like 'P' for Pen) are NOT ignored in other apps while overlay is hidden
        XCTAssertFalse(
            KeystrokeMonitor.isScreenScribbleShortcut(
                keyCode: UInt16(kVK_ANSI_P),
                modifiers: [],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )

        // While overlay is visible, tool & canvas shortcuts ARE ignored
        XCTAssertTrue(
            KeystrokeMonitor.isScreenScribbleShortcut(
                keyCode: UInt16(kVK_ANSI_P),
                modifiers: [],
                isOverlayVisible: true,
                shortcuts: state.shortcuts
            )
        )
        XCTAssertTrue(
            KeystrokeMonitor.isScreenScribbleShortcut(
                keyCode: UInt16(kVK_ANSI_W),
                modifiers: [],
                isOverlayVisible: true,
                shortcuts: state.shortcuts
            )
        )
        XCTAssertTrue(
            KeystrokeMonitor.isScreenScribbleShortcut(
                keyCode: UInt16(kVK_Escape),
                modifiers: [],
                isOverlayVisible: true,
                shortcuts: state.shortcuts
            )
        )

        // Unrelated shortcuts in other apps still pass through
        XCTAssertFalse(
            KeystrokeMonitor.isScreenScribbleShortcut(
                keyCode: UInt16(kVK_ANSI_S),
                modifiers: [.command],
                isOverlayVisible: false,
                shortcuts: state.shortcuts
            )
        )
    }

    @MainActor
    func testIgnoredKeystrokesPersistAndFilterExactKeyCombos() {
        let suiteName = "com.screenscribble.tests.ignoredKeystrokes.\(UUID().uuidString)"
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
        let suiteName = "com.screenscribble.tests.toggleAppEnabled.\(UUID().uuidString)"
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
        let legacySuite = "com.screenscribble.tests.toggleAppEnabledLegacyF8.\(UUID().uuidString)"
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
        let suiteName = "com.screenscribble.tests.displayNoOp.\(UUID().uuidString)"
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
        let suiteName = "com.screenscribble.tests.resetDefaults.\(UUID().uuidString)"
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
}
