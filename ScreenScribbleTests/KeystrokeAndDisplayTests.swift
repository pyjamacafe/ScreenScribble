import AppKit
import Carbon.HIToolbox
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
}
