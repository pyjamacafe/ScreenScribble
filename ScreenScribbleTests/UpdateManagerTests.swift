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
    func testUpdateSwapScriptResetsAccessibilityAndInputMonitoringBeforeRelaunch() {
        let script = UpdateManager.swapScriptContents
        let swapRange = script.range(of: #"mv "$SRC" "$DST""#)
        let accessibilityResetRange = script.range(of: #"/usr/bin/tccutil reset Accessibility "$BUNDLE_ID""#)
        let listenEventResetRange = script.range(of: #"/usr/bin/tccutil reset ListenEvent "$BUNDLE_ID""#)
        let relaunchRange = script.range(of: #"/usr/bin/open -n "$DST""#)

        XCTAssertNotNil(swapRange)
        XCTAssertNotNil(accessibilityResetRange)
        XCTAssertNotNil(listenEventResetRange)
        XCTAssertNotNil(relaunchRange)

        if let swapRange, let accessibilityResetRange, let listenEventResetRange, let relaunchRange {
            XCTAssertLessThan(swapRange.upperBound, accessibilityResetRange.lowerBound)
            XCTAssertLessThan(swapRange.upperBound, listenEventResetRange.lowerBound)
            XCTAssertLessThan(accessibilityResetRange.upperBound, relaunchRange.lowerBound)
            XCTAssertLessThan(listenEventResetRange.upperBound, relaunchRange.lowerBound)
        }

        let cmd = KeystrokeMonitor.tccResetTerminalCommand(bundleID: "com.screenscribble.app")
        XCTAssertTrue(cmd.contains("tccutil reset Accessibility com.screenscribble.app"))
        XCTAssertTrue(cmd.contains("tccutil reset ListenEvent com.screenscribble.app"))
    }
}
