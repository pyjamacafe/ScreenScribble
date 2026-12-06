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
