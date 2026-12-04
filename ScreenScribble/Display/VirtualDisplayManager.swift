import AppKit
import CoreGraphics
import Foundation
import Observation

// MARK: - 16:9 HiDPI Presets

enum VirtualDisplayPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case hd720
    case hd900
    case fhd1080
    case qhd1440

    var id: String { rawValue }

    var logicalWidth: Int {
        switch self {
        case .hd720: return 1280
        case .hd900: return 1600
        case .fhd1080: return 1920
        case .qhd1440: return 2560
        }
    }

    var logicalHeight: Int {
        switch self {
        case .hd720: return 720
        case .hd900: return 900
        case .fhd1080: return 1080
        case .qhd1440: return 1440
        }
    }

    /// 2× Retina HiDPI backing pixel width.
    var backingWidth: Int { logicalWidth * 2 }

    /// 2× Retina HiDPI backing pixel height.
    var backingHeight: Int { logicalHeight * 2 }

    var refreshRate: Double { 60.0 }

    var aspectRatio: Double {
        Double(logicalWidth) / Double(logicalHeight)
    }

    var shortTitle: String {
        switch self {
        case .hd720: return "720p HiDPI"
        case .hd900: return "900p HiDPI"
        case .fhd1080: return "1080p HiDPI"
        case .qhd1440: return "1440p HiDPI"
        }
    }

    var backingLabel: String {
        switch self {
        case .hd720: return "2.5K backing"
        case .hd900: return "3.2K backing"
        case .fhd1080: return "4K backing"
        case .qhd1440: return "5K backing"
        }
    }

    var title: String {
        "\(logicalWidth) × \(logicalHeight) HiDPI"
    }

    var menuTitle: String {
        "\(logicalWidth) × \(logicalHeight) HiDPI (\(backingLabel))"
    }
}

// MARK: - Mode Candidate (Testable Value Type)

struct VirtualDisplayModeCandidate: Equatable, Sendable {
    let index: Int
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double

    var isHiDPI: Bool {
        pixelWidth >= width * 2 && pixelHeight >= height * 2
    }
}

// MARK: - Virtual Display Manager

/// Manages a 16:9 HiDPI virtual display backed by CoreGraphics' `CGVirtualDisplay` API
/// and optionally mirrors the Mac's primary/built-in display to it so the Mac screen
/// runs at a crisp 16:9 Retina resolution.
@MainActor
@Observable
final class VirtualDisplayManager {
    static let virtualDisplayName = "ScreenScribble 16:9 HiDPI"
    private static let maxBackingPixelsWide: UInt32 = 5120
    private static let maxBackingPixelsHigh: UInt32 = 2880
    private static let physicalSizeMM = CGSize(width: 597, height: 336) // 27" 16:9

    private(set) var isActive: Bool = false
    private(set) var isMirrored: Bool = false
    private(set) var activePreset: VirtualDisplayPreset = .fhd1080
    private(set) var virtualDisplayID: CGDirectDisplayID?
    private(set) var mirroredTargetDisplayID: CGDirectDisplayID?
    private(set) var mirroredTargetName: String?
    private(set) var lastError: String?

    @ObservationIgnored private var virtualDisplay: CGVirtualDisplay?
    @ObservationIgnored private let displayQueue = DispatchQueue(label: "com.screenscribble.virtualdisplay", qos: .userInitiated)
    @ObservationIgnored private var configureTask: Task<Void, Never>?
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?

    init() {
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.disable()
            }
        }
    }

    isolated deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
        configureTask?.cancel()
        disable()
    }

    var statusSummary: String? {
        guard isActive else { return nil }
        if isMirrored, let name = mirroredTargetName {
            return "Mirroring \(name) at \(activePreset.title)"
        }
        return "Active (Extended) at \(activePreset.title)"
    }

    // MARK: - Lifecycle

    func enable(preset: VirtualDisplayPreset, autoMirror: Bool) {
        configureTask?.cancel()
        lastError = nil

        // If already active, just switch resolution and mirror state without tearing down.
        if let existing = virtualDisplay, isActive {
            activePreset = preset
            let settings = makeSettings(for: preset)
            let applied = existing.apply(settings)
            DiagnosticLogger.shared.log(
                "virtualDisplay",
                "updatePreset",
                details: "preset=\(preset.rawValue) applied=\(applied) autoMirror=\(autoMirror)"
            )
            let vID = existing.displayID
            configureTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled, self.virtualDisplayID == vID else { return }
                self.applyHiDPIMode(preset: preset, on: vID)
                self.syncMirroring(enabled: autoMirror)
            }
            return
        }

        // Capture the physical Mac display before creating the virtual display so we know
        // which display should mirror the new 16:9 virtual screen.
        let targetInfo = Self.findTargetPhysicalDisplay(excluding: nil)

        let descriptor = makeDescriptor()
        guard let display = CGVirtualDisplay(descriptor: descriptor) else {
            lastError = "macOS refused to create a virtual display."
            DiagnosticLogger.shared.log("virtualDisplay", "createFailed", details: "initWithDescriptor returned nil")
            return
        }

        let settings = makeSettings(for: preset)
        guard display.apply(settings) else {
            lastError = "Failed to apply 16:9 HiDPI settings."
            DiagnosticLogger.shared.log("virtualDisplay", "applySettingsFailed", details: "preset=\(preset.rawValue)")
            return
        }

        let vID = display.displayID
        self.virtualDisplay = display
        self.virtualDisplayID = vID
        self.activePreset = preset
        self.isActive = true
        self.isMirrored = false
        self.mirroredTargetDisplayID = targetInfo?.id
        self.mirroredTargetName = targetInfo?.name

        DiagnosticLogger.shared.log(
            "virtualDisplay",
            "created",
            details: "id=\(vID) preset=\(preset.rawValue) target=\(targetInfo?.id ?? 0) autoMirror=\(autoMirror)"
        )

        configureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let online = await self.waitForDisplayOnline(vID, timeoutSeconds: 2.5)
            guard !Task.isCancelled, self.virtualDisplayID == vID else { return }

            if !online {
                DiagnosticLogger.shared.log("virtualDisplay", "onlineTimeout", details: "id=\(vID)")
            }

            self.applyHiDPIMode(preset: preset, on: vID)

            if autoMirror {
                self.syncMirroring(enabled: true)
                // Re-assert HiDPI mode after mirroring transaction settles.
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, self.virtualDisplayID == vID else { return }
                self.applyHiDPIMode(preset: preset, on: vID)
            }
        }
    }

    func disable() {
        configureTask?.cancel()
        configureTask = nil

        if let targetID = mirroredTargetDisplayID, isMirrored {
            _ = Self.unmirrorDisplay(targetID)
        } else if let vID = virtualDisplayID {
            // Safety: unmirror any display currently mirroring our virtual display.
            Self.unmirrorAllMirrors(of: vID)
        }

        let previousID = virtualDisplayID
        virtualDisplay = nil
        virtualDisplayID = nil
        mirroredTargetDisplayID = nil
        mirroredTargetName = nil
        isMirrored = false
        isActive = false
        lastError = nil

        if let previousID {
            DiagnosticLogger.shared.log("virtualDisplay", "disabled", details: "id=\(previousID)")
        }
    }

    func setAutoMirror(_ enabled: Bool) {
        guard isActive else { return }
        syncMirroring(enabled: enabled)
    }

    func updatePreset(_ preset: VirtualDisplayPreset, autoMirror: Bool) {
        activePreset = preset
        guard isActive else { return }
        enable(preset: preset, autoMirror: autoMirror)
    }

    // MARK: - Mirroring

    private func syncMirroring(enabled: Bool) {
        guard isActive, let vID = virtualDisplayID else { return }

        if enabled {
            let target: (id: CGDirectDisplayID, name: String)?
            if let existingID = mirroredTargetDisplayID, existingID != vID {
                target = (existingID, mirroredTargetName ?? "Mac Display")
            } else {
                target = Self.findTargetPhysicalDisplay(excluding: vID)
            }

            guard let target else {
                lastError = "No physical Mac display found to mirror."
                isMirrored = false
                DiagnosticLogger.shared.log("virtualDisplay", "mirrorNoTarget", details: "virtualID=\(vID)")
                return
            }

            let ok = Self.mirrorDisplay(target.id, toMaster: vID)
            mirroredTargetDisplayID = target.id
            mirroredTargetName = target.name
            isMirrored = ok
            if !ok {
                lastError = "Could not mirror \(target.name) to virtual display."
            } else {
                lastError = nil
            }
            DiagnosticLogger.shared.log(
                "virtualDisplay",
                "mirrorResult",
                details: "target=\(target.id) master=\(vID) ok=\(ok)"
            )
        } else {
            if let targetID = mirroredTargetDisplayID {
                _ = Self.unmirrorDisplay(targetID)
            }
            Self.unmirrorAllMirrors(of: vID)
            isMirrored = false
            lastError = nil
            DiagnosticLogger.shared.log("virtualDisplay", "unmirrored", details: "virtualID=\(vID)")
        }
    }

    // MARK: - Descriptor & Settings

    private func makeDescriptor() -> CGVirtualDisplayDescriptor {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = displayQueue
        descriptor.name = Self.virtualDisplayName
        descriptor.maxPixelsWide = Self.maxBackingPixelsWide
        descriptor.maxPixelsHigh = Self.maxBackingPixelsHigh
        descriptor.sizeInMillimeters = Self.physicalSizeMM
        descriptor.vendorID = 0x1E6D
        descriptor.productID = 0x5353 // "SS"
        descriptor.serialNum = 0x0001
        // Display P3 wide-gamut primaries (D65 white point) so mirroring MacBook / Retina displays
        // preserves vivid wide-gamut colors instead of clamping to sRGB.
        descriptor.redPrimary = CGPoint(x: 0.6800, y: 0.3200)
        descriptor.greenPrimary = CGPoint(x: 0.2650, y: 0.6900)
        descriptor.bluePrimary = CGPoint(x: 0.1500, y: 0.0600)
        descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        descriptor.terminationHandler = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                DiagnosticLogger.shared.log("virtualDisplay", "terminatedBySystem", details: "")
                self.disable()
            }
        }
        return descriptor
    }

    private func makeSettings(for preset: VirtualDisplayPreset) -> CGVirtualDisplaySettings {
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        // Provide the requested logical 16:9 mode and its 2× backing mode so CoreGraphics
        // exposes the exact HiDPI (2×) Retina mode cleanly.
        let logicalMode = CGVirtualDisplayMode(
            width: UInt(preset.logicalWidth),
            height: UInt(preset.logicalHeight),
            refreshRate: preset.refreshRate
        )
        let backingMode = CGVirtualDisplayMode(
            width: UInt(preset.backingWidth),
            height: UInt(preset.backingHeight),
            refreshRate: preset.refreshRate
        )
        settings.modes = [logicalMode, backingMode]
        return settings
    }

    // MARK: - CoreGraphics Mode & Display Helpers

    private func waitForDisplayOnline(_ displayID: CGDirectDisplayID, timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if Self.onlineDisplayIDs().contains(displayID) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return false }
        }
        return Self.onlineDisplayIDs().contains(displayID)
    }

    private func applyHiDPIMode(preset: VirtualDisplayPreset, on displayID: CGDirectDisplayID) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let cfModes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              !cfModes.isEmpty else {
            DiagnosticLogger.shared.log("virtualDisplay", "noModesFound", details: "id=\(displayID)")
            return
        }

        let candidates = cfModes.enumerated().map { index, mode in
            VirtualDisplayModeCandidate(
                index: index,
                width: mode.width,
                height: mode.height,
                pixelWidth: mode.pixelWidth,
                pixelHeight: mode.pixelHeight,
                refreshRate: mode.refreshRate
            )
        }

        guard let best = Self.selectBestMode(from: candidates, for: preset) else {
            DiagnosticLogger.shared.log("virtualDisplay", "noMatchingMode", details: "id=\(displayID) count=\(cfModes.count)")
            return
        }

        let chosen = cfModes[best.index]
        let err = CGDisplaySetDisplayMode(displayID, chosen, nil)
        DiagnosticLogger.shared.log(
            "virtualDisplay",
            "setMode",
            details: "id=\(displayID) logical=\(best.width)x\(best.height) backing=\(best.pixelWidth)x\(best.pixelHeight) hz=\(best.refreshRate) err=\(err.rawValue)"
        )
    }

    /// Pure selection logic: picks the exact 2× HiDPI mode matching `preset`, falling back
    /// gracefully to any HiDPI match or logical match if needed.
    nonisolated static func selectBestMode(
        from candidates: [VirtualDisplayModeCandidate],
        for preset: VirtualDisplayPreset
    ) -> VirtualDisplayModeCandidate? {
        guard !candidates.isEmpty else { return nil }

        // 1. Exact logical + exact 2× backing HiDPI match.
        let exactHiDPI = candidates.filter {
            $0.width == preset.logicalWidth
                && $0.height == preset.logicalHeight
                && $0.pixelWidth == preset.backingWidth
                && $0.pixelHeight == preset.backingHeight
        }
        if let best = preferredRefreshCandidate(from: exactHiDPI, targetHz: preset.refreshRate) {
            return best
        }

        // 2. Logical match with any HiDPI backing (>= 2×).
        let anyHiDPI = candidates.filter {
            $0.width == preset.logicalWidth
                && $0.height == preset.logicalHeight
                && $0.isHiDPI
        }
        if let best = preferredRefreshCandidate(from: anyHiDPI, targetHz: preset.refreshRate) {
            return best
        }

        // 3. Fallback: exact logical resolution regardless of HiDPI flag.
        let logicalMatches = candidates.filter {
            $0.width == preset.logicalWidth && $0.height == preset.logicalHeight
        }
        return preferredRefreshCandidate(from: logicalMatches, targetHz: preset.refreshRate)
    }

    private nonisolated static func preferredRefreshCandidate(
        from candidates: [VirtualDisplayModeCandidate],
        targetHz: Double
    ) -> VirtualDisplayModeCandidate? {
        candidates.min { lhs, rhs in
            let lDelta = lhs.refreshRate > 0 ? abs(lhs.refreshRate - targetHz) : 0.1
            let rDelta = rhs.refreshRate > 0 ? abs(rhs.refreshRate - targetHz) : 0.1
            return lDelta < rDelta
        }
    }

    nonisolated static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return []
        }
        return Array(ids.prefix(Int(count)))
    }

    /// Picks the best physical Mac display to mirror to the virtual display:
    /// prefers the built-in display (MacBook screen), then main display, then first online physical display.
    nonisolated static func selectTargetDisplayID(
        onlineIDs: [CGDirectDisplayID],
        builtInPredicate: (CGDirectDisplayID) -> Bool,
        mainDisplayID: CGDirectDisplayID,
        excluding virtualID: CGDirectDisplayID?
    ) -> CGDirectDisplayID? {
        let physical = onlineIDs.filter { $0 != virtualID }
        if let builtIn = physical.first(where: builtInPredicate) {
            return builtIn
        }
        if physical.contains(mainDisplayID) {
            return mainDisplayID
        }
        return physical.first
    }

    private static func findTargetPhysicalDisplay(excluding virtualID: CGDirectDisplayID?) -> (id: CGDirectDisplayID, name: String)? {
        let online = onlineDisplayIDs()
        guard let targetID = selectTargetDisplayID(
            onlineIDs: online,
            builtInPredicate: { CGDisplayIsBuiltin($0) != 0 },
            mainDisplayID: CGMainDisplayID(),
            excluding: virtualID
        ) else {
            return nil
        }

        let screenName = NSScreen.screens
            .first(where: { DisplayInfo.displayID(for: $0) == targetID })?
            .localizedName ?? (CGDisplayIsBuiltin(targetID) != 0 ? "Built-in Display" : "Mac Display")
        return (targetID, screenName)
    }

    private static func mirrorDisplay(_ targetID: CGDirectDisplayID, toMaster masterID: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return false
        }
        let err = CGConfigureDisplayMirrorOfDisplay(config, targetID, masterID)
        guard err == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    private static func unmirrorDisplay(_ targetID: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return false
        }
        let err = CGConfigureDisplayMirrorOfDisplay(config, targetID, kCGNullDirectDisplay)
        guard err == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    private static func unmirrorAllMirrors(of masterID: CGDirectDisplayID) {
        let mirrors = onlineDisplayIDs().filter { id in
            id != masterID && CGDisplayMirrorsDisplay(id) == masterID
        }
        guard !mirrors.isEmpty else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        for id in mirrors {
            CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
        }
        _ = CGCompleteDisplayConfiguration(config, .forSession)
    }
}
