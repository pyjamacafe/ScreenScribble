import AppKit
import CryptoKit
import Foundation
import Observation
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
        let parts = stripped.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = parts[0].split(separator: ".").compactMap { Int($0) }
        guard !coreParts.isEmpty, coreParts.count <= 3 else { return nil }

        self.major = coreParts[0]
        self.minor = coreParts.count > 1 ? coreParts[1] : 0
        self.patch = coreParts.count > 2 ? coreParts[2] : 0
        self.preRelease = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : nil
    }

    var description: String {
        if let preRelease {
            return "\(major).\(minor).\(patch)-\(preRelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // Stable release > pre-release with the same major.minor.patch
        switch (lhs.preRelease, rhs.preRelease) {
        case (nil, nil): return false
        case (_?, nil): return true
        case (nil, _?): return false
        case (let l?, let r?): return l.localizedStandardCompare(r) == .orderedAscending
        }
    }
}

enum ChecksumParser {
    /// Parses standard `shasum -a 256` output (`<hex>  <filename>`) and returns the expected lowercase SHA-256 hex digest for `filename`.
    static func expectedSHA256(for filename: String, in checksumFileContents: String) -> String? {
        for rawLine in checksumFileContents.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let components = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard components.count == 2 else { continue }
            let digest = String(components[0]).lowercased()
            let name = String(components[1]).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "*", with: "")
            if name == filename && digest.count == 64 {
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
    }

    static let repositoryOwner = "pyjamacafe"
    static let repositoryName = "ScreenScribble"
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(repositoryOwner)/\(repositoryName)/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/\(repositoryOwner)/\(repositoryName)/releases")!

    private let defaults: UserDefaults
    private let session: URLSession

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

        if let expectedVersion = defaults.string(forKey: DefaultsKey.pendingUpdatedVersion) {
            defaults.removeObject(forKey: DefaultsKey.pendingUpdatedVersion)
            if let expected = SemanticVersion(expectedVersion),
               let current = SemanticVersion(currentVersionString),
               current >= expected {
                self.status = .justUpdated(version: currentVersionString)
            }
        }
    }

    /// Performs a lightweight silent check on launch if automatic checks are enabled.
    func checkOnLaunchIfNeeded() {
        checkIfStale(minimumInterval: 60 * 10)
    }

    /// Performs a silent background check if automatic checks are enabled and `minimumInterval` has elapsed.
    func checkIfStale(minimumInterval: TimeInterval = 60 * 30) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard checkAutomatically, !isBusy else { return }
        if let lastCheck = defaults.object(forKey: DefaultsKey.lastUpdateCheckDate) as? Date,
           Date().timeIntervalSince(lastCheck) < minimumInterval {
            return
        }
        Task {
            await checkForUpdates(userInitiated: false)
        }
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
        defaults.set(Date(), forKey: DefaultsKey.lastUpdateCheckDate)

        guard let latestVersion = SemanticVersion(dto.tag_name) else {
            throw UpdateError.network("Could not parse release version '\(dto.tag_name)'.")
        }
        guard let zipAsset = dto.assets.first(where: { $0.name.hasSuffix(".zip") }),
              let zipURL = URL(string: zipAsset.browser_download_url),
              let htmlURL = URL(string: dto.html_url) else {
            throw UpdateError.network("Release \(dto.tag_name) is still building or missing its .zip asset.")
        }

        let checksumURL = dto.assets
            .first(where: { $0.name.localizedCaseInsensitiveContains("SHA256") })
            .flatMap { URL(string: $0.browser_download_url) }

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
        guard !isBusy else { return }
        if userInitiated {
            status = .checking
        }

        do {
            let info = try await fetchLatestRelease()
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
            if userInitiated {
                status = .failed(error.localizedDescription)
            }
        }
    }

    /// Always resolves the newest GitHub release before downloading, verifies SHA-256 (when published),
    /// strips quarantine xattr, swaps the installed `.app` atomically, and relaunches ScreenScribble.
    func installAndRelaunch(_ release: GitHubReleaseInfo) async {
        guard !isBusy else { return }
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
        let zipDest = stagingDir.appendingPathComponent(targetRelease.zipAssetName)
        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)

        do {
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

            // 1. Download release ZIP
            let (downloadedTempURL, zipResponse) = try await session.download(from: targetRelease.zipDownloadURL)
            guard let http = zipResponse as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw UpdateError.downloadFailed
            }
            if fm.fileExists(atPath: zipDest.path) {
                try fm.removeItem(at: zipDest)
            }
            try fm.moveItem(at: downloadedTempURL, to: zipDest)
            installProgress = 0.62

            // 2. Verify SHA-256 checksum if SHA256.txt asset exists on the release
            if let checksumURL = targetRelease.checksumURL {
                status = .installing("Verifying SHA-256 checksum…")
                let (checksumData, checksumResp) = try await session.data(from: checksumURL)
                if let csHTTP = checksumResp as? HTTPURLResponse, (200...299).contains(csHTTP.statusCode),
                   let checksumText = String(data: checksumData, encoding: .utf8),
                   let expectedDigest = ChecksumParser.expectedSHA256(for: targetRelease.zipAssetName, in: checksumText) {
                    let actualDigest = try Self.sha256Hex(of: zipDest)
                    guard actualDigest == expectedDigest else {
                        throw UpdateError.checksumMismatch
                    }
                }
            }
            installProgress = 0.76

            // 3. Extract archive using macOS ditto (preserves bundle signatures & symlinks)
            status = .installing("Extracting \(targetRelease.tagName)…")
            try await runProcess("/usr/bin/ditto", arguments: ["-x", "-k", zipDest.path, extractDir.path])
            installProgress = 0.90

            let extractedApp = extractDir.appendingPathComponent("ScreenScribble.app", isDirectory: true)
            guard fm.fileExists(atPath: extractedApp.path) else {
                throw UpdateError.appBundleNotFound
            }

            // Validate bundle identifier matches ScreenScribble
            if let newBundle = Bundle(url: extractedApp),
               let expectedID = Bundle.main.bundleIdentifier,
               let newID = newBundle.bundleIdentifier,
               newID != expectedID {
                throw UpdateError.bundleIdentifierMismatch
            }

            // 4. Clear quarantine xattr so Gatekeeper allows relaunch seamlessly
            _ = try? await runProcess("/usr/bin/xattr", arguments: ["-cr", extractedApp.path])

            // 5. Determine install target (current app path if writable, else /Applications/ScreenScribble.app)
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

            // 6. Launch detached swap-and-relaunch helper and terminate current process
            installProgress = 1.0
            status = .installing("Relaunching \(targetRelease.tagName)…")
            defaults.set(targetRelease.version.description, forKey: DefaultsKey.pendingUpdatedVersion)
            defaults.synchronize()

            try launchSwapScript(
                pid: ProcessInfo.processInfo.processIdentifier,
                sourceAppPath: extractedApp.path,
                targetAppPath: targetAppURL.path,
                stagingDirPath: stagingDir.path,
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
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
        let url = availableRelease?.htmlURL ?? Self.releasesPageURL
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
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: UpdateError.processFailed(executablePath, proc.terminationStatus))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    /// Shell script executed in a detached `nohup` subshell after the current app terminates.
    /// Swaps the `.app` bundle, clears quarantine xattrs, resets stale ad-hoc Accessibility TCC entries
    /// so the new version registers a clean toggleable entry on launch, then relaunches.
    static let swapScriptContents: String = """
    #!/bin/sh
    PID="$1"
    SRC="$2"
    DST="$3"
    STAGE="$4"
    BUNDLE_ID="$5"
    BACKUP="${STAGE}/ScreenScribble-backup.app"

    # Wait up to 15s for the current process to exit cleanly
    i=0
    while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 150 ]; do
      sleep 0.1
      i=$((i + 1))
    done

    if [ -d "$DST" ]; then
      mv "$DST" "$BACKUP" || exit 1
    fi

    if mv "$SRC" "$DST"; then
      /usr/bin/xattr -cr "$DST" 2>/dev/null || true
      if [ -n "$BUNDLE_ID" ]; then
        /usr/bin/tccutil reset Accessibility "$BUNDLE_ID" 2>/dev/null || true
      fi
      /usr/bin/open -n "$DST"
      rm -rf "$STAGE"
    else
      if [ -d "$BACKUP" ]; then
        mv "$BACKUP" "$DST"
      fi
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
        case downloadFailed
        case checksumMismatch
        case appBundleNotFound
        case bundleIdentifierMismatch
        case destinationNotWritable(String)
        case processFailed(String, Int32)

        var errorDescription: String? {
            switch self {
            case .network(let message):
                return message
            case .downloadFailed:
                return "Failed to download the release archive from GitHub."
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
final class UpdaterWindowController {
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
        win.setContentSize(NSSize(width: 390, height: 184))
        win.center()
        win.level = .floating

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.window = nil
            }
        }

        self.window = win
        win.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func dismiss() {
        window?.close()
        window = nil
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
