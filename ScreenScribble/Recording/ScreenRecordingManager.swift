import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Observation
import os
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
    private let systemAudioInput: AVAssetWriterInput?
    private let microphoneAudioInput: AVAssetWriterInput?
    private var cachedPixelBufferFormatDescription: CMVideoFormatDescription?

    nonisolated(unsafe) private static let frameStatusCFKey: CFString = SCStreamFrameInfo.status.rawValue as CFString

    private enum WriterState {
        case idle
        case writing
        case failed(Error)
        case finishing([CheckedContinuation<Result<URL, Error>, Never>])
        case finished(Result<URL, Error>)
    }

    private var writerState: WriterState = .idle
    private var hasStartedSession: Bool = false
    private var firstVideoPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var lastSystemAudioPTS: CMTime = .invalid
    private var lastMicrophoneAudioPTS: CMTime = .invalid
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
        self.writerQueue = DispatchQueue(
            label: "com.screenscribble.recording.writer",
            qos: .userInitiated,
            autoreleaseFrequency: .workItem
        )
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

        guard writer.canAdd(vInput) else {
            throw NSError(
                domain: "com.screenscribble.recording",
                code: -102,
                userInfo: [NSLocalizedDescriptionKey: "Unable to attach video track to AVAssetWriter."]
            )
        }
        writer.add(vInput)

        let systemAudioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ]

        // Voice microphones are typically mono; encoding 1 channel cuts software AAC CPU roughly in half
        // with identical spoken-voice fidelity while keeping system audio full stereo.
        let microphoneAudioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000
        ]

        var sysInput: AVAssetWriterInput?
        if captureSystemAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: systemAudioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                sysInput = input
            }
        }

        var micInput: AVAssetWriterInput?
        if captureMicrophone {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: microphoneAudioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                micInput = input
            }
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.systemAudioInput = sysInput
        self.microphoneAudioInput = micInput
    }

    func start() throws {
        var startError: Error?
        writerQueue.sync {
            startError = startOnQueue()
        }
        if let startError {
            throw startError
        }
    }

    func startAsync() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writerQueue.async { [self] in
                if let err = startOnQueue() {
                    continuation.resume(throwing: err)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func startOnQueue() -> Error? {
        switch writerState {
        case .writing:
            return nil
        case .idle:
            if assetWriter.startWriting() {
                writerState = .writing
                return nil
            } else {
                let err = assetWriter.error ?? NSError(
                    domain: "com.screenscribble.recording",
                    code: -103,
                    userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter failed to start writing."]
                )
                writerState = .failed(err)
                return err
            }
        case .failed(let err):
            return err
        case .finishing, .finished:
            return NSError(
                domain: "com.screenscribble.recording",
                code: -106,
                userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter has already been finalized."]
            )
        }
    }

    /// Appends a live `SCStream` sample buffer. Must be called on `writerQueue` (the `SCStreamOutput` queue).
    func appendStreamSampleBuffer(_ sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard case .writing = writerState else { return }
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }

        switch type {
        case .screen:
            appendScreenSampleBufferOnQueue(sampleBuffer)
        case .audio:
            appendAudioSampleBufferOnQueue(sampleBuffer, to: systemAudioInput, isMicrophone: false)
        case .microphone:
            appendAudioSampleBufferOnQueue(sampleBuffer, to: microphoneAudioInput, isMicrophone: true)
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
                switch writerState {
                case .finishing(var waiters):
                    waiters.append(continuation)
                    writerState = .finishing(waiters)

                case .finished(let result):
                    continuation.resume(returning: result)

                case .failed(let err):
                    onFailure = nil
                    if writtenVideoFrames == 0 {
                        if assetWriter.status == .writing {
                            assetWriter.cancelWriting()
                        }
                        try? FileManager.default.removeItem(at: outputURL)
                    }
                    // Preserve `outputURL` when `writtenVideoFrames > 0` so flushed 5s moof fragments stay intact.
                    let result: Result<URL, Error> = .failure(err)
                    writerState = .finished(result)
                    continuation.resume(returning: result)

                case .idle:
                    onFailure = nil
                    assetWriter.cancelWriting()
                    if writtenVideoFrames == 0 {
                        try? FileManager.default.removeItem(at: outputURL)
                    }
                    let err = assetWriter.error ?? NSError(
                        domain: "com.screenscribble.recording",
                        code: -104,
                        userInfo: [NSLocalizedDescriptionKey: "No video frames were captured before stopping."]
                    )
                    let result: Result<URL, Error> = .failure(err)
                    writerState = .finished(result)
                    continuation.resume(returning: result)

                case .writing:
                    onFailure = nil
                    guard hasStartedSession, writtenVideoFrames > 0, assetWriter.status == .writing else {
                        if writtenVideoFrames == 0 {
                            assetWriter.cancelWriting()
                            try? FileManager.default.removeItem(at: outputURL)
                        }
                        let fallbackMessage = writtenVideoFrames == 0
                            ? "No video frames were captured before stopping."
                            : "Recording ended unexpectedly before finalization."
                        let err = assetWriter.error ?? NSError(
                            domain: "com.screenscribble.recording",
                            code: -104,
                            userInfo: [NSLocalizedDescriptionKey: fallbackMessage]
                        )
                        let result: Result<URL, Error> = .failure(err)
                        writerState = .finished(result)
                        continuation.resume(returning: result)
                        return
                    }

                    videoInput.markAsFinished()
                    systemAudioInput?.markAsFinished()
                    microphoneAudioInput?.markAsFinished()
                    writerState = .finishing([continuation])

                    assetWriter.finishWriting { [self] in
                        self.writerQueue.async {
                            let result: Result<URL, Error>
                            if self.assetWriter.status == .completed {
                                result = .success(self.outputURL)
                            } else {
                                let err = self.assetWriter.error ?? NSError(
                                    domain: "com.screenscribble.recording",
                                    code: -105,
                                    userInfo: [NSLocalizedDescriptionKey: "Failed to finalize recording file."]
                                )
                                result = .failure(err)
                            }
                            let waiters: [CheckedContinuation<Result<URL, Error>, Never>]
                            if case .finishing(let pending) = self.writerState {
                                waiters = pending
                            } else {
                                waiters = []
                            }
                            self.writerState = .finished(result)
                            for waiter in waiters {
                                waiter.resume(returning: result)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Queue-Isolated Append Helpers

    private func transitionToFailedOnQueue(_ error: Error) {
        guard case .writing = writerState else { return }
        writerState = .failed(error)
        let handler = onFailure
        onFailure = nil
        handler?(error)
    }

    /// Zero-allocation CoreFoundation lookup checking `SCStreamFrameInfo.status == .complete`,
    /// avoiding Swift `Array`/`Dictionary` bridging (`as? [[SCStreamFrameInfo: Any]]`) on every frame.
    static func isCompleteScreenFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0,
              let rawDict = CFArrayGetValueAtIndex(attachments, 0) else {
            return false
        }
        let dict = Unmanaged<CFDictionary>.fromOpaque(rawDict).takeUnretainedValue()
        let keyPtr = Unmanaged.passUnretained(Self.frameStatusCFKey).toOpaque()
        guard let rawVal = CFDictionaryGetValue(dict, keyPtr) else {
            return false
        }
        let valueRef = Unmanaged<CFTypeRef>.fromOpaque(rawVal).takeUnretainedValue()
        guard CFGetTypeID(valueRef) == CFNumberGetTypeID() else { return false }
        let cfNum = Unmanaged<CFNumber>.fromOpaque(rawVal).takeUnretainedValue()
        var statusValue: Int = -1
        guard CFNumberGetValue(cfNum, .nsIntegerType, &statusValue) else {
            return false
        }
        return statusValue == SCFrameStatus.complete.rawValue
    }

    private func appendScreenSampleBufferOnQueue(_ sampleBuffer: CMSampleBuffer) {
        // ScreenCaptureKit delivers idle/blank status buffers with no pixel data; skip anything other than `.complete`.
        guard Self.isCompleteScreenFrame(sampleBuffer) else { return }
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetImageBuffer(sampleBuffer) != nil else {
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        _ = appendVideoSampleBufferOnQueue(sampleBuffer, presentationTime: pts)
    }

    private func appendVideoSampleBufferOnQueue(_ sampleBuffer: CMSampleBuffer, presentationTime pts: CMTime) -> Bool {
        guard case .writing = writerState else { return false }
        guard pts.isValid, !pts.isIndefinite else { return false }
        guard assetWriter.status == .writing else {
            let err = assetWriter.error ?? NSError(
                domain: "com.screenscribble.recording",
                code: -107,
                userInfo: [NSLocalizedDescriptionKey: "Video writer entered an unexpected state (status: \(assetWriter.status.rawValue))."]
            )
            transitionToFailedOnQueue(err)
            return false
        }

        if hasStartedSession, lastVideoPTS.isValid, CMTimeCompare(pts, lastVideoPTS) <= 0 {
            // Drop duplicate or out-of-order timestamps to keep AVAssetWriter strictly monotonic.
            return false
        }

        guard videoInput.isReadyForMoreMediaData else { return false }

        if !hasStartedSession {
            assetWriter.startSession(atSourceTime: pts)
            firstVideoPTS = pts
            hasStartedSession = true
        }

        let appended = videoInput.append(sampleBuffer)
        if appended {
            lastVideoPTS = pts
            writtenVideoFrames += 1
        } else if assetWriter.status != .writing || assetWriter.error != nil {
            let err = assetWriter.error ?? NSError(
                domain: "com.screenscribble.recording",
                code: -108,
                userInfo: [NSLocalizedDescriptionKey: "Failed to append video frame to recording."]
            )
            transitionToFailedOnQueue(err)
        }
        return appended
    }

    private func appendPixelBufferOnQueue(_ pixelBuffer: CVPixelBuffer, presentationTime pts: CMTime) -> Bool {
        let formatDescription: CMVideoFormatDescription
        if let cached = cachedPixelBufferFormatDescription,
           CMVideoFormatDescriptionMatchesImageBuffer(cached, imageBuffer: pixelBuffer) {
            formatDescription = cached
        } else {
            var created: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created
            )
            guard status == noErr, let created else { return false }
            cachedPixelBufferFormatDescription = created
            formatDescription = created
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr, let sampleBuffer else { return false }
        return appendVideoSampleBufferOnQueue(sampleBuffer, presentationTime: pts)
    }

    private func appendAudioSampleBufferOnQueue(
        _ sampleBuffer: CMSampleBuffer,
        to input: AVAssetWriterInput?,
        isMicrophone: Bool
    ) {
        guard case .writing = writerState else { return }
        guard let input, hasStartedSession else { return }
        guard assetWriter.status == .writing else {
            let err = assetWriter.error ?? NSError(
                domain: "com.screenscribble.recording",
                code: -107,
                userInfo: [NSLocalizedDescriptionKey: "Video writer entered an unexpected state (status: \(assetWriter.status.rawValue))."]
            )
            transitionToFailedOnQueue(err)
            return
        }
        guard CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, !pts.isIndefinite else { return }
        // Never append audio earlier than the initial video session timestamp.
        guard CMTimeCompare(pts, firstVideoPTS) >= 0 else { return }

        let lastPTS = isMicrophone ? lastMicrophoneAudioPTS : lastSystemAudioPTS
        if lastPTS.isValid, CMTimeCompare(pts, lastPTS) <= 0 {
            return
        }

        guard input.isReadyForMoreMediaData else { return }

        if input.append(sampleBuffer) {
            if isMicrophone {
                lastMicrophoneAudioPTS = pts
            } else {
                lastSystemAudioPTS = pts
            }
        } else if assetWriter.status != .writing || assetWriter.error != nil {
            let err = assetWriter.error ?? NSError(
                domain: "com.screenscribble.recording",
                code: -109,
                userInfo: [NSLocalizedDescriptionKey: "Failed to append audio samples to recording."]
            )
            transitionToFailedOnQueue(err)
        }
    }
}

// MARK: - Stream Output & Delegate Bridge

private final class RecordingStreamBridge: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    let writer: RecordingAssetWriter
    let onStreamStopped: (@Sendable (Error?) -> Void)?

    init(writer: RecordingAssetWriter, onStreamStopped: (@Sendable (Error?) -> Void)? = nil) {
        self.writer = writer
        self.onStreamStopped = onStreamStopped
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
    @ObservationIgnored private var microphoneDiscoveryTask: Task<Void, Never>?
    @ObservationIgnored private var activeConfig: RecordingConfigurationSnapshot?
    @ObservationIgnored private var autoEnabledVirtualDisplay: Bool = false
    @ObservationIgnored private var autoVirtualDisplayGeneration: UInt64?
    @ObservationIgnored private var virtualDisplayManagerRef: VirtualDisplayManager?
    @ObservationIgnored private var currentRecordingURL: URL?
    @ObservationIgnored private var sessionGeneration: UInt64 = 0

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

    isolated deinit {
        elapsedTask?.cancel()
        microphoneDiscoveryTask?.cancel()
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
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            proc.arguments = ["reset", "ScreenCapture", bundleID]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice

            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finishOnce: @Sendable () -> Void = {
                let shouldResume = resumed.withLock { already in
                    if already { return false }
                    already = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }

            proc.terminationHandler = { _ in
                finishOnce()
            }
            do {
                try proc.run()
            } catch {
                proc.terminationHandler = nil
                finishOnce()
            }
        }

        _ = requestScreenRecordingPermission()
    }

    func refreshMicrophones() {
        microphoneDiscoveryTask?.cancel()
        microphoneDiscoveryTask = Task { @MainActor [weak self] in
            let devices = await Task.detached(priority: .utility) {
                Self.discoverMicrophones()
            }.value
            guard !Task.isCancelled, let self else { return }
            self.availableMicrophones = devices
        }
    }

    private nonisolated static func discoverMicrophones() -> [RecordingAudioDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let defaultID = AVCaptureDevice.default(for: .audio)?.uniqueID
        return discovery.devices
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

        sessionGeneration &+= 1
        let expectedGen = sessionGeneration

        lastError = nil
        state = .starting
        activeConfig = configuration
        virtualDisplayManagerRef = virtualDisplayManager
        autoEnabledVirtualDisplay = false
        autoVirtualDisplayGeneration = nil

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
                guard self.sessionGeneration == expectedGen, self.state == .starting else { return }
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
            if vdManager.isActive {
                autoEnabledVirtualDisplay = true
                autoVirtualDisplayGeneration = expectedGen
                await vdManager.waitUntilReady()
                guard self.sessionGeneration == expectedGen, self.state == .starting else {
                    restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
                    return
                }
            }
        }

        // 4. Query shareable displays & windows.
        let shareableContent: SCShareableContent
        do {
            shareableContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            hasScreenRecordingPermission = true
        } catch {
            guard self.sessionGeneration == expectedGen, self.state == .starting else {
                restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
                return
            }
            restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
            failStart(message: "Unable to access screen capture: \(error.localizedDescription)")
            return
        }
        guard self.sessionGeneration == expectedGen, self.state == .starting else {
            restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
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
            restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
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
            restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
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
                        await self?.handleWriterFailure(error: error, generation: expectedGen)
                    }
                }
            )
            try await writer.startAsync()
        } catch {
            guard self.sessionGeneration == expectedGen, self.state == .starting else {
                restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
                return
            }
            restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
            failStart(message: "Could not initialize video writer: \(error.localizedDescription)")
            return
        }
        guard self.sessionGeneration == expectedGen, self.state == .starting else {
            _ = await writer.finish()
            restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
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
        if useMicrophone,
           let micID = configuration.microphoneDeviceID,
           !micID.isEmpty,
           AVCaptureDevice(uniqueID: micID) != nil {
            streamConfig.microphoneCaptureDeviceID = micID
        }

        let bridge = RecordingStreamBridge(writer: writer) { [weak self] error in
            Task { @MainActor [weak self] in
                await self?.handleStreamDidStop(error: error, generation: expectedGen)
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
            guard self.sessionGeneration == expectedGen, self.state == .starting else {
                restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
                return
            }
            restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
            failStart(message: "Failed to start recording: \(error.localizedDescription)")
            return
        }

        guard self.sessionGeneration == expectedGen, self.state == .starting else {
            try? await newStream.stopCapture()
            _ = await writer.finish()
            restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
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
        startElapsedTimer(outputURL: outputURL, generation: expectedGen)
    }

    func stopRecording() async {
        guard isRecording || state == .starting else { return }
        sessionGeneration &+= 1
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

    private func handleWriterFailure(error: Error, generation expectedGen: UInt64) async {
        guard sessionGeneration == expectedGen, (isRecording || state == .starting) else { return }
        sessionGeneration &+= 1
        state = .stopping
        stopElapsedTimer()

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

    private func handleStreamDidStop(error: Error?, generation expectedGen: UInt64) async {
        guard sessionGeneration == expectedGen, (isRecording || state == .starting) else { return }
        sessionGeneration &+= 1
        state = .stopping
        stopElapsedTimer()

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

    private func startElapsedTimer(outputURL: URL, generation expectedGen: UInt64) {
        stopElapsedTimer()
        let startInstant = ContinuousClock.now
        elapsedTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.isRecording, self.sessionGeneration == expectedGen else { break }
                let duration = ContinuousClock.now - startInstant
                let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
                self.elapsedSeconds = max(0, seconds)

                let sizeBytes = await Task.detached(priority: .utility) { () -> Int64? in
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: outputURL.path),
                          let size = attrs[.size] as? NSNumber else {
                        return nil
                    }
                    return size.int64Value
                }.value

                guard !Task.isCancelled, self.isRecording, self.sessionGeneration == expectedGen else { break }
                if let sizeBytes {
                    self.recordedFileSizeBytes = sizeBytes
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

    private func restoreAutoVirtualDisplayIfNeeded(forGeneration generation: UInt64? = nil) {
        if let generation, autoVirtualDisplayGeneration != generation {
            return
        }
        if autoEnabledVirtualDisplay {
            autoEnabledVirtualDisplay = false
            autoVirtualDisplayGeneration = nil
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
