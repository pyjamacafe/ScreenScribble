import AppKit
import AVFoundation
import Foundation
import Observation

/// Serialized AVFoundation capture session owner for a single explicitly selected camera.
/// All session configuration and start/stop calls run exclusively on its serial `queue` so camera startup
/// never blocks the main thread and stopping completely releases hardware resources (turning off the macOS
/// green camera dot and dropping idle CPU to 0%).
private final class CaptureSessionController: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue: DispatchQueue
    private var currentDeviceID: String?
    private var isInvalidated: Bool = false

    init(sessionQueue: DispatchQueue) {
        self.queue = sessionQueue
    }

    deinit {
        // Defense-in-depth: guarantee hardware capture never stays active if a controller deallocates.
        if session.isRunning {
            session.stopRunning()
        }
        if !session.inputs.isEmpty || !session.outputs.isEmpty {
            session.beginConfiguration()
            for output in session.outputs {
                session.removeOutput(output)
            }
            for input in session.inputs {
                session.removeInput(input)
            }
            session.commitConfiguration()
        }
    }

    func start(deviceID: String, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.isInvalidated else { return }

            let device = Self.resolveDevice(id: deviceID)
            guard let device else {
                self.stopLocked()
                completion(.failure(CameraCaptureError.noCameraAvailable))
                return
            }

            if self.session.isRunning && self.currentDeviceID == device.uniqueID {
                completion(.success(device.uniqueID))
                return
            }

            let preferredPresets: [AVCaptureSession.Preset] = [.iFrame960x540, .medium, .vga640x480, .hd1280x720]
            self.session.beginConfiguration()
            for existing in self.session.inputs {
                self.session.removeInput(existing)
            }
            // Reset preset to a device-compatible value before adding input so addInput never rejects
            // due to a stale preset from a different camera.
            if let preAddPreset = preferredPresets.first(where: {
                device.supportsSessionPreset($0) && self.session.canSetSessionPreset($0)
            }) {
                self.session.sessionPreset = preAddPreset
            } else if self.session.canSetSessionPreset(.high) {
                self.session.sessionPreset = .high
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                    self.currentDeviceID = device.uniqueID
                } else {
                    self.session.commitConfiguration()
                    completion(.failure(CameraCaptureError.unableToAddInput))
                    return
                }
            } catch {
                self.session.commitConfiguration()
                completion(.failure(error))
                return
            }

            // Re-evaluate lightweight overlay presets (~540p/480p/720p) once the input is attached.
            if let chosenPreset = preferredPresets.first(where: { self.session.canSetSessionPreset($0) }) {
                self.session.sessionPreset = chosenPreset
            }

            self.session.commitConfiguration()

            // Cap capture frame rate to 30 fps when supported so 60 fps webcams don't double CPU load.
            Self.capFrameRate(of: device, maxFPS: 30)

            if !self.session.isRunning {
                self.session.startRunning()
            }
            completion(.success(device.uniqueID))
        }
    }

    func stopForSleep() {
        queue.async { [weak self] in
            guard let self, !self.isInvalidated else { return }
            self.stopLocked()
        }
    }

    func stop(completion: (@Sendable () -> Void)? = nil) {
        // Capture `self` strongly so removing this controller from `CameraCaptureManager.controllers`
        // immediately after calling `stop()` never cancels `stopLocked()` before `session.stopRunning()` runs.
        queue.async {
            self.isInvalidated = true
            self.stopLocked()
            completion?()
        }
    }

    private func stopLocked() {
        if session.isRunning {
            session.stopRunning()
        }
        session.beginConfiguration()
        for output in session.outputs {
            session.removeOutput(output)
        }
        for input in session.inputs {
            session.removeInput(input)
        }
        session.commitConfiguration()
        currentDeviceID = nil
    }

    private static func capFrameRate(of device: AVCaptureDevice, maxFPS: Int32) {
        do {
            // C2: Acquire exclusive configuration lock BEFORE reading activeFormat or frame-rate lock flags
            // to eliminate TOCTOU format/effect changes and prevent Objective-C NSInvalidArgumentException.
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            let format = device.activeFormat
            let supportedRanges = format.videoSupportedFrameRateRanges.map {
                CameraFrameDurationRange(minFrameDuration: $0.minFrameDuration, maxFrameDuration: $0.maxFrameDuration)
            }

            var activeEffectRanges: [CameraFrameDurationRange?] = []
            if device.isPortraitEffectActive {
                activeEffectRanges.append(
                    format.videoFrameRateRangeForPortraitEffect.map {
                        CameraFrameDurationRange(minFrameDuration: $0.minFrameDuration, maxFrameDuration: $0.maxFrameDuration)
                    }
                )
            }
            if device.isCenterStageActive {
                activeEffectRanges.append(
                    format.videoFrameRateRangeForCenterStage.map {
                        CameraFrameDurationRange(minFrameDuration: $0.minFrameDuration, maxFrameDuration: $0.maxFrameDuration)
                    }
                )
            }
            if device.isStudioLightActive {
                activeEffectRanges.append(
                    format.videoFrameRateRangeForStudioLight.map {
                        CameraFrameDurationRange(minFrameDuration: $0.minFrameDuration, maxFrameDuration: $0.maxFrameDuration)
                    }
                )
            }
            if device.isBackgroundReplacementActive {
                activeEffectRanges.append(
                    format.videoFrameRateRangeForBackgroundReplacement.map {
                        CameraFrameDurationRange(minFrameDuration: $0.minFrameDuration, maxFrameDuration: $0.maxFrameDuration)
                    }
                )
            }
            if !device.reactionEffectsInProgress.isEmpty {
                activeEffectRanges.append(
                    format.videoFrameRateRangeForReactionEffectsInProgress.map {
                        CameraFrameDurationRange(minFrameDuration: $0.minFrameDuration, maxFrameDuration: $0.maxFrameDuration)
                    }
                )
            }

            let snapshot = CameraFrameRateCapSnapshot(
                maxFPS: maxFPS,
                isAutoVideoFrameRateEnabled: device.isAutoVideoFrameRateEnabled,
                isVideoFrameDurationLocked: device.isVideoFrameDurationLocked,
                isFollowingExternalSyncDevice: device.isFollowingExternalSyncDevice,
                currentMinFrameDuration: device.activeVideoMinFrameDuration,
                currentMaxFrameDuration: device.activeVideoMaxFrameDuration,
                supportedRanges: supportedRanges,
                activeEffectRanges: activeEffectRanges
            )
            guard let plan = CameraCaptureManager.resolveFrameRateCapPlan(snapshot) else {
                return
            }

            if let updatedMax = plan.maxFrameDuration {
                device.activeVideoMaxFrameDuration = updatedMax
            }
            device.activeVideoMinFrameDuration = plan.minFrameDuration
        } catch {
            // Non-fatal: some virtual or Continuity cameras lock frame rate externally.
        }
    }

    private static func resolveDevice(id: String) -> AVCaptureDevice? {
        guard !id.isEmpty else { return nil }
        if let direct = AVCaptureDevice(uniqueID: id),
           direct.hasMediaType(.video),
           direct.isConnected {
            return direct
        }
        return discoverVideoDevices().first(where: { $0.uniqueID == id })
    }

    static func discoverVideoDeviceSnapshot() -> (devices: [CameraDeviceInfo], defaultID: String?) {
        let devices = discoverVideoDevices()
        let infos = devices.map { device in
            CameraDeviceInfo(
                id: device.uniqueID,
                name: device.localizedName,
                isExternal: device.deviceType != .builtInWideAngleCamera
            )
        }
        return (infos, AVCaptureDevice.default(for: .video)?.uniqueID)
    }

    static func discoverVideoDevices() -> [AVCaptureDevice] {
        var deviceTypes: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14.0, *) {
            deviceTypes.append(.continuityCamera)
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices
    }
}

enum CameraCaptureError: LocalizedError, Sendable {
    case noCameraAvailable
    case unableToAddInput

    var errorDescription: String? {
        switch self {
        case .noCameraAvailable:
            return "No video camera is currently connected."
        case .unableToAddInput:
            return "Unable to attach the selected camera to the capture session."
        }
    }
}

struct CameraFrameDurationRange: Equatable, Sendable {
    let minFrameDuration: CMTime
    let maxFrameDuration: CMTime

    func contains(_ duration: CMTime) -> Bool {
        guard duration.isValid && !duration.isIndefinite,
              minFrameDuration.isValid && !minFrameDuration.isIndefinite,
              maxFrameDuration.isValid && !maxFrameDuration.isIndefinite else {
            return false
        }
        return minFrameDuration <= duration && duration <= maxFrameDuration
    }
}

struct CameraFrameRateCapSnapshot: Equatable, Sendable {
    var maxFPS: Int32
    var isAutoVideoFrameRateEnabled: Bool
    var isVideoFrameDurationLocked: Bool
    var isFollowingExternalSyncDevice: Bool
    var currentMinFrameDuration: CMTime = .invalid
    var currentMaxFrameDuration: CMTime = .invalid
    var supportedRanges: [CameraFrameDurationRange]
    var activeEffectRanges: [CameraFrameDurationRange?] = []
}

struct CameraFrameRateCapPlan: Equatable, Sendable {
    let minFrameDuration: CMTime
    let maxFrameDuration: CMTime?
}

/// Manages macOS camera permissions, live device discovery (built-in, USB, Continuity Camera),
/// and independent background `AVCaptureSession` lifecycles for one or more simultaneous Camera Overlays.
@Observable
@MainActor
final class CameraCaptureManager {
    private(set) var availableDevices: [CameraDeviceInfo] = []
    private(set) var authorizationStatus: AVAuthorizationStatus = .notDetermined
    private(set) var activeDeviceIDs: Set<String> = []
    private(set) var errorMessagesByDeviceID: [String: String] = [:]
    private(set) var lastErrorMessage: String?
    private var cachedDefaultDeviceID: String?

    @ObservationIgnored var onDevicesChanged: (() -> Void)?

    @ObservationIgnored private let deviceSnapshotProvider: @Sendable () -> (devices: [CameraDeviceInfo], defaultID: String?)
    @ObservationIgnored private let isUsingCustomSnapshotProvider: Bool
    @ObservationIgnored private var controllers: [String: CaptureSessionController] = [:]
    @ObservationIgnored private var sessionQueuesByDeviceID: [String: DispatchQueue] = [:]
    @ObservationIgnored private var desiredDeviceIDs: [String] = []
    @ObservationIgnored private var restartTasksByDeviceID: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var restartAttemptsByDeviceID: [String: Int] = [:]
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var discoveryPendingNotify: Bool = false
    @ObservationIgnored private var discoveryPendingReconcile: Bool = false
    @ObservationIgnored private var hasCompletedInitialDiscovery: Bool = false
    @ObservationIgnored private var lastDiscoveryUptime: TimeInterval = -.greatestFiniteMagnitude
    @ObservationIgnored private var isSystemSleeping: Bool = false
    @ObservationIgnored private var syncGeneration: UInt64 = 0
    @ObservationIgnored private var connectedObserver: NSObjectProtocol?
    @ObservationIgnored private var disconnectedObserver: NSObjectProtocol?
    @ObservationIgnored private var runtimeErrorObserver: NSObjectProtocol?
    @ObservationIgnored private var willSleepObserver: NSObjectProtocol?
    @ObservationIgnored private var didWakeObserver: NSObjectProtocol?

    private static let discoveryCoalesceWindowSeconds: TimeInterval = 1.0

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// Pure frame-rate cap validation (C2): guards every `AVCaptureDevice` state that throws
    /// `NSInvalidArgumentException` when setting `activeVideoMinFrameDuration` / `activeVideoMaxFrameDuration`.
    nonisolated static func resolveFrameRateCapPlan(_ snapshot: CameraFrameRateCapSnapshot) -> CameraFrameRateCapPlan? {
        guard snapshot.maxFPS > 0,
              !snapshot.isAutoVideoFrameRateEnabled,
              !snapshot.isVideoFrameDurationLocked,
              !snapshot.isFollowingExternalSyncDevice else {
            return nil
        }

        let targetDuration = CMTime(value: 1, timescale: snapshot.maxFPS)
        if snapshot.currentMinFrameDuration.isValid,
           !snapshot.currentMinFrameDuration.isIndefinite,
           snapshot.currentMinFrameDuration >= targetDuration {
            return nil
        }

        guard snapshot.supportedRanges.contains(where: { $0.contains(targetDuration) }) else {
            return nil
        }

        for effectRange in snapshot.activeEffectRanges {
            guard let effectRange, effectRange.contains(targetDuration) else {
                return nil
            }
        }

        let updatedMax: CMTime?
        if snapshot.currentMaxFrameDuration.isValid,
           !snapshot.currentMaxFrameDuration.isIndefinite,
           snapshot.currentMaxFrameDuration < targetDuration {
            updatedMax = targetDuration
        } else {
            updatedMax = nil
        }

        return CameraFrameRateCapPlan(minFrameDuration: targetDuration, maxFrameDuration: updatedMax)
    }

    var isRunning: Bool {
        !activeDeviceIDs.isEmpty
    }

    var hasPermission: Bool {
        authorizationStatus == .authorized
    }

    var isPermissionDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    var defaultDeviceID: String? {
        if let cachedDefaultDeviceID,
           availableDevices.contains(where: { $0.id == cachedDefaultDeviceID }) {
            return cachedDefaultDeviceID
        }
        return availableDevices.first?.id
    }

    init(
        deviceSnapshotProvider: (@Sendable () -> (devices: [CameraDeviceInfo], defaultID: String?))? = nil
    ) {
        self.isUsingCustomSnapshotProvider = (deviceSnapshotProvider != nil)
        self.deviceSnapshotProvider = deviceSnapshotProvider ?? {
            CaptureSessionController.discoverVideoDeviceSnapshot()
        }
        refreshAuthorizationStatus()
        if !Self.isRunningTests || isUsingCustomSnapshotProvider {
            refreshDevicesAsync(notify: false)
        }
        observeDeviceAndLifecycleChanges()
    }

    isolated deinit {
        discoveryTask?.cancel()
        for task in restartTasksByDeviceID.values {
            task.cancel()
        }
        restartTasksByDeviceID.removeAll()
        if let connectedObserver {
            NotificationCenter.default.removeObserver(connectedObserver)
        }
        if let disconnectedObserver {
            NotificationCenter.default.removeObserver(disconnectedObserver)
        }
        if let runtimeErrorObserver {
            NotificationCenter.default.removeObserver(runtimeErrorObserver)
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if let willSleepObserver {
            workspaceCenter.removeObserver(willSleepObserver)
        }
        if let didWakeObserver {
            workspaceCenter.removeObserver(didWakeObserver)
        }
        for controller in controllers.values {
            controller.stop()
        }
    }

    func refreshAuthorizationStatus() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard authorizationStatus != status else { return }
        authorizationStatus = status
    }

    /// Non-blocking device refresh (M10): coalesces back-to-back calls (such as `performCameraOverlaySync`
    /// running right after `refreshDevicesAsync` finished) and runs CoreMediaIO / Continuity XPC discovery
    /// off `@MainActor` so UI interactions never stall on device enumeration.
    func refreshDevices() {
        guard !Self.isRunningTests || isUsingCustomSnapshotProvider else { return }
        if hasCompletedInitialDiscovery,
           (ProcessInfo.processInfo.systemUptime - lastDiscoveryUptime) < Self.discoveryCoalesceWindowSeconds {
            return
        }
        refreshDevicesAsync(notify: true)
    }

    func waitForPendingDeviceRefresh() async {
        await discoveryTask?.value
    }

    private func refreshDevicesAsync(notify: Bool, reconcileOnCompletion: Bool = false) {
        discoveryPendingNotify = discoveryPendingNotify || notify
        discoveryPendingReconcile = discoveryPendingReconcile || reconcileOnCompletion
        guard discoveryTask == nil else { return }

        let provider = deviceSnapshotProvider
        discoveryTask = Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                provider()
            }.value
            guard !Task.isCancelled, let self else { return }
            self.discoveryTask = nil
            let shouldNotify = self.discoveryPendingNotify
            let shouldReconcile = self.discoveryPendingReconcile
            self.discoveryPendingNotify = false
            self.discoveryPendingReconcile = false

            self.hasCompletedInitialDiscovery = true
            self.lastDiscoveryUptime = ProcessInfo.processInfo.systemUptime
            if self.availableDevices != snapshot.devices {
                self.availableDevices = snapshot.devices
            }
            self.cachedDefaultDeviceID = snapshot.defaultID
            if shouldReconcile, !self.isSystemSleeping, !self.desiredDeviceIDs.isEmpty {
                self.refreshAuthorizationStatus()
                if self.authorizationStatus == .authorized {
                    self.startSessions(for: self.desiredDeviceIDs)
                }
            }
            if shouldNotify {
                self.onDevicesChanged?()
            }
        }
    }

    private func sessionQueue(for deviceID: String) -> DispatchQueue {
        if let existing = sessionQueuesByDeviceID[deviceID] {
            return existing
        }
        let queue = DispatchQueue(
            label: "com.screenscribble.camera.session.\(String(deviceID.prefix(16)))",
            qos: .userInitiated
        )
        sessionQueuesByDeviceID[deviceID] = queue
        return queue
    }

    private func makeController(for deviceID: String) -> CaptureSessionController {
        CaptureSessionController(sessionQueue: sessionQueue(for: deviceID))
    }

    func session(for deviceID: String) -> AVCaptureSession {
        if let existing = controllers[deviceID] {
            return existing.session
        }
        let controller = makeController(for: deviceID)
        controllers[deviceID] = controller
        return controller.session
    }

    func requestAccessIfNeeded() async -> Bool {
        refreshAuthorizationStatus()
        switch authorizationStatus {
        case .authorized:
            return true
        case .notDetermined:
            PermissionsManager.activateAppForPermissionPrompt()
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            refreshAuthorizationStatus()
            if granted {
                refreshDevicesAsync(notify: false)
                await discoveryTask?.value
            }
            return granted
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Reconciles active `AVCaptureSession`s to exactly match `desiredDeviceIDs`.
    /// Stops and removes any session not in `desiredDeviceIDs`, and starts new ones.
    func syncActiveCameras(
        desiredDeviceIDs: [String],
        promptIfNeeded: Bool,
        refreshDeviceList: Bool = true
    ) {
        // Avoid touching AVFoundation hardware or TCC dialogs during XCTest runs.
        guard !Self.isRunningTests else { return }

        syncGeneration &+= 1
        let expectedGeneration = syncGeneration
        self.desiredDeviceIDs = desiredDeviceIDs

        refreshAuthorizationStatus()
        if refreshDeviceList {
            refreshDevicesAsync(notify: false)
        }

        let desiredSet = Set(desiredDeviceIDs)

        // Stop & remove sessions for cameras no longer desired
        for (id, controller) in controllers where !desiredSet.contains(id) {
            restartTasksByDeviceID.removeValue(forKey: id)?.cancel()
            restartAttemptsByDeviceID.removeValue(forKey: id)
            controller.stop()
            controllers.removeValue(forKey: id)
            activeDeviceIDs.remove(id)
            errorMessagesByDeviceID.removeValue(forKey: id)
        }

        guard !desiredDeviceIDs.isEmpty else {
            lastErrorMessage = nil
            return
        }

        guard !isSystemSleeping else { return }

        if authorizationStatus == .authorized {
            startSessions(for: desiredDeviceIDs)
            return
        }

        if authorizationStatus == .notDetermined && promptIfNeeded {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let granted = await self.requestAccessIfNeeded()
                guard self.syncGeneration == expectedGeneration, !self.isSystemSleeping else { return }
                if granted {
                    self.startSessions(for: desiredDeviceIDs)
                } else {
                    self.lastErrorMessage = "Camera access was denied. Enable ScreenScribble in Privacy & Security → Camera."
                }
            }
            return
        }

        if isPermissionDenied {
            lastErrorMessage = "Camera access is disabled in System Settings → Privacy & Security → Camera."
        }
    }

    func stopAll(completion: (@Sendable () -> Void)? = nil) {
        syncGeneration &+= 1
        desiredDeviceIDs.removeAll()
        for task in restartTasksByDeviceID.values {
            task.cancel()
        }
        restartTasksByDeviceID.removeAll()
        restartAttemptsByDeviceID.removeAll()

        let activeControllers = Array(controllers.values)
        controllers.removeAll()
        activeDeviceIDs.removeAll()
        errorMessagesByDeviceID.removeAll()
        lastErrorMessage = nil

        guard !activeControllers.isEmpty else {
            completion?()
            return
        }

        if let completion {
            let group = DispatchGroup()
            for controller in activeControllers {
                group.enter()
                controller.stop {
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                completion()
            }
        } else {
            for controller in activeControllers {
                controller.stop()
            }
        }
    }

    func openCameraPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    func openSystemVideoEffects() {
        AVCaptureDevice.showSystemUserInterface(.videoEffects)
    }

    private func startSessions(for deviceIDs: [String]) {
        lastErrorMessage = nil
        for deviceID in deviceIDs {
            let controller: CaptureSessionController
            if let existing = controllers[deviceID] {
                controller = existing
            } else {
                let created = makeController(for: deviceID)
                controllers[deviceID] = created
                controller = created
            }
            startController(controller, deviceID: deviceID)
        }
    }

    private func startController(_ controller: CaptureSessionController, deviceID: String) {
        controller.start(deviceID: deviceID) { [weak self, weak controller] result in
            Task { @MainActor [weak self, weak controller] in
                guard let self, let controller, self.controllers[deviceID] === controller else { return }
                switch result {
                case .success:
                    self.restartAttemptsByDeviceID.removeValue(forKey: deviceID)
                    self.activeDeviceIDs.insert(deviceID)
                    self.errorMessagesByDeviceID.removeValue(forKey: deviceID)
                    self.lastErrorMessage = self.errorMessagesByDeviceID.values.first
                case .failure(let error):
                    self.activeDeviceIDs.remove(deviceID)
                    self.errorMessagesByDeviceID[deviceID] = error.localizedDescription
                    self.lastErrorMessage = error.localizedDescription
                }
            }
        }
    }

    private func scheduleRestart(for deviceID: String, controller: CaptureSessionController) {
        let attempts = restartAttemptsByDeviceID[deviceID, default: 0]
        guard attempts < 3 else { return }
        restartAttemptsByDeviceID[deviceID] = attempts + 1
        restartTasksByDeviceID[deviceID]?.cancel()
        let delayMs = 400 * (attempts + 1)
        restartTasksByDeviceID[deviceID] = Task { @MainActor [weak self, weak controller] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled,
                  let self,
                  let controller,
                  !self.isSystemSleeping,
                  self.controllers[deviceID] === controller,
                  self.desiredDeviceIDs.contains(deviceID) else { return }
            self.startController(controller, deviceID: deviceID)
        }
    }

    private func handleSessionRuntimeError(session erroredSession: AVCaptureSession, errorMessage: String) {
        guard let match = controllers.first(where: { $0.value.session === erroredSession }) else {
            return
        }
        let deviceID = match.key
        let controller = match.value
        errorMessagesByDeviceID[deviceID] = errorMessage
        lastErrorMessage = errorMessage
        if !erroredSession.isRunning {
            activeDeviceIDs.remove(deviceID)
            if !isSystemSleeping && desiredDeviceIDs.contains(deviceID) {
                scheduleRestart(for: deviceID, controller: controller)
            }
        }
    }

    private func observeDeviceAndLifecycleChanges() {
        connectedObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !Self.isRunningTests else { return }
                self.refreshDevicesAsync(notify: true)
            }
        }

        disconnectedObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !Self.isRunningTests else { return }
                self.refreshDevicesAsync(notify: true)
            }
        }

        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            nonisolated(unsafe) let sessionObj = notification.object as? AVCaptureSession
            let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                ?? "Camera capture session encountered a runtime error."
            MainActor.assumeIsolated {
                guard let self, let sessionObj else { return }
                self.handleSessionRuntimeError(session: sessionObj, errorMessage: message)
            }
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        willSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isSystemSleeping = true
                for task in self.restartTasksByDeviceID.values {
                    task.cancel()
                }
                self.restartTasksByDeviceID.removeAll()
                self.activeDeviceIDs.removeAll()
                for controller in self.controllers.values {
                    controller.stopForSleep()
                }
            }
        }

        didWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isSystemSleeping = false
                self.restartAttemptsByDeviceID.removeAll()
                guard !Self.isRunningTests else { return }
                self.refreshDevicesAsync(notify: true, reconcileOnCompletion: true)
            }
        }
    }
}
