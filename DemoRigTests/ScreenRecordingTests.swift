import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import ScreenCaptureKit
import Testing
import VideoToolbox
@testable import DemoRig

private final class MockMicrophoneVolumeBackend: MicrophoneVolumeBackend {
    struct State {
        var uidToDevice: [String: AudioDeviceID] = [:]
        var defaultDeviceID: AudioDeviceID = 42
        var channelsByDevice: [AudioDeviceID: UInt32] = [42: 2]
        var mutes: [AudioDeviceID: [AudioObjectPropertyElement: Bool]] = [:]
        var settableMutes: [AudioDeviceID: Set<AudioObjectPropertyElement>] = [:]
        var volumes: [AudioDeviceID: [AudioObjectPropertySelector: [AudioObjectPropertyElement: Float32]]] = [:]
        var settableVolumes: [AudioDeviceID: [AudioObjectPropertySelector: Set<AudioObjectPropertyElement>]] = [:]
    }

    let lock: OSAllocatedUnfairLock<State>

    init(_ configure: (inout State) -> Void = { _ in }) {
        var initial = State()
        configure(&initial)
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    func translateUIDToDevice(_ uid: String) -> AudioDeviceID? {
        lock.withLock { $0.uidToDevice[uid] }
    }

    func defaultInputDeviceID() -> AudioDeviceID {
        lock.withLock { $0.defaultDeviceID }
    }

    func inputChannelCount(deviceID: AudioDeviceID) -> UInt32 {
        lock.withLock { $0.channelsByDevice[deviceID] ?? 0 }
    }

    func readMute(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool? {
        lock.withLock { $0.mutes[deviceID]?[element] }
    }

    func writeMute(deviceID: AudioDeviceID, element: AudioObjectPropertyElement, muted: Bool) -> Bool {
        lock.withLock { state in
            guard state.settableMutes[deviceID]?.contains(element) == true else { return false }
            state.mutes[deviceID, default: [:]][element] = muted
            return true
        }
    }

    func readVolumeScalar(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement
    ) -> Float32? {
        lock.withLock { $0.volumes[deviceID]?[selector]?[element] }
    }

    func writeVolumeScalar(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement,
        value: Float32
    ) -> Bool {
        lock.withLock { state in
            guard state.settableVolumes[deviceID]?[selector]?.contains(element) == true else { return false }
            state.volumes[deviceID, default: [:]][selector, default: [:]][element] = value
            return true
        }
    }
}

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
        let dir = URL(fileURLWithPath: "/tmp/DemoRigRecordings", isDirectory: true)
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
        #expect(first.lastPathComponent == "DemoRig-2026-12-03-23-45-10.mp4")

        let second = RecordingFileNaming.makeOutputURL(
            directory: dir,
            format: .mov,
            date: date,
            fileExists: { url in
                url.lastPathComponent == "DemoRig-2026-12-03-23-45-10.mov"
            }
        )
        #expect(second.lastPathComponent == "DemoRig-2026-12-03-23-45-10-2.mov")
    }

    @Test func `elapsed time formatting handles minutes and hours`() {
        #expect(RecordingFileNaming.formatElapsedTime(0) == "00:00")
        #expect(RecordingFileNaming.formatElapsedTime(65.9) == "01:05")
        #expect(RecordingFileNaming.formatElapsedTime(3661) == "1:01:01")
    }

    @Test @MainActor func `recording preferences persist in SessionState and build snapshot`() {
        let suiteName = "com.demorig.tests.recording.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        #expect(state.resolvedRecordingSaveDirectoryURL.path.hasSuffix("/Movies/DemoRig/screen recordings"))
        #expect(state.resolvedWhiteboardSaveDirectoryURL.path.hasSuffix("/Movies/DemoRig/whiteboards"))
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
        let ignored = KeystrokeMonitor.isDemoRigShortcut(
            keyCode: UInt16(shortcut.keyCode),
            modifiers: [.command, .shift],
            isOverlayVisible: false,
            shortcuts: [.toggleRecording: shortcut]
        )
        #expect(ignored == true)
    }

    @Test func `AVAssetWriter encodes 10-bit HEVC Display P3 video with exact P3_D65 color tags`() async throws {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DemoRig-P3-10bit-\(UUID().uuidString).mp4")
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
            .appendingPathComponent("DemoRig-Rec709-H264-\(UUID().uuidString).mp4")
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
        let suiteName = "com.demorig.tests.statusbar.icons.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults, debouncePersistence: false)
        let controller = AppController(state: state)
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
        let suiteName = "com.demorig.tests.statusbar.retain.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        weak var weakController: AppController?
        weak var weakMenuController: StatusBarMenuController?
        do {
            let state = SessionState(defaults: defaults, debouncePersistence: false)
            let controller = AppController(state: state)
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
        let suiteName = "com.demorig.tests.micaudio.\(UUID().uuidString)"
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
            ScreenRecordingManager.tccResetTerminalCommand(bundleID: "com.demorig.app")
                == "tccutil reset ScreenCapture com.demorig.app"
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

    @Test func `MicrophoneInputVolumeController resolves default input, unmutes all channels, and boosts volume without touching live hardware`() {
        let mainElem = kAudioObjectPropertyElementMain
        let virtualSel = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
        let scalarSel = kAudioDevicePropertyVolumeScalar

        let backend = MockMicrophoneVolumeBackend { st in
            st.defaultDeviceID = 42
            st.uidToDevice = ["usb-studio-mic": 99]
            st.channelsByDevice = [42: 2, 99: 2]
            // Both master (elementMain = 0) AND per-channel mutes (1, 2) are active (L8.6 regression).
            st.mutes[42] = [mainElem: true, 1: true, 2: true]
            st.settableMutes[42] = [mainElem, 1, 2]
            st.volumes[42] = [virtualSel: [mainElem: 0.35]]
            st.settableVolumes[42] = [virtualSel: [mainElem]]

            // Device 99 exposes only per-channel scalar volume controls.
            st.volumes[99] = [scalarSel: [1: 0.40, 2: 0.95]]
            st.settableVolumes[99] = [scalarSel: [1, 2]]
        }

        let defaultID = MicrophoneInputVolumeController.resolveInputDeviceID(uid: nil, backend: backend)
        let fallbackID = MicrophoneInputVolumeController.resolveInputDeviceID(uid: "non-existent-mic-uid", backend: backend)
        let translatedID = MicrophoneInputVolumeController.resolveInputDeviceID(uid: "usb-studio-mic", backend: backend)
        #expect(defaultID == 42)
        #expect(fallbackID == 42)
        #expect(translatedID == 99)

        let result = MicrophoneInputVolumeController.ensureHighInputVolume(
            deviceUID: nil,
            targetVolume: 1.0,
            backend: backend
        )
        #expect(result.deviceID == 42)
        #expect(result.previousVolume == 0.35)
        #expect(result.didAdjustVolume == true)
        #expect(result.unmuted == true)
        #expect((result.appliedVolume ?? 0) >= 0.99)

        // Verify BOTH master mute AND per-channel mutes were cleared (L8.6: no early return after elementMain).
        #expect(backend.readMute(deviceID: 42, element: mainElem) == false)
        #expect(backend.readMute(deviceID: 42, element: 1) == false)
        #expect(backend.readMute(deviceID: 42, element: 2) == false)

        // Calling with a lower target must never lower an already-higher input volume.
        let noLower = MicrophoneInputVolumeController.ensureHighInputVolume(
            deviceUID: nil,
            targetVolume: 0.50,
            backend: backend
        )
        #expect(noLower.didAdjustVolume == false)
        #expect((noLower.appliedVolume ?? 0) >= 0.99)

        // Verify per-channel fallback boosts only channels below target without lowering higher channels.
        let perChannel = MicrophoneInputVolumeController.ensureHighInputVolume(
            deviceUID: "usb-studio-mic",
            targetVolume: 0.90,
            backend: backend
        )
        #expect(perChannel.deviceID == 99)
        #expect(perChannel.didAdjustVolume == true)
        #expect(backend.readVolumeScalar(deviceID: 99, selector: scalarSel, element: 1) == 0.90)
        #expect(backend.readVolumeScalar(deviceID: 99, selector: scalarSel, element: 2) == 0.95)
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

        let suiteName = "com.demorig.tests.statuspill.\(UUID().uuidString)"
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

        // Await fade-out deterministically across parallel @MainActor Swift Testing load.
        for _ in 0..<140 where hud.isShowing {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(hud.isShowing == false)
        #expect(hud.panel?.alphaValue == 0)
        #expect(hud.panel?.isVisible == false)
    }

    @Test @MainActor func `separate audio tracks preference defaults false, persists, and menu bar exposes Voice Isolation`() {
        let suiteName = "com.demorig.tests.separateAudio.\(UUID().uuidString)"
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

        // 3. Stall-safety: if only one stream delivers > 600 ms, mixer emits rather than stalling forever.
        let soloMixer = RealtimeStereoAudioMixer()
        soloMixer.setOriginPTS(origin)
        var soloEmitted: [CMSampleBuffer] = []
        for step in 0..<40 { // 800 ms of mic-only while system audio never arrives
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
        #expect(soloEmitted.reduce(0) { $0 + CMSampleBufferGetNumSamples($1) } == 38_400)

        // 4. Late-stream skew rescue: if mic lags System Audio by 800 ms (> 600 ms holdback),
        //    mixer rescues mic onto the live output timeline instead of dropping all future mic audio.
        let skewMixer = RealtimeStereoAudioMixer()
        skewMixer.setOriginPTS(origin)
        var skewEmitted: [CMSampleBuffer] = []
        for step in 0..<45 { // 900 ms of silent system audio advances nextEmitSampleIndex past 0
            let pts = CMTimeAdd(origin, CMTime(value: CMTimeValue(step * 960), timescale: 48_000))
            let sysBuf = try makeStereoNonInterleavedFloatSampleBuffer(
                sampleRate: 48_000, frameCount: 960, presentationTime: pts,
                left: { _ in 0 }, right: { _ in 0 }
            )
            skewEmitted.append(contentsOf: skewMixer.ingest(sysBuf, source: .system))
        }
        #expect(!skewEmitted.isEmpty)

        // Now deliver 10 chunks of audible mic whose PTS starts way back at t = 0 (already behind nextEmitSampleIndex).
        for step in 0..<10 {
            let pts = CMTimeAdd(origin, CMTime(value: CMTimeValue(step * 960), timescale: 48_000))
            let lateMic = try makeMonoFloatAudioSampleBuffer(
                sampleRate: 48_000, frameCount: 960, presentationTime: pts,
                generator: { _ in 0.35 }
            )
            skewEmitted.append(contentsOf: skewMixer.ingest(lateMic, source: .microphone))
        }
        skewEmitted.append(contentsOf: skewMixer.flushRemaining())
        #expect(skewMixer.micSkewRescues >= 1)
        #expect(skewMixer.peakOutputAmplitude > 0.30)
    }

    @Test func `LinearPCMExtractor decodes 24-bit packed, 24-in-32, big-endian fallback, and feeds mixed MP4`() async throws {
        let extractor = LinearPCMExtractor()
        var left: [Float] = []
        var right: [Float] = []
        var mono: [Float] = []

        // 1. Packed 24-bit signed little-endian stereo (typical Hollyland / RØDE USB wireless microphone format).
        let int24Packed = try makeInterleavedInt24PackedSampleBuffer(
            sampleRate: 48_000,
            channels: 2,
            frameCount: 480,
            presentationTime: .zero,
            generator: { _, ch in ch == 0 ? 0.50 : -0.25 }
        )
        let asbd24 = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(int24Packed)!)?.pointee)
        #expect(extractor.extractStereo(from: int24Packed, asbd: asbd24, frameCount: 480, left: &left, right: &right) == true)
        #expect(abs(left[10] - 0.50) < 0.002)
        #expect(abs(right[10] - (-0.25)) < 0.002)
        #expect(extractor.extractMono(from: int24Packed, asbd: asbd24, frameCount: 480, into: &mono) == true)
        #expect(abs(mono[10] - 0.125) < 0.002)

        // 2. 24-bit signed integer stored high-aligned inside 32-bit words.
        let int24In32 = try makeInterleavedInt24In32SampleBuffer(
            sampleRate: 48_000,
            channels: 1,
            frameCount: 480,
            alignedHigh: true,
            presentationTime: .zero,
            generator: { _ in 0.40 }
        )
        let asbd24In32 = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(int24In32)!)?.pointee)
        #expect(extractor.extractStereo(from: int24In32, asbd: asbd24In32, frameCount: 480, left: &left, right: &right) == true)
        #expect(abs(left[10] - 0.40) < 0.002)
        #expect(abs(right[10] - 0.40) < 0.002)

        // 3. Big-endian Int16 exercises the CoreAudio AudioConverter fallback path.
        let bigEndianInt16 = try makeBigEndianMonoInt16SampleBuffer(
            sampleRate: 48_000,
            frameCount: 480,
            presentationTime: .zero,
            value: 0.30
        )
        let asbdBE = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(bigEndianInt16)!)?.pointee)
        #expect(extractor.extractStereo(from: bigEndianInt16, asbd: asbdBE, frameCount: 480, left: &left, right: &right) == true)
        #expect(abs(left[10] - 0.30) < 0.005)
        #expect(abs(right[10] - 0.30) < 0.005)

        // 4. End-to-end 10-bit HEVC MP4 with real host-clock nanosecond PTS, non-interleaved silent
        //    48 kHz system audio, and audible 24-bit packed USB microphone audio -> audible Track 1!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-24bit-mp4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("usb24_mixed.mp4")
        let spec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 320, height: 180),
            frameRate: 30,
            codec: .hevc,
            colorProfile: .displayP3,
            quality: .standard,
            use10BitHEVC: true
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

        let baseHostPTS = CMClockGetTime(CMClockGetHostTimeClock())
        var audioStep = 0
        for index in 0..<15 {
            let pb = try makeSyntheticPixelBuffer(width: 320, height: 180, pixelFormat: spec.capturePixelFormat)
            let videoPTS = CMTimeAdd(baseHostPTS, CMTime(value: CMTimeValue(index), timescale: 30))
            _ = writer.appendPixelBuffer(pb, presentationTime: videoPTS)

            let targetAudioStep = min(25, ((index + 1) * 25 + 14) / 15)
            while audioStep < targetAudioStep {
                let pts = CMTimeAdd(baseHostPTS, CMTime(value: CMTimeValue(audioStep * 960), timescale: 48_000))
                let silentSys = try makeStereoNonInterleavedFloatSampleBuffer(
                    sampleRate: 48_000, frameCount: 960, presentationTime: pts,
                    left: { _ in 0 }, right: { _ in 0 }
                )
                let usb24Mic = try makeInterleavedInt24PackedSampleBuffer(
                    sampleRate: 48_000, channels: 2, frameCount: 960, presentationTime: pts,
                    generator: { i, _ in sin(Float(audioStep * 960 + i) * 2.0 * .pi * 440.0 / 48_000.0) * 0.45 }
                )
                writer.writerQueue.sync {
                    writer.appendStreamSampleBuffer(silentSys, of: .audio)
                    writer.appendStreamSampleBuffer(usb24Mic, of: .microphone)
                }
                audioStep += 1
            }
            try await Task.sleep(for: .milliseconds(8))
        }

        let savedURL = try await writer.finish().get()
        let asset = AVURLAsset(url: savedURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 1)
        let track = try #require(audioTracks.first)
        let peakAmplitude = try await decodeMaxAbsAudioAmplitude(asset: asset, track: track)
        #expect(peakAmplitude > 0.20, "Expected audible 24-bit USB mic signal on mixed MP4 Track 1, got peak \(peakAmplitude)")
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
        let peakAmplitude = try await decodeMaxAbsAudioAmplitude(asset: asset, track: track)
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

    @Test func `RealtimeStereoAudioMixer ring buffer wrap-around past 262144 frames zeroes stale audio and handles overflow jumps`() throws {
        let mixer = RealtimeStereoAudioMixer()
        let origin = CMTime(value: 0, timescale: 48_000)
        mixer.setOriginPTS(origin)

        let chunkFrames = RealtimeStereoAudioMixer.emitChunkFrames // 960
        let loudChunks = 290 // 290 * 960 = 278,400 frames (> 262,144 ringCapacity)
        var emitted: [CMSampleBuffer] = []

        for step in 0..<loudChunks {
            let pts = CMTime(value: CMTimeValue(step * chunkFrames), timescale: 48_000)
            let sysBuf = try makeStereoInterleavedFloatSampleBuffer(
                sampleRate: 48_000,
                frameCount: chunkFrames,
                presentationTime: pts,
                left: { _ in 0.40 },
                right: { _ in -0.35 }
            )
            let micBuf = try makeMonoFloatAudioSampleBuffer(
                sampleRate: 48_000,
                frameCount: chunkFrames,
                presentationTime: pts,
                generator: { _ in 0.25 }
            )
            mixer.ingest(sysBuf, source: .system) { emitted.append($0) }
            mixer.ingest(micBuf, source: .microphone) { emitted.append($0) }
        }

        // Now switch both sources to pure silence well past one full ring wrap-around.
        let silentChunks = 16
        for offset in 0..<silentChunks {
            let step = loudChunks + offset
            let pts = CMTime(value: CMTimeValue(step * chunkFrames), timescale: 48_000)
            let silentSys = try makeStereoInterleavedFloatSampleBuffer(
                sampleRate: 48_000,
                frameCount: chunkFrames,
                presentationTime: pts,
                left: { _ in 0 },
                right: { _ in 0 }
            )
            let silentMic = try makeMonoFloatAudioSampleBuffer(
                sampleRate: 48_000,
                frameCount: chunkFrames,
                presentationTime: pts,
                generator: { _ in 0 }
            )
            mixer.ingest(silentSys, source: .system) { emitted.append($0) }
            mixer.ingest(silentMic, source: .microphone) { emitted.append($0) }
        }
        mixer.flushRemaining { emitted.append($0) }

        #expect(emitted.count == loudChunks + silentChunks)
        // Every emitted sample in the final silent chunks must be exact 0.0 (no stale ring wrap-around leakage).
        for silentBuf in emitted.suffix(silentChunks) {
            let samples = readInterleavedStereoFloats(in: silentBuf)
            #expect(samples.count == chunkFrames * 2)
            #expect(samples.allSatisfy { $0 == 0 })
        }

        // Also verify extreme timeline jump (> 4s maxAccumulatorFrames) zeroes skipped slots before wrapping.
        let jumpMixer = RealtimeStereoAudioMixer()
        jumpMixer.setOriginPTS(origin)
        var jumpEmitted: [CMSampleBuffer] = []
        let loudEarly = try makeMonoFloatAudioSampleBuffer(
            sampleRate: 48_000,
            frameCount: chunkFrames,
            presentationTime: origin,
            generator: { _ in 0.5 }
        )
        jumpMixer.ingest(loudEarly, source: .microphone) { jumpEmitted.append($0) }

        let jumpPTS = CMTime(value: CMTimeValue(RealtimeStereoAudioMixer.ringCapacity + chunkFrames), timescale: 48_000)
        let silentAfterJump = try makeMonoFloatAudioSampleBuffer(
            sampleRate: 48_000,
            frameCount: chunkFrames,
            presentationTime: jumpPTS,
            generator: { _ in 0 }
        )
        jumpMixer.ingest(silentAfterJump, source: .microphone) { jumpEmitted.append($0) }
        jumpMixer.flushRemaining { jumpEmitted.append($0) }

        let lastJumpBuf = try #require(jumpEmitted.last)
        let jumpSamples = readInterleavedStereoFloats(in: lastJumpBuf)
        #expect(jumpSamples.allSatisfy { $0 == 0 })
    }

    @Test func `direct VoiceIsolation processToMonoBuffer feeds RealtimeStereoAudioMixer ingestMonoFloat and mixed MP4`() async throws {
        let processor = MicrophoneVoiceIsolationProcessor()
        let mixer = RealtimeStereoAudioMixer()
        let origin = CMTime(value: 48_000, timescale: 48_000)
        mixer.setOriginPTS(origin)

        let sampleRate: Double = 48_000
        let framesPerChunk = 960
        var directEmitted: [CMSampleBuffer] = []
        var directCallbackCount = 0

        for step in 0..<15 {
            // Start 120 ms past origin so latency-compensated (~92 ms) PTS stays >= origin for all chunks.
            let pts = CMTimeAdd(origin, CMTime(value: CMTimeValue(5_760 + step * framesPerChunk), timescale: 48_000))
            let sysBuf = try makeStereoInterleavedFloatSampleBuffer(
                sampleRate: sampleRate,
                frameCount: framesPerChunk,
                presentationTime: pts,
                left: { _ in 0 },
                right: { _ in 0 }
            )
            mixer.ingest(sysBuf, source: .system) { directEmitted.append($0) }

            let micBuf = try makeMonoFloatAudioSampleBuffer(
                sampleRate: sampleRate,
                frameCount: framesPerChunk,
                presentationTime: pts,
                generator: { i in
                    let t = Float(step * framesPerChunk + i) / Float(sampleRate)
                    return sin(2.0 * .pi * 220.0 * t) * 0.35
                }
            )
            let ok = processor.processToMonoBuffer(micBuf) { monoSamples, rate, compensatedPTS in
                directCallbackCount += 1
                #expect(monoSamples.count == framesPerChunk)
                #expect(rate == sampleRate)
                #expect(CMTimeCompare(compensatedPTS, pts) <= 0)
                mixer.ingestMonoFloat(monoSamples, sampleRate: rate, presentationTime: compensatedPTS, source: .microphone) {
                    directEmitted.append($0)
                }
            }
            #expect(ok == true)
        }

        let flushedTail = processor.flushTailToMonoBuffer { monoSamples, rate, tailPTS in
            #expect(monoSamples.count > 0)
            mixer.ingestMonoFloat(monoSamples, sampleRate: rate, presentationTime: tailPTS, source: .microphone) {
                directEmitted.append($0)
            }
        }
        #expect(flushedTail == true)
        mixer.flushRemaining { directEmitted.append($0) }

        #expect(directCallbackCount == 15)
        #expect(mixer.micPacketsAccepted == 16)
        #expect(!directEmitted.isEmpty)

        // End-to-end mixed + voice-isolated RecordingAssetWriter verification.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-mixed-iso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("mixed_voice_iso.mp4")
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
            enableMicrophoneVoiceIsolation: true,
            separateAudioTracks: false
        )
        try writer.start()

        var audioStep = 0
        for index in 0..<12 {
            let pb = try makeSyntheticPixelBuffer(width: 320, height: 180, pixelFormat: spec.capturePixelFormat)
            _ = writer.appendPixelBuffer(pb, presentationTime: CMTime(value: CMTimeValue(index), timescale: 30))
            let targetAudioStep = min(20, ((index + 1) * 20 + 11) / 12)
            while audioStep < targetAudioStep {
                let pts = CMTime(value: CMTimeValue(audioStep * 960), timescale: 48_000)
                let sys = try makeStereoInterleavedFloatSampleBuffer(
                    sampleRate: 48_000, frameCount: 960, presentationTime: pts,
                    left: { _ in 0 }, right: { _ in 0 }
                )
                let mic = try makeMonoFloatAudioSampleBuffer(
                    sampleRate: 48_000, frameCount: 960, presentationTime: pts,
                    generator: { i in sin(Float(audioStep * 960 + i) * 0.05) * 0.25 }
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
        #expect(audioTracks.count == 1)
    }

    // MARK: - v2.0.0 Audit Regression Tests (H2, H3, M3, M4, L8)

    @Test func `H3: RealtimeStereoAudioMixer decays clockOffsetFrames after post-stall recovery without ping-pong drift`() throws {
        let mixer = RealtimeStereoAudioMixer()
        let origin = CMTime(value: 48_000, timescale: 48_000) // t = 1.0s
        mixer.setOriginPTS(origin)

        let chunkFrames = RealtimeStereoAudioMixer.emitChunkFrames // 960 (20 ms @ 48 kHz)
        var emitted: [CMSampleBuffer] = []

        // 1. Both streams run in sync for 0.20s (steps 0..<10, frames 0..<9_600).
        for step in 0..<10 {
            let pts = CMTimeAdd(origin, CMTime(value: CMTimeValue(step * chunkFrames), timescale: 48_000))
            let sys = try makeStereoInterleavedFloatSampleBuffer(
                sampleRate: 48_000, frameCount: chunkFrames, presentationTime: pts,
                left: { _ in 0 }, right: { _ in 0 }
            )
            let mic = try makeMonoFloatAudioSampleBuffer(
                sampleRate: 48_000, frameCount: chunkFrames, presentationTime: pts,
                generator: { _ in 0 }
            )
            mixer.ingest(sys, source: .system) { emitted.append($0) }
            mixer.ingest(mic, source: .microphone) { emitted.append($0) }
        }
        #expect(mixer.micClockOffsetFrames == 0)
        #expect(mixer.systemClockOffsetFrames == 0)

        // 2. USB/Bluetooth mic stalls for 1.00s (steps 10..<60 -> t = +0.20s..+1.20s) while system audio
        //    continues normally, advancing nextEmitSampleIndex past maxHoldbackFrames (600 ms).
        for step in 10..<60 {
            let pts = CMTimeAdd(origin, CMTime(value: CMTimeValue(step * chunkFrames), timescale: 48_000))
            let sys = try makeStereoInterleavedFloatSampleBuffer(
                sampleRate: 48_000, frameCount: chunkFrames, presentationTime: pts,
                left: { _ in 0 }, right: { _ in 0 }
            )
            mixer.ingest(sys, source: .system) { emitted.append($0) }
        }

        // 3. A single delayed pre-stall mic packet arrives with old PTS at step 10 (t = +0.20s),
        //    behind nextEmitSampleIndex -> triggers skew rescue (`micClockOffsetFrames > 0`).
        let staleMicPTS = CMTimeAdd(origin, CMTime(value: CMTimeValue(10 * chunkFrames), timescale: 48_000))
        let staleMic = try makeMonoFloatAudioSampleBuffer(
            sampleRate: 48_000, frameCount: chunkFrames, presentationTime: staleMicPTS,
            generator: { _ in 0.05 }
        )
        mixer.ingest(staleMic, source: .microphone) { emitted.append($0) }
        #expect(mixer.micSkewRescues == 1)
        #expect(mixer.micClockOffsetFrames > 0)

        // 4. Mic recovers back onto the live host clock at step 60 (t = +1.20s), followed by a synchronized
        //    clap/marker at step 62 (t = +1.24s) on BOTH system (L=+0.40, R=0) and mic (mono=+0.30).
        for step in 60..<65 {
            let pts = CMTimeAdd(origin, CMTime(value: CMTimeValue(step * chunkFrames), timescale: 48_000))
            let isMarker = (step == 62)
            let sys = try makeStereoInterleavedFloatSampleBuffer(
                sampleRate: 48_000, frameCount: chunkFrames, presentationTime: pts,
                left: { _ in isMarker ? 0.40 : 0.0 },
                right: { _ in 0.0 }
            )
            let mic = try makeMonoFloatAudioSampleBuffer(
                sampleRate: 48_000, frameCount: chunkFrames, presentationTime: pts,
                generator: { _ in isMarker ? 0.30 : 0.0 }
            )
            mixer.ingest(sys, source: .system) { emitted.append($0) }
            mixer.ingest(mic, source: .microphone) { emitted.append($0) }
        }
        mixer.flushRemaining { emitted.append($0) }

        // Post-stall recovery must decay micClockOffsetFrames completely back to 0 without triggering system skew rescue.
        #expect(mixer.micClockOffsetFrames == 0)
        #expect(mixer.systemClockOffsetFrames == 0)
        #expect(mixer.systemSkewRescues == 0)

        // Verify the synchronized clap at step 62 landed at exact PTS = origin + 62 * 960 with mixed L=0.70, R=0.30.
        let expectedMarkerPTS = CMTimeAdd(origin, CMTime(value: CMTimeValue(62 * chunkFrames), timescale: 48_000))
        let markerChunk = try #require(emitted.first(where: {
            CMTimeCompare(CMSampleBufferGetPresentationTimeStamp($0), expectedMarkerPTS) == 0
        }))
        let markerSamples = readInterleavedStereoFloats(in: markerChunk)
        #expect(markerSamples.count == chunkFrames * 2)
        #expect(abs(markerSamples[10] - 0.70) < 0.01)
        #expect(abs(markerSamples[11] - 0.30) < 0.01)
    }

    @Test func `M4: LinearPCMExtractor and RealtimeStereoAudioMixer safely resize asymmetric stereo buffers`() throws {
        let extractor = LinearPCMExtractor()

        // 1. Fast-path Float32 stereo with oversized `left` (1024) and empty `right` (0).
        let floatStereo = try makeStereoInterleavedFloatSampleBuffer(
            sampleRate: 48_000,
            frameCount: 480,
            presentationTime: .zero,
            left: { _ in 0.35 },
            right: { _ in -0.45 }
        )
        let floatASBD = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(floatStereo)!)?.pointee)
        var leftOversized = [Float](repeating: 0, count: 1024)
        var rightEmpty: [Float] = []
        #expect(extractor.extractStereo(from: floatStereo, asbd: floatASBD, frameCount: 480, left: &leftOversized, right: &rightEmpty) == true)
        #expect(rightEmpty.count >= 480)
        #expect(abs(leftOversized[0] - 0.35) < 0.001)
        #expect(abs(rightEmpty[479] - (-0.45)) < 0.001)

        // 2. Fast-path 24-bit packed stereo with oversized `left` (1024) and undersized `right` (16).
        let int24Stereo = try makeInterleavedInt24PackedSampleBuffer(
            sampleRate: 48_000,
            channels: 2,
            frameCount: 480,
            presentationTime: .zero,
            generator: { _, ch in ch == 0 ? 0.25 : -0.60 }
        )
        let int24ASBD = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(int24Stereo)!)?.pointee)
        var rightSmall = [Float](repeating: 0, count: 16)
        #expect(extractor.extractStereo(from: int24Stereo, asbd: int24ASBD, frameCount: 480, left: &leftOversized, right: &rightSmall) == true)
        #expect(rightSmall.count >= 480)
        #expect(abs(leftOversized[479] - 0.25) < 0.002)
        #expect(abs(rightSmall[479] - (-0.60)) < 0.002)

        // 3. AudioConverter fallback (big-endian Int16) with oversized `left` (1024) and undersized `right` (8).
        let bigEndian = try makeBigEndianMonoInt16SampleBuffer(
            sampleRate: 48_000,
            frameCount: 480,
            presentationTime: .zero,
            value: 0.50
        )
        let beASBD = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(bigEndian)!)?.pointee)
        var rightTiny = [Float](repeating: 0, count: 8)
        #expect(extractor.extractStereo(from: bigEndian, asbd: beASBD, frameCount: 480, left: &leftOversized, right: &rightTiny) == true)
        #expect(rightTiny.count >= 480)
        #expect(abs(leftOversized[479] - 0.50) < 0.005)
        #expect(abs(rightTiny[479] - 0.50) < 0.005)
    }

    @Test @MainActor func `H2 & L8: ScreenRecordingManager fires onRecordingActiveChanged, refreshes dynamic filter, preserves file size, and handles userStopped and stop-during-starting`() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-h2-l8-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "com.demorig.tests.h2l8.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = SessionState(defaults: defaults, debouncePersistence: false)
        state.recordingSaveDirectoryPath = dir.path
        state.recordingRevealOnFinish = true
        let config = state.recordingConfigurationSnapshot()

        let manager = ScreenRecordingManager()
        defer { manager.statusHUDController.dismissImmediately() }

        var activeTransitions: [Bool] = []
        manager.onRecordingActiveChanged = { isActive in
            activeTransitions.append(isActive)
        }

        var refreshedExclusions: [(CGDirectDisplayID, Set<CGWindowID>)] = []
        manager.contentFilterUpdaterForTesting = { displayID, excluded in
            refreshedExclusions.append((displayID, excluded))
        }

        var revealedURLs: [URL] = []
        manager.fileRevealer = { url in
            revealedURLs.append(url)
        }

        // No-op when idle.
        await manager.refreshContentFilterIfRecording()
        #expect(refreshedExclusions.isEmpty)

        // 1. Active session + dynamic chrome window refresh + normal stop preserving final file size (H2 + L8.1).
        let dynamicChromeIDs = OSAllocatedUnfairLock(initialState: Set<CGWindowID>([101]))
        let spec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 320, height: 180),
            frameRate: 30,
            codec: .h264,
            colorProfile: .rec709,
            quality: .standard,
            use10BitHEVC: false
        )
        let url1 = dir.appendingPathComponent("session1.mp4")
        let writer1 = try RecordingAssetWriter(
            outputURL: url1,
            fileFormat: .mp4,
            encodingSpec: spec,
            captureSystemAudio: false,
            captureMicrophone: false
        )
        try writer1.start()
        for i in 0..<6 {
            let pb = try makeSyntheticPixelBuffer(width: 320, height: 180, pixelFormat: spec.capturePixelFormat)
            _ = writer1.appendPixelBuffer(pb, presentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }

        var stopHookCalled = false
        _ = manager.attachTestRecordingSession(
            configuration: config,
            writer: writer1,
            targetDisplayID: 777,
            excludedWindowNumbers: { dynamicChromeIDs.withLock { $0 } },
            stopCaptureHook: { stopHookCalled = true }
        )
        #expect(activeTransitions == [true])

        // Mid-recording: ToolbarPanel (202) and Settings window (303) are created dynamically.
        dynamicChromeIDs.withLock { $0.formUnion([202, 303]) }
        await manager.refreshContentFilterIfRecording()
        #expect(refreshedExclusions.count == 1)
        #expect(refreshedExclusions[0].0 == 777)
        #expect(refreshedExclusions[0].1.isSuperset(of: [101, 202, 303]))
        let hudIDs = manager.statusHUDController.excludedWindowNumbers()
        #expect(refreshedExclusions[0].1.isSuperset(of: hudIDs))

        await manager.stopRecording(showFeedbackPill: false)
        #expect(stopHookCalled == true)
        #expect(manager.state == .idle)
        #expect(manager.lastRecordingURL == url1)
        #expect(manager.recordedFileSizeBytes > 0, "L8.1: final recordedFileSizeBytes must not be zeroed by cleanupSession")
        #expect(revealedURLs == [url1])
        #expect(activeTransitions == [true, false])

        // 2. Stream stopped by macOS purple menu-bar indicator (`SCStreamError.userStopped` -3808) (L8.2 + H2).
        let url2 = dir.appendingPathComponent("session2.mp4")
        let writer2 = try RecordingAssetWriter(
            outputURL: url2,
            fileFormat: .mp4,
            encodingSpec: spec,
            captureSystemAudio: false,
            captureMicrophone: false
        )
        try writer2.start()
        for i in 0..<6 {
            let pb = try makeSyntheticPixelBuffer(width: 320, height: 180, pixelFormat: spec.capturePixelFormat)
            _ = writer2.appendPixelBuffer(pb, presentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        let gen2 = manager.attachTestRecordingSession(
            configuration: config,
            writer: writer2,
            targetDisplayID: 777,
            excludedWindowNumbers: { dynamicChromeIDs.withLock { $0 } }
        )
        let userStoppedError = NSError(domain: SCStreamErrorDomain, code: SCStreamError.userStopped.rawValue)
        #expect(ScreenRecordingManager.isUserInitiatedStreamStop(userStoppedError) == true)
        await manager.simulateStreamDidStopForTesting(error: userStoppedError, generation: gen2)
        #expect(manager.lastError == nil, "L8.2: userStopped (-3808) must not set lastError")
        #expect(manager.lastRecordingURL == url2)
        #expect(manager.recordedFileSizeBytes > 0)
        #expect(revealedURLs == [url1, url2], "L8.2: userStopped (-3808) must honor revealOnFinish")
        #expect(activeTransitions == [true, false, true, false])

        // 3. Writer failure & start failure both fire onRecordingActiveChanged(false).
        let url3 = dir.appendingPathComponent("session3.mp4")
        let writer3 = try RecordingAssetWriter(
            outputURL: url3,
            fileFormat: .mp4,
            encodingSpec: spec,
            captureSystemAudio: false,
            captureMicrophone: false
        )
        let gen3 = manager.attachTestRecordingSession(
            configuration: config,
            writer: writer3,
            targetDisplayID: 777,
            excludedWindowNumbers: { [] }
        )
        await manager.simulateWriterFailureForTesting(
            error: NSError(domain: "test", code: -99, userInfo: [NSLocalizedDescriptionKey: "Disk full"]),
            generation: gen3
        )
        if case .error = manager.state {} else { Issue.record("Expected .error state on writer failure") }
        #expect(activeTransitions == [true, false, true, false, true, false])

        manager.simulateStartFailureForTesting(message: "Permission denied")
        #expect(activeTransitions.last == false)

        // 4. L8.3: stopRecording() called during `.starting` waits for in-flight start to unwind before `.idle`.
        activeTransitions.removeAll()
        var startUnwound = false
        let startTask = Task { @MainActor in
            await manager.simulateStartingSessionForTesting(configuration: config) {
                try? await Task.sleep(for: .milliseconds(40))
                startUnwound = true
            }
        }
        // Yield so `simulateStartingSessionForTesting` enters `.starting`.
        await Task.yield()
        #expect(manager.state == .starting)
        await manager.stopRecording(showFeedbackPill: false)
        await startTask.value
        #expect(startUnwound == true)
        #expect(manager.state == .idle)
        #expect(activeTransitions == [false])
    }

    @Test @MainActor func `L8: mid-recording sample-rate switch flushes voice-isolation tail and microphone hotplug observer refreshes list`() async throws {
        // 1. Mid-recording sample-rate switch (48 kHz -> 16 kHz) flushes buffered 48 kHz tail before reconfiguring.
        let processor = MicrophoneVoiceIsolationProcessor()
        var emittedRates: [Double] = []
        for step in 0..<10 {
            let pts = CMTime(value: CMTimeValue(step * 960), timescale: 48_000)
            let buf48 = try makeMonoFloatAudioSampleBuffer(
                sampleRate: 48_000,
                frameCount: 960,
                presentationTime: pts,
                generator: { i in sin(Float(step * 960 + i) * 0.08) * 0.25 }
            )
            let ok = processor.processToMonoBuffer(buf48) { _, rate, _ in
                emittedRates.append(rate)
            }
            #expect(ok == true)
        }
        #expect(emittedRates.count == 10)

        // First 16 kHz packet after route switch must emit TWO callbacks: flushed 48 kHz tail + new 16 kHz packet!
        var switchCallbacks: [(count: Int, rate: Double, pts: CMTime)] = []
        let switchPTS = CMTime(value: CMTimeValue(10 * 960), timescale: 48_000)
        let buf16 = try makeMonoFloatAudioSampleBuffer(
            sampleRate: 16_000,
            frameCount: 320,
            presentationTime: switchPTS,
            generator: { i in sin(Float(i) * 0.15) * 0.25 }
        )
        let switchedOK = processor.processToMonoBuffer(buf16) { samples, rate, pts in
            switchCallbacks.append((samples.count, rate, pts))
        }
        #expect(switchedOK == true)
        #expect(switchCallbacks.count == 2)
        if switchCallbacks.count == 2 {
            #expect(switchCallbacks[0].rate == 48_000)
            #expect(switchCallbacks[0].count > 1_000) // ~92.5 ms tail @ 48 kHz (~4,440 frames)
            #expect(switchCallbacks[1].rate == 16_000)
            #expect(switchCallbacks[1].count == 320)
        }

        // 2. Microphone hotplug notifications trigger `refreshMicrophones()`.
        let center = NotificationCenter()
        let manager = ScreenRecordingManager()
        defer { manager.removeMicrophoneHotplugObservers() }

        let mockState = OSAllocatedUnfairLock(initialState: [
            RecordingAudioDevice(id: "built-in", name: "MacBook Pro Microphone", isDefault: true)
        ])
        manager.microphoneDiscoverer = {
            mockState.withLock { $0 }
        }
        manager.installMicrophoneHotplugObservers(notificationCenter: center, installCoreAudioListeners: false)

        center.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
        for _ in 0..<30 where manager.availableMicrophones.count != 1 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.availableMicrophones.map(\.id) == ["built-in"])

        mockState.withLock { devices in
            devices = [
                RecordingAudioDevice(id: "usb-mic", name: "USB Studio Mic", isDefault: true),
                RecordingAudioDevice(id: "built-in", name: "MacBook Pro Microphone", isDefault: false)
            ]
        }
        center.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
        for _ in 0..<30 where manager.availableMicrophones.count != 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.availableMicrophones.map(\.id) == ["usb-mic", "built-in"])
    }

    @Test func `M3: migrated SampleBufferReceiver pipeline writes playable MP4 with voice-isolated tail and survives sparse audio`() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-m3-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("migrated_receiver_e2e.mp4")
        let spec = RecordingVideoEncodingSpec(
            pixelSize: RecordingPixelSize(width: 320, height: 180),
            frameRate: 30,
            codec: .hevc,
            colorProfile: .displayP3,
            quality: .high,
            use10BitHEVC: true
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
        try await writer.startAsync()

        // Feed 1 audio packet at t=0 and then 50 video frames (1.67s @ 30fps) with sparse audio,
        // proving real-time receiver configuration never stalls past frame 36, followed by audible audio up to 1.6s.
        let initialSys = try makeStereoInterleavedFloatSampleBuffer(
            sampleRate: 48_000,
            frameCount: 960,
            presentationTime: .zero,
            left: { i in sin(Float(i) * 2.0 * .pi * 440.0 / 48_000.0) * 0.40 },
            right: { i in sin(Float(i) * 2.0 * .pi * 440.0 / 48_000.0) * 0.40 }
        )
        let initialMic = try makeMonoFloatAudioSampleBuffer(
            sampleRate: 48_000,
            frameCount: 960,
            presentationTime: .zero,
            generator: { i in sin(Float(i) * 2.0 * .pi * 330.0 / 48_000.0) * 0.45 }
        )

        var appendedFrames = 0
        for index in 0..<50 {
            let pb = try makeSyntheticPixelBuffer(width: 320, height: 180, pixelFormat: spec.capturePixelFormat)
            let vPTS = CMTime(value: CMTimeValue(index), timescale: 30)
            if writer.appendPixelBuffer(pb, presentationTime: vPTS) {
                appendedFrames += 1
            }
            if index == 0 {
                writer.writerQueue.sync {
                    writer.appendStreamSampleBuffer(initialSys, of: .audio)
                    writer.appendStreamSampleBuffer(initialMic, of: .microphone)
                }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(appendedFrames > 40, "Real-time SampleBufferReceiver must not stall at frame 36 during sparse audio gaps (appended \(appendedFrames)/50)")

        let savedURL = try await writer.finish().get()
        let asset = AVURLAsset(url: savedURL)
        let isPlayable = try await asset.load(.isPlayable)
        #expect(isPlayable == true)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 2)
        let sysPeak = try await decodeMaxAbsAudioAmplitude(asset: asset, track: audioTracks[0])
        let micPeak = try await decodeMaxAbsAudioAmplitude(asset: asset, track: audioTracks[1])
        #expect(sysPeak > 0.15)
        #expect(micPeak > 0.15)
    }

    private func makeStereoNonInterleavedFloatSampleBuffer(
        sampleRate: Double,
        frameCount: Int,
        presentationTime: CMTime,
        left: (Int) -> Float,
        right: (Int) -> Float
    ) throws -> CMSampleBuffer {
        var leftSamples = [Float](repeating: 0, count: frameCount)
        var rightSamples = [Float](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            leftSamples[i] = left(i)
            rightSamples[i] = right(i)
        }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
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

        let planeBytes = frameCount * MemoryLayout<Float>.size
        let totalBytes = planeBytes * 2
        var block: CMBlockBuffer?
        let bStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: totalBytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: totalBytes,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard bStatus == kCMBlockBufferNoErr, let block else { throw NSError(domain: "ScreenRecordingTests", code: Int(bStatus)) }
        _ = leftSamples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: planeBytes)
        }
        _ = rightSamples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: planeBytes, dataLength: planeBytes)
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

    private func makeInterleavedInt24PackedSampleBuffer(
        sampleRate: Double,
        channels: Int,
        frameCount: Int,
        presentationTime: CMTime,
        generator: (Int, Int) -> Float
    ) throws -> CMSampleBuffer {
        var bytes = [UInt8](repeating: 0, count: frameCount * channels * 3)
        for i in 0..<frameCount {
            for ch in 0..<channels {
                let clamped = max(-1.0, min(0.999999, generator(i, ch)))
                let v = Int32((clamped * 8_388_607.0).rounded())
                let base = (i * channels + ch) * 3
                bytes[base] = UInt8(truncatingIfNeeded: v)
                bytes[base + 1] = UInt8(truncatingIfNeeded: v >> 8)
                bytes[base + 2] = UInt8(truncatingIfNeeded: v >> 16)
            }
        }
        let bpf = UInt32(channels * 3)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bpf,
            mFramesPerPacket: 1,
            mBytesPerFrame: bpf,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 24,
            mReserved: 0
        )
        var fmtDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &fmtDesc
        )
        guard fmtStatus == noErr, let fmtDesc else { throw NSError(domain: "ScreenRecordingTests", code: Int(fmtStatus)) }

        var block: CMBlockBuffer?
        let bStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard bStatus == kCMBlockBufferNoErr, let block else { throw NSError(domain: "ScreenRecordingTests", code: Int(bStatus)) }
        _ = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count)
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

    private func makeInterleavedInt24In32SampleBuffer(
        sampleRate: Double,
        channels: Int,
        frameCount: Int,
        alignedHigh: Bool,
        presentationTime: CMTime,
        generator: (Int) -> Float
    ) throws -> CMSampleBuffer {
        var words = [Int32](repeating: 0, count: frameCount * channels)
        for i in 0..<frameCount {
            let clamped = max(-1.0, min(0.999999, generator(i)))
            let v24 = Int32((clamped * 8_388_607.0).rounded())
            let word = alignedHigh ? (v24 << 8) : v24
            for ch in 0..<channels {
                words[i * channels + ch] = word
            }
        }
        let bpf = UInt32(channels * 4)
        let flags: AudioFormatFlags = kAudioFormatFlagIsSignedInteger | (alignedHigh ? kAudioFormatFlagIsAlignedHigh : 0)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags,
            mBytesPerPacket: bpf,
            mFramesPerPacket: 1,
            mBytesPerFrame: bpf,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 24,
            mReserved: 0
        )
        var fmtDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &fmtDesc
        )
        guard fmtStatus == noErr, let fmtDesc else { throw NSError(domain: "ScreenRecordingTests", code: Int(fmtStatus)) }

        let byteCount = words.count * MemoryLayout<Int32>.size
        var block: CMBlockBuffer?
        let bStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard bStatus == kCMBlockBufferNoErr, let block else { throw NSError(domain: "ScreenRecordingTests", code: Int(bStatus)) }
        _ = words.withUnsafeBytes { raw in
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

    private func makeBigEndianMonoInt16SampleBuffer(
        sampleRate: Double,
        frameCount: Int,
        presentationTime: CMTime,
        value: Float
    ) throws -> CMSampleBuffer {
        let s = Int16((max(-1.0, min(0.9999, value)) * 32_767.0).rounded()).bigEndian
        let samples = [Int16](repeating: s, count: frameCount)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsBigEndian,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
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

    private func decodeMaxAbsAudioAmplitude(asset: AVURLAsset, track: AVAssetTrack) async throws -> Float {
        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var peak: Float = 0
        while let readySample = try await provider.next() {
            let samplePeak = readySample.withUnsafeSampleBuffer { maxAbsMonoFloat(in: $0) }
            peak = max(peak, samplePeak)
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
