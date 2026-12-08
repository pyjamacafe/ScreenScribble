import AppKit
import CryptoKit
import Foundation
import Observation
import os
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
    /// Parses standard `shasum -a 256` output (`<hex>  <filename>`) and returns the expected lowercase SHA-256 hex digest for `filename`.
    static func expectedSHA256(for filename: String, in checksumFileContents: String) -> String? {
        guard !filename.isEmpty else { return nil }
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
            if name == filename {
                return digest
            }
        }
        return nil
    }
}

// MARK: - GitHub Release Models

struct GitHubReleaseInfo: Equatable, Sendable {
    let tagName: String
    let version: SemanticVersion
    let htmlURL: URL
    let zipDownloadURL: URL
    let zipAssetName: String
    let checksumURL: URL?
    let releaseNotes: String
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
        case installing(String)
        case failed(String)
    }

    private enum DefaultsKey {
        static let autoCheckUpdates = "autoCheckUpdates"
        static let lastUpdateCheckDate = "lastUpdateCheckDate"
        static let pendingUpdatedVersion = "pendingUpdatedVersion"
        static let lastLaunchedVersion = "lastLaunchedVersion"
        static let lastLaunchedBuild = "lastLaunchedBuild"
    }

    static let repositoryOwner = "pyjamacafe"
    static let repositoryName = "ScreenScribble"
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(repositoryOwner)/\(repositoryName)/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/\(repositoryOwner)/\(repositoryName)/releases")!

    private let defaults: UserDefaults
    private let session: URLSession

    @ObservationIgnored private var isSilentCheckInFlight = false
    @ObservationIgnored private var activeCheckTask: Task<Void, Never>?

    /// Invoked right before launching the detached swap script so active recordings and pending
    /// persistence finalize before the 15-second process-exit wait timer begins.
    @ObservationIgnored var onBeforeTerminate: (@MainActor () async -> Void)?

    var status: Status = .idle
    var installProgress: Double? = nil

    var checkAutomatically: Bool {
        didSet { defaults.set(checkAutomatically, forKey: DefaultsKey.autoCheckUpdates) }
    }

    var currentVersionString: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
    }

    var currentBuildString: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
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
        case .checking:
            return "Checking for Update…"
        case .installing(let step):
            return step
        case .idle, .upToDate, .justUpdated, .failed:
            return "Check for Update"
        }
    }

    init(defaults: UserDefaults = .standard, session: URLSession = .shared) {
        self.defaults = defaults
        self.session = session
        if defaults.object(forKey: DefaultsKey.autoCheckUpdates) != nil {
            self.checkAutomatically = defaults.bool(forKey: DefaultsKey.autoCheckUpdates)
        } else {
            self.checkAutomatically = true
        }

        let currentVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
        let currentBuild = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        let previousVersion = defaults.string(forKey: DefaultsKey.lastLaunchedVersion)
        let previousBuild = defaults.string(forKey: DefaultsKey.lastLaunchedBuild)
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
                }
            } else if hadCompletedOnboarding {
                // First launch after updating from a release prior to `lastLaunchedVersion` tracking (e.g. DMG / install.sh).
                detectedUpdate = true
            }
        }

        defaults.set(currentVersion, forKey: DefaultsKey.lastLaunchedVersion)
        defaults.set(currentBuild, forKey: DefaultsKey.lastLaunchedBuild)

        if detectedUpdate {
            self.status = .justUpdated(version: currentVersion)
        }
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

    static func isAllowedGitHubURL(_ url: URL) -> Bool {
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

    static func isSafeAssetName(_ name: String) -> Bool {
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
        request.setValue("ScreenScribble/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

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
        guard let zipAsset = dto.assets.first(where: { $0.name.hasSuffix(".zip") }),
              Self.isSafeAssetName(zipAsset.name),
              let zipURL = URL(string: zipAsset.browser_download_url),
              let htmlURL = URL(string: dto.html_url) else {
            throw UpdateError.network("Release \(dto.tag_name) is still building or missing its .zip asset.")
        }
        guard Self.isAllowedGitHubURL(zipURL), Self.isAllowedGitHubURL(htmlURL) else {
            throw UpdateError.untrustedURL
        }

        let checksumURL: URL?
        if let checksumAsset = dto.assets.first(where: { $0.name.localizedCaseInsensitiveContains("SHA256") }) {
            guard let parsed = URL(string: checksumAsset.browser_download_url),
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

    /// Always resolves the newest GitHub release before downloading, verifies SHA-256 checksum and code signature,
    /// strips quarantine xattr, swaps the installed `.app` atomically, and relaunches ScreenScribble.
    func installAndRelaunch(_ release: GitHubReleaseInfo) async {
        guard !isBusy else { return }
        activeCheckTask?.cancel()
        activeCheckTask = nil

        installProgress = 0.08
        status = .installing("Checking latest release…")

        // If a newer release shipped since this button was shown, jump directly to it instead of updating incrementally.
        let targetRelease: GitHubReleaseInfo
        if let latest = try? await fetchLatestRelease(), latest.version > release.version {
            targetRelease = latest
        } else {
            targetRelease = release
        }

        installProgress = 0.20
        status = .installing("Downloading \(targetRelease.tagName)…")

        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("ScreenScribbleUpdate-\(UUID().uuidString)", isDirectory: true)
        let zipDest = stagingDir.appendingPathComponent("release.zip", isDirectory: false)
        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)

        do {
            guard Self.isSafeAssetName(targetRelease.zipAssetName) else {
                throw UpdateError.invalidAssetName
            }
            guard Self.isAllowedGitHubURL(targetRelease.zipDownloadURL) else {
                throw UpdateError.untrustedURL
            }
            guard let checksumURL = targetRelease.checksumURL else {
                throw UpdateError.checksumUnavailable("Release \(targetRelease.tagName) is missing a SHA-256 checksum asset.")
            }
            guard Self.isAllowedGitHubURL(checksumURL) else {
                throw UpdateError.untrustedURL
            }

            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

            // 1. Download release ZIP
            var zipRequest = URLRequest(url: targetRelease.zipDownloadURL)
            zipRequest.cachePolicy = .reloadIgnoringLocalCacheData
            zipRequest.setValue("ScreenScribble/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
            zipRequest.timeoutInterval = 120

            let (downloadedTempURL, zipResponse) = try await session.download(for: zipRequest)
            defer { try? fm.removeItem(at: downloadedTempURL) }

            guard let http = zipResponse as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw UpdateError.downloadFailed
            }
            if fm.fileExists(atPath: zipDest.path) {
                try fm.removeItem(at: zipDest)
            }
            try fm.moveItem(at: downloadedTempURL, to: zipDest)
            installProgress = 0.62

            // 2. Verify SHA-256 checksum (fail closed if missing, unreadable, or mismatched)
            status = .installing("Verifying SHA-256 checksum…")
            var checksumRequest = URLRequest(url: checksumURL)
            checksumRequest.cachePolicy = .reloadIgnoringLocalCacheData
            checksumRequest.setValue("ScreenScribble/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
            checksumRequest.timeoutInterval = 20

            let (checksumData, checksumResp) = try await session.data(for: checksumRequest)
            guard let csHTTP = checksumResp as? HTTPURLResponse, (200...299).contains(csHTTP.statusCode) else {
                throw UpdateError.checksumUnavailable("Could not download the SHA-256 checksum file.")
            }
            guard let checksumText = String(data: checksumData, encoding: .utf8),
                  let expectedDigest = ChecksumParser.expectedSHA256(for: targetRelease.zipAssetName, in: checksumText) else {
                throw UpdateError.checksumUnavailable("No valid SHA-256 entry found for \(targetRelease.zipAssetName).")
            }

            let actualDigest = try await Task.detached(priority: .utility) {
                try Self.sha256Hex(of: zipDest)
            }.value
            guard actualDigest == expectedDigest else {
                throw UpdateError.checksumMismatch
            }
            installProgress = 0.76

            // 3. Extract archive using macOS ditto (preserves bundle signatures & symlinks)
            status = .installing("Extracting \(targetRelease.tagName)…")
            try await runProcess("/usr/bin/ditto", arguments: ["-x", "-k", zipDest.path, extractDir.path])
            installProgress = 0.86

            let extractedApp = extractDir.appendingPathComponent("ScreenScribble.app", isDirectory: true)
            let resourceValues = try? extractedApp.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard resourceValues?.isDirectory == true,
                  resourceValues?.isSymbolicLink != true else {
                throw UpdateError.appBundleNotFound
            }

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
            try await runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", extractedApp.path])
            installProgress = 0.92

            // 5. Clear quarantine xattr so Gatekeeper allows relaunch seamlessly
            _ = try? await runProcess("/usr/bin/xattr", arguments: ["-cr", extractedApp.path])

            // 6. Determine install target (current app path if writable, else /Applications/ScreenScribble.app)
            let currentAppURL = Bundle.main.bundleURL
            let targetAppURL: URL
            if currentAppURL.pathExtension == "app",
               fm.isWritableFile(atPath: currentAppURL.deletingLastPathComponent().path) {
                targetAppURL = currentAppURL
            } else {
                targetAppURL = URL(fileURLWithPath: "/Applications/ScreenScribble.app", isDirectory: true)
            }

            guard fm.isWritableFile(atPath: targetAppURL.deletingLastPathComponent().path) else {
                throw UpdateError.destinationNotWritable(targetAppURL.deletingLastPathComponent().path)
            }

            // 7. Finalize recordings/state before launching detached swap helper (starts 15s wait timer)
            installProgress = 1.0
            status = .installing("Relaunching \(targetRelease.tagName)…")
            await onBeforeTerminate?()

            defaults.set(targetRelease.version.description, forKey: DefaultsKey.pendingUpdatedVersion)
            defaults.synchronize()

            try launchSwapScript(
                pid: ProcessInfo.processInfo.processIdentifier,
                sourceAppPath: extractedApp.path,
                targetAppPath: targetAppURL.path,
                stagingDirPath: stagingDir.path,
                bundleIdentifier: expectedID
            )

            NSApplication.shared.terminate(nil)
        } catch {
            installProgress = nil
            defaults.removeObject(forKey: DefaultsKey.pendingUpdatedVersion)
            try? fm.removeItem(at: stagingDir)
            status = .failed(error.localizedDescription)
        }
    }

    func openReleasesPage() {
        let candidate = availableRelease?.htmlURL
        let url = candidate.flatMap { Self.isAllowedGitHubURL($0) ? $0 : nil } ?? Self.releasesPageURL
        NSWorkspace.shared.open(url)
    }

    // MARK: - Helpers

    private nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func runProcess(_ executablePath: String, arguments: [String]) async throws {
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

    /// Shell script executed in a detached `nohup` subshell after the current app terminates.
    /// Swaps the `.app` bundle using a same-volume backup, clears quarantine xattrs, resets stale ad-hoc
    /// Accessibility and ScreenCapture TCC entries (only when the installed bundle is ad-hoc signed, so
    /// properly signed releases keep permissions across updates), then relaunches.
    static let swapScriptContents: String = """
    #!/bin/sh
    PID="$1"
    SRC="$2"
    DST="$3"
    STAGE="$4"
    BUNDLE_ID="$5"
    BACKUP="$(dirname "$DST")/.ScreenScribble-backup-${PID}.app"

    # Wait up to 15s for the current process to exit cleanly
    i=0
    while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 150 ]; do
      sleep 0.1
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

    if [ "$BACKUP_OK" -eq 1 ] && mv "$SRC" "$DST"; then
      /usr/bin/xattr -cr "$DST" 2>/dev/null || true
      if [ -n "$BUNDLE_ID" ] && /usr/bin/codesign -dv "$DST" 2>&1 | /usr/bin/grep '^Signature=adhoc$' >/dev/null; then
        /usr/bin/tccutil reset Accessibility "$BUNDLE_ID" 2>/dev/null || true
        /usr/bin/tccutil reset ScreenCapture "$BUNDLE_ID" 2>/dev/null || true
        /usr/bin/tccutil reset Camera "$BUNDLE_ID" 2>/dev/null || true
        /usr/bin/tccutil reset Microphone "$BUNDLE_ID" 2>/dev/null || true
      fi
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

    private func launchSwapScript(
        pid: Int32,
        sourceAppPath: String,
        targetAppPath: String,
        stagingDirPath: String,
        bundleIdentifier: String
    ) throws {
        let scriptURL = URL(fileURLWithPath: stagingDirPath).appendingPathComponent("apply-update.sh")
        try Self.swapScriptContents.write(to: scriptURL, atomically: true, encoding: .utf8)

        // Detach via nohup so NSApplication.terminate cannot SIGHUP the swap script.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = ["/bin/sh", scriptURL.path, "\(pid)", sourceAppPath, targetAppPath, stagingDirPath, bundleIdentifier]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private enum UpdateError: LocalizedError {
        case network(String)
        case untrustedURL
        case invalidAssetName
        case downloadFailed
        case checksumUnavailable(String)
        case checksumMismatch
        case appBundleNotFound
        case bundleIdentifierMismatch
        case destinationNotWritable(String)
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
                return "SHA-256 verification failed. The download may be corrupted."
            case .appBundleNotFound:
                return "ScreenScribble.app was not found inside the downloaded archive."
            case .bundleIdentifierMismatch:
                return "Downloaded app bundle identifier does not match ScreenScribble."
            case .destinationNotWritable(let dir):
                return "Cannot write to \(dir). Download the update manually from GitHub Releases."
            case .processFailed(let tool, let code):
                return "\(tool) exited with status \(code)."
            }
        }
    }
}

// MARK: - Standalone Menu Bar Updater Progress Window

@MainActor
final class UpdaterWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func present(updateManager: UpdateManager) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }

        let contentView = UpdaterProgressView(updateManager: updateManager) { [weak self] in
            self?.dismiss()
        }
        let hostingController = NSHostingController(rootView: contentView)
        let win = NSWindow(contentViewController: hostingController)
        win.title = "Software Update"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.titlebarAppearsTransparent = true
        win.delegate = self
        win.setContentSize(NSSize(width: 390, height: 184))
        win.center()
        win.level = .floating

        self.window = win
        win.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func dismiss() {
        let current = window
        window = nil
        current?.close()
    }

    func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSWindow, closing === window {
            window = nil
        }
    }
}

struct UpdaterProgressView: View {
    @Bindable var updateManager: UpdateManager
    var onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.tint)

                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(.headline)
                    Text("Current version: v\(updateManager.currentVersionString) (build \(updateManager.currentBuildString))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            statusContent

            Spacer(minLength: 0)

            HStack {
                if case .failed = updateManager.status {
                    Button("Open Releases…") {
                        updateManager.openReleasesPage()
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                if case .updateAvailable(let release) = updateManager.status {
                    Button("Install & Relaunch") {
                        Task {
                            await updateManager.installAndRelaunch(release)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                } else if case .failed = updateManager.status {
                    Button("Try Again") {
                        Task {
                            await updateManager.checkForUpdates(userInitiated: true)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button("Close") {
                    onClose()
                }
                .buttonStyle(.bordered)
                .disabled(updateManager.isInstalling)
            }
        }
        .padding(18)
        .frame(width: 390, height: 184)
    }

    private var headerTitle: String {
        switch updateManager.status {
        case .checking:
            return "Checking for Updates…"
        case .installing:
            return "Updating ScreenScribble"
        case .updateAvailable(let release):
            return "ScreenScribble \(release.tagName) Available"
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
            }

        case .updateAvailable(let release):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: 0, total: 1.0)
                    .progressViewStyle(.linear)
                Text("Version \(release.tagName) is ready to download and install.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
