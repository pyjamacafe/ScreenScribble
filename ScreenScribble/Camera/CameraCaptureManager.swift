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
        let targetDuration = CMTime(value: 1, timescale: maxFPS)
        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        guard let matchingRange = ranges.first(where: {
            $0.minFrameDuration <= targetDuration && targetDuration <= $0.maxFrameDuration
        }) else {
            return
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let currentMax = device.activeVideoMaxFrameDuration
            if currentMax.isValid && !currentMax.isIndefinite && currentMax < targetDuration {
                device.activeVideoMaxFrameDuration = min(targetDuration, matchingRange.maxFrameDuration)
            }
            device.activeVideoMinFrameDuration = targetDuration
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

    @ObservationIgnored private var controllers: [String: CaptureSessionController] = [:]
    @ObservationIgnored private var sessionQueuesByDeviceID: [String: DispatchQueue] = [:]
    @ObservationIgnored private var desiredDeviceIDs: [String] = []
    @ObservationIgnored private var restartTasksByDeviceID: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var restartAttemptsByDeviceID: [String: Int] = [:]
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var isSystemSleeping: Bool = false
    @ObservationIgnored private var syncGeneration: UInt64 = 0
    @ObservationIgnored private var connectedObserver: NSObjectProtocol?
    @ObservationIgnored private var disconnectedObserver: NSObjectProtocol?
    @ObservationIgnored private var runtimeErrorObserver: NSObjectProtocol?
    @ObservationIgnored private var willSleepObserver: NSObjectProtocol?
    @ObservationIgnored private var didWakeObserver: NSObjectProtocol?

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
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

    init() {
        refreshAuthorizationStatus()
        if !Self.isRunningTests {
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

    func refreshDevices() {
        let snapshot = CaptureSessionController.discoverVideoDeviceSnapshot()
        if availableDevices != snapshot.devices {
            availableDevices = snapshot.devices
        }
        cachedDefaultDeviceID = snapshot.defaultID
    }

    private func refreshDevicesAsync(notify: Bool, reconcileOnCompletion: Bool = false) {
        discoveryTask?.cancel()
        discoveryTask = Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                CaptureSessionController.discoverVideoDeviceSnapshot()
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.availableDevices != snapshot.devices {
                self.availableDevices = snapshot.devices
            }
            self.cachedDefaultDeviceID = snapshot.defaultID
            if reconcileOnCompletion, !self.isSystemSleeping, !self.desiredDeviceIDs.isEmpty {
                self.refreshAuthorizationStatus()
                if self.authorizationStatus == .authorized {
                    self.startSessions(for: self.desiredDeviceIDs)
                }
            }
            if notify {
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
                refreshDevices()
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
