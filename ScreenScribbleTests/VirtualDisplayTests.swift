import AppKit
import CoreGraphics
import Foundation
import os
import Testing
@testable import ScreenScribble

struct VirtualDisplayTests {
    @Test(arguments: VirtualDisplayPreset.allCases)
    func `all presets are exact 16:9 with 2x HiDPI backing`(preset: VirtualDisplayPreset) {
        #expect(preset.logicalWidth * 9 == preset.logicalHeight * 16)
        #expect(preset.backingWidth == preset.logicalWidth * 2)
        #expect(preset.backingHeight == preset.logicalHeight * 2)
        #expect(abs(preset.aspectRatio - (16.0 / 9.0)) < 0.0001)
        #expect(preset.refreshRate == 60.0)
    }

    @Test func `1080p preset has 4K backing dimensions`() {
        let preset = VirtualDisplayPreset.fhd1080
        #expect(preset.logicalWidth == 1920)
        #expect(preset.logicalHeight == 1080)
        #expect(preset.backingWidth == 3840)
        #expect(preset.backingHeight == 2160)
    }

    @Test func `selectBestMode prefers exact 2x HiDPI mode over 1x mode`() {
        let candidates = [
            VirtualDisplayModeCandidate(index: 0, width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
            VirtualDisplayModeCandidate(index: 1, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 30),
            VirtualDisplayModeCandidate(index: 2, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60),
            VirtualDisplayModeCandidate(index: 3, width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60),
        ]

        let selected = VirtualDisplayManager.selectBestMode(from: candidates, for: .fhd1080)
        #expect(selected?.index == 2)
        #expect(selected?.isHiDPI == true)
    }

    @Test func `selectBestMode falls back cleanly when exact 2x is unavailable`() {
        let candidates = [
            VirtualDisplayModeCandidate(index: 0, width: 1280, height: 720, pixelWidth: 1280, pixelHeight: 720, refreshRate: 60),
            VirtualDisplayModeCandidate(index: 1, width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
        ]

        let selected = VirtualDisplayManager.selectBestMode(from: candidates, for: .hd720)
        #expect(selected?.index == 0)
    }

    @Test func `selectTargetDisplayID prefers built-in display and excludes virtual display`() {
        let builtInID: CGDirectDisplayID = 1
        let externalID: CGDirectDisplayID = 2
        let virtualID: CGDirectDisplayID = 99

        let chosen = VirtualDisplayManager.selectTargetDisplayID(
            onlineIDs: [externalID, virtualID, builtInID],
            builtInPredicate: { $0 == builtInID },
            mainDisplayID: externalID,
            excluding: virtualID
        )
        #expect(chosen == builtInID)
    }

    @Test func `selectTargetDisplayID falls back to main display when no built-in display exists`() {
        let external1: CGDirectDisplayID = 10
        let external2: CGDirectDisplayID = 20
        let virtualID: CGDirectDisplayID = 99

        let chosen = VirtualDisplayManager.selectTargetDisplayID(
            onlineIDs: [external1, external2, virtualID],
            builtInPredicate: { _ in false },
            mainDisplayID: external2,
            excluding: virtualID
        )
        #expect(chosen == external2)
    }

    @Test @MainActor func `virtual display preferences persist in SessionState`() {
        let suiteName = "com.screenscribble.tests.virtualdisplay.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        #expect(state.virtualDisplayPreset == .fhd1080)
        #expect(state.virtualDisplayAutoMirror == true)
        #expect(state.virtualDisplayAutoHideMenuBar == false)
        #expect(state.virtualDisplayAutoHideDock == false)

        let defaultSnapshot = state.recordingConfigurationSnapshot()
        #expect(defaultSnapshot.virtualDisplayAutoHideMenuBar == false)
        #expect(defaultSnapshot.virtualDisplayAutoHideDock == false)

        state.virtualDisplayPreset = .hd720
        state.virtualDisplayAutoMirror = false
        state.virtualDisplayAutoHideMenuBar = true

        let reloaded = SessionState(defaults: defaults)
        #expect(reloaded.virtualDisplayPreset == .hd720)
        #expect(reloaded.virtualDisplayAutoMirror == false)
        #expect(reloaded.virtualDisplayAutoHideMenuBar == true)
        #expect(reloaded.virtualDisplayAutoHideDock == false)
        #expect(reloaded.recordingConfigurationSnapshot().virtualDisplayAutoHideMenuBar == true)
        #expect(reloaded.recordingConfigurationSnapshot().virtualDisplayAutoHideDock == false)

        reloaded.virtualDisplayAutoHideDock = true
        let reloadedBoth = SessionState(defaults: defaults)
        #expect(reloadedBoth.virtualDisplayAutoHideMenuBar == true)
        #expect(reloadedBoth.virtualDisplayAutoHideDock == true)
        #expect(reloadedBoth.recordingConfigurationSnapshot().virtualDisplayAutoHideDock == true)

        #expect(NSImage(systemSymbolName: "menubar.arrow.up.rectangle", accessibilityDescription: nil) != nil)
        #expect(NSImage(systemSymbolName: "dock.arrow.down.rectangle", accessibilityDescription: nil) != nil)
    }

    @Test @MainActor func `legacy recording auto-hide preferences migrate to virtual display`() {
        let suiteName = "com.screenscribble.tests.vdautohidemigrate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(true, forKey: "recordingAutoHideMenuBar")
        defaults.set(true, forKey: "recordingAutoHideDock")

        let migrated = SessionState(defaults: defaults)
        #expect(migrated.virtualDisplayAutoHideMenuBar == true)
        #expect(migrated.virtualDisplayAutoHideDock == true)

        // Explicit new false value overrides legacy true keys on subsequent reloads.
        migrated.virtualDisplayAutoHideMenuBar = false
        migrated.virtualDisplayAutoHideDock = false
        let reloaded = SessionState(defaults: defaults)
        #expect(reloaded.virtualDisplayAutoHideMenuBar == false)
        #expect(reloaded.virtualDisplayAutoHideDock == false)
    }

    @Test @MainActor func `DesktopChromeAutoHideController supports live toggle, all menu bar modes, and idempotent restore`() {
        struct MockState: Sendable {
            var dock: Bool
            var menuBar: DesktopChromeMenuBarState
            var dockWrites: [Bool] = []
            var menuBarWrites: [DesktopChromeMenuBarState] = []
            var allowWrites: Bool = true
        }

        func makeController(_ initial: MockState) -> (DesktopChromeAutoHideController, OSAllocatedUnfairLock<MockState>) {
            let box = OSAllocatedUnfairLock(initialState: initial)
            let backend = DesktopChromeSystemBackend(
                getDockAutoHide: { box.withLock { $0.dock } },
                setDockAutoHide: { value in
                    box.withLock { st in
                        guard st.allowWrites else { return false }
                        st.dock = value
                        st.dockWrites.append(value)
                        return true
                    }
                },
                getMenuBarState: { box.withLock { $0.menuBar } },
                setMenuBarState: { value in
                    box.withLock { st in
                        guard st.allowWrites else { return false }
                        st.menuBar = value
                        st.menuBarWrites.append(value)
                        return true
                    }
                }
            )
            return (DesktopChromeAutoHideController(backend: backend), box)
        }

        // 1. Default macOS ("In Full Screen Only") + visible Dock.
        let defaultInitial = DesktopChromeMenuBarState(
            isAutoHideEnabled: false,
            hideMenuBarPreference: false,
            visibleInFullscreenPreference: nil
        )
        let (controller, box) = makeController(MockState(dock: false, menuBar: defaultInitial))

        #expect(controller.apply(autoHideMenuBar: false, autoHideDock: false, generation: 1) == .init(didHideMenuBar: false, didHideDock: false))
        #expect(controller.hasPendingRestore == false)
        #expect(box.withLock { $0.dockWrites.isEmpty && $0.menuBarWrites.isEmpty })

        // Activating virtual screen hides both.
        #expect(controller.apply(autoHideMenuBar: true, autoHideDock: true, generation: 2) == .init(didHideMenuBar: true, didHideDock: true))
        #expect(controller.hasPendingRestore == true)
        #expect(box.withLock { $0.dock } == true)
        #expect(box.withLock { $0.menuBar } == DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: nil
        ))

        // Live toggle Dock OFF while Virtual Screen stays active -> restores only Dock, keeps Menu Bar hidden.
        let dockOff = controller.apply(autoHideMenuBar: true, autoHideDock: false, generation: 2)
        #expect(dockOff == .init(didHideMenuBar: false, didHideDock: false, didRestoreMenuBar: false, didRestoreDock: true))
        #expect(box.withLock { $0.dock } == false)
        #expect(box.withLock { $0.menuBar.isAutoHideEnabled } == true)
        #expect(controller.hasPendingRestore == true)

        // Live toggle Dock back ON -> hides Dock without disturbing saved original Menu Bar state.
        let dockOnAgain = controller.apply(autoHideMenuBar: true, autoHideDock: true, generation: 2)
        #expect(dockOnAgain == .init(didHideMenuBar: false, didHideDock: true))
        #expect(box.withLock { $0.dock } == true)

        // Stale generation restore must not disturb generation 2.
        #expect(controller.restoreIfNeeded(forGeneration: 1) == .init(didRestoreMenuBar: false, didRestoreDock: false))
        #expect(controller.hasPendingRestore == true)

        // Deactivating restores exact original values.
        #expect(controller.restoreIfNeeded(forGeneration: 2) == .init(didRestoreMenuBar: true, didRestoreDock: true))
        #expect(controller.hasPendingRestore == false)
        #expect(box.withLock { $0.dock } == false)
        #expect(box.withLock { $0.menuBar } == defaultInitial)

        // Idempotent second restore issues zero additional writes.
        let writeCountsBefore = box.withLock { ($0.dockWrites.count, $0.menuBarWrites.count) }
        #expect(controller.restoreIfNeeded() == .init(didRestoreMenuBar: false, didRestoreDock: false))
        #expect(box.withLock { ($0.dockWrites.count, $0.menuBarWrites.count) } == writeCountsBefore)

        // 2. "Never" mode (visibleInFullscreenPreference == true): hides both desktop & fullscreen and restores both.
        let neverInitial = DesktopChromeMenuBarState(
            isAutoHideEnabled: false,
            hideMenuBarPreference: false,
            visibleInFullscreenPreference: true
        )
        let (neverCtrl, neverBox) = makeController(MockState(dock: true, menuBar: neverInitial))
        #expect(neverCtrl.apply(autoHideMenuBar: true, autoHideDock: true, generation: 1) == .init(didHideMenuBar: true, didHideDock: false))
        #expect(neverBox.withLock { $0.menuBar } == DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: false
        ))
        #expect(neverBox.withLock { $0.dockWrites.isEmpty })
        #expect(neverCtrl.restoreIfNeeded() == .init(didRestoreMenuBar: true, didRestoreDock: false))
        #expect(neverBox.withLock { $0.menuBar } == neverInitial)
        #expect(neverBox.withLock { $0.dock } == true)

        // 3. "On Desktop Only" mode: only fullscreen preference changes and restores.
        let desktopOnlyInitial = DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: true
        )
        let (desktopCtrl, desktopBox) = makeController(MockState(dock: false, menuBar: desktopOnlyInitial))
        #expect(desktopCtrl.apply(autoHideMenuBar: true, autoHideDock: false, generation: 1) == .init(didHideMenuBar: true, didHideDock: false))
        #expect(desktopBox.withLock { $0.menuBar } == DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: false
        ))
        #expect(desktopCtrl.restoreIfNeeded() == .init(didRestoreMenuBar: true, didRestoreDock: false))
        #expect(desktopBox.withLock { $0.menuBar } == desktopOnlyInitial)

        // 4. Already auto-hidden ("Always" + Dock hidden): zero writes, never unhides on deactivation.
        let alwaysInitial = DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: nil
        )
        let (alwaysCtrl, alwaysBox) = makeController(MockState(dock: true, menuBar: alwaysInitial))
        #expect(alwaysCtrl.apply(autoHideMenuBar: true, autoHideDock: true, generation: 1) == .init(didHideMenuBar: false, didHideDock: false))
        #expect(alwaysCtrl.hasPendingRestore == false)
        #expect(alwaysCtrl.restoreIfNeeded() == .init(didRestoreMenuBar: false, didRestoreDock: false))
        #expect(alwaysBox.withLock { $0.dockWrites.isEmpty && $0.menuBarWrites.isEmpty })

        // 5. Failed backend writes leave no pending restore.
        let (failCtrl, _) = makeController(MockState(dock: false, menuBar: defaultInitial, allowWrites: false))
        #expect(failCtrl.apply(autoHideMenuBar: true, autoHideDock: true, generation: 1) == .init(didHideMenuBar: false, didHideDock: false))
        #expect(failCtrl.hasPendingRestore == false)

        // 6. Inactive VirtualDisplayManager ignores live chrome toggle (zero backend touches).
        let touchCount = OSAllocatedUnfairLock(initialState: 0)
        let spyBackend = DesktopChromeSystemBackend(
            getDockAutoHide: { touchCount.withLock { $0 += 1 }; return false },
            setDockAutoHide: { _ in touchCount.withLock { $0 += 1 }; return true },
            getMenuBarState: { touchCount.withLock { $0 += 1 }; return defaultInitial },
            setMenuBarState: { _ in touchCount.withLock { $0 += 1 }; return true }
        )
        let vdManager = VirtualDisplayManager(desktopChromeBackend: spyBackend)
        #expect(vdManager.isActive == false)
        vdManager.setAutoHideDesktopChrome(menuBar: true, dock: true)
        #expect(touchCount.withLock { $0 } == 0)

        // 7. Live backend symbols resolve read-only on this macOS host without mutating state.
        #expect(DesktopChromeSystemBackend.live.getDockAutoHide() != nil)
        #expect(DesktopChromeSystemBackend.live.getMenuBarState() != nil)
    }

    @Test @MainActor func `auto-hide menu bar and dock appear under Virtual Screen menu instead of Recording`() {
        let suiteName = "com.screenscribble.tests.vdmenu.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = AppController(state: SessionState(defaults: defaults))
        let menuController = StatusBarMenuController(controller: controller)
        let menu = NSMenu()
        menuController.rebuildMenu(menu)

        let vsSubmenu = menu.items.first(where: { $0.title.hasPrefix("Virtual Screen") })?.submenu
        let recSubmenu = menu.items.first(where: { $0.title.hasPrefix("Screen Recording") })?.submenu
        #expect(vsSubmenu != nil)
        #expect(recSubmenu != nil)

        let vsTitles = vsSubmenu?.items.map(\.title) ?? []
        let recTitles = recSubmenu?.items.map(\.title) ?? []
        #expect(vsTitles.contains("Auto-Hide Menu Bar"))
        #expect(vsTitles.contains("Auto-Hide Dock"))
        #expect(!recTitles.contains("Auto-Hide Menu Bar"))
        #expect(!recTitles.contains("Auto-Hide Dock"))
    }

    @Test func `waitForDisplayOnline resolves via screen parameter notification and times out cleanly`() async {
        let targetID: CGDirectDisplayID = 777_001
        let isOnline = OSAllocatedUnfairLock(initialState: false)

        let waitTask = Task {
            await VirtualDisplayManager.waitForDisplayOnline(
                targetID,
                timeout: .seconds(2),
                onlineIDsProvider: {
                    isOnline.withLock { $0 ? [targetID] : [] }
                }
            )
        }

        try? await Task.sleep(for: .milliseconds(30))
        isOnline.withLock { $0 = true }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let resolved = await waitTask.value
        #expect(resolved == true)

        let timedOut = await VirtualDisplayManager.waitForDisplayOnline(
            targetID,
            timeout: .milliseconds(40),
            onlineIDsProvider: { [] }
        )
        #expect(timedOut == false)
    }

    @Test func `C1 termination handler bridges 1-argument raw context pointer without ARC object retain`() {
        let receivedAddress = OSAllocatedUnfairLock<UInt?>(initialState: nil)
        // Non-object bit pattern that would immediately crash objc_retain / swift_unknownObjectRetain
        // if bridged as an Objective-C object parameter.
        let sentinel = UnsafeMutableRawPointer(bitPattern: 0xDEAD_BEE0)!

        let handler: SSVirtualDisplayTerminationHandler = { context in
            let addr = context.map { UInt(bitPattern: $0) }
            receivedAddress.withLock { $0 = addr }
        }
        SSInvokeVirtualDisplayTerminationHandler(handler, sentinel)
        #expect(receivedAddress.withLock { $0 } == UInt(bitPattern: sentinel))
    }

    @Test @MainActor func `H13 desktop chrome crash-recovery journal is persisted before mutation and restored on init`() throws {
        let suiteName = "com.screenscribble.tests.vdjournal.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initialMenuBar = DesktopChromeMenuBarState(
            isAutoHideEnabled: false,
            hideMenuBarPreference: false,
            visibleInFullscreenPreference: true
        )

        struct JournalSpyState: Sendable {
            var dock: Bool
            var menuBar: DesktopChromeMenuBarState
            var journalObservedDuringMenuBarWrite: DesktopChromeRecoveryJournal?
            var journalObservedDuringDockWrite: DesktopChromeRecoveryJournal?
            var allowWrites: Bool = true
        }

        let box = OSAllocatedUnfairLock(initialState: JournalSpyState(dock: false, menuBar: initialMenuBar))
        nonisolated(unsafe) let defaultsRef = defaults
        let key = DesktopChromeAutoHideController.recoveryJournalDefaultsKey

        let makeBackend: () -> DesktopChromeSystemBackend = {
            DesktopChromeSystemBackend(
                getDockAutoHide: { box.withLock { $0.dock } },
                setDockAutoHide: { enabled in
                    let currentJournal = defaultsRef.data(forKey: key).flatMap {
                        try? JSONDecoder().decode(DesktopChromeRecoveryJournal.self, from: $0)
                    }
                    return box.withLock { st in
                        st.journalObservedDuringDockWrite = currentJournal
                        guard st.allowWrites else { return false }
                        st.dock = enabled
                        return true
                    }
                },
                getMenuBarState: { box.withLock { $0.menuBar } },
                setMenuBarState: { target in
                    let currentJournal = defaultsRef.data(forKey: key).flatMap {
                        try? JSONDecoder().decode(DesktopChromeRecoveryJournal.self, from: $0)
                    }
                    return box.withLock { st in
                        st.journalObservedDuringMenuBarWrite = currentJournal
                        guard st.allowWrites else { return false }
                        st.menuBar = target
                        return true
                    }
                }
            )
        }

        // 1. Journal MUST already be written to UserDefaults BEFORE backend mutates system preferences.
        var activeController: DesktopChromeAutoHideController? = DesktopChromeAutoHideController(
            backend: makeBackend(),
            journalDefaults: defaults
        )
        let applied = activeController?.apply(autoHideMenuBar: true, autoHideDock: true, generation: 1)
        #expect(applied == .init(didHideMenuBar: true, didHideDock: true))
        #expect(box.withLock { $0.journalObservedDuringMenuBarWrite?.previousMenuBarState } == initialMenuBar)
        #expect(box.withLock { $0.journalObservedDuringDockWrite?.previousDockAutoHide } == false)
        #expect(box.withLock { $0.dock } == true)
        #expect(box.withLock { $0.menuBar.isAutoHideEnabled } == true)

        // Simulate abrupt process crash (SIGKILL / power loss): drop controller without calling restoreIfNeeded().
        activeController = nil
        #expect(defaults.data(forKey: key) != nil)

        // 2. Next launch: VirtualDisplayManager.init automatically restores orphaned Menu Bar & Dock state
        // via the injectable backend and clears the recovery journal.
        let recoveredManager = VirtualDisplayManager(
            desktopChromeBackend: makeBackend(),
            journalDefaults: defaults
        )
        #expect(recoveredManager.lastDesktopChromeCrashRecoveryResult == .init(didRestoreMenuBar: true, didRestoreDock: true))
        #expect(box.withLock { $0.dock } == false)
        #expect(box.withLock { $0.menuBar } == initialMenuBar)
        #expect(defaults.data(forKey: key) == nil)

        // 3. Failed mutation rolls back tentative journal entry so no false orphan remains.
        box.withLock { $0.allowWrites = false }
        let failingController = DesktopChromeAutoHideController(
            backend: makeBackend(),
            journalDefaults: defaults
        )
        #expect(failingController.apply(autoHideMenuBar: true, autoHideDock: true, generation: 2) == .init(didHideMenuBar: false, didHideDock: false))
        #expect(defaults.data(forKey: key) == nil)
    }

    @Test func `M9 selectTargetDisplayID excludes sleeping clamshell built-in display and wake reconciliation restores mirroring`() {
        let sleepingBuiltIn: CGDirectDisplayID = 1
        let awakeExternal: CGDirectDisplayID = 2
        let virtualID: CGDirectDisplayID = 99

        // Clamshell mode: built-in panel is online in CGGetOnlineDisplayList, but CGDisplayIsAsleep != 0.
        let chosen = VirtualDisplayManager.selectTargetDisplayID(
            onlineIDs: [sleepingBuiltIn, awakeExternal, virtualID],
            builtInPredicate: { $0 == sleepingBuiltIn },
            asleepPredicate: { $0 == sleepingBuiltIn },
            mainDisplayID: awakeExternal,
            excluding: virtualID
        )
        #expect(chosen == awakeExternal)

        // If every physical display is asleep, returns nil instead of mirroring a sleeping panel.
        let allAsleep = VirtualDisplayManager.selectTargetDisplayID(
            onlineIDs: [sleepingBuiltIn, virtualID],
            builtInPredicate: { $0 == sleepingBuiltIn },
            asleepPredicate: { $0 == sleepingBuiltIn },
            mainDisplayID: sleepingBuiltIn,
            excluding: virtualID
        )
        #expect(allAsleep == nil)

        // Wake reconciliation decision table:
        // (a) Virtual display went offline across sleep -> wait briefly or disable.
        #expect(
            VirtualDisplayManager.evaluateWakeReconciliation(
                isVirtualDisplayOnline: false,
                matchesPresetMode: false,
                activeAutoMirror: true,
                hasAwakeMirroredPhysicalDisplay: false
            ) == .waitForOnlineOrDisable
        )
        // (b) `.forAppOnly` mirroring dropped across sleep even though virtual display kept its HiDPI mode -> re-mirror!
        #expect(
            VirtualDisplayManager.evaluateWakeReconciliation(
                isVirtualDisplayOnline: true,
                matchesPresetMode: true,
                activeAutoMirror: true,
                hasAwakeMirroredPhysicalDisplay: false
            ) == .reconcile(reassertMode: false, reassertMirror: true)
        )
        // (c) Both mode and mirroring survived wake -> no-op.
        #expect(
            VirtualDisplayManager.evaluateWakeReconciliation(
                isVirtualDisplayOnline: true,
                matchesPresetMode: true,
                activeAutoMirror: true,
                hasAwakeMirroredPhysicalDisplay: true
            ) == .none
        )
    }
}
