import AppKit
import CryptoKit
import Darwin
import Foundation
import Observation
import os
import Security
import SwiftUI

// MARK: - SemVer & Checksum Parsing (Pure, Unit-Testable)

struct SemanticVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let preRelease: String?

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        guard !stripped.isEmpty else { return nil }

        // Strip SemVer 2.0 build metadata (`+...`) before splitting pre-release and core segments.
        let buildSplit = stripped.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        if buildSplit.count > 1 && buildSplit[1].isEmpty {
            return nil
        }
        let withoutBuild = buildSplit[0]
        guard !withoutBuild.isEmpty else { return nil }

        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let rawCoreSegments = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(rawCoreSegments.count) else { return nil }

        var coreParts: [Int] = []
        coreParts.reserveCapacity(rawCoreSegments.count)
        for segment in rawCoreSegments {
            guard !segment.isEmpty,
                  segment.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(segment) else {
                return nil
            }
            coreParts.append(value)
        }

        if parts.count > 1 {
            let pre = parts[1]
            guard !pre.isEmpty else { return nil }
            let preSegments = pre.split(separator: ".", omittingEmptySubsequences: false)
            guard preSegments.allSatisfy({ seg in
                !seg.isEmpty && seg.allSatisfy { ch in
                    ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")
                }
            }) else {
                return nil
            }
            self.preRelease = String(pre)
        } else {
            self.preRelease = nil
        }

        self.major = coreParts[0]
        self.minor = coreParts.count > 1 ? coreParts[1] : 0
        self.patch = coreParts.count > 2 ? coreParts[2] : 0
    }

    var description: String {
        if let preRelease {
            return "\(major).\(minor).\(patch)-\(preRelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        lhs.major == rhs.major
            && lhs.minor == rhs.minor
            && lhs.patch == rhs.patch
            && comparePreRelease(lhs.preRelease, rhs.preRelease) == .orderedSame
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        return comparePreRelease(lhs.preRelease, rhs.preRelease) == .orderedAscending
    }

    private static func comparePreRelease(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        // Stable release > pre-release with the same major.minor.patch
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (_?, nil): return .orderedAscending
        case (nil, _?): return .orderedDescending
        case (let l?, let r?):
            let lParts = l.split(separator: ".", omittingEmptySubsequences: false)
            let rParts = r.split(separator: ".", omittingEmptySubsequences: false)
            let commonCount = min(lParts.count, rParts.count)
            for idx in 0..<commonCount {
                let lSeg = lParts[idx]
                let rSeg = rParts[idx]
                let lIsNum = lSeg.allSatisfy { $0.isASCII && $0.isNumber }
                let rIsNum = rSeg.allSatisfy { $0.isASCII && $0.isNumber }
                if lIsNum && rIsNum {
                    let lTrim = lSeg.drop(while: { $0 == "0" })
                    let rTrim = rSeg.drop(while: { $0 == "0" })
                    if lTrim.count != rTrim.count {
                        return lTrim.count < rTrim.count ? .orderedAscending : .orderedDescending
                    }
                    if lTrim != rTrim {
                        return lTrim.utf8.lexicographicallyPrecedes(rTrim.utf8) ? .orderedAscending : .orderedDescending
                    }
                } else if lIsNum {
                    return .orderedAscending
                } else if rIsNum {
                    return .orderedDescending
                } else if lSeg != rSeg {
                    return lSeg.utf8.lexicographicallyPrecedes(rSeg.utf8) ? .orderedAscending : .orderedDescending
                }
            }
            if lParts.count == rParts.count { return .orderedSame }
            return lParts.count < rParts.count ? .orderedAscending : .orderedDescending
        }
    }
}

enum ChecksumParser {
    /// Parses standard `shasum -a 256` / `sha256sum` output (`<64-hex>  <filename>`) into a
    /// dictionary mapping normalized filename to lowercase 64-character SHA-256 hex digest.
    /// Supports space/tab separators, optional `*` binary prefix, optional `./` path prefix,
    /// CRLF line endings, and uppercase/lowercase hex while ignoring short or invalid digests.
    nonisolated static func parseSHA256Sums(_ checksumFileContents: String) -> [String: String] {
        var table: [String: String] = [:]
        for rawLine in checksumFileContents.components(separatedBy: .newlines) {
            let line = rawLine
                .replacingOccurrences(of: "\r", with: "")
                .trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let components = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard components.count == 2 else { continue }
            let digest = String(components[0]).lowercased()
            guard digest.count == 64,
                  digest.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
                continue
            }
            var name = String(components[1]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") {
                name.removeFirst()
            }
            if name.hasPrefix("./") {
                name.removeFirst(2)
            }
            guard !name.isEmpty, table[name] == nil else { continue }
            table[name] = digest
        }
        return table
    }

    /// Parses standard `shasum -a 256` output (`<hex>  <filename>`) and returns the expected lowercase SHA-256 hex digest for `filename`.
    nonisolated static func expectedSHA256(for filename: String, in checksumFileContents: String) -> String? {
        guard !filename.isEmpty else { return nil }
        return parseSHA256Sums(checksumFileContents)[filename]
    }
}

struct UpdateReleaseAsset: Equatable, Sendable {
    let name: String
    let browserDownloadURL: String
}

struct SelectedMacAssets: Equatable, Sendable {
    let zipAsset: UpdateReleaseAsset?
    let dmgAsset: UpdateReleaseAsset?
    let checksumAsset: UpdateReleaseAsset?
}

enum UpdateReleaseHelper {
    /// Selects the best macOS `.zip`, `.dmg`, and checksum assets from a GitHub Release.
    /// Prefers assets whose lowercase name contains `"macos"`, ignores `.ipa` files and `"ios"` zips,
    /// and prefers `SHA256SUMS.txt` (case-insensitive) before falling back to any `*sha256*` asset.
    nonisolated static func selectMacAssets(from assets: [UpdateReleaseAsset]) -> SelectedMacAssets {
        let nonIOSAssets = assets.filter { asset in
            let lower = asset.name.lowercased()
            guard !lower.hasSuffix(".ipa") else { return false }
            return !isIOSAssetName(lower)
        }

        let zipCandidates = nonIOSAssets.filter { $0.name.lowercased().hasSuffix(".zip") }
        let dmgCandidates = nonIOSAssets.filter { $0.name.lowercased().hasSuffix(".dmg") }

        let zipAsset = zipCandidates.first(where: { $0.name.lowercased().contains("macos") })
            ?? zipCandidates.first
        let dmgAsset = dmgCandidates.first(where: { $0.name.lowercased().contains("macos") })
            ?? dmgCandidates.first

        let checksumAsset = assets.first(where: { $0.name.lowercased() == "sha256sums.txt" })
            ?? assets.first(where: { $0.name.lowercased().contains("sha256") })

        return SelectedMacAssets(
            zipAsset: zipAsset,
            dmgAsset: dmgAsset,
            checksumAsset: checksumAsset
        )
    }

    private nonisolated static func isIOSAssetName(_ lowerName: String) -> Bool {
        let tokens = lowerName.split { ch in
            !(ch.isASCII && (ch.isLetter || ch.isNumber))
        }
        return tokens.contains { token in
            token == "ios" || (token.hasPrefix("ios") && token.dropFirst(3).allSatisfy { $0.isASCII && $0.isNumber })
        }
    }
}

enum UpdateShellQuoting {
    /// Strict POSIX single-quote escaping safe for paths containing spaces, apostrophes, quotes, or metacharacters.
    nonisolated static func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Escapes backslashes and double quotes for embedding inside an AppleScript double-quoted string literal.
    nonisolated static func escapeForAppleScript(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Builds the privileged atomic backup-and-swap shell command (with cross-volume `ditto` fallback,
    /// rollback on failure, Gatekeeper quarantine removal, and executable-bit restoration).
    /// Intentionally excludes `tccutil reset` so per-user TCC entries are reset as the logged-in console user
    /// inside the unprivileged relaunch helper instead of as `root`.
    nonisolated static func privilegedSwapShellCommand(
        appPath: String,
        newAppPath: String,
        backupPath: String,
        stagePath: String
    ) -> String {
        let appQ = shQuote(appPath)
        let newQ = shQuote(newAppPath)
        let backupQ = shQuote(backupPath)
        let stageQ = shQuote(stagePath)
        return "if [ -e \(appQ) ] || [ -L \(appQ) ]; then rm -rf \(backupQ) && mv \(appQ) \(backupQ) || exit 1; HAD_OLD=1; else HAD_OLD=0; fi && ((mv \(newQ) \(appQ) 2>/dev/null || /usr/bin/ditto \(newQ) \(appQ)) && (rm -rf \(backupQ) 2>/dev/null || true) || (rm -rf \(appQ); [ \"$HAD_OLD\" -eq 1 ] && [ -e \(backupQ) ] && mv \(backupQ) \(appQ); exit 1)) && (/usr/bin/xattr -dr com.apple.quarantine \(appQ) 2>/dev/null || true) && (/bin/chmod +x \(appQ)/Contents/MacOS/* 2>/dev/null || true) && rm -rf \(stageQ)"
    }

    nonisolated static func appleScriptSource(forShellCommand command: String) -> String {
        "do shell script \"\(escapeForAppleScript(command))\" with administrator privileges"
    }
}

// MARK: - GitHub Release Models

struct GitHubReleaseInfo: Equatable, Sendable {
    let tagName: String
    let version: SemanticVersion
    let htmlURL: URL
    let zipDownloadURL: URL
    let zipAssetName: String
    let dmgDownloadURL: URL?
    let dmgAssetName: String?
    let checksumURL: URL?
    let releaseNotes: String

    init(
        tagName: String,
        version: SemanticVersion,
        htmlURL: URL,
        zipDownloadURL: URL,
        zipAssetName: String,
        dmgDownloadURL: URL? = nil,
        dmgAssetName: String? = nil,
        checksumURL: URL?,
        releaseNotes: String
    ) {
        self.tagName = tagName
        self.version = version
        self.htmlURL = htmlURL
        self.zipDownloadURL = zipDownloadURL
        self.zipAssetName = zipAssetName
        self.dmgDownloadURL = dmgDownloadURL
        self.dmgAssetName = dmgAssetName
        self.checksumURL = checksumURL
        self.releaseNotes = releaseNotes
    }
}

private struct GitHubReleaseDTO: Decodable {
    struct AssetDTO: Decodable {
        let name: String
        let browser_download_url: String
    }

    let tag_name: String
    let html_url: String
    let body: String?
    let draft: Bool?
    let prerelease: Bool?
    let assets: [AssetDTO]
}

// MARK: - UpdateManager

@MainActor
@Observable
final class UpdateManager {
    enum Status: Equatable {
        case idle
        case checking
        case upToDate(currentVersion: String)
        case justUpdated(version: String)
        case updateAvailable(GitHubReleaseInfo)
        case readyToInstallDMG(GitHubReleaseInfo, fileURL: URL, checksumVerified: Bool)
        case installing(String)
        case failed(String)
    }

    private enum DefaultsKey {
        static let autoCheckUpdates = "autoCheckUpdates"
        static let lastUpdateCheckDate = "lastUpdateCheckDate"
        static let skippedVersion = "skippedUpdateVersion"
        static let pendingUpdatedVersion = "pendingUpdatedVersion"
        static let lastLaunchedVersion = "lastLaunchedVersion"
        static let lastLaunchedBuild = "lastLaunchedBuild"
        static let lastLaunchedCDHash = "lastLaunchedCDHash"
    }

    static let repositoryOwner = "pyjamacafe"
    static let repositoryName = "ScreenScribble"
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(repositoryOwner)/\(repositoryName)/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/\(repositoryOwner)/\(repositoryName)/releases")!
    nonisolated static let updatesStagingRootName = "ScreenScribbleUpdates"
    nonisolated static let downloadChunkSize = 65_536
    nonisolated static let manualQuarantineCommand = #"xattr -dr com.apple.quarantine "/Applications/ScreenScribble.app""#
    nonisolated static let adHocResetTCCServices: [String] = [
        "Accessibility",
        "ScreenCapture",
        "Camera",
        "Microphone"
    ]

    private let defaults: UserDefaults
    private let session: URLSession

    @ObservationIgnored private var isSilentCheckInFlight = false
    @ObservationIgnored private var activeCheckTask: Task<Void, Never>?

    typealias PrivilegedAppleScriptExecutor = @Sendable (_ appleScriptSource: String) async throws -> Void

    /// Invoked right before launching the detached swap script or after privileged install succeeds so active
    /// recordings and pending disk persistence flush cleanly before `Darwin.exit(0)`.
    @ObservationIgnored var onBeforeTerminate: (@MainActor () async -> Void)?
    /// Invoked if launching the post-teardown relaunch helper fails after `onBeforeTerminate` already ran.
    @ObservationIgnored var onCancelTermination: (@MainActor () -> Void)?
    @ObservationIgnored var privilegedAppleScriptExecutor: PrivilegedAppleScriptExecutor = UpdateManager.livePrivilegedAppleScriptExecutor
    @ObservationIgnored var targetParentWritableOverride: Bool?
    @ObservationIgnored var swapHelperSpawner: (@MainActor (_ pid: Int32, _ sourceAppPath: String, _ targetAppPath: String, _ stagingDirPath: String, _ bundleIdentifier: String) throws -> Void)?
    @ObservationIgnored var relaunchHelperSpawner: (@MainActor (_ pid: Int32, _ targetAppPath: String, _ bundleIdentifier: String) throws -> Void)?
    @ObservationIgnored var processExitHandler: (@MainActor (Int32) -> Void) = { code in Darwin.exit(code) }

    var status: Status = .idle {
        didSet {
            let hasUpdate: Bool
            if case .updateAvailable = status {
                hasUpdate = true
            } else {
                hasUpdate = false
            }
            if hasAvailableUpdate != hasUpdate {
                hasAvailableUpdate = hasUpdate
            }
        }
    }
    private(set) var hasAvailableUpdate: Bool = false
    var installProgress: Double? = nil
    var skippedVersion: String? {
        didSet {
            if let skippedVersion, !skippedVersion.isEmpty {
                defaults.set(skippedVersion, forKey: DefaultsKey.skippedVersion)
            } else {
                defaults.removeObject(forKey: DefaultsKey.skippedVersion)
            }
        }
    }

    var checkAutomatically: Bool {
        didSet { defaults.set(checkAutomatically, forKey: DefaultsKey.autoCheckUpdates) }
    }

    var isSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    var canSelfReplaceApp: Bool {
        !isSandboxed && Bundle.main.bundleURL.pathExtension == "app"
    }

    var isAppParentWritable: Bool {
        FileManager.default.isWritableFile(
            atPath: Bundle.main.bundleURL.deletingLastPathComponent().path
        )
    }

    var currentVersionString: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
    }

    var currentBuildString: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
    }

    private var userAgentHeaderValue: String {
        "ScreenScribble-macOS/\(currentVersionString)"
    }

    var availableRelease: GitHubReleaseInfo? {
        if case .updateAvailable(let info) = status { return info }
        return nil
    }

    var isChecking: Bool {
        if case .checking = status { return true }
        return false
    }

    var isInstalling: Bool {
        if case .installing = status { return true }
        return false
    }

    var isBusy: Bool {
        isChecking || isInstalling
    }

    var didJustUpdate: Bool {
        if case .justUpdated = status { return true }
        return false
    }

    /// Title shown directly in the menu bar dropdown.
    var menuItemTitle: String {
        switch status {
        case .updateAvailable(let release):
            return "Update to \(release.tagName)"
        case .readyToInstallDMG(let release, _, _):
            return "Open \(release.tagName) Installer"
        case .checking:
            return "Checking for Update…"
        case .installing(let step):
            return step
        case .idle, .upToDate, .justUpdated, .failed:
            return "Check for Update"
        }
    }

    init(
        defaults: UserDefaults = .standard,
        session: URLSession = .shared,
        currentCDHash: String? = nil,
        isAdHocSigned: Bool? = nil
    ) {
        self.defaults = defaults
        self.session = session
        if defaults.object(forKey: DefaultsKey.autoCheckUpdates) != nil {
            self.checkAutomatically = defaults.bool(forKey: DefaultsKey.autoCheckUpdates)
        } else {
            self.checkAutomatically = true
        }
        self.skippedVersion = defaults.string(forKey: DefaultsKey.skippedVersion)

        let currentVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
        let currentBuild = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        let resolvedAdHoc = isAdHocSigned ?? Self.cachedBundleSigningIdentity.isAdHocSigned
        let resolvedCDHash = currentCDHash ?? Self.cachedBundleSigningIdentity.cdHashHex
        let previousVersion = defaults.string(forKey: DefaultsKey.lastLaunchedVersion)
        let previousBuild = defaults.string(forKey: DefaultsKey.lastLaunchedBuild)
        let previousCDHash = defaults.string(forKey: DefaultsKey.lastLaunchedCDHash)
        let hadCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")

        var detectedUpdate = false
        if let expectedVersion = defaults.string(forKey: DefaultsKey.pendingUpdatedVersion) {
            defaults.removeObject(forKey: DefaultsKey.pendingUpdatedVersion)
            if let expected = SemanticVersion(expectedVersion),
               let current = SemanticVersion(currentVersion),
               current >= expected {
                detectedUpdate = true
            }
        }
        if !detectedUpdate {
            if let previousVersion {
                if previousVersion != currentVersion || (previousBuild != nil && previousBuild != currentBuild) {
                    detectedUpdate = true
                } else if resolvedAdHoc,
                          let previousCDHash,
                          let resolvedCDHash,
                          previousCDHash != resolvedCDHash {
                    // Same-version ad-hoc rebuild produces a new CDHash, invalidating stale TCC grants.
                    detectedUpdate = true
                }
            } else if hadCompletedOnboarding {
                // First launch after updating from a release prior to `lastLaunchedVersion` tracking (e.g. DMG / install.sh).
                detectedUpdate = true
            }
        }

        // Always persist current markers immediately so the app never enters a reset loop on subsequent launches.
        defaults.set(currentVersion, forKey: DefaultsKey.lastLaunchedVersion)
        defaults.set(currentBuild, forKey: DefaultsKey.lastLaunchedBuild)
        if let resolvedCDHash {
            defaults.set(resolvedCDHash, forKey: DefaultsKey.lastLaunchedCDHash)
        }

        if detectedUpdate {
            self.status = .justUpdated(version: currentVersion)
        }
    }

    func skipVersion(_ release: GitHubReleaseInfo) {
        skippedVersion = release.version.description
        if case .updateAvailable(let current) = status, current.version == release.version {
            status = .idle
        }
    }

    func openDownloadedInstaller(_ fileURL: URL) {
        NSWorkspace.shared.open(fileURL)
    }

    func copyManualQuarantineCommand() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(Self.manualQuarantineCommand, forType: .string)
    }

    /// Performs a lightweight silent check on launch if automatic checks are enabled.
    func checkOnLaunchIfNeeded() {
        checkIfStale(minimumInterval: 60 * 10)
    }

    /// Performs a silent background check if automatic checks are enabled and `minimumInterval` has elapsed.
    func checkIfStale(minimumInterval: TimeInterval = 60 * 30) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard checkAutomatically, !isBusy, !isSilentCheckInFlight else { return }
        if let lastCheck = defaults.object(forKey: DefaultsKey.lastUpdateCheckDate) as? Date,
           Date().timeIntervalSince(lastCheck) < minimumInterval {
            return
        }
        activeCheckTask = Task { [weak self] in
            await self?.checkForUpdates(userInitiated: false)
        }
    }

    nonisolated static func isAllowedGitHubURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        let suffix = ".githubusercontent.com"
        return host == "github.com"
            || host == "objects.githubusercontent.com"
            || host == "release-assets.githubusercontent.com"
            || (host.count > suffix.count && host.hasSuffix(suffix))
    }

    nonisolated static func isSafeAssetName(_ name: String) -> Bool {
        !name.isEmpty
            && !name.contains("/")
            && !name.contains("\\")
            && !name.contains("..")
            && !name.contains("\0")
    }

    private func fetchLatestRelease() async throws -> GitHubReleaseInfo {
        var request = URLRequest(url: Self.latestReleaseAPIURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(userAgentHeaderValue, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.network("Unexpected network response.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw UpdateError.network("GitHub API returned HTTP \(http.statusCode).")
        }

        let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        guard dto.draft != true, dto.prerelease != true else {
            throw UpdateError.network("Latest release '\(dto.tag_name)' is a draft or pre-release.")
        }
        defaults.set(Date(), forKey: DefaultsKey.lastUpdateCheckDate)

        guard let latestVersion = SemanticVersion(dto.tag_name) else {
            throw UpdateError.network("Could not parse release version '\(dto.tag_name)'.")
        }

        let mappedAssets = dto.assets.map {
            UpdateReleaseAsset(name: $0.name, browserDownloadURL: $0.browser_download_url)
        }
        let selected = UpdateReleaseHelper.selectMacAssets(from: mappedAssets)

        guard let zipAsset = selected.zipAsset,
              Self.isSafeAssetName(zipAsset.name),
              let zipURL = URL(string: zipAsset.browserDownloadURL),
              let htmlURL = URL(string: dto.html_url) else {
            throw UpdateError.network("Release \(dto.tag_name) is still building or missing its macOS .zip asset.")
        }
        guard Self.isAllowedGitHubURL(zipURL), Self.isAllowedGitHubURL(htmlURL) else {
            throw UpdateError.untrustedURL
        }

        let dmgURL: URL?
        let dmgName: String?
        if let dmgAsset = selected.dmgAsset, Self.isSafeAssetName(dmgAsset.name) {
            guard let parsed = URL(string: dmgAsset.browserDownloadURL),
                  Self.isAllowedGitHubURL(parsed) else {
                throw UpdateError.untrustedURL
            }
            dmgURL = parsed
            dmgName = dmgAsset.name
        } else {
            dmgURL = nil
            dmgName = nil
        }

        let checksumURL: URL?
        if let checksumAsset = selected.checksumAsset {
            guard let parsed = URL(string: checksumAsset.browserDownloadURL),
                  Self.isAllowedGitHubURL(parsed) else {
                throw UpdateError.untrustedURL
            }
            checksumURL = parsed
        } else {
            checksumURL = nil
        }

        return GitHubReleaseInfo(
            tagName: dto.tag_name,
            version: latestVersion,
            htmlURL: htmlURL,
            zipDownloadURL: zipURL,
            zipAssetName: zipAsset.name,
            dmgDownloadURL: dmgURL,
            dmgAssetName: dmgName,
            checksumURL: checksumURL,
            releaseNotes: dto.body ?? ""
        )
    }

    func checkForUpdates(userInitiated: Bool) async {
        if userInitiated {
            guard !isBusy else { return }
            activeCheckTask?.cancel()
            activeCheckTask = nil
            status = .checking
        } else {
            guard !isBusy, !isSilentCheckInFlight else { return }
            isSilentCheckInFlight = true
        }

        defer {
            if !userInitiated {
                isSilentCheckInFlight = false
            }
        }

        do {
            let info = try await fetchLatestRelease()
            guard !Task.isCancelled, !isInstalling else { return }
            if !userInitiated && isChecking { return }

            guard let currentVersion = SemanticVersion(currentVersionString) else {
                if userInitiated {
                    status = .failed("Could not parse current version '\(currentVersionString)'.")
                }
                return
            }

            if info.version > currentVersion {
                if !userInitiated, skippedVersion == info.version.description {
                    if case .justUpdated = status {
                        // Preserve the post-update banner in Settings
                    } else {
                        status = .idle
                    }
                    return
                }
                status = .updateAvailable(info)
            } else {
                if userInitiated {
                    status = .upToDate(currentVersion: currentVersionString)
                } else if case .justUpdated = status {
                    // Preserve the post-update banner in Settings
                } else {
                    status = .idle
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled || isInstalling {
                return
            }
            if userInitiated {
                status = .failed(error.localizedDescription)
            }
        }
    }

    /// Always resolves the newest GitHub release before downloading, streams in 64 KiB chunks while
    /// computing SHA-256 incrementally against `SHA256SUMS.txt` (failing closed and deleting on mismatch),
    /// extracts via `ditto`, strips `com.apple.quarantine` and restores executable bits, swaps atomically
    /// (with cross-volume `ditto` fallback and admin-elevation prompt when needed), resets targeted ad-hoc
    /// TCC entries as the logged-in console user, and exits via `Darwin.exit(0)` after flushing disk state.
    /// When sandboxed or not launched from a `.app` bundle, downloads & verifies the `.dmg` (or `.zip`),
    /// opens it in Finder, and exposes a copyable quarantine-removal command.
    func installAndRelaunch(_ release: GitHubReleaseInfo) async {
        guard !isBusy else { return }
        activeCheckTask?.cancel()
        activeCheckTask = nil

        installProgress = 0.04
        status = .installing("Checking latest release…")

        // If a newer release shipped since this button was shown, jump directly to it instead of updating incrementally.
        let targetRelease: GitHubReleaseInfo
        if let latest = try? await fetchLatestRelease(), latest.version > release.version {
            targetRelease = latest
        } else {
            targetRelease = release
        }

        let willSelfReplace = canSelfReplaceApp
        let assetName: String
        let assetURL: URL
        if willSelfReplace {
            assetName = targetRelease.zipAssetName
            assetURL = targetRelease.zipDownloadURL
        } else if let dmgName = targetRelease.dmgAssetName, let dmgURL = targetRelease.dmgDownloadURL {
            assetName = dmgName
            assetURL = dmgURL
        } else {
            assetName = targetRelease.zipAssetName
            assetURL = targetRelease.zipDownloadURL
        }

        installProgress = 0.06
        status = .installing("Downloading \(targetRelease.tagName)…")

        let fm = FileManager.default
        let updatesRoot = fm.temporaryDirectory.appendingPathComponent(Self.updatesStagingRootName, isDirectory: true)
        let stagingDir = updatesRoot.appendingPathComponent("ScreenScribbleUpdate-\(UUID().uuidString)", isDirectory: true)
        let archiveDest = stagingDir.appendingPathComponent(willSelfReplace ? "release.zip" : assetName, isDirectory: false)
        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
        var didRunBeforeTerminate = false

        do {
            guard Self.isSafeAssetName(assetName) else {
                throw UpdateError.invalidAssetName
            }
            guard Self.isAllowedGitHubURL(assetURL) else {
                throw UpdateError.untrustedURL
            }
            guard let checksumURL = targetRelease.checksumURL else {
                throw UpdateError.checksumUnavailable("Release \(targetRelease.tagName) is missing a SHA-256 checksum asset.")
            }
            guard Self.isAllowedGitHubURL(checksumURL) else {
                throw UpdateError.untrustedURL
            }

            try fm.createDirectory(at: willSelfReplace ? extractDir : stagingDir, withIntermediateDirectories: true)

            // 1. Stream download in 64 KiB buffers while hashing SHA-256 incrementally
            var downloadRequest = URLRequest(url: assetURL)
            downloadRequest.cachePolicy = .reloadIgnoringLocalCacheData
            downloadRequest.setValue(userAgentHeaderValue, forHTTPHeaderField: "User-Agent")
            downloadRequest.timeoutInterval = 120

            let releaseTag = targetRelease.tagName
            let actualDigest = try await Self.streamDownloadWithSHA256(
                request: downloadRequest,
                to: archiveDest,
                session: session
            ) { [weak self] bytesReceived, totalBytes in
                guard let self else { return }
                if totalBytes > 0 {
                    let fraction = min(max(Double(bytesReceived) / Double(totalBytes), 0), 1)
                    self.installProgress = 0.06 + (fraction * 0.64)
                } else {
                    self.installProgress = nil
                }
                self.status = .installing(Self.formatDownloadStatus(tag: releaseTag, received: bytesReceived, total: totalBytes))
            }
            installProgress = 0.72

            // 2. Verify SHA-256 checksum (fail closed and delete immediately on mismatch)
            status = .installing("Verifying SHA-256 checksum…")
            var checksumRequest = URLRequest(url: checksumURL)
            checksumRequest.cachePolicy = .reloadIgnoringLocalCacheData
            checksumRequest.setValue(userAgentHeaderValue, forHTTPHeaderField: "User-Agent")
            checksumRequest.timeoutInterval = 20

            let (checksumData, checksumResp) = try await session.data(for: checksumRequest)
            guard let csHTTP = checksumResp as? HTTPURLResponse, (200...299).contains(csHTTP.statusCode) else {
                try? fm.removeItem(at: archiveDest)
                throw UpdateError.checksumUnavailable("Could not download the SHA-256 checksum file.")
            }
            guard let checksumText = String(data: checksumData, encoding: .utf8),
                  let expectedDigest = ChecksumParser.parseSHA256Sums(checksumText)[assetName] else {
                try? fm.removeItem(at: archiveDest)
                throw UpdateError.checksumUnavailable("No valid SHA-256 entry found for \(assetName).")
            }

            guard actualDigest == expectedDigest else {
                try? fm.removeItem(at: archiveDest)
                throw UpdateError.checksumMismatch
            }
            installProgress = 0.78

            // Sandboxed / non-.app fallback: open verified DMG/ZIP and show manual quarantine instructions.
            if !willSelfReplace {
                skippedVersion = nil
                installProgress = nil
                NSWorkspace.shared.open(archiveDest)
                status = .readyToInstallDMG(targetRelease, fileURL: archiveDest, checksumVerified: true)
                return
            }

            // 3. Extract via macOS ditto, strip quarantine xattr, and restore executable permissions off the main actor
            status = .installing("Extracting \(targetRelease.tagName)…")
            let extractedApp = try await Self.extractAndPrepareStagedApp(
                zipURL: archiveDest,
                extractDir: extractDir
            )
            installProgress = 0.88

            // Fail-closed bundle identifier and executable validation
            guard let expectedID = Bundle.main.bundleIdentifier, !expectedID.isEmpty,
                  let newBundle = Bundle(url: extractedApp),
                  let newID = newBundle.bundleIdentifier, !newID.isEmpty,
                  newID == expectedID,
                  let executableURL = newBundle.executableURL,
                  fm.isExecutableFile(atPath: executableURL.path) else {
                throw UpdateError.bundleIdentifierMismatch
            }

            // 4. Verify code signature integrity (ad-hoc signed builds also pass --verify --deep --strict)
            status = .installing("Verifying code signature…")
            try await Self.runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", extractedApp.path])
            installProgress = 0.94

            // 5. Determine install target (current `.app` bundle unless running from a read-only disk image volume)
            let currentAppURL = Bundle.main.bundleURL
            let isReadOnlyVolume = (try? currentAppURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
            let targetAppURL: URL = isReadOnlyVolume
                ? URL(fileURLWithPath: "/Applications/ScreenScribble.app", isDirectory: true)
                : currentAppURL
            let parentWritable = targetParentWritableOverride
                ?? fm.isWritableFile(atPath: targetAppURL.deletingLastPathComponent().path)
            let pid = ProcessInfo.processInfo.processIdentifier

            if parentWritable {
                // Path A: Writable parent directory — flush recordings/state, then launch detached atomic swap helper
                installProgress = 1.0
                status = .installing("Relaunching \(targetRelease.tagName)…")
                didRunBeforeTerminate = true
                await onBeforeTerminate?()

                defaults.set(targetRelease.version.description, forKey: DefaultsKey.pendingUpdatedVersion)
                skippedVersion = nil
                defaults.synchronize()

                if let swapHelperSpawner {
                    try swapHelperSpawner(pid, extractedApp.path, targetAppURL.path, stagingDir.path, expectedID)
                } else {
                    try launchSwapScript(
                        pid: pid,
                        sourceAppPath: extractedApp.path,
                        targetAppPath: targetAppURL.path,
                        stagingDirPath: stagingDir.path,
                        bundleIdentifier: expectedID
                    )
                }
            } else {
                // Path B: Non-writable parent directory — run privileged atomic swap off @MainActor FIRST so
                // cancelling the macOS admin prompt never tears down live recordings/cameras or latches quit state.
                installProgress = 0.97
                status = .installing("Requesting administrator approval…")
                let backupPath = targetAppURL
                    .deletingLastPathComponent()
                    .appendingPathComponent(".ScreenScribble-backup-\(pid).app")
                    .path
                let shellCommand = UpdateShellQuoting.privilegedSwapShellCommand(
                    appPath: targetAppURL.path,
                    newAppPath: extractedApp.path,
                    backupPath: backupPath,
                    stagePath: stagingDir.path
                )
                let appleScriptSource = UpdateShellQuoting.appleScriptSource(forShellCommand: shellCommand)
                try await privilegedAppleScriptExecutor(appleScriptSource)

                installProgress = 1.0
                status = .installing("Relaunching \(targetRelease.tagName)…")
                didRunBeforeTerminate = true
                await onBeforeTerminate?()

                defaults.set(targetRelease.version.description, forKey: DefaultsKey.pendingUpdatedVersion)
                skippedVersion = nil
                defaults.synchronize()

                if let relaunchHelperSpawner {
                    try relaunchHelperSpawner(pid, targetAppURL.path, expectedID)
                } else {
                    try launchUnprivilegedRelaunchScript(
                        pid: pid,
                        targetAppPath: targetAppURL.path,
                        bundleIdentifier: expectedID
                    )
                }
            }

            DiagnosticLogger.shared.flush()
            // Use Darwin.exit(0) instead of NSApplication.terminate(nil) so modal SwiftUI update sheets cannot block quit.
            processExitHandler(0)
        } catch {
            if didRunBeforeTerminate {
                onCancelTermination?()
            }
            installProgress = nil
            defaults.removeObject(forKey: DefaultsKey.pendingUpdatedVersion)
            try? fm.removeItem(at: stagingDir)
            status = .failed(error.localizedDescription)
        }
    }

    func openReleasesPage() {
        let candidate: URL?
        switch status {
        case .updateAvailable(let info), .readyToInstallDMG(let info, _, _):
            candidate = info.htmlURL
        default:
            candidate = nil
        }
        let url = candidate.flatMap { Self.isAllowedGitHubURL($0) ? $0 : nil } ?? Self.releasesPageURL
        NSWorkspace.shared.open(url)
    }

    // MARK: - Helpers

    nonisolated static func formatDownloadStatus(tag: String, received: Int64, total: Int64) -> String {
        let mb = 1_048_576.0
        let receivedMB = Double(received) / mb
        if total > 0 {
            let totalMB = Double(total) / mb
            return String(format: "Downloading %@… (%.1f / %.1f MB)", tag, receivedMB, totalMB)
        }
        return String(format: "Downloading %@… (%.1f MB)", tag, receivedMB)
    }

    /// Streams `request` directly to `destinationURL` in 64 KiB chunks while computing SHA-256 incrementally.
    /// Throttles `@Observable` progress writes to `>= 0.08s` and deletes any partial file on error/cancellation.
    nonisolated static func streamDownloadWithSHA256(
        request: URLRequest,
        to destinationURL: URL,
        session: URLSession,
        progressThrottleSeconds: TimeInterval = 0.08,
        onProgress: (@MainActor @Sendable (_ bytesReceived: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) async throws -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw UpdateError.downloadFailed
        }
        let totalBytes = http.expectedContentLength

        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw UpdateError.downloadFailed
        }

        do {
            let handle = try FileHandle(forWritingTo: destinationURL)
            defer { try? handle.close() }

            var hasher = SHA256()
            var buffer = Data()
            buffer.reserveCapacity(downloadChunkSize)
            var bytesReceived: Int64 = 0
            let throttle = Duration.seconds(progressThrottleSeconds)
            var lastProgressAt = ContinuousClock.now - throttle

            for try await byte in asyncBytes {
                try Task.checkCancellation()
                buffer.append(byte)
                if buffer.count >= downloadChunkSize {
                    hasher.update(data: buffer)
                    try handle.write(contentsOf: buffer)
                    bytesReceived += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)

                    if let onProgress {
                        let now = ContinuousClock.now
                        if now - lastProgressAt >= throttle {
                            lastProgressAt = now
                            let snapshot = bytesReceived
                            await onProgress(snapshot, totalBytes)
                        }
                    }
                }
            }

            if !buffer.isEmpty {
                hasher.update(data: buffer)
                try handle.write(contentsOf: buffer)
                bytesReceived += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: false)
            }

            try handle.synchronize()

            if let onProgress {
                let snapshot = bytesReceived
                await onProgress(snapshot, totalBytes)
            }

            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
    }

    /// Executes a privileged `NSAppleScript` off `@MainActor` so the macOS authentication dialog
    /// never blocks UI updates or main-thread event processing.
    nonisolated static let livePrivilegedAppleScriptExecutor: PrivilegedAppleScriptExecutor = { appleScriptSource in
        try await Task.detached(priority: .userInitiated) {
            var errorDict: NSDictionary?
            guard let script = NSAppleScript(source: appleScriptSource) else {
                throw UpdateError.privilegedInstallFailed("Could not initialize administrator installer script.")
            }
            _ = script.executeAndReturnError(&errorDict)
            if let errorDict {
                let errorNumber = (errorDict[NSAppleScript.errorNumber] as? Int) ?? 0
                if errorNumber == -128 {
                    throw UpdateError.privilegedInstallCancelled
                }
                let message = (errorDict[NSAppleScript.errorBriefMessage] as? String)
                    ?? (errorDict[NSAppleScript.errorMessage] as? String)
                    ?? "Administrator approval failed."
                throw UpdateError.privilegedInstallFailed(message)
            }
        }.value
    }

    /// Runs `ditto -xk`, pre-clears `com.apple.quarantine`, and restores `0o755` POSIX permissions on every
    /// regular file in `Contents/MacOS/` off the main actor.
    nonisolated static func extractAndPrepareStagedApp(zipURL: URL, extractDir: URL) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try await runProcess("/usr/bin/ditto", arguments: ["-x", "-k", zipURL.path, extractDir.path])

            let fm = FileManager.default
            let preferredApp = extractDir.appendingPathComponent("ScreenScribble.app", isDirectory: true)
            let extractedApp: URL
            if isNonSymlinkDirectory(preferredApp) {
                extractedApp = preferredApp
            } else if let contents = try? fm.contentsOfDirectory(
                at: extractDir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ), let firstApp = contents.first(where: { $0.pathExtension == "app" && isNonSymlinkDirectory($0) }) {
                extractedApp = firstApp
            } else {
                throw UpdateError.appBundleNotFound
            }

            // Pre-clear Gatekeeper quarantine on staged bundle
            _ = try? await runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", extractedApp.path])

            // Restore POSIX executable permissions (0o755) on every regular file inside Contents/MacOS/
            try restoreExecutablePermissions(inAppBundle: extractedApp)
            return extractedApp
        }.value
    }

    nonisolated static func restoreExecutablePermissions(inAppBundle appURL: URL) throws {
        let fm = FileManager.default
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        guard isNonSymlinkDirectory(macOSDir) else { return }
        let entries = try fm.contentsOfDirectory(
            at: macOSDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        )
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: entry.path)
        }
    }

    private nonisolated static func isNonSymlinkDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true
    }

    struct BundleSigningIdentity: Equatable, Sendable {
        let isAdHocSigned: Bool
        let cdHashHex: String?
    }

    nonisolated static let cachedBundleSigningIdentity: BundleSigningIdentity = bundleSigningIdentity()

    nonisolated static func bundleSigningIdentity(bundleURL: URL = Bundle.main.bundleURL) -> BundleSigningIdentity {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else {
            return BundleSigningIdentity(isAdHocSigned: false, cdHashHex: nil)
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return BundleSigningIdentity(isAdHocSigned: false, cdHashHex: nil)
        }
        let flagsRaw = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let isAdHoc = (flagsRaw & SecCodeSignatureFlags.adhoc.rawValue) != 0
        let cdHashHex: String?
        if let unique = info[kSecCodeInfoUnique as String] as? Data, !unique.isEmpty {
            cdHashHex = unique.map { String(format: "%02x", $0) }.joined()
        } else {
            cdHashHex = nil
        }
        return BundleSigningIdentity(isAdHocSigned: isAdHoc, cdHashHex: cdHashHex)
    }

    nonisolated static func currentBundleCDHashHex(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        if bundleURL == Bundle.main.bundleURL {
            return cachedBundleSigningIdentity.cdHashHex
        }
        return bundleSigningIdentity(bundleURL: bundleURL).cdHashHex
    }

    nonisolated static func isBundleAdHocSigned(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        if bundleURL == Bundle.main.bundleURL {
            return cachedBundleSigningIdentity.isAdHocSigned
        }
        return bundleSigningIdentity(bundleURL: bundleURL).isAdHocSigned
    }

    private nonisolated static func runProcess(_ executablePath: String, arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let resumed = OSAllocatedUnfairLock(initialState: false)
        let cancelled = OSAllocatedUnfairLock(initialState: false)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumeOnce: @Sendable (Result<Void, Error>) -> Void = { result in
                    let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                        if alreadyResumed { return false }
                        alreadyResumed = true
                        return true
                    }
                    guard shouldResume else { return }
                    continuation.resume(with: result)
                }

                if cancelled.withLock({ $0 }) || Task.isCancelled {
                    resumeOnce(.failure(CancellationError()))
                    return
                }

                process.terminationHandler = { proc in
                    if cancelled.withLock({ $0 }) {
                        resumeOnce(.failure(CancellationError()))
                    } else if proc.terminationStatus == 0 {
                        resumeOnce(.success(()))
                    } else {
                        resumeOnce(.failure(UpdateError.processFailed(executablePath, proc.terminationStatus)))
                    }
                }
                do {
                    try process.run()
                    if cancelled.withLock({ $0 }) {
                        process.terminate()
                    }
                } catch {
                    process.terminationHandler = nil
                    resumeOnce(.failure(error))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            if process.isRunning {
                process.terminate()
            }
        }
    }

    /// Shell script executed in a detached `nohup` subshell after the current app terminates (Path A).
    /// Performs an atomic backup-and-swap (with cross-volume `ditto` fallback), strips `com.apple.quarantine`,
    /// restores executable bits on `Contents/MacOS/*`, resets stale ad-hoc TCC entries strictly for
    /// `Accessibility`, `ScreenCapture`, `Camera`, and `Microphone`, and relaunches.
    nonisolated static let swapScriptContents: String = """
    #!/bin/sh
    PID="$1"
    SRC="$2"
    DST="$3"
    STAGE="$4"
    BUNDLE_ID="$5"
    BACKUP="$(dirname "$DST")/.ScreenScribble-backup-${PID}.app"

    # Wait up to 15s for the current process to exit cleanly
    i=0
    while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 100 ]; do
      sleep 0.15
      i=$((i + 1))
    done

    # Never swap over a live process
    if kill -0 "$PID" 2>/dev/null; then
      rm -rf "$STAGE"
      exit 1
    fi

    HAD_EXISTING=0
    BACKUP_OK=1
    if [ -e "$DST" ] || [ -L "$DST" ]; then
      HAD_EXISTING=1
      rm -rf "$BACKUP"
      if ! mv "$DST" "$BACKUP"; then
        BACKUP_OK=0
      fi
    fi

    if [ "$BACKUP_OK" -eq 1 ] && (mv "$SRC" "$DST" 2>/dev/null || /usr/bin/ditto "$SRC" "$DST"); then
      /usr/bin/xattr -dr com.apple.quarantine "$DST" 2>/dev/null || true
      /bin/chmod +x "$DST/Contents/MacOS/"* 2>/dev/null || true
      if [ -n "$BUNDLE_ID" ] && /usr/bin/codesign -dv "$DST" 2>&1 | /usr/bin/grep '^Signature=adhoc$' >/dev/null; then
        /usr/bin/tccutil reset Accessibility "$BUNDLE_ID" 2>/dev/null || true
        /usr/bin/tccutil reset ScreenCapture "$BUNDLE_ID" 2>/dev/null || true
        /usr/bin/tccutil reset Camera "$BUNDLE_ID" 2>/dev/null || true
        /usr/bin/tccutil reset Microphone "$BUNDLE_ID" 2>/dev/null || true
      fi
      sleep 0.2
      if /usr/bin/open -n "$DST"; then
        rm -rf "$BACKUP" "$STAGE"
        exit 0
      fi
      if [ "$HAD_EXISTING" -eq 1 ] && [ -e "$BACKUP" ]; then
        rm -rf "$DST"
        mv "$BACKUP" "$DST" 2>/dev/null || true
        /usr/bin/open -n "$DST" 2>/dev/null || true
      fi
      rm -rf "$STAGE"
      exit 1
    else
      if [ "$BACKUP_OK" -eq 1 ] && [ "$HAD_EXISTING" -eq 1 ] && [ -e "$BACKUP" ]; then
        rm -rf "$DST"
        mv "$BACKUP" "$DST" 2>/dev/null || true
      fi
      if [ -e "$DST" ]; then
        /usr/bin/open -n "$DST" 2>/dev/null || true
      fi
      rm -rf "$STAGE"
      exit 1
    fi
    """

    /// Detached unprivileged helper executed after a privileged `NSAppleScript` swap (Path B).
    /// Runs as the logged-in console user so `tccutil reset` clears the user's TCC database (not `root`'s).
    nonisolated static let relaunchScriptContents: String = """
    PID="$1"
    DST="$2"
    BUNDLE_ID="$3"

    i=0
    while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 100 ]; do
      sleep 0.15
      i=$((i + 1))
    done

    if [ -n "$BUNDLE_ID" ] && /usr/bin/codesign -dv "$DST" 2>&1 | /usr/bin/grep '^Signature=adhoc$' >/dev/null; then
      /usr/bin/tccutil reset Accessibility "$BUNDLE_ID" 2>/dev/null || true
      /usr/bin/tccutil reset ScreenCapture "$BUNDLE_ID" 2>/dev/null || true
      /usr/bin/tccutil reset Camera "$BUNDLE_ID" 2>/dev/null || true
      /usr/bin/tccutil reset Microphone "$BUNDLE_ID" 2>/dev/null || true
    fi
    sleep 0.2
    /usr/bin/open -n "$DST"
    """

    private func launchSwapScript(
        pid: Int32,
        sourceAppPath: String,
        targetAppPath: String,
        stagingDirPath: String,
        bundleIdentifier: String
    ) throws {
        let scriptURL = URL(fileURLWithPath: stagingDirPath).appendingPathComponent("apply-update.sh")
        try Self.swapScriptContents.write(to: scriptURL, atomically: true, encoding: .utf8)

        // Detach via nohup so process exit cannot SIGHUP the swap script.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = ["/bin/sh", scriptURL.path, "\(pid)", sourceAppPath, targetAppPath, stagingDirPath, bundleIdentifier]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private func launchUnprivilegedRelaunchScript(
        pid: Int32,
        targetAppPath: String,
        bundleIdentifier: String
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = [
            "/bin/sh",
            "-c",
            Self.relaunchScriptContents,
            "relaunch-helper",
            "\(pid)",
            targetAppPath,
            bundleIdentifier
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    enum UpdateError: LocalizedError {
        case network(String)
        case untrustedURL
        case invalidAssetName
        case downloadFailed
        case checksumUnavailable(String)
        case checksumMismatch
        case appBundleNotFound
        case bundleIdentifierMismatch
        case privilegedInstallCancelled
        case privilegedInstallFailed(String)
        case processFailed(String, Int32)

        var errorDescription: String? {
            switch self {
            case .network(let message):
                return message
            case .untrustedURL:
                return "Refused update URL outside trusted GitHub HTTPS hosts."
            case .invalidAssetName:
                return "Refused release archive with an invalid asset filename."
            case .downloadFailed:
                return "Failed to download the release archive from GitHub."
            case .checksumUnavailable(let message):
                return "\(message) Refusing unverified update."
            case .checksumMismatch:
                return "SHA-256 verification failed. The downloaded file was deleted."
            case .appBundleNotFound:
                return "ScreenScribble.app was not found inside the downloaded archive."
            case .bundleIdentifierMismatch:
                return "Downloaded app bundle identifier does not match ScreenScribble."
            case .privilegedInstallCancelled:
                return "Administrator approval was cancelled. ScreenScribble was not modified."
            case .privilegedInstallFailed(let message):
                return "Administrator install failed: \(message)"
            case .processFailed(let tool, let code):
                return "\(tool) exited with status \(code)."
            }
        }
    }
}

// MARK: - Standalone Menu Bar Updater Progress Window

@MainActor
final class UpdaterWindowController: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    private weak var activeUpdateManager: UpdateManager?

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func present(updateManager: UpdateManager) {
        activeUpdateManager = updateManager
        if let existing = window {
            if !Self.isRunningTests {
                NSApplication.shared.setActivationPolicy(.regular)
                NSRunningApplication.current.activate(options: [.activateAllWindows])
                NSApplication.shared.activate()
            }
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let contentView = UpdaterProgressView(updateManager: updateManager) { [weak self] in
            self?.dismiss()
        }
        let hostingController = NSHostingController(rootView: contentView)
        let win = NSWindow(contentViewController: hostingController)
        win.title = "Software Update"
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.isReleasedWhenClosed = false
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.delegate = self
        win.contentMinSize = NSSize(width: 430, height: 224)
        win.center()
        win.level = .floating

        self.window = win
        if !Self.isRunningTests {
            NSApplication.shared.setActivationPolicy(.regular)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            NSApplication.shared.activate()
        }
        win.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        guard activeUpdateManager?.isInstalling != true else { return }
        let current = window
        window = nil
        current?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard activeUpdateManager?.isInstalling != true else {
            if !Self.isRunningTests {
                NSSound.beep()
            }
            return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if closing == nil || closing === window {
            window = nil
        }
        if !Self.isRunningTests {
            let hasOtherVisibleStandardWindow = NSApplication.shared.windows.contains {
                $0 !== closing && $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel)
            }
            if !hasOtherVisibleStandardWindow {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
        }
    }
}

struct UpdaterProgressView: View {
    @Bindable var updateManager: UpdateManager
    var onClose: () -> Void
    @State private var copiedQuarantineCommand = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: headerSymbolName)
                    .font(.system(size: 20, weight: .semibold))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .glassEffect(
                        headerGlassStyle,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(.headline)
                    Text("Current version: v\(updateManager.currentVersionString) (build \(updateManager.currentBuildString))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            statusContent

            Spacer(minLength: 0)

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    if case .updateAvailable(let release) = updateManager.status {
                        Button("Skip Version") {
                            updateManager.skipVersion(release)
                            onClose()
                        }
                        .buttonStyle(.glass)
                    } else if case .readyToInstallDMG = updateManager.status {
                        Button(copiedQuarantineCommand ? "Copied Command" : "Copy Quarantine Fix") {
                            updateManager.copyManualQuarantineCommand()
                            copiedQuarantineCommand = true
                        }
                        .buttonStyle(.glass)
                    } else if case .failed = updateManager.status {
                        Button("Open Releases…") {
                            updateManager.openReleasesPage()
                        }
                        .buttonStyle(.glass)
                    }

                    Spacer()

                    if case .updateAvailable(let release) = updateManager.status {
                        Button(updateManager.canSelfReplaceApp ? "Install & Relaunch" : "Download Installer") {
                            Task {
                                await updateManager.installAndRelaunch(release)
                            }
                        }
                        .buttonStyle(.glassProminent)
                    } else if case .readyToInstallDMG(_, let fileURL, _) = updateManager.status {
                        Button("Open Installer") {
                            updateManager.openDownloadedInstaller(fileURL)
                        }
                        .buttonStyle(.glassProminent)
                    } else if case .failed = updateManager.status {
                        Button("Try Again") {
                            Task {
                                await updateManager.checkForUpdates(userInitiated: true)
                            }
                        }
                        .buttonStyle(.glassProminent)
                    }

                    Button("Close") {
                        onClose()
                    }
                    .buttonStyle(.glass)
                    .disabled(updateManager.isInstalling)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 36)
        .padding(.bottom, 18)
        .frame(width: 430)
        .frame(minHeight: 224)
        .fixedSize(horizontal: false, vertical: true)
        .ignoresSafeArea(.container, edges: .top)
    }

    private var headerSymbolName: String {
        switch updateManager.status {
        case .upToDate, .justUpdated:
            return "checkmark"
        case .failed:
            return "exclamationmark.triangle"
        case .updateAvailable, .readyToInstallDMG:
            return "arrow.down.to.line"
        case .checking, .installing, .idle:
            return "arrow.triangle.2.circlepath"
        }
    }

    private var headerGlassStyle: Glass {
        switch updateManager.status {
        case .upToDate, .justUpdated:
            return .regular.tint(.green)
        case .failed:
            return .regular.tint(.orange)
        case .updateAvailable, .readyToInstallDMG, .checking, .installing, .idle:
            return .regular.tint(.accentColor)
        }
    }

    private var headerTitle: String {
        switch updateManager.status {
        case .checking:
            return "Checking for Updates…"
        case .installing:
            return "Updating ScreenScribble"
        case .updateAvailable(let release):
            return "ScreenScribble \(release.tagName) Available"
        case .readyToInstallDMG(let release, _, _):
            return "Install ScreenScribble \(release.tagName)"
        case .upToDate, .justUpdated:
            return "ScreenScribble Is Up to Date"
        case .failed:
            return "Update Failed"
        case .idle:
            return "Software Update"
        }
    }

    @ViewBuilder
    private var statusContent: some View {
        switch updateManager.status {
        case .checking:
            VStack(alignment: .leading, spacing: 6) {
                ProgressView()
                    .progressViewStyle(.linear)
                Text("Contacting GitHub Releases…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .installing(let step):
            VStack(alignment: .leading, spacing: 6) {
                if let progress = updateManager.installProgress {
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
                Text(step)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

        case .updateAvailable(let release):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: 0, total: 1.0)
                    .progressViewStyle(.linear)
                Text(updateManager.canSelfReplaceApp
                     ? "Version \(release.tagName) is ready to download, verify, and install."
                     : "Version \(release.tagName) is ready to download and open.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .readyToInstallDMG(_, _, let checksumVerified):
            VStack(alignment: .leading, spacing: 6) {
                Text(checksumVerified
                     ? "SHA-256 verified. Drag ScreenScribble.app to Applications, then run in Terminal:"
                     : "Drag ScreenScribble.app to Applications, then run in Terminal:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(UpdateManager.manualQuarantineCommand)
                    .font(.system(size: 10.5, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    )
            }

        case .upToDate(let current), .justUpdated(let current):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: 1.0, total: 1.0)
                    .progressViewStyle(.linear)
                Text("You are running the latest version (v\(current)).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)

        case .idle:
            VStack(alignment: .leading, spacing: 6) {
                ProgressView()
                    .progressViewStyle(.linear)
                Text("Preparing update check…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
