import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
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

    @Test @MainActor func `recording auto-hide menu bar and dock default to false, persist, and reach snapshot`() {
        let suiteName = "com.screenscribble.tests.autohide.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        #expect(state.recordingAutoHideMenuBar == false)
        #expect(state.recordingAutoHideDock == false)

        let defaultSnapshot = state.recordingConfigurationSnapshot()
        #expect(defaultSnapshot.autoHideMenuBar == false)
        #expect(defaultSnapshot.autoHideDock == false)

        state.recordingAutoHideMenuBar = true
        let menuOnly = SessionState(defaults: defaults)
        #expect(menuOnly.recordingAutoHideMenuBar == true)
        #expect(menuOnly.recordingAutoHideDock == false)
        #expect(menuOnly.recordingConfigurationSnapshot().autoHideMenuBar == true)
        #expect(menuOnly.recordingConfigurationSnapshot().autoHideDock == false)

        menuOnly.recordingAutoHideDock = true
        let both = SessionState(defaults: defaults)
        #expect(both.recordingAutoHideMenuBar == true)
        #expect(both.recordingAutoHideDock == true)
        #expect(both.recordingConfigurationSnapshot().autoHideMenuBar == true)
        #expect(both.recordingConfigurationSnapshot().autoHideDock == true)

        #expect(NSImage(systemSymbolName: "menubar.arrow.up.rectangle", accessibilityDescription: nil) != nil)
        #expect(NSImage(systemSymbolName: "dock.arrow.down.rectangle", accessibilityDescription: nil) != nil)
    }

    @Test @MainActor func `RecordingDesktopChromeController hides only when needed, handles all menu bar modes, and restores idempotently`() {
        struct MockState: Sendable {
            var dock: Bool
            var menuBar: DesktopChromeMenuBarState
            var dockWrites: [Bool] = []
            var menuBarWrites: [DesktopChromeMenuBarState] = []
            var allowWrites: Bool = true
        }

        func makeController(_ initial: MockState) -> (RecordingDesktopChromeController, OSAllocatedUnfairLock<MockState>) {
            let box = OSAllocatedUnfairLock(initialState: initial)
            let backend = DesktopChromeSystemBackend(
                getDockAutoHide: { box.withLock { $0.dock } },
                setDockAutoHide: { value in
                    box.withLock { st in
                        guard st.allowWrites else { return false }
                        st.dock = value
                        st.dockWrites.append(value)
                        return true
                    }
                },
                getMenuBarState: { box.withLock { $0.menuBar } },
                setMenuBarState: { value in
                    box.withLock { st in
                        guard st.allowWrites else { return false }
                        st.menuBar = value
                        st.menuBarWrites.append(value)
                        return true
                    }
                }
            )
            return (RecordingDesktopChromeController(backend: backend), box)
        }

        // 1. Default macOS ("In Full Screen Only") + visible Dock: hides both, restores exact prior state, double-restore is a no-op.
        let defaultInitial = DesktopChromeMenuBarState(
            isAutoHideEnabled: false,
            hideMenuBarPreference: false,
            visibleInFullscreenPreference: nil
        )
        let (controller, box) = makeController(MockState(dock: false, menuBar: defaultInitial))

        let noop = controller.apply(autoHideMenuBar: false, autoHideDock: false, generation: 1)
        #expect(noop == .init(didHideMenuBar: false, didHideDock: false))
        #expect(controller.hasPendingRestore == false)
        #expect(box.withLock { $0.dockWrites.isEmpty && $0.menuBarWrites.isEmpty })

        let applied = controller.apply(autoHideMenuBar: true, autoHideDock: true, generation: 2)
        #expect(applied == .init(didHideMenuBar: true, didHideDock: true))
        #expect(controller.hasPendingRestore == true)
        #expect(box.withLock { $0.dock } == true)
        #expect(box.withLock { $0.menuBar } == DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: nil
        ))

        // Stale generation restore must not disturb generation 2.
        let staleRestore = controller.restoreIfNeeded(forGeneration: 1)
        #expect(staleRestore == .init(didRestoreMenuBar: false, didRestoreDock: false))
        #expect(controller.hasPendingRestore == true)
        #expect(box.withLock { $0.dock } == true)

        // Matching generation restores original values exactly.
        let restored = controller.restoreIfNeeded(forGeneration: 2)
        #expect(restored == .init(didRestoreMenuBar: true, didRestoreDock: true))
        #expect(controller.hasPendingRestore == false)
        #expect(box.withLock { $0.dock } == false)
        #expect(box.withLock { $0.menuBar } == defaultInitial)

        // Idempotent second restore issues zero additional writes.
        let writeCountsBefore = box.withLock { ($0.dockWrites.count, $0.menuBarWrites.count) }
        let secondRestore = controller.restoreIfNeeded()
        #expect(secondRestore == .init(didRestoreMenuBar: false, didRestoreDock: false))
        #expect(box.withLock { ($0.dockWrites.count, $0.menuBarWrites.count) } == writeCountsBefore)

        // 2. "Never" mode (visibleInFullscreenPreference == true): hides both desktop & fullscreen and restores both.
        let neverInitial = DesktopChromeMenuBarState(
            isAutoHideEnabled: false,
            hideMenuBarPreference: false,
            visibleInFullscreenPreference: true
        )
        let (neverCtrl, neverBox) = makeController(MockState(dock: true, menuBar: neverInitial))
        let neverApplied = neverCtrl.apply(autoHideMenuBar: true, autoHideDock: true, generation: 1)
        #expect(neverApplied == .init(didHideMenuBar: true, didHideDock: false))
        #expect(neverBox.withLock { $0.menuBar } == DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: false
        ))
        #expect(neverBox.withLock { $0.dockWrites.isEmpty })
        let neverRestored = neverCtrl.restoreIfNeeded()
        #expect(neverRestored == .init(didRestoreMenuBar: true, didRestoreDock: false))
        #expect(neverBox.withLock { $0.menuBar } == neverInitial)
        #expect(neverBox.withLock { $0.dock } == true)

        // 3. "On Desktop Only" mode: desktop already hidden, only fullscreen preference changes and restores.
        let desktopOnlyInitial = DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: true
        )
        let (desktopCtrl, desktopBox) = makeController(MockState(dock: false, menuBar: desktopOnlyInitial))
        #expect(desktopCtrl.apply(autoHideMenuBar: true, autoHideDock: false, generation: 1) == .init(didHideMenuBar: true, didHideDock: false))
        #expect(desktopBox.withLock { $0.menuBar } == DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: false
        ))
        #expect(desktopCtrl.restoreIfNeeded() == .init(didRestoreMenuBar: true, didRestoreDock: false))
        #expect(desktopBox.withLock { $0.menuBar } == desktopOnlyInitial)

        // 4. Already auto-hidden ("Always" + Dock hidden): zero writes, never unhides on stop.
        let alwaysInitial = DesktopChromeMenuBarState(
            isAutoHideEnabled: true,
            hideMenuBarPreference: true,
            visibleInFullscreenPreference: nil
        )
        let (alwaysCtrl, alwaysBox) = makeController(MockState(dock: true, menuBar: alwaysInitial))
        #expect(alwaysCtrl.apply(autoHideMenuBar: true, autoHideDock: true, generation: 1) == .init(didHideMenuBar: false, didHideDock: false))
        #expect(alwaysCtrl.hasPendingRestore == false)
        #expect(alwaysCtrl.restoreIfNeeded() == .init(didRestoreMenuBar: false, didRestoreDock: false))
        #expect(alwaysBox.withLock { $0.dockWrites.isEmpty && $0.menuBarWrites.isEmpty })

        // 5. Failed backend writes leave no pending restore.
        let (failCtrl, _) = makeController(MockState(dock: false, menuBar: defaultInitial, allowWrites: false))
        #expect(failCtrl.apply(autoHideMenuBar: true, autoHideDock: true, generation: 1) == .init(didHideMenuBar: false, didHideDock: false))
        #expect(failCtrl.hasPendingRestore == false)

        // 6. Live backend symbols resolve read-only on this macOS host without mutating state.
        #expect(DesktopChromeSystemBackend.live.getDockAutoHide() != nil)
        #expect(DesktopChromeSystemBackend.live.getMenuBarState() != nil)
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
