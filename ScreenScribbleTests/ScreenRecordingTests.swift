import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
import VideoToolbox
@testable import ScreenScribble

struct ScreenRecordingTests {
    @Test func `720p HiDPI virtual screen resolves to crisp 2560x1440 (2K) in nativeHiDPI mode`() {
        let preset = VirtualDisplayPreset.hd720
        let size = RecordingPixelSize.resolve(
            logicalWidth: preset.logicalWidth,
            logicalHeight: preset.logicalHeight,
            backingScaleFactor: 2.0,
            resolutionScale: .nativeHiDPI
        )
        #expect(size.width == 2560)
        #expect(size.height == 1440)
        #expect(size.label == "2560 × 1440")
    }

    @Test func `720p HiDPI virtual screen resolves to 1280x720 in 1x standard mode`() {
        let preset = VirtualDisplayPreset.hd720
        let size = RecordingPixelSize.resolve(
            logicalWidth: preset.logicalWidth,
            logicalHeight: preset.logicalHeight,
            backingScaleFactor: 2.0,
            resolutionScale: .standard
        )
        #expect(size.width == 1280)
        #expect(size.height == 720)
    }

    @Test func `odd pixel dimensions are aligned to even numbers for hardware encoders`() {
        let size = RecordingPixelSize.resolve(
            logicalWidth: 1511,
            logicalHeight: 983,
            backingScaleFactor: 1.0,
            resolutionScale: .standard
        )
        #expect(size.width % 2 == 0)
        #expect(size.height % 2 == 0)
        #expect(size.width == 1510)
        #expect(size.height == 982)
    }

    @Test func `encoding spec selects 10-bit HEVC Main10, constant quality, B-frames, and 8s GOP`() {
        let size2K = RecordingPixelSize(width: 2560, height: 1440)
        let specHigh = RecordingVideoEncodingSpec(
            pixelSize: size2K,
            frameRate: 60,
            codec: .hevc,
            colorProfile: .displayP3,
            quality: .high,
            use10BitHEVC: true
        )
        #expect(specHigh.is10BitActive == true)
        #expect(specHigh.capturePixelFormat == kCVPixelFormatType_ARGB2101010LEPacked)
        #expect(specHigh.constantQualityFactor == 0.75)

        let settings = specHigh.makeAVVideoOutputSettings(useConstantQuality: true)
        let compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any]
        #expect(compression?[kVTCompressionPropertyKey_ConstantQualityFactor as String] as? Double == 0.75)
        #expect(compression?[AVVideoAllowFrameReorderingKey] as? Bool == true)
        #expect(compression?[AVVideoMaxKeyFrameIntervalDurationKey] as? Double == 8.0)
        #expect(compression?[kVTCompressionPropertyKey_RealTime as String] as? Bool == true)
        #expect(compression?[AVVideoAverageBitRateKey] == nil)

        let specStudio = RecordingVideoEncodingSpec(
            pixelSize: size2K,
            frameRate: 60,
            codec: .hevc,
            colorProfile: .rec709,
            quality: .studio,
            use10BitHEVC: true
        )
        #expect(specStudio.constantQualityFactor == 0.88)

        let specH264 = RecordingVideoEncodingSpec(
            pixelSize: size2K,
            frameRate: 60,
            codec: .h264,
            colorProfile: .rec709,
            quality: .high,
            use10BitHEVC: true
        )
        #expect(specH264.is10BitActive == false)
        #expect(specH264.capturePixelFormat == kCVPixelFormatType_32BGRA)
        #expect(specH264.targetBitrate > specHigh.targetBitrate)
    }

    @Test func `output URL naming generates timestamped filename and resolves collisions`() {
        let dir = URL(fileURLWithPath: "/tmp/ScreenScribbleRecordings", isDirectory: true)
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone.current
        components.year = 2026
        components.month = 12
        components.day = 3
        components.hour = 23
        components.minute = 45
        components.second = 10
        let date = components.date!

        let first = RecordingFileNaming.makeOutputURL(
            directory: dir,
            format: .mp4,
            date: date,
            fileExists: { _ in false }
        )
        #expect(first.lastPathComponent == "ScreenScribble-2026-12-03-23-45-10.mp4")

        let second = RecordingFileNaming.makeOutputURL(
            directory: dir,
            format: .mov,
            date: date,
            fileExists: { url in
                url.lastPathComponent == "ScreenScribble-2026-12-03-23-45-10.mov"
            }
        )
        #expect(second.lastPathComponent == "ScreenScribble-2026-12-03-23-45-10-2.mov")
    }

    @Test func `elapsed time formatting handles minutes and hours`() {
        #expect(RecordingFileNaming.formatElapsedTime(0) == "00:00")
        #expect(RecordingFileNaming.formatElapsedTime(65.9) == "01:05")
        #expect(RecordingFileNaming.formatElapsedTime(3661) == "1:01:01")
    }

    @Test @MainActor func `recording preferences persist in SessionState and build snapshot`() {
        let suiteName = "com.screenscribble.tests.recording.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        #expect(state.recordingResolutionScale == .nativeHiDPI)
        #expect(state.recordingColorProfile == .displayP3)
        #expect(state.recordingQuality == .high)
        #expect(state.recording10BitHEVC == true)
        #expect(state.recordingFrameRate == .fps60)
        #expect(state.recordingCodec == .hevc)
        #expect(state.recordingFileFormat == .mp4)
        #expect(state.recordSystemAudio == true)
        #expect(state.recordMicrophone == false)
        #expect(state.recordingHideToolbar == true)
        #expect(state.recordingRevealOnFinish == true)
        #expect(state.recordingAutoEnable720pHiDPI == false)

        state.recordingFrameRate = .fps30
        state.recordingCodec = .h264
        state.recordingFileFormat = .mov
        state.recordingResolutionScale = .standard
        state.recordingColorProfile = .rec709
        state.recordingQuality = .studio
        state.recording10BitHEVC = false
        state.recordSystemAudio = false
        state.recordMicrophone = true
        state.selectedMicrophoneID = "mic-123"
        state.recordingShowCursor = false
        state.recordingHideToolbar = false
        state.recordingRevealOnFinish = false
        state.recordingAutoEnable720pHiDPI = true
        state.recordingSaveDirectoryPath = "/tmp/MyRecordings"

        let reloaded = SessionState(defaults: defaults)
        #expect(reloaded.recordingFrameRate == .fps30)
        #expect(reloaded.recordingCodec == .h264)
        #expect(reloaded.recordingFileFormat == .mov)
        #expect(reloaded.recordingResolutionScale == .standard)
        #expect(reloaded.recordingColorProfile == .rec709)
        #expect(reloaded.recordingQuality == .studio)
        #expect(reloaded.recording10BitHEVC == false)
        #expect(reloaded.recordSystemAudio == false)
        #expect(reloaded.recordMicrophone == true)
        #expect(reloaded.selectedMicrophoneID == "mic-123")
        #expect(reloaded.recordingShowCursor == false)
        #expect(reloaded.recordingHideToolbar == false)
        #expect(reloaded.recordingRevealOnFinish == false)
        #expect(reloaded.recordingAutoEnable720pHiDPI == true)
        #expect(reloaded.resolvedRecordingSaveDirectoryURL.path == "/tmp/MyRecordings")

        let snapshot = reloaded.recordingConfigurationSnapshot()
        #expect(snapshot.frameRate == .fps30)
        #expect(snapshot.codec == .h264)
        #expect(snapshot.fileFormat == .mov)
        #expect(snapshot.resolutionScale == .standard)
        #expect(snapshot.colorProfile == .rec709)
        #expect(snapshot.quality == .studio)
        #expect(snapshot.use10BitHEVC == false)
        #expect(snapshot.captureSystemAudio == false)
        #expect(snapshot.captureMicrophone == true)
        #expect(snapshot.microphoneDeviceID == "mic-123")
        #expect(snapshot.autoEnable720pHiDPIVirtualScreen == true)
    }

    @Test func `toggleRecording shortcut is global and suppressed in KeystrokeMonitor`() {
        let shortcut = ShortcutAction.toggleRecording.defaultShortcut
        #expect(ShortcutAction.toggleRecording.requiresModifier == true)
        let ignored = KeystrokeMonitor.isScreenScribbleShortcut(
            keyCode: UInt16(shortcut.keyCode),
            modifiers: [.command, .shift],
            isOverlayVisible: false,
            shortcuts: [.toggleRecording: shortcut]
        )
        #expect(ignored == true)
    }

    @Test func `AVAssetWriter encodes 10-bit HEVC Display P3 video with exact P3_D65 color tags`() async throws {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenScribble-P3-10bit-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let spec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 320, height: 180),
            frameRate: 60,
            codec: .hevc,
            colorProfile: .displayP3,
            quality: .high,
            use10BitHEVC: true
        )
        let writer = try RecordingAssetWriter(
            outputURL: tmpURL,
            fileFormat: .mp4,
            encodingSpec: spec,
            captureSystemAudio: false,
            captureMicrophone: false
        )
        try writer.start()

        for index in 0..<6 {
            let pb = try makeSyntheticPixelBuffer(
                width: spec.pixelSize.width,
                height: spec.pixelSize.height,
                pixelFormat: spec.capturePixelFormat
            )
            let pts = CMTime(value: CMTimeValue(index), timescale: 60)
            #expect(writer.appendPixelBuffer(pb, presentationTime: pts) == true)
        }

        let result = await writer.finish()
        let savedURL = try result.get()
        #expect(FileManager.default.fileExists(atPath: savedURL.path))

        let asset = AVURLAsset(url: savedURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(tracks.count == 1)
        let formatDescriptions = try await tracks[0].load(.formatDescriptions)
        #expect(!formatDescriptions.isEmpty)
        let desc = formatDescriptions[0]
        let primaries = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
        let transfer = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        let matrix = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String

        #expect(primaries == AVVideoColorPrimaries_P3_D65)
        #expect(transfer == AVVideoTransferFunction_ITU_R_709_2)
        #expect(matrix == AVVideoYCbCrMatrix_ITU_R_709_2)
    }

    @Test func `AVAssetWriter encodes H264 Rec709 video with exact ITU_R_709_2 color tags`() async throws {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenScribble-Rec709-H264-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let spec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 320, height: 180),
            frameRate: 30,
            codec: .h264,
            colorProfile: .rec709,
            quality: .standard,
            use10BitHEVC: false
        )
        let writer = try RecordingAssetWriter(
            outputURL: tmpURL,
            fileFormat: .mp4,
            encodingSpec: spec,
            captureSystemAudio: false,
            captureMicrophone: false
        )
        try writer.start()

        for index in 0..<6 {
            let pb = try makeSyntheticPixelBuffer(
                width: spec.pixelSize.width,
                height: spec.pixelSize.height,
                pixelFormat: spec.capturePixelFormat
            )
            let pts = CMTime(value: CMTimeValue(index), timescale: 30)
            #expect(writer.appendPixelBuffer(pb, presentationTime: pts) == true)
        }

        let result = await writer.finish()
        let savedURL = try result.get()
        #expect(FileManager.default.fileExists(atPath: savedURL.path))

        let asset = AVURLAsset(url: savedURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(tracks.count == 1)
        let formatDescriptions = try await tracks[0].load(.formatDescriptions)
        #expect(!formatDescriptions.isEmpty)
        let desc = formatDescriptions[0]
        let primaries = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
        let transfer = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        let matrix = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String

        #expect(primaries == AVVideoColorPrimaries_ITU_R_709_2)
        #expect(transfer == AVVideoTransferFunction_ITU_R_709_2)
        #expect(matrix == AVVideoYCbCrMatrix_ITU_R_709_2)
    }

    @Test @MainActor func `status bar menu populates SF Symbol icons on every non-separator menu item`() {
        let controller = AppController()
        let menuController = StatusBarMenuController(controller: controller)
        let menu = NSMenu()
        menuController.rebuildMenu(menu)

        #expect(!menu.items.isEmpty)

        func verifyIcons(in targetMenu: NSMenu) {
            for item in targetMenu.items where !item.isSeparatorItem {
                #expect(item.image != nil, "Missing icon on menu item: \(item.title)")
                if let sub = item.submenu {
                    verifyIcons(in: sub)
                }
            }
        }
        verifyIcons(in: menu)

        let titles = menu.items.map(\.title)
        #expect(titles.contains("Deactivate Tools") || titles.contains("Activate Tools"))
        #expect(titles.contains(where: { $0.hasPrefix("Annotations") }))
        #expect(titles.contains(where: { $0.hasPrefix("Screen Recording") }))
    }

    @Test @MainActor func `StatusBarMenuController does not retain cycle AppController`() {
        weak var weakController: AppController?
        weak var weakMenuController: StatusBarMenuController?
        do {
            let controller = AppController()
            let menuController = StatusBarMenuController(controller: controller)
            let menu = NSMenu()
            menuController.rebuildMenu(menu)
            weakController = controller
            weakMenuController = menuController
        }
        #expect(weakMenuController == nil)
        #expect(weakController == nil)
    }

    @Test func `RecordingAssetWriter concurrent finish without frames returns failure`() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-writer-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("empty.mov")
        let spec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 320, height: 180),
            frameRate: 30,
            codec: .h264,
            colorProfile: .rec709,
            quality: .standard,
            use10BitHEVC: false
        )
        let writer = try RecordingAssetWriter(
            outputURL: url,
            fileFormat: .mov,
            encodingSpec: spec,
            captureSystemAudio: false,
            captureMicrophone: false
        )
        try writer.start()
        async let r1 = writer.finish()
        async let r2 = writer.finish()
        let (first, second) = await (r1, r2)
        if case .success = first { Issue.record("Expected first finish() without frames to fail") }
        if case .success = second { Issue.record("Expected second concurrent finish() without frames to fail") }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func `isCompleteScreenFrame filters complete vs idle buffers without Swift bridging and RealTime settings apply`() throws {
        let pb = try makeSyntheticPixelBuffer(width: 64, height: 64, pixelFormat: kCVPixelFormatType_32BGRA)
        var fmt: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fmt) == noErr)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)

        func makeSample(status: SCFrameStatus?) throws -> CMSampleBuffer {
            var sb: CMSampleBuffer?
            let err = CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pb,
                formatDescription: fmt!,
                sampleTiming: &timing,
                sampleBufferOut: &sb
            )
            #expect(err == noErr)
            let sample = sb!
            if let status,
               let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
               CFArrayGetCount(arr) > 0,
               let raw = CFArrayGetValueAtIndex(arr, 0) {
                let dict = Unmanaged<CFMutableDictionary>.fromOpaque(raw).takeUnretainedValue()
                var val = status.rawValue
                let num = CFNumberCreate(kCFAllocatorDefault, .nsIntegerType, &val)
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(SCStreamFrameInfo.status.rawValue as CFString).toOpaque(),
                    Unmanaged.passUnretained(num!).toOpaque()
                )
            }
            return sample
        }

        #expect(RecordingAssetWriter.isCompleteScreenFrame(try makeSample(status: .complete)) == true)
        #expect(RecordingAssetWriter.isCompleteScreenFrame(try makeSample(status: .idle)) == false)
        #expect(RecordingAssetWriter.isCompleteScreenFrame(try makeSample(status: .blank)) == false)
        #expect(RecordingAssetWriter.isCompleteScreenFrame(try makeSample(status: nil)) == false)

        // Confirm ConstantQualityFactor + RealTime: true is accepted directly by AVAssetWriter for 10-bit HEVC.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-rt-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = try AVAssetWriter(outputURL: dir.appendingPathComponent("probe.mov"), fileType: .mov)
        let hevcSpec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 2560, height: 1440),
            frameRate: 60,
            codec: .hevc,
            colorProfile: .displayP3,
            quality: .high,
            use10BitHEVC: true
        )
        #expect(writer.canApply(outputSettings: hevcSpec.makeAVVideoOutputSettings(useConstantQuality: true), forMediaType: .video) == true)

        // Confirm Info.plist disables automatic camera reaction hand-gesture ML by default.
        let gestureDefault = Bundle.main.object(forInfoDictionaryKey: "NSCameraReactionEffectGesturesEnabledDefault") as? Bool
        #expect(gestureDefault == false)
    }

    @Test @MainActor func `microphone auto-boost and voice isolation default to enabled and persist`() {
        let suiteName = "com.screenscribble.tests.micaudio.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        #expect(state.recordingAutoBoostMicVolume == true)
        #expect(state.recordingMicrophoneVoiceIsolation == true)

        let defaultSnapshot = state.recordingConfigurationSnapshot()
        #expect(defaultSnapshot.autoBoostMicrophoneVolume == true)
        #expect(defaultSnapshot.enableMicrophoneVoiceIsolation == true)

        state.recordingAutoBoostMicVolume = false
        state.recordingMicrophoneVoiceIsolation = false

        let reloaded = SessionState(defaults: defaults)
        #expect(reloaded.recordingAutoBoostMicVolume == false)
        #expect(reloaded.recordingMicrophoneVoiceIsolation == false)
        let snapshot = reloaded.recordingConfigurationSnapshot()
        #expect(snapshot.autoBoostMicrophoneVolume == false)
        #expect(snapshot.enableMicrophoneVoiceIsolation == false)
        #expect(reloaded.hasUsedScreenRecording == false)
        reloaded.hasUsedScreenRecording = true
        let reloadedAgain = SessionState(defaults: defaults)
        #expect(reloadedAgain.hasUsedScreenRecording == true)
    }

    @Test func `ScreenRecordingManager formats TCC reset command safely and detects ad-hoc signing`() {
        #expect(
            ScreenRecordingManager.tccResetTerminalCommand(bundleID: "com.screenscribble.app")
                == "tccutil reset ScreenCapture com.screenscribble.app"
        )
        #expect(
            ScreenRecordingManager.tccResetTerminalCommand(bundleID: "com.example.bad id;rm")
                == "tccutil reset ScreenCapture 'com.example.bad id;rm'"
        )
        #expect(
            ScreenRecordingManager.tccResetTerminalCommand(bundleID: "")
                == "tccutil reset ScreenCapture ''"
        )
        // Debug test host is ad-hoc signed with CODE_SIGN_IDENTITY = "-"
        #expect(ScreenRecordingManager.isBundleAdHocSigned(at: Bundle.main.bundleURL) == true)
    }

    @Test func `MicrophoneInputVolumeController resolves default input and boosts volume without lowering`() {
        let defaultID = MicrophoneInputVolumeController.resolveInputDeviceID(uid: nil)
        let fallbackID = MicrophoneInputVolumeController.resolveInputDeviceID(uid: "non-existent-mic-uid-\(UUID().uuidString)")
        #expect(fallbackID == defaultID)

        // Safely verify boost-only behavior if the host has a settable software input volume, restoring immediately.
        guard defaultID != 0,
              let originalVolume = MicrophoneInputVolumeController.currentInputVolume(deviceID: defaultID) else {
            return
        }
        defer {
            _ = MicrophoneInputVolumeController.setInputVolume(deviceID: defaultID, volume: originalVolume)
        }

        if MicrophoneInputVolumeController.setInputVolume(deviceID: defaultID, volume: 0.35) {
            let result = MicrophoneInputVolumeController.ensureHighInputVolume(deviceUID: nil, targetVolume: 1.0)
            #expect(result.deviceID == defaultID)
            #expect(result.didAdjustVolume == true)
            #expect((result.appliedVolume ?? 0) >= 0.99)

            // Calling with a lower target must never lower an already-higher input volume.
            let noLower = MicrophoneInputVolumeController.ensureHighInputVolume(deviceUID: nil, targetVolume: 0.50)
            #expect(noLower.didAdjustVolume == false)
            #expect((noLower.appliedVolume ?? 0) >= 0.99)
        }
    }

    @Test func `MicrophoneVoiceIsolationProcessor attenuates non-voice tone, compensates PTS, and flushes tail`() throws {
        // 1. 48 kHz mono Float32 steady sine wave (non-voice)
        let processor = MicrophoneVoiceIsolationProcessor()
        let sampleRate = 48_000.0
        let framesPerChunk = 960
        var lastCompensatedPTS: CMTime = .invalid
        var steadyStatePeak: Float = 0

        for step in 0..<30 {
            let inputPTS = CMTime(value: CMTimeValue(step * framesPerChunk), timescale: 48_000)
            let sample = try makeMonoFloatAudioSampleBuffer(
                sampleRate: sampleRate,
                frameCount: framesPerChunk,
                presentationTime: inputPTS,
                generator: { i in sin(Float(step * framesPerChunk + i) * 0.04) * 0.25 }
            )
            let processed = processor.process(sample)
            #expect(CMSampleBufferGetNumSamples(processed) == framesPerChunk)
            let outPTS = CMSampleBufferGetPresentationTimeStamp(processed)
            if processor.latencySeconds > 0.01 {
                let delta = CMTimeGetSeconds(CMTimeSubtract(inputPTS, outPTS))
                #expect(abs(delta - processor.latencySeconds) < 0.002)
            }
            if lastCompensatedPTS.isValid {
                #expect(CMTimeCompare(outPTS, lastCompensatedPTS) > 0)
            }
            lastCompensatedPTS = outPTS
            if step >= 15 {
                steadyStatePeak = max(steadyStatePeak, maxAbsMonoFloat(in: processed))
            }
        }
        #expect(processor.latencySeconds > 0.01)
        #expect(steadyStatePeak < 0.05, "Expected AUSoundIsolation to heavily attenuate non-voice sine wave, got peak \(steadyStatePeak)")

        let tail = try #require(processor.flushTail())
        #expect(CMSampleBufferGetNumSamples(tail) > 0)
        #expect(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(tail), lastCompensatedPTS) > 0)

        // 2. 48 kHz interleaved stereo Int16 PCM converts and renders cleanly without failure
        let int16Processor = MicrophoneVoiceIsolationProcessor()
        let int16Sample = try makeInterleavedStereoInt16SampleBuffer(
            sampleRate: sampleRate,
            frameCount: framesPerChunk,
            presentationTime: CMTime(value: 0, timescale: 48_000)
        )
        let processedInt16 = int16Processor.process(int16Sample)
        #expect(CMSampleBufferGetNumSamples(processedInt16) == framesPerChunk)
        #expect(int16Processor.latencySeconds > 0.01)
    }

    @Test func `AVAssetWriter encodes video plus voice-isolated mono AAC microphone track`() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-mic-iso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("mic_isolated.mov")
        let spec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 320, height: 180),
            frameRate: 30,
            codec: .h264,
            colorProfile: .rec709,
            quality: .standard,
            use10BitHEVC: false
        )
        let writer = try RecordingAssetWriter(
            outputURL: url,
            fileFormat: .mov,
            encodingSpec: spec,
            captureSystemAudio: false,
            captureMicrophone: true,
            enableMicrophoneVoiceIsolation: true
        )
        try writer.start()

        // Interleave 12 video frames (0.4s @ 30fps) with 20 microphone packets (0.4s @ 48kHz, 960 frames each)
        // mirroring real-time SCStream delivery so AVAssetWriter's multi-track interleaver stays ready.
        var appendedVideoFrames = 0
        var micStep = 0
        for index in 0..<12 {
            let pb = try makeSyntheticPixelBuffer(width: 320, height: 180, pixelFormat: spec.capturePixelFormat)
            let videoPTS = CMTime(value: CMTimeValue(index), timescale: 30)
            if writer.appendPixelBuffer(pb, presentationTime: videoPTS) {
                appendedVideoFrames += 1
            }
            let targetMicStep = min(20, ((index + 1) * 20 + 11) / 12)
            while micStep < targetMicStep {
                let micPTS = CMTime(value: CMTimeValue(micStep * 960), timescale: 48_000)
                let micSample = try makeMonoFloatAudioSampleBuffer(
                    sampleRate: 48_000,
                    frameCount: 960,
                    presentationTime: micPTS,
                    generator: { i in sin(Float(micStep * 960 + i) * 0.05) * 0.2 }
                )
                writer.writerQueue.sync {
                    writer.appendStreamSampleBuffer(micSample, of: .microphone)
                }
                micStep += 1
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(appendedVideoFrames >= 6)

        let savedURL = try await writer.finish().get()
        let asset = AVURLAsset(url: savedURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 1)
        if let track = audioTracks.first {
            let descs = try await track.load(.formatDescriptions)
            #expect(!descs.isEmpty)
            if let firstDesc = descs.first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(firstDesc)?.pointee {
                #expect(asbd.mChannelsPerFrame == 1)
                #expect(Int(asbd.mSampleRate.rounded()) == 48_000)
            }
        }
    }

    @Test @MainActor func `recording status pill panel is transparent, non-activating, and excluded from capture`() {
        #expect(RecordingStatusPillEvent.started.message == "Recording Started")
        #expect(RecordingStatusPillEvent.stopped.message == "Recording Stopped")
        #expect(NSImage(systemSymbolName: RecordingStatusPillEvent.started.symbolName, accessibilityDescription: nil) != nil)
        #expect(NSImage(systemSymbolName: RecordingStatusPillEvent.stopped.symbolName, accessibilityDescription: nil) != nil)

        let hud = RecordingStatusHUDController(fadeInDuration: 0, holdDuration: 0.05, fadeOutDuration: 0)
        defer { hud.dismissImmediately() }

        let panel = hud.prepareWindowForCaptureExclusion()
        #expect(panel.sharingType == .none)
        #expect(panel.ignoresMouseEvents == true)
        #expect(panel.isOpaque == false)
        #expect(panel.backgroundColor == .clear)
        #expect(panel.hasShadow == false)
        #expect(panel.canBecomeKey == false)
        #expect(panel.canBecomeMain == false)
        #expect(panel.level.rawValue > CanvasPanel.floatingOverlayLevel.rawValue)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.stationary))
        #expect(panel.collectionBehavior.contains(.ignoresCycle))
        #expect(panel.windowNumber > 0)
        #expect(panel.isVisible == false)

        let windowID = CGWindowID(panel.windowNumber)
        #expect(hud.excludedWindowNumbers().contains(windowID))

        let suiteName = "com.screenscribble.tests.statuspill.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = SessionState(defaults: defaults, debouncePersistence: false)
        let windowManager = OverlayWindowManager(state: state)
        #expect(windowManager.recordingExcludedWindowNumbers().contains(windowID))
    }

    @Test func `recording status pill positions cleanly at top-center of display`() {
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let frame = RecordingStatusHUDController.pillPanelFrame(for: visible)
        #expect(frame.width == 340)
        #expect(frame.height == 68)
        #expect(frame.midX == visible.midX)
        #expect(frame.maxY == visible.maxY - 22)

        let narrow = NSRect(x: 100, y: 50, width: 300, height: 120)
        let clamped = RecordingStatusHUDController.pillPanelFrame(for: narrow)
        #expect(clamped.width == 268)
        #expect(clamped.minX >= narrow.minX)
        #expect(clamped.maxX <= narrow.maxX)
        #expect(clamped.minY >= narrow.minY)
    }

    @Test @MainActor func `recording status pill shows immediately on start and stop, handles rapid toggle, and fades out`() async {
        let hud = RecordingStatusHUDController(fadeInDuration: 0, holdDuration: 0.05, fadeOutDuration: 0)
        defer { hud.dismissImmediately() }

        hud.show(.started, targetDisplayID: nil)
        #expect(hud.isShowing == true)
        #expect(hud.currentEvent == .started)
        #expect(hud.panel?.sharingType == NSWindow.SharingType.none)
        #expect(hud.panel?.alphaValue == RecordingStatusHUDController.peakAlpha)
        #expect(RecordingStatusHUDController.peakAlpha < 1.0)

        // Rapid stop replaces start immediately without leaving stale state.
        hud.show(.stopped, targetDisplayID: nil)
        #expect(hud.isShowing == true)
        #expect(hud.currentEvent == .stopped)
        #expect(hud.panel?.alphaValue == RecordingStatusHUDController.peakAlpha)

        try? await Task.sleep(for: .milliseconds(120))
        #expect(hud.isShowing == false)
        #expect(hud.panel?.alphaValue == 0)
        #expect(hud.panel?.isVisible == false)
    }

    @Test @MainActor func `separate audio tracks preference defaults false, persists, and menu bar exposes Voice Isolation`() {
        let suiteName = "com.screenscribble.tests.separateAudio.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        #expect(state.recordingSeparateAudioTracks == false)
        #expect(state.recordingConfigurationSnapshot().separateAudioTracks == false)

        state.recordingSeparateAudioTracks = true
        let reloaded = SessionState(defaults: defaults)
        #expect(reloaded.recordingSeparateAudioTracks == true)
        #expect(reloaded.recordingConfigurationSnapshot().separateAudioTracks == true)

        // Verify SF Symbols used in Settings / Menu Bar resolve on macOS.
        #expect(NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: nil) != nil)
        #expect(NSImage(systemSymbolName: "person.wave.2", accessibilityDescription: nil) != nil)

        // Verify Menu Bar Screen Recording submenu exposes Voice Isolation toggle and tracks recordMicrophone state.
        let controller = AppController(state: state)
        let menuController = StatusBarMenuController(controller: controller)
        controller.state.recordMicrophone = false
        controller.state.recordingMicrophoneVoiceIsolation = true
        let menuWhenMicOff = NSMenu()
        menuController.rebuildMenu(menuWhenMicOff)
        let recItemOff = menuWhenMicOff.items.first(where: { $0.title.hasPrefix("Screen Recording") })
        let voiceIsoOff = recItemOff?.submenu?.items.first(where: { $0.title == "Voice Isolation" })
        #expect(voiceIsoOff != nil)
        #expect(voiceIsoOff?.isEnabled == false)
        #expect(voiceIsoOff?.state == NSControl.StateValue.on)

        controller.state.recordMicrophone = true
        let menuWhenMicOn = NSMenu()
        menuController.rebuildMenu(menuWhenMicOn)
        let recItemOn = menuWhenMicOn.items.first(where: { $0.title.hasPrefix("Screen Recording") })
        let voiceIsoOn = recItemOn?.submenu?.items.first(where: { $0.title == "Voice Isolation" })
        #expect(voiceIsoOn != nil)
        #expect(voiceIsoOn?.isEnabled == true)
        #expect(voiceIsoOn?.state == NSControl.StateValue.on)

        if let voiceIsoOn, let action = voiceIsoOn.action {
            NSApp.sendAction(action, to: voiceIsoOn.target, from: voiceIsoOn)
        }
        #expect(controller.state.recordingMicrophoneVoiceIsolation == false)
    }

    @Test func `RealtimeStereoAudioMixer aligns latency-shifted mic with system audio, resamples, soft-limits, and flushes`() throws {
        // 1. Soft limiter is bit-exact below 0.90 and smoothly bounds peaks below 1.0.
        #expect(RealtimeStereoAudioMixer.softLimit(0.42) == 0.42)
        #expect(RealtimeStereoAudioMixer.softLimit(-0.85) == -0.85)
        let limitedPos = RealtimeStereoAudioMixer.softLimit(1.8)
        let limitedNeg = RealtimeStereoAudioMixer.softLimit(-1.8)
        #expect(limitedPos > 0.90 && limitedPos < 1.0)
        #expect(limitedNeg < -0.90 && limitedNeg > -1.0)

        // 2. System audio arrives 100 ms ahead of latency-compensated mic (simulating AUSoundIsolation).
        let mixer = RealtimeStereoAudioMixer()
        let origin = CMTime(value: 48_000, timescale: 48_000) // t = 1.0s
        mixer.setOriginPTS(origin)

        var emitted: [CMSampleBuffer] = []
        // Feed 10 chunks (200 ms) of constant system audio L = +0.20, R = -0.10.
        for step in 0..<10 {
            let pts = CMTimeAdd(origin, CMTime(value: CMTimeValue(step * 960), timescale: 48_000))
            let sysBuf = try makeStereoInterleavedFloatSampleBuffer(
                sampleRate: 48_000,
                frameCount: 960,
                presentationTime: pts,
                left: { _ in 0.20 },
                right: { _ in -0.10 }
            )
            emitted.append(contentsOf: mixer.ingest(sysBuf, source: .system))
        }
        // Within 250 ms holdback window, mixer waits for mic rather than dropping mic audio.
        #expect(emitted.isEmpty)

        // Now feed 10 chunks (200 ms) of 16 kHz mono mic (+0.30) aligned at the SAME origin timeline (arriving late).
        for step in 0..<10 {
            let pts = CMTimeAdd(origin, CMTime(value: CMTimeValue(step * 960), timescale: 48_000))
            let micBuf = try makeMonoFloatAudioSampleBuffer(
                sampleRate: 16_000,
                frameCount: 320, // 20 ms @ 16 kHz -> resamples to 960 frames @ 48 kHz
                presentationTime: pts,
                generator: { _ in 0.30 }
            )
            emitted.append(contentsOf: mixer.ingest(micBuf, source: .microphone))
        }
        emitted.append(contentsOf: mixer.flushRemaining())

        let totalFrames = emitted.reduce(0) { $0 + CMSampleBufferGetNumSamples($1) }
        #expect(totalFrames == 9_600)

        // Check mixed values: Left = 0.20 + 0.30 = 0.50, Right = -0.10 + 0.30 = 0.20.
        let firstChunk = try #require(emitted.first)
        let firstSamples = readInterleavedStereoFloats(in: firstChunk)
        #expect(firstSamples.count == 960 * 2)
        #expect(abs(firstSamples[20] - 0.50) < 0.01)
        #expect(abs(firstSamples[21] - 0.20) < 0.01)

        // 3. Stall-safety: if only one stream delivers > 250 ms, mixer emits rather than stalling forever.
        let soloMixer = RealtimeStereoAudioMixer()
        soloMixer.setOriginPTS(origin)
        var soloEmitted: [CMSampleBuffer] = []
        for step in 0..<20 { // 400 ms of mic-only while system audio never arrives
            let pts = CMTimeAdd(origin, CMTime(value: CMTimeValue(step * 960), timescale: 48_000))
            let micBuf = try makeMonoFloatAudioSampleBuffer(
                sampleRate: 48_000,
                frameCount: 960,
                presentationTime: pts,
                generator: { _ in 0.25 }
            )
            soloEmitted.append(contentsOf: soloMixer.ingest(micBuf, source: .microphone))
        }
        #expect(!soloEmitted.isEmpty)
        soloEmitted.append(contentsOf: soloMixer.flushRemaining())
        #expect(soloEmitted.reduce(0) { $0 + CMSampleBufferGetNumSamples($1) } == 19_200)
    }

    @Test func `AVAssetWriter mixes silent system audio and audible mic into one playable stereo MP4 audio track`() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-mixed-mp4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("mixed_audio.mp4")
        let spec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 320, height: 180),
            frameRate: 30,
            codec: .h264,
            colorProfile: .rec709,
            quality: .standard,
            use10BitHEVC: false
        )
        let writer = try RecordingAssetWriter(
            outputURL: url,
            fileFormat: .mp4,
            encodingSpec: spec,
            captureSystemAudio: true,
            captureMicrophone: true,
            enableMicrophoneVoiceIsolation: false,
            separateAudioTracks: false
        )
        try writer.start()

        // Interleave 15 video frames (0.5s @ 30fps), silent system audio, and audible 440Hz mic audio.
        var audioStep = 0
        for index in 0..<15 {
            let pb = try makeSyntheticPixelBuffer(width: 320, height: 180, pixelFormat: spec.capturePixelFormat)
            let videoPTS = CMTime(value: CMTimeValue(index), timescale: 30)
            _ = writer.appendPixelBuffer(pb, presentationTime: videoPTS)

            let targetAudioStep = min(25, ((index + 1) * 25 + 14) / 15)
            while audioStep < targetAudioStep {
                let pts = CMTime(value: CMTimeValue(audioStep * 960), timescale: 48_000)
                let silentSystem = try makeStereoInterleavedFloatSampleBuffer(
                    sampleRate: 48_000,
                    frameCount: 960,
                    presentationTime: pts,
                    left: { _ in 0 },
                    right: { _ in 0 }
                )
                let audibleMic = try makeMonoFloatAudioSampleBuffer(
                    sampleRate: 48_000,
                    frameCount: 960,
                    presentationTime: pts,
                    generator: { i in sin(Float(audioStep * 960 + i) * 2.0 * .pi * 440.0 / 48_000.0) * 0.45 }
                )
                writer.writerQueue.sync {
                    writer.appendStreamSampleBuffer(silentSystem, of: .audio)
                    writer.appendStreamSampleBuffer(audibleMic, of: .microphone)
                }
                audioStep += 1
            }
            try await Task.sleep(for: .milliseconds(8))
        }

        let savedURL = try await writer.finish().get()
        let asset = AVURLAsset(url: savedURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        // Universal VLC / browser / QuickTime compatibility: exactly ONE stereo AAC audio track.
        #expect(audioTracks.count == 1)

        let track = try #require(audioTracks.first)
        let descs = try await track.load(.formatDescriptions)
        let firstDesc = try #require(descs.first)
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(firstDesc)?.pointee)
        #expect(asbd.mChannelsPerFrame == 2)
        #expect(Int(asbd.mSampleRate.rounded()) == 48_000)

        // Decode Track 1 back to PCM and verify the audible mic signal survived into Track 1.
        let peakAmplitude = try decodeMaxAbsAudioAmplitude(asset: asset, track: track)
        #expect(peakAmplitude > 0.20, "Expected audible mixed microphone signal on Track 1, got peak \(peakAmplitude)")
    }

    @Test func `AVAssetWriter preserves two separate audio tracks when separateAudioTracks is enabled`() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-sep-mp4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("separate_audio.mp4")
        let spec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 320, height: 180),
            frameRate: 30,
            codec: .h264,
            colorProfile: .rec709,
            quality: .standard,
            use10BitHEVC: false
        )
        let writer = try RecordingAssetWriter(
            outputURL: url,
            fileFormat: .mp4,
            encodingSpec: spec,
            captureSystemAudio: true,
            captureMicrophone: true,
            enableMicrophoneVoiceIsolation: false,
            separateAudioTracks: true
        )
        try writer.start()

        var audioStep = 0
        for index in 0..<10 {
            let pb = try makeSyntheticPixelBuffer(width: 320, height: 180, pixelFormat: spec.capturePixelFormat)
            _ = writer.appendPixelBuffer(pb, presentationTime: CMTime(value: CMTimeValue(index), timescale: 30))

            let targetAudioStep = min(16, ((index + 1) * 16 + 9) / 10)
            while audioStep < targetAudioStep {
                let pts = CMTime(value: CMTimeValue(audioStep * 960), timescale: 48_000)
                let sys = try makeStereoInterleavedFloatSampleBuffer(
                    sampleRate: 48_000, frameCount: 960, presentationTime: pts,
                    left: { _ in 0.05 }, right: { _ in 0.05 }
                )
                let mic = try makeMonoFloatAudioSampleBuffer(
                    sampleRate: 48_000, frameCount: 960, presentationTime: pts,
                    generator: { _ in 0.15 }
                )
                writer.writerQueue.sync {
                    writer.appendStreamSampleBuffer(sys, of: .audio)
                    writer.appendStreamSampleBuffer(mic, of: .microphone)
                }
                audioStep += 1
            }
            try await Task.sleep(for: .milliseconds(8))
        }

        let savedURL = try await writer.finish().get()
        let asset = AVURLAsset(url: savedURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 2)
    }

    private func makeStereoInterleavedFloatSampleBuffer(
        sampleRate: Double,
        frameCount: Int,
        presentationTime: CMTime,
        left: (Int) -> Float,
        right: (Int) -> Float
    ) throws -> CMSampleBuffer {
        var samples = [Float](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            samples[i * 2] = left(i)
            samples[i * 2 + 1] = right(i)
        }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var fmtDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &fmtDesc
        )
        guard fmtStatus == noErr, let fmtDesc else { throw NSError(domain: "ScreenRecordingTests", code: Int(fmtStatus)) }

        let byteCount = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        let bStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard bStatus == kCMBlockBufferNoErr, let block else { throw NSError(domain: "ScreenRecordingTests", code: Int(bStatus)) }
        _ = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
        }
        var sample: CMSampleBuffer?
        let sStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmtDesc,
            sampleCount: frameCount, presentationTimeStamp: presentationTime,
            packetDescriptions: nil, sampleBufferOut: &sample
        )
        guard sStatus == noErr, let sample else { throw NSError(domain: "ScreenRecordingTests", code: Int(sStatus)) }
        return sample
    }

    private func readInterleavedStereoFloats(in sampleBuffer: CMSampleBuffer) -> [Float] {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return [] }
        var length = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let ptr else {
            return []
        }
        let count = length / MemoryLayout<Float>.size
        return ptr.withMemoryRebound(to: Float.self, capacity: count) { Array(UnsafeBufferPointer(start: $0, count: count)) }
    }

    private func decodeMaxAbsAudioAmplitude(asset: AVURLAsset, track: AVAssetTrack) throws -> Float {
        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "ScreenRecordingTests", code: -1)
        }
        var peak: Float = 0
        while let sample = output.copyNextSampleBuffer() {
            peak = max(peak, maxAbsMonoFloat(in: sample))
        }
        return peak
    }

    private func makeMonoFloatAudioSampleBuffer(
        sampleRate: Double,
        frameCount: Int,
        presentationTime: CMTime,
        generator: (Int) -> Float
    ) throws -> CMSampleBuffer {
        var samples = [Float](repeating: 0, count: frameCount)
        for i in 0..<frameCount { samples[i] = generator(i) }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var fmtDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &fmtDesc
        )
        guard fmtStatus == noErr, let fmtDesc else { throw NSError(domain: "ScreenRecordingTests", code: Int(fmtStatus)) }

        let byteCount = frameCount * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        let bStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard bStatus == kCMBlockBufferNoErr, let block else { throw NSError(domain: "ScreenRecordingTests", code: Int(bStatus)) }
        _ = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
        }
        var sample: CMSampleBuffer?
        let sStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmtDesc,
            sampleCount: frameCount, presentationTimeStamp: presentationTime,
            packetDescriptions: nil, sampleBufferOut: &sample
        )
        guard sStatus == noErr, let sample else { throw NSError(domain: "ScreenRecordingTests", code: Int(sStatus)) }
        return sample
    }

    private func makeInterleavedStereoInt16SampleBuffer(
        sampleRate: Double,
        frameCount: Int,
        presentationTime: CMTime
    ) throws -> CMSampleBuffer {
        var samples = [Int16](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            let v = Int16(sin(Float(i) * 0.04) * 4000)
            samples[i * 2] = v
            samples[i * 2 + 1] = v
        }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var fmtDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &fmtDesc
        )
        guard fmtStatus == noErr, let fmtDesc else { throw NSError(domain: "ScreenRecordingTests", code: Int(fmtStatus)) }

        let byteCount = samples.count * MemoryLayout<Int16>.size
        var block: CMBlockBuffer?
        let bStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard bStatus == kCMBlockBufferNoErr, let block else { throw NSError(domain: "ScreenRecordingTests", code: Int(bStatus)) }
        _ = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
        }
        var sample: CMSampleBuffer?
        let sStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmtDesc,
            sampleCount: frameCount, presentationTimeStamp: presentationTime,
            packetDescriptions: nil, sampleBufferOut: &sample
        )
        guard sStatus == noErr, let sample else { throw NSError(domain: "ScreenRecordingTests", code: Int(sStatus)) }
        return sample
    }

    private func maxAbsMonoFloat(in sampleBuffer: CMSampleBuffer) -> Float {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return 0 }
        var length = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let ptr else {
            return 0
        }
        let count = length / MemoryLayout<Float>.size
        return ptr.withMemoryRebound(to: Float.self, capacity: count) { fPtr in
            var peak: Float = 0
            for i in 0..<count { peak = max(peak, abs(fPtr[i])) }
            return peak
        }
    }

    private func makeSyntheticPixelBuffer(width: Int, height: Int, pixelFormat: OSType) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            pixelFormat,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else {
            throw NSError(domain: "ScreenRecordingTests", code: Int(status))
        }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            memset(base, 0x40, CVPixelBufferGetBytesPerRow(pb) * height)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }
}
