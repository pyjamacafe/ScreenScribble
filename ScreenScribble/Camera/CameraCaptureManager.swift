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
    private var isInvalidated: Bool = false
    private var lastSegmentationTime: CFTimeInterval = 0
    private static let minSegmentationInterval: CFTimeInterval = 1.0 / 24.0
    private static let maxSegmentedDimension: CGFloat = 640.0

    private lazy var ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])
    private lazy var blendFilter = CIFilter(name: "CIBlendWithMask")
    private lazy var sequenceHandler = VNSequenceRequestHandler()
    private lazy var segmentationRequest: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .fast
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()

    init(labelSuffix: String) {
        self.queue = DispatchQueue(label: "com.screenscribble.camera.session.\(labelSuffix)", qos: .userInitiated)
        self.videoOutputQueue = DispatchQueue(label: "com.screenscribble.camera.segmentation.\(labelSuffix)", qos: .userInteractive)
        super.init()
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

        // Throttle Vision + CoreImage compositing to ~24 fps so 60 fps webcams don't burn redundant CPU/GPU.
        let now = CACurrentMediaTime()
        guard now - lastSegmentationTime >= Self.minSegmentationInterval else {
            return
        }
        lastSegmentationTime = now

        do {
            try sequenceHandler.perform([segmentationRequest], on: pixelBuffer, orientation: .up)
        } catch {
            return
        }

        guard let maskPixelBuffer = segmentationRequest.results?.first?.pixelBuffer else {
            return
        }

        var inputImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rawExtent = inputImage.extent
        let maxSide = max(rawExtent.width, rawExtent.height)
        if maxSide > Self.maxSegmentedDimension {
            let downscale = Self.maxSegmentedDimension / maxSide
            inputImage = inputImage.transformed(by: CGAffineTransform(scaleX: downscale, y: downscale))
        }
        let extent = inputImage.extent
        guard extent.width > 0, extent.height > 0 else { return }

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
            // Downscale by 0.25x before Gaussian blur (~16x fewer blur taps, identical smooth bokeh).
            let quarter = inputImage.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
            let blurredQuarter = quarter
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 4.5)
                .cropped(to: quarter.extent)
            backgroundImage = blurredQuarter
                .transformed(by: CGAffineTransform(scaleX: 4.0, y: 4.0))
                .cropped(to: extent)
        }

        guard let blendFilter else { return }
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

            self.session.beginConfiguration()
            // Prefer lightweight capture presets suited for floating overlays (~540p/480p/720p)
            // instead of .high (1080p/4K), dramatically lowering CPU/GPU & Video Effects overhead.
            let preferredPresets: [AVCaptureSession.Preset] = [.iFrame960x540, .medium, .vga640x480, .hd1280x720]
            if let chosenPreset = preferredPresets.first(where: { self.session.canSetSessionPreset($0) }) {
                self.session.sessionPreset = chosenPreset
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

            // Cap capture frame rate to 30 fps when supported so 60 fps webcams don't double CPU load.
            Self.capFrameRate(of: device, maxFPS: 30)

            if !self.session.isRunning {
                self.session.startRunning()
            }
            completion(.success(device.uniqueID))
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
        detachVideoOutputLocked()
        videoOutputQueue.sync {
            self.backgroundMode = .off
            self.onSegmentedFrame = nil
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
        guard ranges.contains(where: { $0.minFrameDuration <= targetDuration && targetDuration <= $0.maxFrameDuration }) else {
            return
        }
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = targetDuration
            device.unlockForConfiguration()
        } catch {
            // Non-fatal: some virtual or Continuity cameras lock frame rate externally.
        }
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
    @ObservationIgnored private var syncGeneration: UInt64 = 0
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

        syncGeneration &+= 1
        let expectedGeneration = syncGeneration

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
                guard self.syncGeneration == expectedGeneration else { return }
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
