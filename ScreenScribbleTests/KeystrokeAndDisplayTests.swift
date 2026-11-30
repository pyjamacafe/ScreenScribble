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
    func testKeystrokeHUDStoreStackLimitRepeatCollapsingAndSinglePill() {
        let store = KeystrokeHUDStore()
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Stack retains at most maxCount entries
        store.record(label: "a", style: .stack, maxCount: 3, duration: 2.0, now: t0, scheduleExpiry: false)
        store.record(label: "b", style: .stack, maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.1), scheduleExpiry: false)
        store.record(label: "c", style: .stack, maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.2), scheduleExpiry: false)
        store.record(label: "d", style: .stack, maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.3), scheduleExpiry: false)
        XCTAssertEqual(store.entries.map(\.displayText), ["b", "c", "d"])

        // Rapid identical repeats display each repeated keystroke directly without a ×N count
        store.record(label: "d", style: .stack, maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.4), scheduleExpiry: false)
        store.record(label: "d", style: .stack, maxCount: 3, duration: 2.0, now: t0.addingTimeInterval(0.5), scheduleExpiry: false)
        XCTAssertEqual(store.entries.map(\.displayText), ["d", "d", "d"])

        // Single pill mode keeps only the latest pill
        store.record(label: "⌘K", style: .singlePill, maxCount: 5, duration: 2.0, now: t0.addingTimeInterval(1.5), scheduleExpiry: false)
        XCTAssertEqual(store.entries.map(\.displayText), ["⌘K"])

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
        state.keystrokeStyle = .stack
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
}
