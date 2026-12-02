import AppKit
import AVFoundation
import CoreImage
import Foundation
import Observation
import Vision

/// Serialized AVFoundation capture session owner for a single camera. All session configuration and
/// start/stop calls run exclusively on its serial `queue` so camera startup never blocks the main thread
/// and stopping completely releases hardware resources (turning off the macOS green camera dot and dropping idle CPU to 0%).
///
/// When `backgroundMode` is `.off`, no `AVCaptureVideoDataOutput` is attached (0% per-frame CPU/GPU overhead).
/// When `.transparentCutout` or `.blurredBackground` is active, an `AVCaptureVideoDataOutput` runs Vision
/// `VNGeneratePersonSegmentationRequest` (`.balanced`) + Metal-backed `CIContext` compositing on a dedicated serial queue.
private final class CaptureSessionController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue: DispatchQueue
    private let videoOutputQueue: DispatchQueue
    private var currentDeviceID: String?

    private var videoOutput: AVCaptureVideoDataOutput?
    private var backgroundMode: CameraBackgroundMode = .off
    private var onSegmentedFrame: (@Sendable (CGImage?) -> Void)?

    private lazy var ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private lazy var sequenceHandler = VNSequenceRequestHandler()
    private lazy var segmentationRequest: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()

    init(labelSuffix: String) {
        self.queue = DispatchQueue(label: "com.screenscribble.camera.session.\(labelSuffix)", qos: .userInitiated)
        self.videoOutputQueue = DispatchQueue(label: "com.screenscribble.camera.segmentation.\(labelSuffix)", qos: .userInteractive)
        super.init()
    }

    func setBackgroundMode(
        _ mode: CameraBackgroundMode,
        onFrame: (@Sendable (CGImage?) -> Void)?
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let needsOutput = (mode != .off)
            let hadOutput = (self.videoOutput != nil)

            self.videoOutputQueue.sync {
                self.backgroundMode = mode
                self.onSegmentedFrame = onFrame
            }

            if needsOutput && !hadOutput {
                self.attachVideoOutputLocked()
            } else if !needsOutput && hadOutput {
                self.detachVideoOutputLocked()
                onFrame?(nil)
            }
        }
    }

    private func attachVideoOutputLocked() {
        guard videoOutput == nil else { return }
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoOutputQueue)

        session.beginConfiguration()
        if session.canAddOutput(output) {
            session.addOutput(output)
            videoOutput = output
        }
        session.commitConfiguration()
    }

    private func detachVideoOutputLocked() {
        guard let existing = videoOutput else { return }
        existing.setSampleBufferDelegate(nil, queue: nil)
        session.beginConfiguration()
        session.removeOutput(existing)
        session.commitConfiguration()
        videoOutput = nil
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let mode = self.backgroundMode
        let callback = self.onSegmentedFrame
        guard mode != .off,
              let callback,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        do {
            try sequenceHandler.perform([segmentationRequest], on: pixelBuffer, orientation: .up)
        } catch {
            return
        }

        guard let maskPixelBuffer = segmentationRequest.results?.first?.pixelBuffer else {
            return
        }

        let inputImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = inputImage.extent
        let maskImage = CIImage(cvPixelBuffer: maskPixelBuffer)
        let maskExtent = maskImage.extent
        guard maskExtent.width > 0, maskExtent.height > 0 else { return }

        let scaleX = extent.width / maskExtent.width
        let scaleY = extent.height / maskExtent.height
        let scaledMask = maskImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        let backgroundImage: CIImage
        switch mode {
        case .off:
            return
        case .transparentCutout:
            backgroundImage = CIImage.empty()
        case .blurredBackground:
            backgroundImage = inputImage
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 18.0)
                .cropped(to: extent)
        }

        guard let blendFilter = CIFilter(name: "CIBlendWithMask") else { return }
        blendFilter.setValue(inputImage, forKey: kCIInputImageKey)
        blendFilter.setValue(backgroundImage, forKey: kCIInputBackgroundImageKey)
        blendFilter.setValue(scaledMask, forKey: kCIInputMaskImageKey)

        guard let outputImage = blendFilter.outputImage?.cropped(to: extent),
              let cgImage = ciContext.createCGImage(outputImage, from: extent) else {
            return
        }

        callback(cgImage)
    }

    func start(deviceID: String, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }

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

            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(.high) {
                self.session.sessionPreset = .high
            }
            for existing in self.session.inputs {
                self.session.removeInput(existing)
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

            self.session.commitConfiguration()

            if !self.session.isRunning {
                self.session.startRunning()
            }
            completion(.success(device.uniqueID))
        }
    }

    func stop(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            self?.stopLocked()
            completion?()
        }
    }

    private func stopLocked() {
        if session.isRunning {
            session.stopRunning()
        }
        detachVideoOutputLocked()
        videoOutputQueue.sync {
            self.backgroundMode = .off
            self.onSegmentedFrame = nil
        }
        session.beginConfiguration()
        for input in session.inputs {
            session.removeInput(input)
        }
        session.commitConfiguration()
        currentDeviceID = nil
    }

    private static func resolveDevice(id: String) -> AVCaptureDevice? {
        let devices = discoverVideoDevices()
        if !id.isEmpty, let match = devices.first(where: { $0.uniqueID == id }) {
            return match
        }
        return AVCaptureDevice.default(for: .video) ?? devices.first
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

    @ObservationIgnored var onDevicesChanged: (() -> Void)?

    @ObservationIgnored private var controllers: [String: CaptureSessionController] = [:]
    @ObservationIgnored private var connectedObserver: NSObjectProtocol?
    @ObservationIgnored private var disconnectedObserver: NSObjectProtocol?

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
        AVCaptureDevice.default(for: .video)?.uniqueID ?? availableDevices.first?.id
    }

    init() {
        refreshAuthorizationStatus()
        refreshDevices()
        observeDeviceChanges()
    }

    isolated deinit {
        if let connectedObserver {
            NotificationCenter.default.removeObserver(connectedObserver)
        }
        if let disconnectedObserver {
            NotificationCenter.default.removeObserver(disconnectedObserver)
        }
        for controller in controllers.values {
            controller.stop()
        }
    }

    func refreshAuthorizationStatus() {
        authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    }

    func refreshDevices() {
        let devices = CaptureSessionController.discoverVideoDevices()
        availableDevices = devices.map { device in
            CameraDeviceInfo(
                id: device.uniqueID,
                name: device.localizedName,
                isExternal: device.deviceType != .builtInWideAngleCamera
            )
        }
    }

    func session(for deviceID: String) -> AVCaptureSession {
        if let existing = controllers[deviceID] {
            return existing.session
        }
        let controller = CaptureSessionController(labelSuffix: String(deviceID.prefix(16)))
        controllers[deviceID] = controller
        return controller.session
    }

    func setBackgroundMode(
        _ mode: CameraBackgroundMode,
        for deviceID: String,
        onFrame: (@Sendable (CGImage?) -> Void)?
    ) {
        let controller: CaptureSessionController
        if let existing = controllers[deviceID] {
            controller = existing
        } else {
            guard mode != .off else { return }
            let created = CaptureSessionController(labelSuffix: String(deviceID.prefix(16)))
            controllers[deviceID] = created
            controller = created
        }
        controller.setBackgroundMode(mode, onFrame: onFrame)
    }

    func requestAccessIfNeeded() async -> Bool {
        refreshAuthorizationStatus()
        switch authorizationStatus {
        case .authorized:
            return true
        case .notDetermined:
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
    func syncActiveCameras(desiredDeviceIDs: [String], promptIfNeeded: Bool) {
        // Avoid touching AVFoundation hardware or TCC dialogs during XCTest runs.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

        refreshAuthorizationStatus()
        refreshDevices()

        let desiredSet = Set(desiredDeviceIDs)

        // Stop & remove sessions for cameras no longer desired
        for (id, controller) in controllers where !desiredSet.contains(id) {
            controller.stop()
            controllers.removeValue(forKey: id)
            activeDeviceIDs.remove(id)
            errorMessagesByDeviceID.removeValue(forKey: id)
        }

        guard !desiredDeviceIDs.isEmpty else {
            lastErrorMessage = nil
            return
        }

        if authorizationStatus == .authorized {
            startSessions(for: desiredDeviceIDs)
            return
        }

        if authorizationStatus == .notDetermined && promptIfNeeded {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let granted = await self.requestAccessIfNeeded()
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

    func stopAll() {
        for controller in controllers.values {
            controller.stop()
        }
        controllers.removeAll()
        activeDeviceIDs.removeAll()
        errorMessagesByDeviceID.removeAll()
        lastErrorMessage = nil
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
                let created = CaptureSessionController(labelSuffix: String(deviceID.prefix(16)))
                controllers[deviceID] = created
                controller = created
            }

            controller.start(deviceID: deviceID) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.controllers[deviceID] != nil else { return }
                    switch result {
                    case .success:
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
    }

    private func observeDeviceChanges() {
        connectedObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshDevices()
                self.onDevicesChanged?()
            }
        }

        disconnectedObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshDevices()
                self.onDevicesChanged?()
            }
        }
    }
}
