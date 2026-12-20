import AppKit
import CryptoKit
import os
import XCTest
@testable import ScreenScribble

private final class MockUpdateURLProtocol: URLProtocol {
    static let handler = OSAllocatedUnfairLock<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(initialState: nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler = Self.handler.withLock { $0 }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            // Deliver data in multiple slices to exercise incremental streaming.
            let sliceSize = 32_768
            var offset = 0
            while offset < data.count {
                let end = min(offset + sliceSize, data.count)
                client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
                offset = end
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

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

        manager.status = .readyToInstallDMG(
            release,
            fileURL: URL(fileURLWithPath: "/tmp/ScreenScribble-v1.4.0.dmg"),
            checksumVerified: true
        )
        XCTAssertEqual(manager.menuItemTitle, "Open v1.4.0 Installer")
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
        for _ in 0..<50 where manager.activeCycleKind != .accessibility || manager.stepStates[.accessibility] != .awaitingToggle {
            await Task.yield()
        }
        XCTAssertEqual(manager.activeCycleKind, .accessibility)
        mockStatuses[.accessibility] = .granted
        manager.refreshAllStatuses()
        for _ in 0..<50 where manager.activeCycleKind != .screenRecording || manager.stepStates[.screenRecording] != .awaitingToggle {
            await Task.yield()
        }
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
        state.boardThemePreference = .dark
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
        XCTAssertEqual(state.boardThemePreference, .system)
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
        XCTAssertEqual(reloaded.boardThemePreference, .system)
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

    func testParseSHA256SumsTableCoversSeparatorsCaseAndInvalidLines() {
        let digestA = "22770F3317AD4456D0607DC7EB9B8701AEEB318AD30B30E423F884DEA655F581"
        let digestB = "e4156d12ab978ccfe89ef2a16ccfe814fa3e9d85dd8d21bbe051613c691d8535"
        let digestC = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let sample = """
        \(digestA)  ScreenScribble-v2.0.0-macos27-arm64.dmg
        \(digestB)\t*ScreenScribble-v2.0.0-macos27-arm64.zip
        \(digestC)  *./ScreenScribble-v2.0.0-universal.zip\r
        deadbeef  too-short.zip
        \(String(repeating: "g", count: 64))  non-hex.zip
        malformed-line-without-separator
        """

        let table = ChecksumParser.parseSHA256Sums(sample)
        XCTAssertEqual(table.count, 3)
        XCTAssertEqual(table["ScreenScribble-v2.0.0-macos27-arm64.dmg"], digestA.lowercased())
        XCTAssertEqual(table["ScreenScribble-v2.0.0-macos27-arm64.zip"], digestB)
        XCTAssertEqual(table["ScreenScribble-v2.0.0-universal.zip"], digestC)
        XCTAssertNil(table["too-short.zip"])
        XCTAssertNil(table["non-hex.zip"])
    }

    func testSemanticVersionUppercaseVAndSinglePartVersions() {
        XCTAssertEqual(SemanticVersion("V2"), SemanticVersion("2.0.0"))
        XCTAssertEqual(SemanticVersion("v3.4+meta.9"), SemanticVersion("3.4.0"))
        XCTAssertLessThan(SemanticVersion("1.2.0-rc.1+build.1")!, SemanticVersion("1.2.0")!)
        XCTAssertNil(SemanticVersion("1.2.3+"))
        XCTAssertNil(SemanticVersion("1.2.3-"))
    }

    func testSelectMacAssetsPrefersMacOSIgnoresIOSAndPrefersSHA256Sums() {
        let assets = [
            UpdateReleaseAsset(name: "ScreenScribble-v2.0.0-iOS-arm64.ipa", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/ScreenScribble-v2.0.0-iOS-arm64.ipa"),
            UpdateReleaseAsset(name: "ScreenScribble-v2.0.0-ios18.zip", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/ScreenScribble-v2.0.0-ios18.zip"),
            UpdateReleaseAsset(name: "ScreenScribble-v2.0.0-generic.zip", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/ScreenScribble-v2.0.0-generic.zip"),
            UpdateReleaseAsset(name: "ScreenScribble-v2.0.0-macos27-arm64.zip", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/ScreenScribble-v2.0.0-macos27-arm64.zip"),
            UpdateReleaseAsset(name: "ScreenScribble-v2.0.0-generic.dmg", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/ScreenScribble-v2.0.0-generic.dmg"),
            UpdateReleaseAsset(name: "ScreenScribble-v2.0.0-macOS-arm64.dmg", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/ScreenScribble-v2.0.0-macOS-arm64.dmg"),
            UpdateReleaseAsset(name: "ScreenScribble-v2.0.0-SHA256.txt", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/ScreenScribble-v2.0.0-SHA256.txt"),
            UpdateReleaseAsset(name: "SHA256SUMS.txt", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/SHA256SUMS.txt")
        ]

        let selected = UpdateReleaseHelper.selectMacAssets(from: assets)
        XCTAssertEqual(selected.zipAsset?.name, "ScreenScribble-v2.0.0-macos27-arm64.zip")
        XCTAssertEqual(selected.dmgAsset?.name, "ScreenScribble-v2.0.0-macOS-arm64.dmg")
        XCTAssertEqual(selected.checksumAsset?.name, "SHA256SUMS.txt")

        // Falls back to legacy per-tag SHA256 file when SHA256SUMS.txt is absent, and ignores iOS-only zips.
        let legacyAssets = [
            UpdateReleaseAsset(name: "App-ios-arm64.zip", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v1.0.0/App-ios-arm64.zip"),
            UpdateReleaseAsset(name: "App-v1.0.0-SHA256.txt", browserDownloadURL: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v1.0.0/App-v1.0.0-SHA256.txt")
        ]
        let legacySelected = UpdateReleaseHelper.selectMacAssets(from: legacyAssets)
        XCTAssertNil(legacySelected.zipAsset)
        XCTAssertEqual(legacySelected.checksumAsset?.name, "App-v1.0.0-SHA256.txt")
    }

    func testShellQuotingAndPrivilegedSwapCommandHandleSpacesApostrophesAndQuotes() throws {
        let trickyApp = "/Applications/Piyush's Apps/Screen \"Scribble\" $1.app"
        let trickyNew = "/tmp/stage dir/it's\\new/ScreenScribble.app"
        let trickyBackup = "/Applications/Piyush's Apps/.backup-'123'.app"
        let trickyStage = "/tmp/stage dir/it's\\new"

        XCTAssertEqual(UpdateShellQuoting.shQuote("plain"), "'plain'")
        XCTAssertEqual(UpdateShellQuoting.shQuote("Bob's App"), "'Bob'\\''s App'")
        XCTAssertEqual(UpdateShellQuoting.escapeForAppleScript(#"a\b "c""#), #"a\\b \"c\""#)

        let shellCmd = UpdateShellQuoting.privilegedSwapShellCommand(
            appPath: trickyApp,
            newAppPath: trickyNew,
            backupPath: trickyBackup,
            stagePath: trickyStage
        )
        XCTAssertTrue(shellCmd.contains("/usr/bin/ditto"))
        XCTAssertTrue(shellCmd.contains("/usr/bin/xattr -dr com.apple.quarantine"))
        XCTAssertTrue(shellCmd.contains("/bin/chmod +x"))
        XCTAssertTrue(shellCmd.contains("'Piyush'\\''s Apps'") || shellCmd.contains("Piyush'\\''s Apps"))
        // Critical: never run tccutil as root inside do shell script ... with administrator privileges.
        XCTAssertFalse(shellCmd.contains("tccutil"))

        let appleScript = UpdateShellQuoting.appleScriptSource(forShellCommand: shellCmd)
        XCTAssertTrue(appleScript.hasPrefix("do shell script \""))
        XCTAssertTrue(appleScript.hasSuffix("\" with administrator privileges"))
        XCTAssertTrue(appleScript.contains(#"\\"#))
        XCTAssertTrue(appleScript.contains(#"\""#))

        // Verify POSIX /bin/sh parses swap script, relaunch script, and privileged one-liner with zero syntax errors.
        for script in [UpdateManager.swapScriptContents, UpdateManager.relaunchScriptContents, shellCmd] {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-n", "-c", script]
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, "Shell syntax check failed for script:\n\(script)")
        }

        // Verify swapScriptContents includes cross-volume ditto fallback, quarantine removal, chmod +x, and no tccutil All.
        XCTAssertTrue(UpdateManager.swapScriptContents.contains("/usr/bin/ditto \"$SRC\" \"$DST\""))
        XCTAssertTrue(UpdateManager.swapScriptContents.contains("/usr/bin/xattr -dr com.apple.quarantine \"$DST\""))
        XCTAssertTrue(UpdateManager.swapScriptContents.contains("/bin/chmod +x \"$DST/Contents/MacOS/\"*"))
        XCTAssertFalse(UpdateManager.swapScriptContents.contains("tccutil reset All"))

        // Verify unprivileged relaunch helper resets only the exact 4 TCC services behind the ad-hoc guard.
        let relaunch = UpdateManager.relaunchScriptContents
        XCTAssertTrue(relaunch.contains("Signature=adhoc"))
        for svc in ["Accessibility", "ScreenCapture", "Camera", "Microphone"] {
            XCTAssertTrue(relaunch.contains("/usr/bin/tccutil reset \(svc) \"$BUNDLE_ID\""))
        }
        XCTAssertFalse(relaunch.contains("ListenEvent"))
        XCTAssertFalse(relaunch.contains("tccutil reset All"))
    }

    @MainActor
    func testAdHocCDHashUpdateGuardPreventsResetLoops() {
        let suiteName = "com.screenscribble.tests.cdhash.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Initial launch stores CDHash without triggering update.
        let first = UpdateManager(defaults: defaults, currentCDHash: "aaaa1111", isAdHocSigned: true)
        XCTAssertFalse(first.didJustUpdate)

        // Same version/build/CDHash does not trigger update.
        let same = UpdateManager(defaults: defaults, currentCDHash: "aaaa1111", isAdHocSigned: true)
        XCTAssertFalse(same.didJustUpdate)

        // New CDHash on same version/build triggers once for ad-hoc builds, then clears.
        let rebuilt = UpdateManager(defaults: defaults, currentCDHash: "bbbb2222", isAdHocSigned: true)
        XCTAssertTrue(rebuilt.didJustUpdate)
        let afterRebuild = UpdateManager(defaults: defaults, currentCDHash: "bbbb2222", isAdHocSigned: true)
        XCTAssertFalse(afterRebuild.didJustUpdate)

        // Non-ad-hoc (Developer ID) builds ignore same-version CDHash mismatch.
        let signed = UpdateManager(defaults: defaults, currentCDHash: "cccc3333", isAdHocSigned: false)
        XCTAssertFalse(signed.didJustUpdate)
    }

    @MainActor
    func testSkippedVersionSuppressesSilentCheckOnly() async {
        let suiteName = "com.screenscribble.tests.skip.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockUpdateURLProtocol.self]
        let mockSession = URLSession(configuration: config)
        defer {
            mockSession.invalidateAndCancel()
            MockUpdateURLProtocol.handler.withLock { $0 = nil }
        }

        let payload = """
        {
          "tag_name": "v99.1.0",
          "html_url": "https://github.com/pyjamacafe/ScreenScribble/releases/tag/v99.1.0",
          "body": "Notes",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "ScreenScribble-v99.1.0-macos27-arm64.zip",
              "browser_download_url": "https://github.com/pyjamacafe/ScreenScribble/releases/download/v99.1.0/ScreenScribble-v99.1.0-macos27-arm64.zip"
            },
            {
              "name": "ScreenScribble-v99.1.0-macos27-arm64.dmg",
              "browser_download_url": "https://github.com/pyjamacafe/ScreenScribble/releases/download/v99.1.0/ScreenScribble-v99.1.0-macos27-arm64.dmg"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/pyjamacafe/ScreenScribble/releases/download/v99.1.0/SHA256SUMS.txt"
            }
          ]
        }
        """.data(using: .utf8)!

        MockUpdateURLProtocol.handler.withLock { handler in
            handler = { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, payload)
            }
        }

        let manager = UpdateManager(defaults: defaults, session: mockSession)
        await manager.checkForUpdates(userInitiated: false)
        guard let release = manager.availableRelease else {
            return XCTFail("Expected v99.1.0 update to be detected")
        }
        XCTAssertEqual(release.dmgAssetName, "ScreenScribble-v99.1.0-macos27-arm64.dmg")

        manager.skipVersion(release)
        XCTAssertEqual(manager.status, .idle)

        // Silent background check stays suppressed for the skipped version.
        await manager.checkForUpdates(userInitiated: false)
        XCTAssertEqual(manager.status, .idle)

        // Explicit user-initiated check still surfaces the update.
        await manager.checkForUpdates(userInitiated: true)
        XCTAssertEqual(manager.availableRelease?.tagName, "v99.1.0")
    }

    @MainActor
    func testStreamingDownloadIncrementalSHA256AndMismatchCleanup() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockUpdateURLProtocol.self]
        let mockSession = URLSession(configuration: config)
        defer {
            mockSession.invalidateAndCancel()
            MockUpdateURLProtocol.handler.withLock { $0 = nil }
        }

        // 150 KiB spans 3 incremental 64 KiB hash buffers (65,536 + 65,536 + 22,528).
        let payload = Data((0..<153_600).map { UInt8($0 & 0xFF) })
        let expectedDigest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let zipURL = URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v99.2.0/ScreenScribble-v99.2.0-macos27-arm64.zip")!
        let sumsURL = URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v99.2.0/SHA256SUMS.txt")!
        let wrongDigest = String(repeating: "0", count: 64)
        let badSumsData = "\(wrongDigest)  ScreenScribble-v99.2.0-macos27-arm64.zip\n".data(using: .utf8)!

        MockUpdateURLProtocol.handler.withLock { handler in
            handler = { request in
                if request.url == sumsURL {
                    let resp = HTTPURLResponse(url: sumsURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (resp, badSumsData)
                }
                if request.url == zipURL {
                    let resp = HTTPURLResponse(
                        url: zipURL,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Length": "\(payload.count)"]
                    )!
                    return (resp, payload)
                }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (resp, Data())
            }
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ScreenScribbleStreamTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dest = tempDir.appendingPathComponent("archive.zip")
        let progressSamples = OSAllocatedUnfairLock<[(Int64, Int64)]>(initialState: [])
        let actualDigest = try await UpdateManager.streamDownloadWithSHA256(
            request: URLRequest(url: zipURL),
            to: dest,
            session: mockSession,
            progressThrottleSeconds: 0
        ) { received, total in
            progressSamples.withLock { $0.append((received, total)) }
        }

        XCTAssertEqual(actualDigest, expectedDigest)
        XCTAssertEqual(try Data(contentsOf: dest), payload)
        XCTAssertEqual(progressSamples.withLock { $0.last?.0 }, Int64(payload.count))
        XCTAssertEqual(progressSamples.withLock { $0.last?.1 }, Int64(payload.count))

        // Verify installAndRelaunch deletes the downloaded file & staging dir immediately on SHA-256 mismatch.
        let updatesRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UpdateManager.updatesStagingRootName, isDirectory: true)
        let beforeEntries = Set((try? FileManager.default.contentsOfDirectory(atPath: updatesRoot.path)) ?? [])

        let suiteName = "com.screenscribble.tests.mismatch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = UpdateManager(defaults: defaults, session: mockSession)
        let release = GitHubReleaseInfo(
            tagName: "v99.2.0",
            version: SemanticVersion("99.2.0")!,
            htmlURL: URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/tag/v99.2.0")!,
            zipDownloadURL: zipURL,
            zipAssetName: "ScreenScribble-v99.2.0-macos27-arm64.zip",
            checksumURL: sumsURL,
            releaseNotes: ""
        )
        await manager.installAndRelaunch(release)

        XCTAssertEqual(manager.status, .failed("SHA-256 verification failed. The downloaded file was deleted."))
        let afterEntries = Set((try? FileManager.default.contentsOfDirectory(atPath: updatesRoot.path)) ?? [])
        XCTAssertEqual(afterEntries, beforeEntries)

        // Verify restoreExecutablePermissions restores 0o755 on Contents/MacOS regular files.
        let fakeApp = tempDir.appendingPathComponent("Fake.app", isDirectory: true)
        let macOSDir = fakeApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        let binURL = macOSDir.appendingPathComponent("ScreenScribble")
        try Data("#!/bin/sh\n".utf8).write(to: binURL)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: binURL.path)

        try UpdateManager.restoreExecutablePermissions(inAppBundle: fakeApp)
        let attrs = try FileManager.default.attributesOfItem(atPath: binURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o755)
    }

    @MainActor
    func testCachedBundleSigningIdentityMatchesDirectQueryAndPermissionsManager() {
        let cached = UpdateManager.cachedBundleSigningIdentity
        let direct = UpdateManager.bundleSigningIdentity(bundleURL: Bundle.main.bundleURL)
        XCTAssertEqual(cached, direct)
        XCTAssertEqual(UpdateManager.isBundleAdHocSigned(), cached.isAdHocSigned)
        XCTAssertEqual(UpdateManager.currentBundleCDHashHex(), cached.cdHashHex)

        let suiteName = "com.screenscribble.tests.signingCache.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let permissions = PermissionsManager(
            defaults: defaults,
            statusReader: { _ in .granted }
        )
        XCTAssertEqual(permissions.isAdHocSigned, cached.isAdHocSigned)

        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("NonExistent-\(UUID().uuidString).app", isDirectory: true)
        let missingIdentity = UpdateManager.bundleSigningIdentity(bundleURL: missingURL)
        XCTAssertFalse(missingIdentity.isAdHocSigned)
        XCTAssertNil(missingIdentity.cdHashHex)
    }

    @MainActor
    func testAccessibilityOptionsAndMacOS273SystemProtectionLabels() {
        let promptKey = "AXTrustedCheckOptionPrompt"
        let checkOnly = PermissionsManager.accessibilityOptions(prompt: false)
        let withPrompt = PermissionsManager.accessibilityOptions(prompt: true)

        XCTAssertNil(checkOnly[promptKey])
        XCTAssertEqual(withPrompt[promptKey] as? Bool, true)

        if #available(macOS 27.3, *) {
            XCTAssertEqual(checkOnly.count, 1)
            XCTAssertEqual(withPrompt.count, 2)
            for (key, value) in checkOnly {
                XCTAssertFalse(key.isEmpty)
                XCTAssertFalse((value as? String ?? "").isEmpty)
            }
            XCTAssertEqual(AppPermissionKind.accessibility.title, "System & App Protection Override")
            XCTAssertEqual(AppPermissionKind.accessibility.shortTitle, "System Protection")
            XCTAssertNotNil(AppPermissionKind.accessibility.setupTip)
        } else {
            XCTAssertEqual(AppPermissionKind.accessibility.title, "Accessibility (Device Control & Data Access)")
            XCTAssertEqual(AppPermissionKind.accessibility.shortTitle, "Accessibility")
            XCTAssertNil(AppPermissionKind.accessibility.setupTip)
        }
        XCTAssertNil(AppPermissionKind.camera.setupTip)
    }

    // MARK: - v2.0.0 Audit Regression Tests (C3, H6, H7, H8, M1, M14, M15, L1, L10)

    func testC3MakeTCCResetRunnerHandlesMissingExecutableStderrAndConcurrentRuns() async throws {
        // 1. Nonexistent binary must return (-1, "") immediately without deadlocking on an open pipe write FD.
        let missingURL = URL(fileURLWithPath: "/nonexistent/screenscribble-missing-\(UUID().uuidString)")
        let missingRunner = PermissionsManager.makeTCCResetRunner(executableURL: missingURL)
        let missingOutcome = await missingRunner("Camera", "com.screenscribble.tests")
        XCTAssertEqual(missingOutcome.exitCode, -1)
        XCTAssertEqual(missingOutcome.stderr, "")

        // 2. Normal zero-exit executable (/usr/bin/true).
        let trueRunner = PermissionsManager.makeTCCResetRunner(executableURL: URL(fileURLWithPath: "/usr/bin/true"))
        let trueOutcome = await trueRunner("Camera", "com.screenscribble.tests")
        XCTAssertEqual(trueOutcome.exitCode, 0)
        XCTAssertEqual(trueOutcome.stderr, "")

        // 3. Stderr-emitting non-zero executable stressed concurrently (no readabilityHandler / EBADF SIGABRT).
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenScribbleC3Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptURL = tempDir.appendingPathComponent("fake-tccutil.sh")
        let script = """
        #!/bin/sh
        echo "Failed to reset $2 for $3" >&2
        exit 7
        """
        try Data(script.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: scriptURL.path)

        let stderrRunner = PermissionsManager.makeTCCResetRunner(executableURL: scriptURL)
        await withTaskGroup(of: (Int32, String).self) { group in
            for idx in 0..<24 {
                group.addTask {
                    await stderrRunner("Camera", "com.screenscribble.tests.\(idx)")
                }
            }
            var count = 0
            for await (code, errText) in group {
                XCTAssertEqual(code, 7)
                XCTAssertTrue(errText.hasPrefix("Failed to reset Camera for com.screenscribble.tests."))
                count += 1
            }
            XCTAssertEqual(count, 24)
        }
    }

    @MainActor
    func testH6PathBAdminCancelSkipsTeardownAndSuccessRunsTeardownAfterApproval() async throws {
        let suiteName = "com.screenscribble.tests.h6.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockUpdateURLProtocol.self]
        let mockSession = URLSession(configuration: config)
        defer {
            mockSession.invalidateAndCancel()
            MockUpdateURLProtocol.handler.withLock { $0 = nil }
        }

        // Build a minimal ad-hoc signed .app archive matching Bundle.main.bundleIdentifier.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenScribbleH6Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bundleID = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let stagedApp = tempDir.appendingPathComponent("ScreenScribble.app", isDirectory: true)
        let contentsDir = stagedApp.appendingPathComponent("Contents", isDirectory: true)
        let macOSDir = contentsDir.appendingPathComponent("Contents_MacOS_placeholder").deletingLastPathComponent().appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleIdentifier</key>
            <string>\(bundleID)</string>
            <key>CFBundleExecutable</key>
            <string>ScreenScribble</string>
            <key>CFBundleName</key>
            <string>ScreenScribble</string>
            <key>CFBundlePackageType</key>
            <string>APPL</string>
            <key>CFBundleShortVersionString</key>
            <string>99.3.0</string>
            <key>CFBundleVersion</key>
            <string>9930</string>
        </dict>
        </plist>
        """
        try Data(infoPlist.utf8).write(to: contentsDir.appendingPathComponent("Info.plist"))
        let execURL = macOSDir.appendingPathComponent("ScreenScribble")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: execURL.path)

        let signProc = Process()
        signProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signProc.arguments = ["--force", "--sign", "-", stagedApp.path]
        try signProc.run()
        signProc.waitUntilExit()
        XCTAssertEqual(signProc.terminationStatus, 0)

        let zipArchiveURL = tempDir.appendingPathComponent("ScreenScribble-v99.3.0-macos27-arm64.zip")
        let dittoProc = Process()
        dittoProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        dittoProc.arguments = ["-c", "-k", "--keepParent", stagedApp.path, zipArchiveURL.path]
        try dittoProc.run()
        dittoProc.waitUntilExit()
        XCTAssertEqual(dittoProc.terminationStatus, 0)

        let zipData = try Data(contentsOf: zipArchiveURL)
        let zipSHA = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
        let zipRemoteURL = URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v99.3.0/ScreenScribble-v99.3.0-macos27-arm64.zip")!
        let sumsRemoteURL = URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v99.3.0/SHA256SUMS.txt")!
        let sumsData = "\(zipSHA)  ScreenScribble-v99.3.0-macos27-arm64.zip\n".data(using: .utf8)!

        MockUpdateURLProtocol.handler.withLock { handler in
            handler = { request in
                if request.url == zipRemoteURL {
                    let resp = HTTPURLResponse(url: zipRemoteURL, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "\(zipData.count)"])!
                    return (resp, zipData)
                }
                if request.url == sumsRemoteURL {
                    let resp = HTTPURLResponse(url: sumsRemoteURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (resp, sumsData)
                }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (resp, Data())
            }
        }

        let release = GitHubReleaseInfo(
            tagName: "v99.3.0",
            version: SemanticVersion("99.3.0")!,
            htmlURL: URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/tag/v99.3.0")!,
            zipDownloadURL: zipRemoteURL,
            zipAssetName: "ScreenScribble-v99.3.0-macos27-arm64.zip",
            checksumURL: sumsRemoteURL,
            releaseNotes: ""
        )

        let controller = AppController(state: SessionState(defaults: defaults))
        let manager = UpdateManager(defaults: defaults, session: mockSession)
        manager.targetParentWritableOverride = false

        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        manager.onBeforeTerminate = { [weak controller] in
            events.withLock { $0.append("onBeforeTerminate") }
            await controller?.prepareForTermination()
        }
        manager.onCancelTermination = { [weak controller] in
            events.withLock { $0.append("onCancelTermination") }
            controller?.cancelTerminationPreparation()
        }

        // 1. User clicks Cancel on the macOS administrator prompt (-128): teardown must NOT run.
        manager.privilegedAppleScriptExecutor = { _ in
            events.withLock { $0.append("privilegedPromptCancelled") }
            throw UpdateManager.UpdateError.privilegedInstallCancelled
        }
        manager.processExitHandler = { code in
            events.withLock { $0.append("exit(\(code))") }
        }

        await manager.installAndRelaunch(release)
        XCTAssertEqual(events.withLock { $0 }, ["privilegedPromptCancelled"])
        XCTAssertFalse(controller.hasCompletedTerminationPreparation)
        XCTAssertNil(defaults.string(forKey: "pendingUpdatedVersion"))
        XCTAssertEqual(manager.status, .failed("Administrator approval was cancelled. ScreenScribble was not modified."))

        // 2. User approves admin prompt, then post-teardown relaunch helper throws -> onCancelTermination unlatches quit flag.
        events.withLock { $0.removeAll() }
        manager.privilegedAppleScriptExecutor = { _ in
            events.withLock { $0.append("privilegedApproved") }
        }
        manager.relaunchHelperSpawner = { _, _, _ in
            events.withLock { $0.append("relaunchHelperFailed") }
            throw UpdateManager.UpdateError.processFailed("/usr/bin/nohup", 1)
        }

        await manager.installAndRelaunch(release)
        XCTAssertEqual(
            events.withLock { $0 },
            ["privilegedApproved", "onBeforeTerminate", "relaunchHelperFailed", "onCancelTermination"]
        )
        XCTAssertFalse(controller.hasCompletedTerminationPreparation, "Quit cleanup flag must unlatch if post-teardown launch fails")

        // 3. Full Path B success runs privileged approval FIRST, then onBeforeTerminate, relaunch helper, and exit(0).
        events.withLock { $0.removeAll() }
        manager.relaunchHelperSpawner = { _, _, _ in
            events.withLock { $0.append("relaunchHelperSpawned") }
        }
        await manager.installAndRelaunch(release)
        XCTAssertEqual(
            events.withLock { $0 },
            ["privilegedApproved", "onBeforeTerminate", "relaunchHelperSpawned", "exit(0)"]
        )
        XCTAssertTrue(controller.hasCompletedTerminationPreparation)
    }

    @MainActor
    func testCheckForUpdatesRejectsUntrustedURLAndSymlinkBundle() async throws {
        let suiteName = "com.screenscribble.tests.untrusted.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockUpdateURLProtocol.self]
        let mockSession = URLSession(configuration: config)
        defer {
            mockSession.invalidateAndCancel()
            MockUpdateURLProtocol.handler.withLock { $0 = nil }
        }

        let untrustedPayload = """
        {
          "tag_name": "v99.4.0",
          "html_url": "https://github.com/pyjamacafe/ScreenScribble/releases/tag/v99.4.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "ScreenScribble-v99.4.0-macos27-arm64.zip",
              "browser_download_url": "https://evil.example.com/ScreenScribble-v99.4.0-macos27-arm64.zip"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/pyjamacafe/ScreenScribble/releases/download/v99.4.0/SHA256SUMS.txt"
            }
          ]
        }
        """.data(using: .utf8)!

        MockUpdateURLProtocol.handler.withLock { handler in
            handler = { request in
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, untrustedPayload)
            }
        }

        let manager = UpdateManager(defaults: defaults, session: mockSession)
        await manager.checkForUpdates(userInitiated: true)
        XCTAssertEqual(manager.status, .failed("Refused update URL outside trusted GitHub HTTPS hosts."))

        // Verify extractAndPrepareStagedApp rejects a zip whose .app entry is a symbolic link.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenScribbleSymlinkTest-\(UUID().uuidString)", isDirectory: true)
        let srcDir = tempDir.appendingPathComponent("src", isDirectory: true)
        let extractDir = tempDir.appendingPathComponent("extract", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let symlinkApp = srcDir.appendingPathComponent("ScreenScribble.app")
        try FileManager.default.createSymbolicLink(atPath: symlinkApp.path, withDestinationPath: "/Applications")
        let symlinkZip = tempDir.appendingPathComponent("symlink.zip")
        let dittoProc = Process()
        dittoProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        dittoProc.arguments = ["-c", "-k", srcDir.path, symlinkZip.path]
        try dittoProc.run()
        dittoProc.waitUntilExit()
        XCTAssertEqual(dittoProc.terminationStatus, 0)

        do {
            _ = try await UpdateManager.extractAndPrepareStagedApp(zipURL: symlinkZip, extractDir: extractDir)
            XCTFail("Expected symlink ScreenScribble.app archive to be rejected")
        } catch let error as UpdateManager.UpdateError {
            if case .appBundleNotFound = error {
                // Expected rejection
            } else {
                XCTFail("Unexpected UpdateError: \(error)")
            }
        }
    }

    @MainActor
    func testH7PostUpdateAdHocGatingBeforeResetHookAndPermissionGrantHook() async {
        // 1. Launch mode helper gates .postUpdate strictly on ad-hoc signing.
        XCTAssertEqual(
            AppController.initialPermissionWizardModeOnLaunch(
                didJustUpdate: true,
                currentVersion: "2.0.0",
                isAdHocSigned: true,
                hasCompletedOnboarding: true,
                allPermissionsGranted: true
            ),
            .postUpdate(version: "2.0.0")
        )
        XCTAssertNil(
            AppController.initialPermissionWizardModeOnLaunch(
                didJustUpdate: true,
                currentVersion: "2.0.0",
                isAdHocSigned: false,
                hasCompletedOnboarding: true,
                allPermissionsGranted: false
            ),
            "Developer-signed builds must preserve TCC grants across updates without presenting .postUpdate reset"
        )
        XCTAssertEqual(
            AppController.initialPermissionWizardModeOnLaunch(
                didJustUpdate: true,
                currentVersion: "2.0.0",
                isAdHocSigned: false,
                hasCompletedOnboarding: false,
                allPermissionsGranted: false
            ),
            .firstInstall
        )

        let suiteName = "com.screenscribble.tests.h7.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 2. Developer-signed PermissionsManager never runs tccutil reset in runPostUpdatePermissionsFlow.
        let signedResetCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let signedManager = PermissionsManager(
            defaults: defaults,
            tccResetRunner: { _, _ in
                signedResetCount.withLock { $0 += 1 }
                return (0, "")
            },
            statusReader: { _ in .granted },
            settleDelay: .zero,
            isAdHocSignedOverride: false
        )
        await signedManager.runPostUpdatePermissionsFlow(version: "2.0.0", waitForManualToggles: false)
        XCTAssertEqual(signedResetCount.withLock { $0 }, 0)

        // 3. Ad-hoc PermissionsManager fires onBeforeTCCReset BEFORE tccResetRunner and fires onPermissionGranted on grant transitions.
        let eventOrder = OSAllocatedUnfairLock<[String]>(initialState: [])
        var mockStatuses: [AppPermissionKind: AppPermissionStatus] = [
            .camera: .notDetermined,
            .microphone: .denied,
            .accessibility: .denied,
            .screenRecording: .denied
        ]
        var grantedCallbacks: [AppPermissionKind] = []

        let adHocManager = PermissionsManager(
            defaults: defaults,
            tccResetRunner: { service, _ in
                eventOrder.withLock { $0.append("reset:\(service)") }
                return (0, "")
            },
            statusReader: { mockStatuses[$0] ?? .denied },
            promptRequester: { kind in
                if kind == .camera {
                    mockStatuses[.camera] = .granted
                    return .granted
                }
                return mockStatuses[kind] ?? .denied
            },
            settleDelay: .zero,
            isAdHocSignedOverride: true
        )
        adHocManager.onBeforeTCCReset = {
            eventOrder.withLock { $0.append("beforeTCCReset") }
        }
        adHocManager.onPermissionGranted = { kind in
            grantedCallbacks.append(kind)
        }

        await adHocManager.runPostUpdatePermissionsFlow(version: "2.0.0", waitForManualToggles: false)
        let recordedOrder = eventOrder.withLock { $0 }
        XCTAssertEqual(
            recordedOrder,
            ["beforeTCCReset", "reset:Accessibility", "reset:ScreenCapture", "reset:Camera", "reset:Microphone"]
        )
        XCTAssertEqual(grantedCallbacks, [.camera])

        // External Settings Camera "Grant Access" path & System Settings toggle refresh also fire onPermissionGranted once.
        mockStatuses[.microphone] = .granted
        adHocManager.recordExternalPermissionCheck(for: .microphone, granted: true)
        XCTAssertEqual(grantedCallbacks, [.camera, .microphone])

        // Calling again when already granted does not double-fire.
        adHocManager.recordExternalPermissionCheck(for: .microphone, granted: true)
        XCTAssertEqual(grantedCallbacks, [.camera, .microphone])
    }

    @MainActor
    func testH8OnboardingWindowStaysLoweredDuringAsyncSystemPromptsAndRestoresOnBecomeActive() async {
        let suiteName = "com.screenscribble.tests.h8.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var openedURLs: [URL] = []
        let state = SessionState(defaults: defaults, debouncePersistence: false)
        let manager = PermissionsManager(
            defaults: defaults,
            statusReader: { _ in .denied },
            promptRequester: { _ in .denied },
            urlOpener: { openedURLs.append($0) },
            settleDelay: .zero
        )
        let onboardingWC = PermissionOnboardingWindowController()
        onboardingWC.present(state: state, permissionsManager: manager, mode: .manualReview)
        defer { onboardingWC.close() }

        guard let popupWin = onboardingWC.window else {
            return XCTFail("Expected onboarding popup window")
        }
        XCTAssertEqual(popupWin.level, .modalPanel)

        // Non-blocking Accessibility request must leave the onboarding window lowered (.floating), not .modalPanel.
        _ = await manager.requestPermission(.accessibility)
        XCTAssertTrue(manager.isSystemPromptActive)
        XCTAssertEqual(popupWin.level, .floating)

        // Immediate self-activation bounce (before resignActive / <350 ms) must NOT prematurely raise to .modalPanel.
        manager.handleApplicationDidBecomeActive(bypassDebounceForTesting: false)
        XCTAssertTrue(manager.isSystemPromptActive)
        XCTAssertEqual(popupWin.level, .floating)

        // Returning to ScreenScribble after the system prompt / System Settings resign+activate cycle restores .modalPanel.
        manager.handleApplicationDidResignActive()
        manager.handleApplicationDidBecomeActive()
        XCTAssertFalse(manager.isSystemPromptActive)
        XCTAssertEqual(popupWin.level, .modalPanel)

        // openSystemSettings also keeps the popup lowered until the user switches back to ScreenScribble.
        manager.openSystemSettings(for: .screenRecording, triggerRegistration: false)
        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertTrue(manager.isSystemPromptActive)
        XCTAssertEqual(popupWin.level, .floating)

        manager.handleApplicationDidResignActive()
        manager.handleApplicationDidBecomeActive()
        XCTAssertFalse(manager.isSystemPromptActive)
        XCTAssertEqual(popupWin.level, .modalPanel)
    }

    @MainActor
    func testM1RestartApplicationPreparesAndRecoversWhenTerminationIsCancelled() async {
        let suiteName = "com.screenscribble.tests.m1.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults, debouncePersistence: true)
        state.focusDimOpacity = 0.75 // Queues debounced persistence write
        let controller = AppController(state: state)

        var order: [String] = []
        await controller.performRestartApplication(
            spawnHelper: { _, _ in
                XCTAssertTrue(controller.hasCompletedTerminationPreparation, "prepareForTermination must finish before spawning relaunch helper")
                XCTAssertEqual(defaults.double(forKey: "focusDimOpacity"), 0.75, "Pending persistence must flush before relaunch")
                order.append("spawned")
                return {
                    order.append("cancelledHelper")
                }
            },
            terminateApp: {
                // Simulate an open modal sheet blocking NSApplication.terminate(nil) so it returns without exiting.
                order.append("terminateBlocked")
            }
        )

        XCTAssertEqual(order, ["spawned", "terminateBlocked", "cancelledHelper"])
        XCTAssertFalse(AppRelauncher.isRelaunching, "isRelaunching must reset when terminate(nil) is blocked")
        XCTAssertFalse(controller.hasCompletedTerminationPreparation, "hasCompletedTerminationPreparation must reset so subsequent quit still runs cleanup")
    }

    @MainActor
    func testM14CancelCycleReentryAndUpdaterWindowCloseGuardAndMinHeight() async {
        let suiteName = "com.screenscribble.tests.m14.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let resetServices = OSAllocatedUnfairLock<[String]>(initialState: [])
        let manager = PermissionsManager(
            defaults: defaults,
            tccResetRunner: { svc, _ in
                resetServices.withLock { $0.append(svc) }
                return (0, "")
            },
            statusReader: { _ in .denied },
            promptRequester: { _ in .denied },
            settleDelay: .zero
        )

        // Start a manual-toggle cycle that suspends at .accessibility (.awaitingToggle).
        let firstCycle = Task { @MainActor in
            await manager.cyclePermissions(kinds: [.accessibility, .screenRecording], waitForManualToggles: true)
        }
        for _ in 0..<50 where manager.stepStates[.accessibility] != .awaitingToggle {
            await Task.yield()
        }
        XCTAssertTrue(manager.isCycling)

        // Re-present behavior: cancelCycle() synchronously, then immediately invoke resetAllAndCyclePermissions
        // in the same turn before firstCycle's defer has unwound.
        manager.cancelCycle()
        await manager.resetAllAndCyclePermissions(reason: "Re-entry after cancel", waitForManualToggles: false)
        await firstCycle.value

        XCTAssertEqual(
            resetServices.withLock { $0 },
            ["Accessibility", "ScreenCapture", "Camera", "Microphone"],
            "Replacement reset+cycle must wait for cancelled cycle to unwind instead of stalling on !isBusy"
        )

        // UpdaterWindowController blocks red-button close mid-install and expands cleanly for .readyToInstallDMG.
        let updater = UpdateManager(defaults: defaults)
        let updaterWC = UpdaterWindowController()
        updaterWC.present(updateManager: updater)
        guard let win = updaterWC.window else {
            return XCTFail("Expected UpdaterWindowController window")
        }

        updater.status = .installing("Extracting v2.0.0…")
        XCTAssertFalse(updaterWC.windowShouldClose(win))
        updaterWC.dismiss()
        XCTAssertNotNil(updaterWC.window, "dismiss() must not close the updater window mid-install")

        let release = GitHubReleaseInfo(
            tagName: "v2.0.0",
            version: SemanticVersion("2.0.0")!,
            htmlURL: URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/tag/v2.0.0")!,
            zipDownloadURL: URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/ScreenScribble-v2.0.0-macos27-arm64.zip")!,
            zipAssetName: "ScreenScribble-v2.0.0-macos27-arm64.zip",
            checksumURL: nil,
            releaseNotes: ""
        )
        updater.status = .readyToInstallDMG(
            release,
            fileURL: URL(fileURLWithPath: "/tmp/ScreenScribble-v2.0.0.dmg"),
            checksumVerified: true
        )
        XCTAssertTrue(updaterWC.windowShouldClose(win))
        XCTAssertEqual(win.contentMinSize, NSSize(width: 430, height: 224))
        win.contentView?.layoutSubtreeIfNeeded()
        if let fittingHeight = win.contentView?.fittingSize.height {
            XCTAssertGreaterThanOrEqual(fittingHeight, 224)
        }
        updaterWC.dismiss()
        XCTAssertNil(updaterWC.window)
    }

    @MainActor
    func testM15PaletteIndexClampingResetBoardRefreshTemporaryVirtualDisplayAndMenuSync() {
        let suiteName = "com.screenscribble.tests.m15.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. M15(1): While boardMode == .transparent, selecting a Dark palette swatch beyond lightBoardPalette.count
        // must NOT clamp down to lightBoardPalette.count - 1.
        let isSystemDark = false
        let state = SessionState(
            defaults: defaults,
            debouncePersistence: false,
            systemDarkModeProvider: { isSystemDark }
        )
        while state.lightBoardPalette.count > 3 {
            state.removeBoardPaletteColor(at: state.lightBoardPalette.count - 1, for: .whiteboard)
        }
        XCTAssertEqual(state.lightBoardPalette.count, 3)
        XCTAssertEqual(state.darkBoardPalette.count, BoardPaletteColor.defaultDarkPalette.count)
        let lastDarkIndex = state.darkBoardPalette.count - 1
        XCTAssertGreaterThan(lastDarkIndex, 2)
        XCTAssertEqual(state.boardMode, .transparent)

        state.selectedBoardPaletteIndex = lastDarkIndex
        XCTAssertEqual(state.selectedBoardPaletteIndex, lastDarkIndex)

        let reloaded = SessionState(defaults: defaults, debouncePersistence: false)
        XCTAssertEqual(reloaded.selectedBoardPaletteIndex, lastDarkIndex)

        state.boardMode = .blackboard
        XCTAssertEqual(state.selectedBoardPaletteIndex, lastDarkIndex)
        state.boardMode = .whiteboard
        XCTAssertEqual(state.selectedBoardPaletteIndex, 2)

        // 2. M15(2): resetAllSettingsToDefaults() refreshes an active board when resetting back to Match System.
        state.setBoardMode(.blackboard) // Forced Dark board while macOS is in Light Mode, with boardPattern == .dots (default)
        XCTAssertEqual(state.boardThemePreference, .dark)
        XCTAssertEqual(state.boardPattern, .dots)

        var toolOrBoardChangedCount = 0
        state.onToolOrBoardChanged = { toolOrBoardChangedCount += 1 }
        state.resetAllSettingsToDefaults()
        XCTAssertEqual(state.boardThemePreference, .system)
        XCTAssertEqual(state.boardMode, .whiteboard, "Active board must refresh from Blackboard to system Light Whiteboard on reset")
        XCTAssertGreaterThanOrEqual(toolOrBoardChangedCount, 1)

        // 3. M15(3): Temporary recording-auto-enabled 720p Virtual Screen is never snapshotted into savedSubControlState.
        let tempSnapshot = AppController.makeSavedSubControlState(
            annotations: true,
            keystrokes: false,
            camera: true,
            virtualDisplayActive: true,
            isUsingTemporaryAutoVirtualDisplay: true
        )
        XCTAssertFalse(tempSnapshot.virtualDisplay)

        let userSnapshot = AppController.makeSavedSubControlState(
            annotations: true,
            keystrokes: false,
            camera: true,
            virtualDisplayActive: true,
            isUsingTemporaryAutoVirtualDisplay: false
        )
        XCTAssertTrue(userSnapshot.virtualDisplay)

        // 4. M15(4): StatusBarMenuController honors key-equivalent/enabled update flags and custom Open Settings / Quit shortcuts.
        XCTAssertTrue(StatusBarMenuController.relevantMenuUpdateProperties.contains(.propertyItemKeyEquivalent))
        XCTAssertTrue(StatusBarMenuController.relevantMenuUpdateProperties.contains(.propertyItemEnabled))

        let controller = AppController(state: state)
        let customSettingsShortcut = KeyShortcut(keyCode: 43, carbonModifiers: UInt32(4096 | 2048 | 256)) // ⌃⌥⌘,
        let customQuitShortcut = KeyShortcut(keyCode: 12, carbonModifiers: UInt32(4096 | 2048 | 256)) // ⌃⌥⌘Q
        state.setShortcut(customSettingsShortcut, for: .openSettings)
        state.setShortcut(customQuitShortcut, for: .quit)

        let bridge = AppCommandBridge()
        bridge.controller = controller
        XCTAssertEqual(bridge.openSettingsShortcut, customSettingsShortcut)
        XCTAssertEqual(bridge.quitShortcut, customQuitShortcut)

        let testMenu = NSMenu()
        controller.statusBarMenuController?.rebuildMenu(testMenu)
        let settingsItem = testMenu.items.first { $0.title == "Settings…" }
        let quitItem = testMenu.items.first { $0.title == "Quit ScreenScribble" }
        XCTAssertEqual(settingsItem?.keyEquivalent, ",")
        XCTAssertEqual(settingsItem?.keyEquivalentModifierMask, [.control, .option, .command])
        XCTAssertEqual(quitItem?.keyEquivalent, "q")
        XCTAssertEqual(quitItem?.keyEquivalentModifierMask, [.control, .option, .command])
    }

    @MainActor
    func testL1HasAvailableUpdateAndL10LoggerDeinitFlushAndSliderBounds() throws {
        let suiteName = "com.screenscribble.tests.l1l10.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let updater = UpdateManager(defaults: defaults)
        XCTAssertFalse(updater.hasAvailableUpdate)
        let release = GitHubReleaseInfo(
            tagName: "v2.0.0",
            version: SemanticVersion("2.0.0")!,
            htmlURL: URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/tag/v2.0.0")!,
            zipDownloadURL: URL(string: "https://github.com/pyjamacafe/ScreenScribble/releases/download/v2.0.0/ScreenScribble-v2.0.0-macos27-arm64.zip")!,
            zipAssetName: "ScreenScribble-v2.0.0-macos27-arm64.zip",
            checksumURL: nil,
            releaseNotes: ""
        )
        updater.status = .updateAvailable(release)
        XCTAssertTrue(updater.hasAvailableUpdate)
        updater.status = .installing("Downloading v2.0.0 — 1.0 / 20.0 MB")
        XCTAssertFalse(updater.hasAvailableUpdate)

        // L10: Slider bounds in SessionState match 0.35...3.0 and 0.20...0.90 without clamping valid edge values.
        let state = SessionState(defaults: defaults, debouncePersistence: false)
        XCTAssertEqual(SessionState.sharpieFadeDurationRange, 0.35...3.0)
        XCTAssertEqual(SessionState.focusDimOpacityRange, 0.20...0.90)
        state.sharpieFadeDuration = 0.35
        XCTAssertEqual(state.sharpieFadeDuration, 0.35, accuracy: 0.0001)
        state.focusDimOpacity = 0.20
        XCTAssertEqual(state.focusDimOpacity, 0.20, accuracy: 0.0001)
        state.focusDimOpacity = 0.90
        XCTAssertEqual(state.focusDimOpacity, 0.90, accuracy: 0.0001)

        // L10: DiagnosticLogger isolated deinit flushes queued writes and closes the file handle cleanly.
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenScribbleLogDeinit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logDir) }

        let logFileURL = logDir.appendingPathComponent("ScreenScribble-diagnostics.log")
        do {
            let logger = DiagnosticLogger(logDirectoryURL: logDir)
            logger.setEnabled(true, state: nil, installEventMonitors: false)
            logger.log("lifecycle", "beforeDeinit", details: "marker=42")
        }
        let contents = try String(contentsOf: logFileURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("[lifecycle] beforeDeinit marker=42"))
    }

    @MainActor
    func testDockActivationPolicyStaysAccessoryUntilSettingsWindowOpensAndRestoresOnClose() {
        let suiteName = "com.screenscribble.tests.dockPolicy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        let controller = AppController(state: state, isAdHocSignedOverride: false)
        var transitions: [NSApplication.ActivationPolicy] = []
        controller.settingsWindowController.applyActivationPolicy = { policy in
            transitions.append(policy)
        }
        defer {
            controller.settingsWindowController.close()
            controller.onboardingController.close()
            controller.updaterWindowController.dismiss()
        }

        // Activating tools, overlay, onboarding, and updater must NOT show a Dock icon.
        controller.setAppEnabled(true)
        controller.windowManager.showOverlay()
        controller.windowManager.hideOverlay(suppressAutoClear: true)
        controller.onboardingController.present(
            state: state,
            permissionsManager: controller.permissionsManager,
            mode: .manualReview
        )
        controller.updaterWindowController.present(updateManager: controller.updateManager)
        XCTAssertTrue(transitions.isEmpty, "Dock icon must stay hidden until Settings opens")

        // Opening Settings switches to `.regular` (Dock icon visible).
        controller.openSettingsWindow()
        XCTAssertTrue(controller.settingsWindowController.isSettingsWindowOpen)
        XCTAssertEqual(transitions, [.regular])

        // Closing Settings immediately reverts to `.accessory` even while onboarding & updater remain open.
        controller.settingsWindowController.close()
        XCTAssertFalse(controller.settingsWindowController.isSettingsWindowOpen)
        XCTAssertEqual(transitions, [.regular, .accessory])
    }
}
