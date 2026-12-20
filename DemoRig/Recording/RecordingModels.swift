import AVFoundation
import CoreGraphics
import Foundation
import VideoToolbox

// MARK: - Recording Configuration Enums

enum RecordingFrameRate: String, CaseIterable, Identifiable, Codable, Sendable {
    case fps30
    case fps60

    var id: String { rawValue }

    var framesPerSecond: Int {
        switch self {
        case .fps30: return 30
        case .fps60: return 60
        }
    }

    var title: String {
        switch self {
        case .fps30: return "30 fps"
        case .fps60: return "60 fps"
        }
    }
}

enum RecordingCodec: String, CaseIterable, Identifiable, Codable, Sendable {
    case hevc
    case h264

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hevc: return "HEVC (H.265)"
        case .h264: return "H.264"
        }
    }

    var subtitle: String {
        switch self {
        case .hevc: return "Supports 10-bit Main10, richest colors & crispest 2K text"
        case .h264: return "8-bit High profile, maximum compatibility across older players"
        }
    }

    var avCodecType: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }
}

enum RecordingFileFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case mp4
    case mov

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mp4: return "MP4 (.mp4)"
        case .mov: return "QuickTime (.mov)"
        }
    }

    var fileExtension: String { rawValue }

    var avFileType: AVFileType {
        switch self {
        case .mp4: return .mp4
        case .mov: return .mov
        }
    }
}

/// Controls whether capture runs at the display's native Retina backing pixel resolution
/// (e.g. 2560 × 1440 "2K" for the 720p HiDPI Virtual Screen) or 1× logical points.
enum RecordingResolutionScale: String, CaseIterable, Identifiable, Codable, Sendable {
    case nativeHiDPI
    case standard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nativeHiDPI: return "Native HiDPI (Crisp 2K / Retina)"
        case .standard: return "1× Logical (Smaller Files)"
        }
    }

    var shortTitle: String {
        switch self {
        case .nativeHiDPI: return "Native HiDPI"
        case .standard: return "1× Logical"
        }
    }
}

/// Deterministic NCLC color profile applied consistently from ScreenCaptureKit capture
/// through AVAssetWriter video color tags (`AVVideoColorPropertiesKey`) to eliminate
/// washed-out QuickTime / browser color shifts.
enum RecordingColorProfile: String, CaseIterable, Identifiable, Codable, Sendable {
    case displayP3
    case rec709

    var id: String { rawValue }

    var title: String {
        switch self {
        case .displayP3: return "Display P3 (Vivid Mac Colors)"
        case .rec709: return "Rec.709 (Standard / YouTube & Web)"
        }
    }

    var shortTitle: String {
        switch self {
        case .displayP3: return "Display P3"
        case .rec709: return "Rec.709"
        }
    }

    var subtitle: String {
        switch self {
        case .displayP3:
            return "Wide-gamut P3_D65 + Rec.709 transfer/matrix — matches MacBook Retina displays vividly."
        case .rec709:
            return "Strict ITU-R BT.709 (1-1-1) — identical contrast and colors across YouTube, Chrome, and OBS."
        }
    }

    var captureColorSpaceName: CFString {
        switch self {
        case .displayP3: return CGColorSpace.displayP3
        case .rec709: return CGColorSpace.itur_709
        }
    }

    var avColorProperties: [String: String] {
        switch self {
        case .displayP3:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        case .rec709:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        }
    }
}

/// Constant-quality (CRF-style) encoder tier using VideoToolbox `ConstantQualityFactor`.
/// Uses minimal bitrate on static coding/whiteboard screens and bursts automatically on motion.
enum RecordingQuality: String, CaseIterable, Identifiable, Codable, Sendable {
    case standard
    case high
    case studio

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Standard (Compact Constant Quality)"
        case .high: return "High (Crisp 2K Coding — Recommended)"
        case .studio: return "Studio (Near-Lossless Master)"
        }
    }

    var shortTitle: String {
        switch self {
        case .standard: return "Standard"
        case .high: return "High"
        case .studio: return "Studio"
        }
    }

    var subtitle: String {
        switch self {
        case .standard: return "Constant quality (0.62) — smallest files while keeping code readable."
        case .high: return "Constant quality (0.75) — razor-sharp 2K code & strokes with tiny static screens."
        case .studio: return "Constant quality (0.88) — near-lossless master for heavy post-editing."
        }
    }

    /// Target constant quality factor (`0.0...1.0`) for `kVTCompressionPropertyKey_ConstantQualityFactor`.
    var constantQualityFactor: Double {
        switch self {
        case .standard: return 0.62
        case .high: return 0.75
        case .studio: return 0.88
        }
    }

    /// Fallback average bitrate (used only if a codec/encoder does not accept ConstantQualityFactor).
    private var reference2K60HevcBitrate: Double {
        switch self {
        case .standard: return 10_000_000
        case .high: return 18_000_000
        case .studio: return 34_000_000
        }
    }

    /// Computes a fallback bitrate scaled by resolution, frame rate, and codec.
    func targetBitrate(width: Int, height: Int, fps: Int, codec: RecordingCodec) -> Int {
        let pixels = Double(max(width, 2) * max(height, 2))
        let refPixels = 2560.0 * 1440.0
        let areaScale = max(0.35, min(2.5, pixels / refPixels))
        let fpsScale = (fps <= 30) ? 0.68 : 1.0
        let codecMultiplier = (codec == .h264) ? 1.30 : 1.0
        let raw = reference2K60HevcBitrate * areaScale * fpsScale * codecMultiplier
        let rounded = Int((raw / 500_000.0).rounded()) * 500_000
        return min(max(rounded, 4_000_000), 100_000_000)
    }
}

/// Encapsulates the exact `SCStreamConfiguration` + `AVAssetWriter` video output settings
/// derived from user preferences (pure & unit-testable).
struct RecordingVideoEncodingSpec: Sendable {
    /// 8-second keyframe interval avoids redundant 2K I-frames on static coding screens (huge size savings, zero quality loss).
    static let maxKeyFrameIntervalDurationSeconds: Double = 8.0

    let pixelSize: RecordingPixelSize
    let frameRate: Int
    let codec: RecordingCodec
    let colorProfile: RecordingColorProfile
    let quality: RecordingQuality
    let use10BitHEVC: Bool

    var is10BitActive: Bool {
        codec == .hevc && use10BitHEVC
    }

    /// Capture pixel format for `SCStreamConfiguration`.
    /// Uses true 10-bit RGB (`l10r`) for HEVC Main10 to prevent 8-bit quantization before encoding,
    /// and 8-bit `BGRA` for 8-bit HEVC / H.264.
    var capturePixelFormat: OSType {
        is10BitActive ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA
    }

    var targetBitrate: Int {
        quality.targetBitrate(
            width: pixelSize.width,
            height: pixelSize.height,
            fps: frameRate,
            codec: codec
        )
    }

    var constantQualityFactor: Double {
        quality.constantQualityFactor
    }

    var profileLevel: CFString {
        switch codec {
        case .hevc:
            return is10BitActive
                ? kVTProfileLevel_HEVC_Main10_AutoLevel
                : kVTProfileLevel_HEVC_Main_AutoLevel
        case .h264:
            return kVTProfileLevel_H264_High_AutoLevel
        }
    }

    /// Builds `AVAssetWriterInput` output settings with explicit NCLC `AVVideoColorPropertiesKey`,
    /// Constant Quality (`ConstantQualityFactor`), B-frame reordering, and 8s keyframe spacing.
    func makeAVVideoOutputSettings(useConstantQuality: Bool = true) -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: frameRate,
            AVVideoMaxKeyFrameIntervalDurationKey: Self.maxKeyFrameIntervalDurationSeconds,
            AVVideoAllowFrameReorderingKey: true,
            AVVideoProfileLevelKey: profileLevel as String,
            kVTCompressionPropertyKey_RealTime as String: true
        ]

        if useConstantQuality {
            compression[kVTCompressionPropertyKey_ConstantQualityFactor as String] = constantQualityFactor
        } else {
            compression[AVVideoAverageBitRateKey] = targetBitrate
        }

        return [
            AVVideoCodecKey: codec.avCodecType,
            AVVideoWidthKey: pixelSize.width,
            AVVideoHeightKey: pixelSize.height,
            AVVideoColorPropertiesKey: colorProfile.avColorProperties,
            AVVideoCompressionPropertiesKey: compression
        ]
    }
}

// MARK: - Resolution & File Naming Helpers

struct RecordingPixelSize: Equatable, Sendable {
    let width: Int
    let height: Int

    var label: String {
        "\(width) × \(height)"
    }

    /// Resolves even-aligned capture pixel dimensions for VideoToolbox encoders.
    /// For example, the `720p HiDPI` virtual screen (`1280 × 720` @ `2×`) resolves to `2560 × 1440` in `.nativeHiDPI`.
    static func resolve(
        logicalWidth: Int,
        logicalHeight: Int,
        backingScaleFactor: CGFloat,
        resolutionScale: RecordingResolutionScale
    ) -> RecordingPixelSize {
        let clampedScale = max(1.0, backingScaleFactor)
        let multiplier: CGFloat = (resolutionScale == .nativeHiDPI) ? clampedScale : 1.0
        let rawWidth = max(2, Int((CGFloat(max(2, logicalWidth)) * multiplier).rounded()))
        let rawHeight = max(2, Int((CGFloat(max(2, logicalHeight)) * multiplier).rounded()))
        // H.264 / HEVC hardware encoders require even pixel dimensions.
        let evenWidth = rawWidth & ~1
        let evenHeight = rawHeight & ~1
        return RecordingPixelSize(width: max(2, evenWidth), height: max(2, evenHeight))
    }
}

struct RecordingAudioDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let isDefault: Bool
}

enum RecordingState: Equatable, Sendable {
    case idle
    case starting
    case recording(startedAt: Date, fileURL: URL, width: Int, height: Int)
    case stopping
    case error(String)

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .starting, .stopping: return true
        default: return false
        }
    }

    var activeFileURL: URL? {
        if case .recording(_, let url, _, _) = self { return url }
        return nil
    }
}

struct RecordingConfigurationSnapshot: Sendable {
    let saveDirectoryURL: URL
    let frameRate: RecordingFrameRate
    let codec: RecordingCodec
    let fileFormat: RecordingFileFormat
    let resolutionScale: RecordingResolutionScale
    let colorProfile: RecordingColorProfile
    let quality: RecordingQuality
    let use10BitHEVC: Bool
    /// Persistent display UUID, or `nil` for Auto (prefers active Virtual Screen, else cursor/main display).
    let targetDisplayPersistentID: String?
    let captureSystemAudio: Bool
    let captureMicrophone: Bool
    let microphoneDeviceID: String?
    let autoBoostMicrophoneVolume: Bool
    let enableMicrophoneVoiceIsolation: Bool
    let separateAudioTracks: Bool
    let showCursor: Bool
    let hideToolbar: Bool
    let revealOnFinish: Bool
    let autoEnable720pHiDPIVirtualScreen: Bool
    let virtualDisplayAutoMirror: Bool
    let virtualDisplayAutoHideMenuBar: Bool
    let virtualDisplayAutoHideDock: Bool
}

enum RecordingFileNaming {
    static let defaultFolderName = "DemoRig"
    static let recordingsSubfolderName = "screen recordings"
    static let whiteboardsSubfolderName = "whiteboards"

    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let posixGregorianCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }()

    static func rootDirectoryURL() -> URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true)
        return movies.appendingPathComponent(defaultFolderName, isDirectory: true)
    }

    static func defaultDirectoryURL() -> URL {
        rootDirectoryURL().appendingPathComponent(recordingsSubfolderName, isDirectory: true)
    }

    static func defaultWhiteboardsDirectoryURL() -> URL {
        rootDirectoryURL().appendingPathComponent(whiteboardsSubfolderName, isDirectory: true)
    }

    static func makeOutputURL(
        directory: URL,
        format: RecordingFileFormat,
        date: Date = Date(),
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        let components = posixGregorianCalendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        let stamp = String(
            format: "%04d-%02d-%02d-%02d-%02d-%02d",
            locale: posixLocale,
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0,
            components.second ?? 0
        )
        let baseName = "DemoRig-\(stamp)"
        let ext = format.fileExtension

        let primary = directory.appendingPathComponent("\(baseName).\(ext)")
        if !fileExists(primary) {
            return primary
        }

        for suffix in 2...999 {
            let candidate = directory.appendingPathComponent("\(baseName)-\(suffix).\(ext)")
            if !fileExists(candidate) {
                return candidate
            }
        }
        return directory.appendingPathComponent("\(baseName)-\(UUID().uuidString.prefix(6)).\(ext)")
    }

    static func formatElapsedTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let floored = min(seconds.rounded(.down), Double(Int.max / 2))
        let total = max(0, Int(floored))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    static func formatFileSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 KB" }
        return bytes.formatted(.byteCount(style: .file, allowedUnits: [.kb, .mb, .gb]))
    }
}
