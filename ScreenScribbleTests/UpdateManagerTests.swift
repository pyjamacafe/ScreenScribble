import AppKit
import os
import XCTest
@testable import ScreenScribble

final class UpdateManagerTests: XCTestCase {
    func testSemanticVersionParsingAndComparison() {
        let v100 = SemanticVersion("v1.0.0")!
        let v110 = SemanticVersion("1.1.0")!
        let v111 = SemanticVersion("v1.1.1")!
        let v120Beta = SemanticVersion("v1.2.0-beta.1")!
        let v120 = SemanticVersion("1.2.0")!
        let v1100 = SemanticVersion("1.10.0")!

        XCTAssertLessThan(v100, v110)
        XCTAssertLessThan(v110, v111)
        XCTAssertLessThan(v111, v120Beta)
        XCTAssertLessThan(v120Beta, v120)
        XCTAssertLessThan(v120, v1100)
        XCTAssertEqual(SemanticVersion("1.2"), SemanticVersion("v1.2.0"))
        XCTAssertNil(SemanticVersion("not-a-version"))
    }

    func testChecksumParserExtractsMatchingSHA256() {
        let sample = """
        22770f3317ad4456d0607dc7eb9b8701aeeb318ad30b30e423f884dea655f581  ScreenScribble-v1.2.0-macos27-arm64.dmg
        e4156d12ab978ccfe89ef2a16ccfe814fa3e9d85dd8d21bbe051613c691d8535  ScreenScribble-v1.2.0-macos27-arm64.zip
        """

        XCTAssertEqual(
            ChecksumParser.expectedSHA256(for: "ScreenScribble-v1.2.0-macos27-arm64.zip", in: sample),
            "e4156d12ab978ccfe89ef2a16ccfe814fa3e9d85dd8d21bbe051613c691d8535"
        )
        XCTAssertNil(
            ChecksumParser.expectedSHA256(for: "ScreenScribble-v9.9.9-macos27-arm64.zip", in: sample)
        )
    }

    func testEmbeddedAppBundleVersionIsExpandedSemVer() {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String

        XCTAssertNotNil(shortVersion)
        XCTAssertNotNil(buildVersion)
        XCTAssertFalse(shortVersion?.contains("$(") ?? true, "Info.plist version placeholder was not expanded")
        let parsed = shortVersion.flatMap(SemanticVersion.init)
        XCTAssertNotNil(parsed, "CFBundleShortVersionString '\(shortVersion ?? "")' must be valid SemVer")
        XCTAssertGreaterThanOrEqual(parsed!, SemanticVersion("1.2.0")!)
    }

    @MainActor
    func testMenuItemTitleReflectsUpdateAvailability() {
        let suiteName = "com.screenscribble.tests.updater.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = UpdateManager(defaults: defaults)
        XCTAssertEqual(manager.menuItemTitle, "Check for Update")

        manager.status = .upToDate(currentVersion: "1.3.4")
        XCTAssertEqual(manager.menuItemTitle, "Check for Update")

        manager.status = .checking
        XCTAssertEqual(manager.menuItemTitle, "Checking for Update…")

        let release = GitHubReleaseInfo(
            tagName: "v1.4.0",
            version: SemanticVersion("1.4.0")!,
            htmlURL: URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/tag/v1.4.0")!,
            zipDownloadURL: URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v1.4.0/ScreenScribble-v1.4.0-macos27-arm64.zip")!,
            zipAssetName: "ScreenScribble-v1.4.0-macos27-arm64.zip",
            checksumURL: nil,
            releaseNotes: ""
        )
        manager.status = .updateAvailable(release)
        XCTAssertEqual(manager.menuItemTitle, "Update to v1.4.0")

        manager.status = .installing("Downloading v1.4.0…")
        XCTAssertEqual(manager.menuItemTitle, "Downloading v1.4.0…")
    }

    @MainActor
    func testUpdateSwapScriptResetsAccessibilityBeforeRelaunch() {
        let script = UpdateManager.swapScriptContents
        let swapRange = script.range(of: #"mv "$SRC" "$DST""#)
        let adhocGuardRange = script.range(of: #"Signature=adhoc"#)
        let accessibilityResetRange = script.range(of: #"/usr/bin/tccutil reset Accessibility "$BUNDLE_ID""#)
        let screenCaptureResetRange = script.range(of: #"/usr/bin/tccutil reset ScreenCapture "$BUNDLE_ID""#)
        let cameraResetRange = script.range(of: #"/usr/bin/tccutil reset Camera "$BUNDLE_ID""#)
        let microphoneResetRange = script.range(of: #"/usr/bin/tccutil reset Microphone "$BUNDLE_ID""#)
        let relaunchRange = script.range(of: #"/usr/bin/open -n "$DST""#)

        XCTAssertNotNil(swapRange)
        XCTAssertNotNil(adhocGuardRange)
        XCTAssertNotNil(accessibilityResetRange)
        XCTAssertNotNil(screenCaptureResetRange)
        XCTAssertNotNil(cameraResetRange)
        XCTAssertNotNil(microphoneResetRange)
        XCTAssertNil(script.range(of: "ListenEvent"))
        XCTAssertNotNil(relaunchRange)

        if let swapRange, let adhocGuardRange,
           let accessibilityResetRange, let screenCaptureResetRange,
           let cameraResetRange, let microphoneResetRange, let relaunchRange {
            XCTAssertLessThan(swapRange.upperBound, adhocGuardRange.lowerBound)
            XCTAssertLessThan(adhocGuardRange.upperBound, accessibilityResetRange.lowerBound)
            XCTAssertLessThan(accessibilityResetRange.upperBound, screenCaptureResetRange.lowerBound)
            XCTAssertLessThan(screenCaptureResetRange.upperBound, cameraResetRange.lowerBound)
            XCTAssertLessThan(cameraResetRange.upperBound, microphoneResetRange.lowerBound)
            XCTAssertLessThan(microphoneResetRange.upperBound, relaunchRange.lowerBound)
        }

        let cmd = KeystrokeMonitor.tccResetTerminalCommand(bundleID: "com.screenscribble.app")
        XCTAssertEqual(cmd, "tccutil reset Accessibility com.screenscribble.app")
    }

    @MainActor
    func testUpdateManagerDetectsVersionAndBuildUpdatesWithoutLooping() {
        let suiteName = "com.screenscribble.tests.updatedetect.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. Fresh install is not treated as an update.
        let fresh = UpdateManager(defaults: defaults)
        XCTAssertFalse(fresh.didJustUpdate)

        // 2. Relaunch on same version/build is not an update.
        let sameLaunch = UpdateManager(defaults: defaults)
        XCTAssertFalse(sameLaunch.didJustUpdate)

        // 3. Version change triggers `didJustUpdate` once, never looping after restart.
        defaults.set("0.9.0", forKey: "lastLaunchedVersion")
        let upgradedVersion = UpdateManager(defaults: defaults)
        XCTAssertTrue(upgradedVersion.didJustUpdate)
        let afterRestart = UpdateManager(defaults: defaults)
        XCTAssertFalse(afterRestart.didJustUpdate)

        // 4. Build number change (same marketing version) triggers `didJustUpdate` once.
        defaults.set("0", forKey: "lastLaunchedBuild")
        let upgradedBuild = UpdateManager(defaults: defaults)
        XCTAssertTrue(upgradedBuild.didJustUpdate)
        XCTAssertFalse(UpdateManager(defaults: defaults).didJustUpdate)

        // 5. Upgrade from older release that had completed onboarding without `lastLaunchedVersion`.
        defaults.removeObject(forKey: "lastLaunchedVersion")
        defaults.removeObject(forKey: "lastLaunchedBuild")
        defaults.set(true, forKey: "hasCompletedOnboarding")
        let legacyUpgrade = UpdateManager(defaults: defaults)
        XCTAssertTrue(legacyUpgrade.didJustUpdate)
        XCTAssertFalse(UpdateManager(defaults: defaults).didJustUpdate)
    }

    @MainActor
    func testPermissionsManagerResetAllAndOneByOneCycle() async {
        let suiteName = "com.screenscribble.tests.permissions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let resetServices = OSAllocatedUnfairLock<[String]>(initialState: [])
        var promptedKinds: [AppPermissionKind] = []
        var mockStatuses: [AppPermissionKind: AppPermissionStatus] = [
            .camera: .granted,
            .microphone: .granted,
            .accessibility: .granted,
            .screenRecording: .granted
        ]

        let manager = PermissionsManager(
            defaults: defaults,
            tccResetRunner: { service, _ in
                resetServices.withLock { $0.append(service) }
                return (0, "")
            },
            statusReader: { kind in
                mockStatuses[kind] ?? .notDetermined
            },
            promptRequester: { kind in
                promptedKinds.append(kind)
                if kind == .camera || kind == .microphone {
                    mockStatuses[kind] = .granted
                    return .granted
                }
                return .denied
            },
            settleDelay: .zero
        )

        XCTAssertEqual(manager.grantedCount, 4)
        XCTAssertTrue(manager.allGranted)

        // Simulate `tccutil reset` clearing all statuses prior to cycling.
        mockStatuses = [
            .camera: .notDetermined,
            .microphone: .notDetermined,
            .accessibility: .denied,
            .screenRecording: .denied
        ]

        await manager.resetAllAndCyclePermissions(
            reason: "App update to v1.11.10",
            waitForManualToggles: false
        )

        XCTAssertEqual(resetServices.withLock { $0 }, ["Accessibility", "ScreenCapture", "Camera", "Microphone"])
        XCTAssertEqual(promptedKinds, [.camera, .microphone, .accessibility, .screenRecording])
        XCTAssertTrue(manager.lastResetSucceeded)
        XCTAssertTrue(manager.needsRestartAfterGrant)
        XCTAssertEqual(manager.lastPermissionResetReason, "App update to v1.11.10")
        XCTAssertNotNil(manager.lastPermissionResetDate)
        XCTAssertEqual(manager.grantedCount, 2)
        XCTAssertEqual(manager.stepStates[.camera], .granted)
        XCTAssertEqual(manager.stepStates[.microphone], .granted)
        XCTAssertEqual(manager.stepStates[.accessibility], .awaitingToggle)
        XCTAssertEqual(manager.stepStates[.screenRecording], .awaitingToggle)

        // Reset tracking metadata persists across reloads.
        let reloaded = PermissionsManager(defaults: defaults, statusReader: { _ in .denied }, settleDelay: .zero)
        XCTAssertEqual(reloaded.lastPermissionResetReason, "App update to v1.11.10")
        XCTAssertNotNil(reloaded.lastPermissionResetDate)

        // Verify waiting manual cycle auto-advances on grant and finishes via `advanceCycleStep`.
        let cycleTask = Task { @MainActor in
            await manager.cyclePermissions(kinds: [.accessibility, .screenRecording], waitForManualToggles: true)
        }
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(manager.activeCycleKind, .accessibility)
        mockStatuses[.accessibility] = .granted
        manager.refreshAllStatuses()
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(manager.activeCycleKind, .screenRecording)
        manager.advanceCycleStep(markSkipped: true)
        await cycleTask.value
        XCTAssertFalse(manager.isCycling)
        XCTAssertEqual(manager.stepStates[.accessibility], .granted)
        XCTAssertEqual(manager.stepStates[.screenRecording], .skipped)

        // POSIX-safe terminal reset command formatting.
        XCTAssertEqual(
            PermissionsManager.tccResetTerminalCommand(bundleID: "com.screenscribble.app"),
            "tccutil reset Accessibility com.screenscribble.app && tccutil reset ScreenCapture com.screenscribble.app && tccutil reset Camera com.screenscribble.app && tccutil reset Microphone com.screenscribble.app"
        )
        XCTAssertTrue(
            PermissionsManager.tccResetTerminalCommand(bundleID: "bad id;rm")
                .contains("'bad id;rm'")
        )
    }

    @MainActor
    func testSettingsWindowMissionControlAndPermissionPopupAlwaysOnTop() {
        let settingsWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        settingsWin.level = .floating
        settingsWin.collectionBehavior = [.transient, .ignoresCycle]
        settingsWin.isExcludedFromWindowsMenu = true

        SettingsWindowController.configureWindowForMissionControl(settingsWin)
        XCTAssertEqual(settingsWin.level, .normal)
        XCTAssertTrue(settingsWin.collectionBehavior.contains(.managed))
        XCTAssertTrue(settingsWin.collectionBehavior.contains(.participatesInCycle))
        XCTAssertTrue(settingsWin.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertFalse(settingsWin.collectionBehavior.contains(.transient))
        XCTAssertFalse(settingsWin.collectionBehavior.contains(.stationary))
        XCTAssertFalse(settingsWin.collectionBehavior.contains(.ignoresCycle))
        XCTAssertFalse(settingsWin.isExcludedFromWindowsMenu)
        XCTAssertFalse(settingsWin.hidesOnDeactivate)

        let popupWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 420),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        PermissionOnboardingWindowController.configurePopupWindow(popupWin, systemPromptActive: false)
        XCTAssertEqual(popupWin.level, .modalPanel)
        XCTAssertGreaterThan(popupWin.level.rawValue, NSWindow.Level.floating.rawValue)
        XCTAssertTrue(popupWin.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(popupWin.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(popupWin.hidesOnDeactivate)

        // While macOS shows a native system TCC alert, popup lowers to .floating (still above normal windows)
        // so the OS dialog is strictly on top.
        PermissionOnboardingWindowController.configurePopupWindow(popupWin, systemPromptActive: true)
        XCTAssertEqual(popupWin.level, .floating)
        XCTAssertGreaterThan(popupWin.level.rawValue, NSWindow.Level.normal.rawValue)
        XCTAssertLessThan(popupWin.level.rawValue, NSWindow.Level.modalPanel.rawValue)

        XCTAssertTrue(SettingsView.SettingsTab.allCases.contains(.permissions))
        for symbol in ["checkmark.shield", "checkmark.shield.fill", "shield.lefthalf.filled", "signature", "clock.arrow.circlepath", "arrow.counterclockwise.circle", "play.circle", "accessibility"] {
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "Missing SF Symbol: \(symbol)")
        }
    }

    @MainActor
    func testSessionStateResetAllSettingsToDefaultsAndTracking() {
        let suiteName = "com.screenscribble.tests.resetsettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults, debouncePersistence: false)
        state.penColor = .blue
        state.penWidth = .thick
        state.sharpiePersistent = false
        state.boardPattern = .grid
        state.showKeystrokes = true
        state.keystrokeMaxCount = 9
        state.setCameraSelected(true, for: "cam-test", name: "Desk Cam")
        var profile = state.profile(for: "cam-test")
        profile.caption = CameraCaptionStyle(text: "Host", fontSize: 22, isBold: true)
        state.setProfile(profile, for: "cam-test")
        state.virtualDisplayPreset = .hd720
        state.virtualDisplayAutoHideMenuBar = true
        state.virtualDisplayAutoHideDock = true
        state.recordingFrameRate = .fps30
        state.recordMicrophone = true
        state.hasUsedScreenRecording = true
        state.setShortcut(KeyShortcut(keyCode: 0, carbonModifiers: 0), for: .pen)

        let perms = PermissionsManager(defaults: defaults, statusReader: { _ in .denied }, settleDelay: .zero)
        XCTAssertNil(perms.lastSettingsResetDate)

        state.resetAllSettingsToDefaults()
        perms.recordSettingsReset()

        XCTAssertEqual(state.penColor, .red)
        XCTAssertEqual(state.penWidth, .medium)
        XCTAssertTrue(state.sharpiePersistent)
        XCTAssertEqual(state.boardPattern, .dots)
        XCTAssertFalse(state.showKeystrokes)
        XCTAssertEqual(state.keystrokeMaxCount, 5)
        XCTAssertTrue(state.selectedCameraIDs.isEmpty)
        XCTAssertTrue(state.enabledCameraIDs.isEmpty)
        XCTAssertTrue(state.cameraProfiles.isEmpty)
        XCTAssertEqual(state.virtualDisplayPreset, .fhd1080)
        XCTAssertFalse(state.virtualDisplayAutoHideMenuBar)
        XCTAssertFalse(state.virtualDisplayAutoHideDock)
        XCTAssertEqual(state.recordingFrameRate, .fps60)
        XCTAssertFalse(state.recordMicrophone)
        XCTAssertFalse(state.hasUsedScreenRecording)
        XCTAssertEqual(state.shortcut(for: .pen), ShortcutAction.pen.defaultShortcut)
        XCTAssertTrue(state.hasCompletedOnboarding)
        XCTAssertTrue(state.isAppEnabled)

        let reloaded = SessionState(defaults: defaults)
        XCTAssertEqual(reloaded.penColor, .red)
        XCTAssertTrue(reloaded.selectedCameraIDs.isEmpty)
        XCTAssertFalse(reloaded.virtualDisplayAutoHideMenuBar)
        XCTAssertTrue(reloaded.hasCompletedOnboarding)

        let reloadedPerms = PermissionsManager(defaults: defaults, statusReader: { _ in .denied }, settleDelay: .zero)
        XCTAssertNotNil(reloadedPerms.lastSettingsResetDate)
    }

    func testSemanticVersionBuildMetadataAndStrictChecksumParser() {
        XCTAssertEqual(SemanticVersion("1.2.3+build.45"), SemanticVersion("1.2.3"))
        XCTAssertNil(SemanticVersion("1.abc.3"))
        XCTAssertNil(SemanticVersion("1..3"))
        XCTAssertNil(SemanticVersion("1.-2.3"))
        XCTAssertLessThan(SemanticVersion("1.0.0-alpha.1")!, SemanticVersion("1.0.0-alpha.beta")!)
        XCTAssertLessThan(SemanticVersion("1.0.0-alpha.2")!, SemanticVersion("1.0.0-alpha.10")!)

        let upperDigest = "E4156D12AB978CCFE89EF2A16CCFE814FA3E9D85DD8D21BBE051613C691D8535"
        let crlfSample = "\(upperDigest) *./ScreenScribble-v1.2.0-macos27-arm64.zip\r\n"
        XCTAssertEqual(
            ChecksumParser.expectedSHA256(for: "ScreenScribble-v1.2.0-macos27-arm64.zip", in: crlfSample),
            upperDigest.lowercased()
        )
        let doubleStar = "\(upperDigest) **ScreenScribble-v1.2.0-macos27-arm64.zip\n"
        XCTAssertNil(ChecksumParser.expectedSHA256(for: "ScreenScribble-v1.2.0-macos27-arm64.zip", in: doubleStar))
        let nonHex = String(repeating: "z", count: 64) + "  ScreenScribble-v1.2.0-macos27-arm64.zip\n"
        XCTAssertNil(ChecksumParser.expectedSHA256(for: "ScreenScribble-v1.2.0-macos27-arm64.zip", in: nonHex))
    }
}
