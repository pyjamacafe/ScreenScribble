import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Observation
@preconcurrency import ScreenCaptureKit
import VideoToolbox

// MARK: - RecordingAssetWriter (Color-Managed AVAssetWriter Pipeline)

/// Thread-safe, serial-queue `AVAssetWriter` pipeline that writes hardware-encoded video
/// with explicit NCLC color properties (`P3_D65` or `ITU_R_709_2`), 10-bit HEVC (`Main10`) / H.264,
/// custom bitrate quality tiers, fragmented crash-safe writing, and synced system + mic AAC audio.
final class RecordingAssetWriter: @unchecked Sendable {
    let outputURL: URL
    let encodingSpec: RecordingVideoEncodingSpec
    let writerQueue: DispatchQueue

    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let systemAudioInput: AVAssetWriterInput?
    private let microphoneAudioInput: AVAssetWriterInput?

    private var isStarted: Bool = false
    private var hasStartedSession: Bool = false
    private var isFinishing: Bool = false
    private var firstVideoPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var writtenVideoFrames: Int = 0
    private var onFailure: (@Sendable (Error) -> Void)?

    init(
        outputURL: URL,
        fileFormat: RecordingFileFormat,
        encodingSpec: RecordingVideoEncodingSpec,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        onFailure: (@Sendable (Error) -> Void)? = nil
    ) throws {
        self.outputURL = outputURL
        self.encodingSpec = encodingSpec
        self.writerQueue = DispatchQueue(label: "com.screenscribble.recording.writer", qos: .userInitiated)
        self.onFailure = onFailure

        // Ensure clean target path.
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: fileFormat.avFileType)
        // Fragmented writing flushes playable moof atoms every 5s so recordings survive unexpected termination.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false

        // Prefer Constant Quality (CRF-style) with automatic fallback to average bitrate if an encoder declines it.
        let preferredSettings = encodingSpec.makeAVVideoOutputSettings(useConstantQuality: true)
        let videoSettings: [String: Any]
        if writer.canApply(outputSettings: preferredSettings, forMediaType: .video) {
            videoSettings = preferredSettings
        } else {
            let fallbackSettings = encodingSpec.makeAVVideoOutputSettings(useConstantQuality: false)
            guard writer.canApply(outputSettings: fallbackSettings, forMediaType: .video) else {
                throw NSError(
                    domain: "com.screenscribble.recording",
                    code: -101,
                    userInfo: [NSLocalizedDescriptionKey: "Video encoder does not support the selected codec, resolution, or color profile."]
                )
            }
            videoSettings = fallbackSettings
        }

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let sourcePixelBufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(encodingSpec.capturePixelFormat),
            kCVPixelBufferWidthKey as String: encodingSpec.pixelSize.width,
            kCVPixelBufferHeightKey as String: encodingSpec.pixelSize.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: sourcePixelBufferAttrs
        )

        guard writer.canAdd(vInput) else {
            throw NSError(
                domain: "com.screenscribble.recording",
                code: -102,
                userInfo: [NSLocalizedDescriptionKey: "Unable to attach video track to AVAssetWriter."]
            )
        }
        writer.add(vInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ]

        var sysInput: AVAssetWriterInput?
        if captureSystemAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                sysInput = input
            }
        }

        var micInput: AVAssetWriterInput?
        if captureMicrophone {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                micInput = input
            }
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.pixelBufferAdaptor = adaptor
        self.systemAudioInput = sysInput
        self.microphoneAudioInput = micInput
    }

    func start() throws {
        var startError: Error?
        writerQueue.sync {
            guard !isStarted else { return }
            if assetWriter.startWriting() {
                isStarted = true
            } else {
                startError = assetWriter.error ?? NSError(
                    domain: "com.screenscribble.recording",
                    code: -103,
                    userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter failed to start writing."]
                )
            }
        }
        if let startError {
            throw startError
        }
    }

    /// Appends a live `SCStream` sample buffer. Must be called on `writerQueue` (the `SCStreamOutput` queue).
    func appendStreamSampleBuffer(_ sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard isStarted, !isFinishing else { return }
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }

        switch type {
        case .screen:
            appendScreenSampleBufferOnQueue(sampleBuffer)
        case .audio:
            appendAudioSampleBufferOnQueue(sampleBuffer, to: systemAudioInput)
        case .microphone:
            appendAudioSampleBufferOnQueue(sampleBuffer, to: microphoneAudioInput)
        @unknown default:
            break
        }
    }

    /// Directly appends a `CVPixelBuffer` at a presentation timestamp (used by unit tests & synthetic frame verification).
    @discardableResult
    func appendPixelBuffer(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) -> Bool {
        var success = false
        writerQueue.sync {
            success = appendPixelBufferOnQueue(pixelBuffer, presentationTime: presentationTime)
        }
        return success
    }

    func currentStats() -> (durationSeconds: TimeInterval, frameCount: Int) {
        writerQueue.sync {
            guard hasStartedSession, firstVideoPTS.isValid, lastVideoPTS.isValid else {
                return (0, writtenVideoFrames)
            }
            let diff = CMTimeSubtract(lastVideoPTS, firstVideoPTS).seconds
            return (diff.isFinite && diff > 0 ? diff : 0, writtenVideoFrames)
        }
    }

    func finish() async -> Result<URL, Error> {
        await withCheckedContinuation { continuation in
            writerQueue.async { [self] in
                guard !isFinishing else {
                    continuation.resume(returning: .success(outputURL))
                    return
                }
                isFinishing = true

                guard isStarted, hasStartedSession, assetWriter.status == .writing else {
                    assetWriter.cancelWriting()
                    try? FileManager.default.removeItem(at: outputURL)
                    let err = assetWriter.error ?? NSError(
                        domain: "com.screenscribble.recording",
                        code: -104,
                        userInfo: [NSLocalizedDescriptionKey: "No video frames were captured before stopping."]
                    )
                    continuation.resume(returning: .failure(err))
                    return
                }

                videoInput.markAsFinished()
                systemAudioInput?.markAsFinished()
                microphoneAudioInput?.markAsFinished()

                assetWriter.finishWriting { [assetWriter, outputURL] in
                    if assetWriter.status == .completed {
                        continuation.resume(returning: .success(outputURL))
                    } else {
                        let err = assetWriter.error ?? NSError(
                            domain: "com.screenscribble.recording",
                            code: -105,
                            userInfo: [NSLocalizedDescriptionKey: "Failed to finalize recording file."]
                        )
                        continuation.resume(returning: .failure(err))
                    }
                }
            }
        }
    }

    // MARK: - Queue-Isolated Append Helpers

    private func appendScreenSampleBufferOnQueue(_ sampleBuffer: CMSampleBuffer) {
        // ScreenCaptureKit delivers idle/blank status buffers with no pixel data; skip anything other than `.complete`.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let firstAttachment = attachments.first,
              let rawStatus = firstAttachment[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete else {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        _ = appendPixelBufferOnQueue(pixelBuffer, presentationTime: pts)
    }

    private func appendPixelBufferOnQueue(_ pixelBuffer: CVPixelBuffer, presentationTime pts: CMTime) -> Bool {
        guard pts.isValid, !pts.isIndefinite else { return false }
        guard assetWriter.status == .writing else {
            if let err = assetWriter.error {
                isFinishing = true
                onFailure?(err)
            }
            return false
        }

        if !hasStartedSession {
            assetWriter.startSession(atSourceTime: pts)
            firstVideoPTS = pts
            hasStartedSession = true
        } else if lastVideoPTS.isValid && CMTimeCompare(pts, lastVideoPTS) <= 0 {
            // Drop duplicate or out-of-order timestamps to keep AVAssetWriter strictly monotonic.
            return false
        }

        guard videoInput.isReadyForMoreMediaData else { return false }

        let appended = pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: pts)
        if appended {
            lastVideoPTS = pts
            writtenVideoFrames += 1
        } else if let err = assetWriter.error {
            isFinishing = true
            onFailure?(err)
        }
        return appended
    }

    private func appendAudioSampleBufferOnQueue(_ sampleBuffer: CMSampleBuffer, to input: AVAssetWriterInput?) {
        guard let input, hasStartedSession, assetWriter.status == .writing else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, !pts.isIndefinite else { return }
        // Never append audio earlier than the initial video session timestamp.
        guard CMTimeCompare(pts, firstVideoPTS) >= 0 else { return }
        guard input.isReadyForMoreMediaData else { return }

        if !input.append(sampleBuffer), let err = assetWriter.error {
            isFinishing = true
            onFailure?(err)
        }
    }
}

// MARK: - Stream Output & Delegate Bridge

private final class RecordingStreamBridge: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    let writer: RecordingAssetWriter
    var onStreamStopped: (@Sendable (Error?) -> Void)?

    init(writer: RecordingAssetWriter) {
        self.writer = writer
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        writer.appendStreamSampleBuffer(sampleBuffer, of: type)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onStreamStopped?(error)
    }
}

// MARK: - ScreenRecordingManager

/// Lightweight, zero-idle-CPU native screen recorder powered by `ScreenCaptureKit` (`SCStreamOutput`)
/// and a color-managed `AVAssetWriter` pipeline with explicit NCLC color tags, 10-bit HEVC Main10,
/// and OBS-grade bitrate control. Allocates nothing while idle and tears down cleanly on stop.
@MainActor
@Observable
final class ScreenRecordingManager {
    private(set) var state: RecordingState = .idle
    private(set) var elapsedSeconds: TimeInterval = 0
    private(set) var recordedFileSizeBytes: Int64 = 0
    private(set) var activeDisplayName: String?
    private(set) var activeResolutionLabel: String?
    private(set) var lastRecordingURL: URL?
    private(set) var lastError: String?
    private(set) var hasScreenRecordingPermission: Bool = false
    private(set) var microphoneAuthorizationStatus: AVAuthorizationStatus = .notDetermined
    private(set) var availableMicrophones: [RecordingAudioDevice] = []

    @ObservationIgnored private var stream: SCStream?
    @ObservationIgnored private var assetWriter: RecordingAssetWriter?
    @ObservationIgnored private var streamBridge: RecordingStreamBridge?
    @ObservationIgnored private var elapsedTask: Task<Void, Never>?
    @ObservationIgnored private var activeConfig: RecordingConfigurationSnapshot?
    @ObservationIgnored private var autoEnabledVirtualDisplay: Bool = false
    @ObservationIgnored private var virtualDisplayManagerRef: VirtualDisplayManager?
    @ObservationIgnored private var currentRecordingURL: URL?

    var isRecording: Bool { state.isRecording }
    var isBusy: Bool { state.isBusy }

    var formattedElapsedTime: String {
        RecordingFileNaming.formatElapsedTime(elapsedSeconds)
    }

    var formattedFileSize: String {
        RecordingFileNaming.formatFileSize(recordedFileSizeBytes)
    }

    init() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            refreshPermissionStatus()
            refreshMicrophones()
        }
    }

    // MARK: - Permissions & Device Discovery

    func refreshPermissionStatus() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        microphoneAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    @discardableResult
    func requestScreenRecordingPermission() -> Bool {
        let granted = CGRequestScreenCaptureAccess()
        refreshPermissionStatus()
        return granted
    }

    func openScreenRecordingSettings() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    static func tccResetTerminalCommand(
        bundleID: String = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
    ) -> String {
        "tccutil reset ScreenCapture \(bundleID)"
    }

    func resetStaleScreenCapturePermissionAndRePrompt() async {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
        await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            proc.arguments = ["reset", "ScreenCapture", bundleID]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()
        }.value

        _ = requestScreenRecordingPermission()
    }

    func refreshMicrophones() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let defaultID = AVCaptureDevice.default(for: .audio)?.uniqueID
        availableMicrophones = discovery.devices
            .map { device in
                RecordingAudioDevice(
                    id: device.uniqueID,
                    name: device.localizedName,
                    isDefault: device.uniqueID == defaultID
                )
            }
            .sorted { lhs, rhs in
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    // MARK: - Start / Stop / Toggle

    func toggleRecording(
        configuration: RecordingConfigurationSnapshot,
        virtualDisplayManager: VirtualDisplayManager?,
        excludedWindowNumbers: @escaping @MainActor () -> Set<CGWindowID>
    ) async {
        if isRecording {
            await stopRecording()
        } else if !isBusy {
            await startRecording(
                configuration: configuration,
                virtualDisplayManager: virtualDisplayManager,
                excludedWindowNumbers: excludedWindowNumbers
            )
        }
    }

    func startRecording(
        configuration: RecordingConfigurationSnapshot,
        virtualDisplayManager: VirtualDisplayManager?,
        excludedWindowNumbers: @escaping @MainActor () -> Set<CGWindowID>
    ) async {
        guard !isRecording, !isBusy else { return }

        lastError = nil
        state = .starting
        activeConfig = configuration
        virtualDisplayManagerRef = virtualDisplayManager
        autoEnabledVirtualDisplay = false

        // 1. Check / request Screen Recording permission lazily on first record attempt.
        refreshPermissionStatus()
        if !hasScreenRecordingPermission {
            let granted = requestScreenRecordingPermission()
            if !granted {
                let message = "Screen Recording permission is required. Enable ScreenScribble in System Settings → Privacy & Security → Screen & System Audio Recording, then restart the app."
                failStart(message: message)
                return
            }
        }

        // 2. Check microphone permission only if microphone capture is turned on.
        var useMicrophone = configuration.captureMicrophone
        if useMicrophone {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            if status == .notDetermined {
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                microphoneAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                if !allowed {
                    useMicrophone = false
                }
            } else if status != .authorized {
                useMicrophone = false
            }
        }

        // 3. Optionally auto-enable the 720p HiDPI (2560 × 1440 / 2K) Virtual Screen for crisp 16:9 demos.
        if configuration.autoEnable720pHiDPIVirtualScreen,
           let vdManager = virtualDisplayManager,
           !vdManager.isActive {
            vdManager.enable(preset: .hd720, autoMirror: configuration.virtualDisplayAutoMirror)
            autoEnabledVirtualDisplay = true
            try? await Task.sleep(for: .milliseconds(550))
        }

        // 4. Query shareable displays & windows.
        let shareableContent: SCShareableContent
        do {
            shareableContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            hasScreenRecordingPermission = true
        } catch {
            restoreAutoVirtualDisplayIfNeeded()
            failStart(message: "Unable to access screen capture: \(error.localizedDescription)")
            return
        }

        // 5. Resolve target display (preferring active Virtual Screen when Target is Auto).
        let cursorPoint = NSEvent.mouseLocation
        let mainDisplayID = NSScreen.main.map(DisplayInfo.displayID(for:))
        guard let targetDisplay = Self.resolveTargetDisplay(
            from: shareableContent.displays,
            preferredPersistentID: configuration.targetDisplayPersistentID,
            virtualDisplayID: virtualDisplayManager?.virtualDisplayID,
            cursorPoint: cursorPoint,
            mainDisplayID: mainDisplayID
        ) else {
            restoreAutoVirtualDisplayIfNeeded()
            failStart(message: "No active display found to record.")
            return
        }

        // 6. Resolve pixel dimensions (2× Retina backing when Native HiDPI is selected -> 2560×1440 on 720p HiDPI).
        let scaleFactor = Self.backingScaleFactor(for: targetDisplay.displayID)
        let pixelSize = RecordingPixelSize.resolve(
            logicalWidth: targetDisplay.width,
            logicalHeight: targetDisplay.height,
            backingScaleFactor: scaleFactor,
            resolutionScale: configuration.resolutionScale
        )

        // 7. Prepare output folder & unique file path.
        do {
            try FileManager.default.createDirectory(
                at: configuration.saveDirectoryURL,
                withIntermediateDirectories: true
            )
        } catch {
            restoreAutoVirtualDisplayIfNeeded()
            failStart(message: "Could not create recordings folder: \(error.localizedDescription)")
            return
        }

        let outputURL = RecordingFileNaming.makeOutputURL(
            directory: configuration.saveDirectoryURL,
            format: configuration.fileFormat
        )
        currentRecordingURL = outputURL

        // 8. Build color-managed AVAssetWriter pipeline with explicit NCLC color tags + 10-bit HEVC Main10.
        let encodingSpec = RecordingVideoEncodingSpec(
            pixelSize: pixelSize,
            frameRate: configuration.frameRate.framesPerSecond,
            codec: configuration.codec,
            colorProfile: configuration.colorProfile,
            quality: configuration.quality,
            use10BitHEVC: configuration.use10BitHEVC
        )

        let writer: RecordingAssetWriter
        do {
            writer = try RecordingAssetWriter(
                outputURL: outputURL,
                fileFormat: configuration.fileFormat,
                encodingSpec: encodingSpec,
                captureSystemAudio: configuration.captureSystemAudio,
                captureMicrophone: useMicrophone,
                onFailure: { [weak self] error in
                    Task { @MainActor [weak self] in
                        await self?.handleWriterFailure(error: error)
                    }
                }
            )
            try writer.start()
        } catch {
            restoreAutoVirtualDisplayIfNeeded()
            failStart(message: "Could not initialize video writer: \(error.localizedDescription)")
            return
        }

        // 9. Build SCContentFilter excluding ScreenScribble UI chrome (Toolbar, Settings, etc.)
        //    while keeping CanvasPanel, BoardBackdropPanel, KeystrokeHUDPanel, and CameraOverlayPanel visible.
        let excludedIDs = excludedWindowNumbers()
        let excludedSCWindows = Self.filterExcludedWindows(
            from: shareableContent.windows,
            excludedWindowNumbers: excludedIDs
        )
        let filter = SCContentFilter(display: targetDisplay, excludingWindows: excludedSCWindows)

        // 10. Configure SCStream matching the exact capture color space and pixel format (10-bit l10r or 8-bit BGRA).
        let streamConfig = SCStreamConfiguration()
        streamConfig.width = pixelSize.width
        streamConfig.height = pixelSize.height
        streamConfig.captureResolution = (configuration.resolutionScale == .nativeHiDPI) ? .best : .nominal
        streamConfig.scalesToFit = true
        streamConfig.showsCursor = configuration.showCursor
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(configuration.frameRate.framesPerSecond))
        streamConfig.queueDepth = 6
        streamConfig.pixelFormat = encodingSpec.capturePixelFormat
        streamConfig.colorSpaceName = configuration.colorProfile.captureColorSpaceName
        streamConfig.capturesAudio = configuration.captureSystemAudio
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.captureMicrophone = useMicrophone
        if useMicrophone, let micID = configuration.microphoneDeviceID, !micID.isEmpty {
            streamConfig.microphoneCaptureDeviceID = micID
        }

        let bridge = RecordingStreamBridge(writer: writer)
        bridge.onStreamStopped = { [weak self] error in
            Task { @MainActor [weak self] in
                await self?.handleStreamDidStop(error: error)
            }
        }

        let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: bridge)

        do {
            try newStream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: writer.writerQueue)
            if configuration.captureSystemAudio {
                try newStream.addStreamOutput(bridge, type: .audio, sampleHandlerQueue: writer.writerQueue)
            }
            if useMicrophone {
                try newStream.addStreamOutput(bridge, type: .microphone, sampleHandlerQueue: writer.writerQueue)
            }
            try await newStream.startCapture()
        } catch {
            _ = await writer.finish()
            restoreAutoVirtualDisplayIfNeeded()
            failStart(message: "Failed to start recording: \(error.localizedDescription)")
            return
        }

        self.assetWriter = writer
        self.streamBridge = bridge
        self.stream = newStream
        self.activeDisplayName = Self.displayName(for: targetDisplay.displayID, virtualDisplayManager: virtualDisplayManager)
        let bitLabel = encodingSpec.is10BitActive ? "10-bit" : "8-bit"
        self.activeResolutionLabel = "\(pixelSize.label) @ \(configuration.frameRate.framesPerSecond) fps · \(configuration.colorProfile.shortTitle) \(bitLabel)"

        DiagnosticLogger.shared.log(
            "recording",
            "start",
            details: "display=\(targetDisplay.displayID) size=\(pixelSize.label) scale=\(scaleFactor) fps=\(configuration.frameRate.framesPerSecond) codec=\(configuration.codec.rawValue) bitDepth=\(bitLabel) color=\(configuration.colorProfile.rawValue) cq=\(encodingSpec.constantQualityFactor) gop=\(RecordingVideoEncodingSpec.maxKeyFrameIntervalDurationSeconds)s bframes=true sysAudio=\(configuration.captureSystemAudio) mic=\(useMicrophone)"
        )

        let startedAt = Date()
        state = .recording(startedAt: startedAt, fileURL: outputURL, width: pixelSize.width, height: pixelSize.height)
        elapsedSeconds = 0
        recordedFileSizeBytes = 0
        startElapsedTimer(startedAt: startedAt, outputURL: outputURL)
    }

    func stopRecording() async {
        guard isRecording || state == .starting else { return }
        guard let activeStream = stream else {
            cleanupSession(resetToIdle: true)
            return
        }

        state = .stopping
        stopElapsedTimer()
        DiagnosticLogger.shared.log("recording", "stopRequested")

        do {
            try await activeStream.stopCapture()
        } catch {
            DiagnosticLogger.shared.log("recording", "stopCaptureWarning", details: error.localizedDescription)
        }

        let writerRef = assetWriter
        let shouldReveal = activeConfig?.revealOnFinish ?? false
        var finalResult: Result<URL, Error>?
        if let writerRef {
            finalResult = await writerRef.finish()
        }

        cleanupSession(resetToIdle: true)

        switch finalResult {
        case .success(let savedURL):
            if FileManager.default.fileExists(atPath: savedURL.path) {
                lastRecordingURL = savedURL
                DiagnosticLogger.shared.log("recording", "saved", details: "file=\(savedURL.lastPathComponent)")
                if shouldReveal {
                    NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                }
            }
        case .failure(let error):
            lastError = error.localizedDescription
            DiagnosticLogger.shared.log("recording", "finishFailed", details: error.localizedDescription)
        case .none:
            break
        }
    }

    func revealLastRecording() {
        guard let url = lastRecordingURL, FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openRecordingsFolder(directoryURL: URL) {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directoryURL)
    }

    // MARK: - Error / Unexpected Stop Handlers

    private func handleWriterFailure(error: Error) async {
        guard state != .stopping else { return }
        let message = "Recording error: \(error.localizedDescription)"
        DiagnosticLogger.shared.log("recording", "writerFailed", details: message)
        if let activeStream = stream {
            try? await activeStream.stopCapture()
        }
        if let writerRef = assetWriter {
            _ = await writerRef.finish()
        }
        lastError = message
        cleanupSession(resetToIdle: false)
        state = .error(message)
    }

    private func handleStreamDidStop(error: Error?) async {
        guard state != .stopping else { return }
        if let error {
            let message = "Recording stopped: \(error.localizedDescription)"
            DiagnosticLogger.shared.log("recording", "streamStopped", details: message)
            lastError = message
        }
        let writerRef = assetWriter
        var savedURL: URL?
        if let writerRef, case .success(let url) = await writerRef.finish() {
            savedURL = url
        }
        cleanupSession(resetToIdle: true)
        if let savedURL, FileManager.default.fileExists(atPath: savedURL.path) {
            lastRecordingURL = savedURL
        }
    }

    // MARK: - Timer & Cleanup

    private func startElapsedTimer(startedAt: Date, outputURL: URL) {
        stopElapsedTimer()
        elapsedTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.isRecording else { break }
                if let writer = self.assetWriter {
                    let stats = writer.currentStats()
                    self.elapsedSeconds = stats.durationSeconds > 0
                        ? stats.durationSeconds
                        : Date().timeIntervalSince(startedAt)
                } else {
                    self.elapsedSeconds = Date().timeIntervalSince(startedAt)
                }
                if let attrs = try? FileManager.default.attributesOfItem(atPath: outputURL.path),
                   let size = attrs[.size] as? NSNumber {
                    self.recordedFileSizeBytes = size.int64Value
                }
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTask?.cancel()
        elapsedTask = nil
    }

    private func failStart(message: String) {
        DiagnosticLogger.shared.log("recording", "startFailed", details: message)
        lastError = message
        cleanupSession(resetToIdle: false)
        state = .error(message)
    }

    private func restoreAutoVirtualDisplayIfNeeded() {
        if autoEnabledVirtualDisplay {
            autoEnabledVirtualDisplay = false
            virtualDisplayManagerRef?.disable()
        }
    }

    private func cleanupSession(resetToIdle: Bool) {
        stopElapsedTimer()
        stream = nil
        assetWriter = nil
        streamBridge = nil
        currentRecordingURL = nil
        activeDisplayName = nil
        activeResolutionLabel = nil
        elapsedSeconds = 0
        recordedFileSizeBytes = 0
        restoreAutoVirtualDisplayIfNeeded()
        activeConfig = nil
        if resetToIdle {
            state = .idle
        }
    }

    // MARK: - Pure Resolution & Display Selection Helpers (Testable)

    static func resolveTargetDisplay(
        from displays: [SCDisplay],
        preferredPersistentID: String?,
        virtualDisplayID: CGDirectDisplayID?,
        cursorPoint: NSPoint,
        mainDisplayID: CGDirectDisplayID?
    ) -> SCDisplay? {
        guard !displays.isEmpty else { return nil }

        // 1. Explicit user-selected display UUID.
        if let preferredPersistentID, !preferredPersistentID.isEmpty,
           let match = displays.first(where: { DisplayInfo.persistentIdentifier(for: $0.displayID) == preferredPersistentID }) {
            return match
        }

        // 2. Auto mode: prefer active ScreenScribble Virtual Display (exact or mirror-set match).
        if let virtualDisplayID {
            if let exact = displays.first(where: { $0.displayID == virtualDisplayID }) {
                return exact
            }
            if let mirrored = displays.first(where: {
                CGDisplayPrimaryDisplay($0.displayID) == virtualDisplayID
                    || CGDisplayMirrorsDisplay($0.displayID) == virtualDisplayID
            }) {
                return mirrored
            }
        }

        // 3. Display currently containing the cursor.
        if let cursorScreen = NSScreen.screens.first(where: { NSMouseInRect(cursorPoint, $0.frame, false) }) {
            let cursorDisplayID = DisplayInfo.displayID(for: cursorScreen)
            if let match = displays.first(where: { $0.displayID == cursorDisplayID }) {
                return match
            }
        }

        // 4. Main display fallback.
        if let mainDisplayID, let match = displays.first(where: { $0.displayID == mainDisplayID }) {
            return match
        }

        return displays.first
    }

    static func filterExcludedWindows(
        from windows: [SCWindow],
        excludedWindowNumbers: Set<CGWindowID>
    ) -> [SCWindow] {
        guard !excludedWindowNumbers.isEmpty else { return [] }
        return windows.filter { excludedWindowNumbers.contains($0.windowID) }
    }

    static func backingScaleFactor(for displayID: CGDirectDisplayID) -> CGFloat {
        if let screen = NSScreen.screens.first(where: { DisplayInfo.displayID(for: $0) == displayID }) {
            return max(1.0, screen.backingScaleFactor)
        }
        if let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 {
            let ratio = CGFloat(mode.pixelWidth) / CGFloat(mode.width)
            if ratio.isFinite && ratio >= 1.0 {
                return ratio
            }
        }
        return 1.0
    }

    private static func displayName(
        for displayID: CGDirectDisplayID,
        virtualDisplayManager: VirtualDisplayManager?
    ) -> String {
        if let vd = virtualDisplayManager, vd.isActive, vd.virtualDisplayID == displayID {
            return "Virtual Screen (\(vd.activePreset.shortTitle))"
        }
        if let screen = NSScreen.screens.first(where: { DisplayInfo.displayID(for: $0) == displayID }) {
            return screen.localizedName
        }
        return "Display \(displayID)"
    }
}
