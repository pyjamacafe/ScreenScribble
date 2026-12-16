import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Observation
import os
@preconcurrency import ScreenCaptureKit
import Security
import SwiftUI
import VideoToolbox

// MARK: - Microphone Input Volume Preparation (CoreAudio)

/// Unmutes and raises the target CoreAudio input device's software gain to high (`1.0` / 100%)
/// immediately before screen recording starts. Gracefully no-ops for fixed-gain hardware devices
/// that do not expose settable software volume controls.
enum MicrophoneInputVolumeController {
    static let highInputVolumeScalar: Float32 = 1.0

    struct PreparationResult: Sendable, Equatable {
        let deviceID: AudioDeviceID
        let previousVolume: Float32?
        let appliedVolume: Float32?
        let unmuted: Bool
        let didAdjustVolume: Bool
    }

    nonisolated static func resolveInputDeviceID(uid: String?) -> AudioDeviceID {
        if let uid, !uid.isEmpty {
            var cfUID: CFString = uid as CFString
            var deviceID = AudioDeviceID(kAudioObjectUnknown)
            var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = withUnsafePointer(to: &cfUID) { uidPtr in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &address,
                    UInt32(MemoryLayout<CFString>.size),
                    uidPtr,
                    &dataSize,
                    &deviceID
                )
            }
            if status == noErr, deviceID != kAudioObjectUnknown {
                return deviceID
            }
        }

        var defaultID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddress,
            0,
            nil,
            &size,
            &defaultID
        )
        return (status == noErr) ? defaultID : AudioDeviceID(kAudioObjectUnknown)
    }

    /// Reads the current scalar input volume (`0.0...1.0`) for `deviceID`, if exposed by the device.
    nonisolated static func currentInputVolume(deviceID: AudioDeviceID) -> Float32? {
        guard deviceID != kAudioObjectUnknown else { return nil }
        if let v = readFloatProperty(
            deviceID: deviceID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            element: kAudioObjectPropertyElementMain
        ) {
            return v
        }
        if let v = readFloatProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: kAudioObjectPropertyElementMain
        ) {
            return v
        }
        let channels = inputChannelCount(deviceID: deviceID)
        var channelValues: [Float32] = []
        if channels > 0 {
            for ch in 1...channels {
                if let v = readFloatProperty(
                    deviceID: deviceID,
                    selector: kAudioDevicePropertyVolumeScalar,
                    element: ch
                ) {
                    channelValues.append(v)
                }
            }
        }
        return channelValues.min()
    }

    /// Ensures the specified microphone (or System Default if `nil`/unplugged) is unmuted
    /// and its input volume is at least `targetVolume` (default `1.0` = 100%). Never lowers volume.
    @discardableResult
    nonisolated static func ensureHighInputVolume(
        deviceUID: String?,
        targetVolume: Float32 = highInputVolumeScalar
    ) -> PreparationResult {
        let clampedTarget = targetVolume.isFinite ? min(max(targetVolume, 0.0), 1.0) : highInputVolumeScalar
        let deviceID = resolveInputDeviceID(uid: deviceUID)
        guard deviceID != kAudioObjectUnknown else {
            return PreparationResult(
                deviceID: AudioDeviceID(kAudioObjectUnknown),
                previousVolume: nil,
                appliedVolume: nil,
                unmuted: false,
                didAdjustVolume: false
            )
        }

        let channels = inputChannelCount(deviceID: deviceID)
        let unmuted = unmuteInputIfNeeded(deviceID: deviceID, channelCount: channels)
        let previous = currentInputVolume(deviceID: deviceID)

        var didAdjust = false
        // Prefer VirtualMainVolume (matches macOS System Settings → Sound → Input slider).
        if setFloatPropertyIfBelow(
            deviceID: deviceID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            element: kAudioObjectPropertyElementMain,
            target: clampedTarget
        ) {
            didAdjust = true
        } else if setFloatPropertyIfBelow(
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: kAudioObjectPropertyElementMain,
            target: clampedTarget
        ) {
            didAdjust = true
        } else if channels > 0 {
            for ch in 1...channels {
                if setFloatPropertyIfBelow(
                    deviceID: deviceID,
                    selector: kAudioDevicePropertyVolumeScalar,
                    element: ch,
                    target: clampedTarget
                ) {
                    didAdjust = true
                }
            }
        }

        let updated = currentInputVolume(deviceID: deviceID)
        return PreparationResult(
            deviceID: deviceID,
            previousVolume: previous,
            appliedVolume: updated,
            unmuted: unmuted,
            didAdjustVolume: didAdjust
        )
    }

    /// Sets the device input volume directly (used to restore state cleanly in tests or callers).
    @discardableResult
    nonisolated static func setInputVolume(deviceID: AudioDeviceID, volume: Float32) -> Bool {
        guard deviceID != kAudioObjectUnknown, volume.isFinite else { return false }
        let clamped = min(max(volume, 0.0), 1.0)
        if writeFloatProperty(
            deviceID: deviceID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            element: kAudioObjectPropertyElementMain,
            value: clamped
        ) {
            return true
        }
        if writeFloatProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: kAudioObjectPropertyElementMain,
            value: clamped
        ) {
            return true
        }
        let channels = inputChannelCount(deviceID: deviceID)
        var anyWritten = false
        if channels > 0 {
            for ch in 1...channels {
                if writeFloatProperty(
                    deviceID: deviceID,
                    selector: kAudioDevicePropertyVolumeScalar,
                    element: ch,
                    value: clamped
                ) {
                    anyWritten = true
                }
            }
        }
        return anyWritten
    }

    private nonisolated static func unmuteInputIfNeeded(deviceID: AudioDeviceID, channelCount: UInt32) -> Bool {
        if clearMuteIfSet(deviceID: deviceID, element: kAudioObjectPropertyElementMain) {
            return true
        }
        var anyUnmuted = false
        if channelCount > 0 {
            for ch in 1...channelCount {
                if clearMuteIfSet(deviceID: deviceID, element: ch) {
                    anyUnmuted = true
                }
            }
        }
        return anyUnmuted
    }

    private nonisolated static func clearMuteIfSet(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr,
              isSettable.boolValue else {
            return false
        }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted) == noErr,
              muted != 0 else {
            return false
        }
        var unmutedValue: UInt32 = 0
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &unmutedValue) == noErr
    }

    private nonisolated static func readFloatProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement
    ) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr,
              value.isFinite else {
            return nil
        }
        return value
    }

    private nonisolated static func writeFloatProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement,
        value: Float32
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr,
              isSettable.boolValue else {
            return false
        }
        var mutableValue = value
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &mutableValue) == noErr
    }

    private nonisolated static func setFloatPropertyIfBelow(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement,
        target: Float32
    ) -> Bool {
        guard let current = readFloatProperty(deviceID: deviceID, selector: selector, element: element) else {
            return false
        }
        guard current < target - 0.005 else {
            return false
        }
        return writeFloatProperty(deviceID: deviceID, selector: selector, element: element, value: target)
    }

    private nonisolated static func inputChannelCount(deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let raw = UnsafeMutableRawBufferPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard let base = raw.baseAddress,
              AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, base) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(base.assumingMemoryBound(to: AudioBufferList.self))
        var total: UInt32 = 0
        for buffer in abl {
            total += buffer.mNumberChannels
        }
        return total
    }
}

// MARK: - Universal Linear PCM Extractor (Float32/64, Int16/24/24-in-32/32 + AudioConverter Fallback)

/// Serial-queue helper that extracts normalized Float32 audio from ANY macOS Linear PCM
/// `CMSampleBuffer` (including 24-bit packed & 24-in-32 USB studio/wireless microphones,
/// Int16, Int32, Float32, Float64, interleaved or non-interleaved, and CoreAudio `AudioConverter`
/// fallback for big-endian / unsigned / exotic formats).
/// Must be accessed exclusively from a single serial queue (`RecordingAssetWriter.writerQueue`).
final class LinearPCMExtractor {
    private var ablScratch: UnsafeMutableRawPointer?
    private var ablScratchCapacity: Int = 0
    private var fallbackConverter: AudioConverterRef?
    private var fallbackSourceASBD: AudioStreamBasicDescription?
    private var fallbackInterleavedFloat: [Float] = []

    deinit {
        ablScratch?.deallocate()
        ablScratch = nil
        ablScratchCapacity = 0
        disposeFallbackConverter()
    }

    static func formatSummary(_ asbd: AudioStreamBasicDescription) -> String {
        let sr = Int(asbd.mSampleRate.rounded())
        let flags = String(asbd.mFormatFlags, radix: 16)
        return "sr=\(sr) ch=\(asbd.mChannelsPerFrame) bits=\(asbd.mBitsPerChannel) bpf=\(asbd.mBytesPerFrame) flags=0x\(flags)"
    }

    func extractMono(
        from sampleBuffer: CMSampleBuffer,
        asbd: AudioStreamBasicDescription,
        frameCount: Int,
        into monoDest: inout [Float]
    ) -> Bool {
        guard frameCount > 0, asbd.mFormatID == kAudioFormatLinearPCM, asbd.mChannelsPerFrame > 0 else {
            return false
        }
        guard let (ablPtr, retainedBlock) = copyAudioBufferList(from: sampleBuffer) else {
            return false
        }
        defer { _ = retainedBlock }

        if monoDest.count < frameCount {
            monoDest = [Float](repeating: 0, count: frameCount)
        }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let channels = Int(asbd.mChannelsPerFrame)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isAlignedHigh = (asbd.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        let bytesPerSample = isNonInterleaved
            ? Int(asbd.mBytesPerFrame)
            : (Int(asbd.mBytesPerFrame) / max(1, channels))
        let invChannels = 1.0 / Float(max(1, channels))

        if !isBigEndian {
            if isFloat && asbd.mBitsPerChannel == 32 && bytesPerSample == 4 {
                if extractMonoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, into: &monoDest, strideBytes: 4) { ptr, offset in
                    ptr.loadUnaligned(fromByteOffset: offset, as: Float.self)
                } {
                    if channels > 1 { scaleBuffer(&monoDest, count: frameCount, factor: invChannels) }
                    return true
                }
            } else if isFloat && asbd.mBitsPerChannel == 64 && bytesPerSample == 8 {
                if extractMonoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, into: &monoDest, strideBytes: 8) { ptr, offset in
                    Float(ptr.loadUnaligned(fromByteOffset: offset, as: Double.self))
                } {
                    if channels > 1 { scaleBuffer(&monoDest, count: frameCount, factor: invChannels) }
                    return true
                }
            } else if isSignedInt && asbd.mBitsPerChannel == 16 && bytesPerSample == 2 {
                let scale = invChannels / 32_768.0
                if extractMonoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, into: &monoDest, strideBytes: 2) { ptr, offset in
                    Float(ptr.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                } {
                    scaleBuffer(&monoDest, count: frameCount, factor: scale)
                    return true
                }
            } else if isSignedInt && asbd.mBitsPerChannel == 24 && bytesPerSample == 3 {
                let scale = invChannels / 8_388_608.0
                if extractMonoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, into: &monoDest, strideBytes: 3) { ptr, offset in
                    Self.decodeInt24LERaw(ptr, byteOffset: offset)
                } {
                    scaleBuffer(&monoDest, count: frameCount, factor: scale)
                    return true
                }
            } else if isSignedInt && asbd.mBitsPerChannel == 24 && bytesPerSample == 4 {
                let scale = isAlignedHigh ? (invChannels / 2_147_483_648.0) : (invChannels / 8_388_608.0)
                if extractMonoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, into: &monoDest, strideBytes: 4) { ptr, offset in
                    let raw = ptr.loadUnaligned(fromByteOffset: offset, as: Int32.self)
                    return isAlignedHigh ? Float(raw) : Float((raw << 8) >> 8)
                } {
                    scaleBuffer(&monoDest, count: frameCount, factor: scale)
                    return true
                }
            } else if isSignedInt && asbd.mBitsPerChannel == 32 && bytesPerSample == 4 {
                let scale = invChannels / 2_147_483_648.0
                if extractMonoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, into: &monoDest, strideBytes: 4) { ptr, offset in
                    Float(ptr.loadUnaligned(fromByteOffset: offset, as: Int32.self))
                } {
                    scaleBuffer(&monoDest, count: frameCount, factor: scale)
                    return true
                }
            }
        }

        guard convertWithAudioConverter(ablPtr: ablPtr, sourceASBD: asbd, frameCount: frameCount) else {
            return false
        }
        for i in 0..<frameCount {
            var sum: Float = 0
            let base = i * channels
            for ch in 0..<channels {
                sum += fallbackInterleavedFloat[base + ch]
            }
            monoDest[i] = sum * invChannels
        }
        return true
    }

    func extractStereo(
        from sampleBuffer: CMSampleBuffer,
        asbd: AudioStreamBasicDescription,
        frameCount: Int,
        left: inout [Float],
        right: inout [Float]
    ) -> Bool {
        guard frameCount > 0, asbd.mFormatID == kAudioFormatLinearPCM, asbd.mChannelsPerFrame > 0 else {
            return false
        }
        guard let (ablPtr, retainedBlock) = copyAudioBufferList(from: sampleBuffer) else {
            return false
        }
        defer { _ = retainedBlock }

        if left.count < frameCount {
            left = [Float](repeating: 0, count: frameCount)
            right = [Float](repeating: 0, count: frameCount)
        }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let channels = Int(asbd.mChannelsPerFrame)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isAlignedHigh = (asbd.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        let bytesPerSample = isNonInterleaved
            ? Int(asbd.mBytesPerFrame)
            : (Int(asbd.mBytesPerFrame) / max(1, channels))

        if !isBigEndian {
            if isFloat && asbd.mBitsPerChannel == 32 && bytesPerSample == 4 {
                if extractStereoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, left: &left, right: &right, strideBytes: 4) { ptr, offset in
                    ptr.loadUnaligned(fromByteOffset: offset, as: Float.self)
                } {
                    return true
                }
            } else if isFloat && asbd.mBitsPerChannel == 64 && bytesPerSample == 8 {
                if extractStereoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, left: &left, right: &right, strideBytes: 8) { ptr, offset in
                    Float(ptr.loadUnaligned(fromByteOffset: offset, as: Double.self))
                } {
                    return true
                }
            } else if isSignedInt && asbd.mBitsPerChannel == 16 && bytesPerSample == 2 {
                let scale: Float = 1.0 / 32_768.0
                if extractStereoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, left: &left, right: &right, strideBytes: 2) { ptr, offset in
                    Float(ptr.loadUnaligned(fromByteOffset: offset, as: Int16.self)) * scale
                } {
                    return true
                }
            } else if isSignedInt && asbd.mBitsPerChannel == 24 && bytesPerSample == 3 {
                let scale: Float = 1.0 / 8_388_608.0
                if extractStereoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, left: &left, right: &right, strideBytes: 3) { ptr, offset in
                    Self.decodeInt24LERaw(ptr, byteOffset: offset) * scale
                } {
                    return true
                }
            } else if isSignedInt && asbd.mBitsPerChannel == 24 && bytesPerSample == 4 {
                let scale: Float = isAlignedHigh ? (1.0 / 2_147_483_648.0) : (1.0 / 8_388_608.0)
                if extractStereoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, left: &left, right: &right, strideBytes: 4) { ptr, offset in
                    let raw = ptr.loadUnaligned(fromByteOffset: offset, as: Int32.self)
                    let val = isAlignedHigh ? Float(raw) : Float((raw << 8) >> 8)
                    return val * scale
                } {
                    return true
                }
            } else if isSignedInt && asbd.mBitsPerChannel == 32 && bytesPerSample == 4 {
                let scale: Float = 1.0 / 2_147_483_648.0
                if extractStereoTyped(buffers: buffers, channels: channels, frameCount: frameCount, isNonInterleaved: isNonInterleaved, left: &left, right: &right, strideBytes: 4) { ptr, offset in
                    Float(ptr.loadUnaligned(fromByteOffset: offset, as: Int32.self)) * scale
                } {
                    return true
                }
            }
        }

        guard convertWithAudioConverter(ablPtr: ablPtr, sourceASBD: asbd, frameCount: frameCount) else {
            return false
        }
        if channels == 1 {
            for i in 0..<frameCount {
                let s = fallbackInterleavedFloat[i]
                left[i] = s
                right[i] = s
            }
        } else {
            for i in 0..<frameCount {
                let base = i * channels
                left[i] = fallbackInterleavedFloat[base]
                right[i] = fallbackInterleavedFloat[base + 1]
            }
        }
        return true
    }

    @inline(__always)
    private static func decodeInt24LERaw(_ ptr: UnsafeRawPointer, byteOffset: Int) -> Float {
        let bytes = ptr.assumingMemoryBound(to: UInt8.self)
        let b0 = Int32(bytes[byteOffset])
        let b1 = Int32(bytes[byteOffset + 1]) << 8
        let b2 = Int32(Int8(bitPattern: bytes[byteOffset + 2])) << 16
        return Float(b0 | b1 | b2)
    }

    private func scaleBuffer(_ buf: inout [Float], count: Int, factor: Float) {
        buf.withUnsafeMutableBufferPointer { dst in
            guard let base = dst.baseAddress else { return }
            for i in 0..<count {
                base[i] *= factor
            }
        }
    }

    private func extractMonoTyped(
        buffers: UnsafeMutableAudioBufferListPointer,
        channels: Int,
        frameCount: Int,
        isNonInterleaved: Bool,
        into monoDest: inout [Float],
        strideBytes: Int,
        decode: (UnsafeRawPointer, Int) -> Float
    ) -> Bool {
        if isNonInterleaved {
            guard buffers.count >= channels else { return false }
            let required = frameCount * strideBytes
            for ch in 0..<channels {
                guard buffers[ch].mData != nil, Int(buffers[ch].mDataByteSize) >= required else {
                    return false
                }
            }
            monoDest.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                let ch0 = UnsafeRawPointer(buffers[0].mData!)
                for i in 0..<frameCount {
                    dstBase[i] = decode(ch0, i * strideBytes)
                }
                for ch in 1..<channels {
                    let chPtr = UnsafeRawPointer(buffers[ch].mData!)
                    for i in 0..<frameCount {
                        dstBase[i] += decode(chPtr, i * strideBytes)
                    }
                }
            }
            return true
        } else {
            guard !buffers.isEmpty,
                  let raw = buffers[0].mData,
                  Int(buffers[0].mDataByteSize) >= frameCount * channels * strideBytes else {
                return false
            }
            let src = UnsafeRawPointer(raw)
            let frameStride = channels * strideBytes
            monoDest.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                if channels == 1 {
                    for i in 0..<frameCount {
                        dstBase[i] = decode(src, i * strideBytes)
                    }
                } else {
                    for i in 0..<frameCount {
                        let frameOffset = i * frameStride
                        var sum: Float = 0
                        for ch in 0..<channels {
                            sum += decode(src, frameOffset + ch * strideBytes)
                        }
                        dstBase[i] = sum
                    }
                }
            }
            return true
        }
    }

    private func extractStereoTyped(
        buffers: UnsafeMutableAudioBufferListPointer,
        channels: Int,
        frameCount: Int,
        isNonInterleaved: Bool,
        left: inout [Float],
        right: inout [Float],
        strideBytes: Int,
        decode: (UnsafeRawPointer, Int) -> Float
    ) -> Bool {
        if isNonInterleaved {
            guard buffers.count >= channels,
                  let ch0Raw = buffers[0].mData,
                  Int(buffers[0].mDataByteSize) >= frameCount * strideBytes else {
                return false
            }
            let ch0 = UnsafeRawPointer(ch0Raw)
            if channels == 1 {
                for i in 0..<frameCount {
                    let s = decode(ch0, i * strideBytes)
                    left[i] = s
                    right[i] = s
                }
                return true
            }
            guard let ch1Raw = buffers[1].mData,
                  Int(buffers[1].mDataByteSize) >= frameCount * strideBytes else {
                return false
            }
            let ch1 = UnsafeRawPointer(ch1Raw)
            for i in 0..<frameCount {
                let offset = i * strideBytes
                left[i] = decode(ch0, offset)
                right[i] = decode(ch1, offset)
            }
            return true
        } else {
            guard !buffers.isEmpty,
                  let raw = buffers[0].mData,
                  Int(buffers[0].mDataByteSize) >= frameCount * channels * strideBytes else {
                return false
            }
            let src = UnsafeRawPointer(raw)
            if channels == 1 {
                for i in 0..<frameCount {
                    let s = decode(src, i * strideBytes)
                    left[i] = s
                    right[i] = s
                }
            } else {
                let frameStride = channels * strideBytes
                for i in 0..<frameCount {
                    let frameOffset = i * frameStride
                    left[i] = decode(src, frameOffset)
                    right[i] = decode(src, frameOffset + strideBytes)
                }
            }
            return true
        }
    }

    private func ensureABLScratch(byteCount: Int) -> UnsafeMutableRawPointer? {
        if let existing = ablScratch, ablScratchCapacity >= byteCount {
            return existing
        }
        ablScratch?.deallocate()
        let allocated = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        ablScratch = allocated
        ablScratchCapacity = byteCount
        return allocated
    }

    private func copyAudioBufferList(from sampleBuffer: CMSampleBuffer) -> (UnsafeMutablePointer<AudioBufferList>, CMBlockBuffer?)? {
        var neededSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, neededSize >= MemoryLayout<AudioBufferList>.size,
              let scratch = ensureABLScratch(byteCount: neededSize) else {
            return nil
        }

        let ablPtr = scratch.assumingMemoryBound(to: AudioBufferList.self)
        var retainedBlock: CMBlockBuffer?
        let getStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &retainedBlock
        )
        guard getStatus == noErr else { return nil }
        return (ablPtr, retainedBlock)
    }

    private func disposeFallbackConverter() {
        if let conv = fallbackConverter {
            AudioConverterDispose(conv)
            fallbackConverter = nil
            fallbackSourceASBD = nil
        }
    }

    private static func asbdEquals(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate
            && a.mFormatID == b.mFormatID
            && a.mFormatFlags == b.mFormatFlags
            && a.mBytesPerPacket == b.mBytesPerPacket
            && a.mFramesPerPacket == b.mFramesPerPacket
            && a.mBytesPerFrame == b.mBytesPerFrame
            && a.mChannelsPerFrame == b.mChannelsPerFrame
            && a.mBitsPerChannel == b.mBitsPerChannel
    }

    private func convertWithAudioConverter(
        ablPtr: UnsafeMutablePointer<AudioBufferList>,
        sourceASBD: AudioStreamBasicDescription,
        frameCount: Int
    ) -> Bool {
        let channels = Int(sourceASBD.mChannelsPerFrame)
        guard channels > 0 else { return false }

        if fallbackConverter == nil || fallbackSourceASBD.map({ !Self.asbdEquals($0, sourceASBD) }) ?? true {
            disposeFallbackConverter()
            var src = sourceASBD
            let bytesPerFrame = UInt32(channels * MemoryLayout<Float>.size)
            var dst = AudioStreamBasicDescription(
                mSampleRate: sourceASBD.mSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: bytesPerFrame,
                mFramesPerPacket: 1,
                mBytesPerFrame: bytesPerFrame,
                mChannelsPerFrame: sourceASBD.mChannelsPerFrame,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var created: AudioConverterRef?
            let status = AudioConverterNew(&src, &dst, &created)
            guard status == noErr, let created else { return false }
            fallbackConverter = created
            fallbackSourceASBD = sourceASBD
        }

        guard let converter = fallbackConverter else { return false }
        let totalFloats = frameCount * channels
        if fallbackInterleavedFloat.count < totalFloats {
            fallbackInterleavedFloat = [Float](repeating: 0, count: totalFloats)
        }
        let byteCount = UInt32(totalFloats * MemoryLayout<Float>.size)
        let convertStatus: OSStatus = fallbackInterleavedFloat.withUnsafeMutableBytes { outRaw in
            var outABL = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: sourceASBD.mChannelsPerFrame,
                    mDataByteSize: byteCount,
                    mData: outRaw.baseAddress
                )
            )
            return AudioConverterConvertComplexBuffer(converter, UInt32(frameCount), ablPtr, &outABL)
        }
        return convertStatus == noErr
    }
}

// MARK: - Microphone Voice Isolation Processor (Apple AUSoundIsolation)

/// Serial-queue processor wrapping Apple's native `kAudioUnitSubType_AUSoundIsolation` (`'vois'`)
/// neural voice-isolation Audio Unit (`High Quality Voice` with automatic fallback to `Voice`).
/// Operates directly on `SCStreamOutputType.microphone` `CMSampleBuffer`s, keeping exact lip-sync
/// via `kAudioUnitProperty_Latency` PTS compensation and tail-flushing on recording stop.
/// Must be accessed exclusively from a single serial queue (`RecordingAssetWriter.writerQueue`).
final class MicrophoneVoiceIsolationProcessor {
    private static let maxFramesPerSlice: UInt32 = 4096

    private var audioUnit: AudioUnit?
    private var isInitialized: Bool = false
    private var isDisabledForCurrentRate: Bool = false
    private var configuredSampleRate: Double = 0
    private var outputFormatDescription: CMAudioFormatDescription?
    private(set) var latencySeconds: Double = 0
    private(set) var usedHighQualityModel: Bool = false
    private var renderedSampleTime: Float64 = 0
    private var lastRawEndPTS: CMTime = .invalid
    private var didBypassForSystemMode: Bool = false

    // Pre-allocated reusable buffers (no per-packet heap churn on the serial writer queue).
    private let pcmExtractor = LinearPCMExtractor()
    private var monoInputBuffer: [Float] = []
    private var monoOutputBuffer: [Float] = []
    private var sliceOutputBuffer: [Float] = [Float](repeating: 0, count: Int(maxFramesPerSlice))

    // Transient slice view read synchronously inside `AudioUnitRender`'s `inputProc`.
    private var activeInputPointer: UnsafePointer<Float>?
    private var activeInputFrameCount: Int = 0

    deinit {
        teardownAudioUnit()
    }

    /// Processes a native-format microphone `CMSampleBuffer` through `AUSoundIsolation`, returning a
    /// latency-compensated mono Float32 `CMSampleBuffer` (or the original buffer unchanged on unsupported formats).
    func process(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer {
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return sampleBuffer
        }

        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0 else {
            return sampleBuffer
        }

        // Reconfigure audio unit if sample rate changed (first packet or Bluetooth/USB route switch).
        if abs(asbd.mSampleRate - configuredSampleRate) > 0.5 {
            configure(sampleRate: asbd.mSampleRate)
        }
        guard !isDisabledForCurrentRate,
              let au = audioUnit,
              isInitialized,
              let outFormatDesc = outputFormatDescription else {
            return sampleBuffer
        }

        if didBypassForSystemMode {
            AudioUnitReset(au, kAudioUnitScope_Global, 0)
            renderedSampleTime = 0
            didBypassForSystemMode = false
        }

        guard pcmExtractor.extractMono(from: sampleBuffer, asbd: asbd, frameCount: frameCount, into: &monoInputBuffer) else {
            return sampleBuffer
        }

        guard renderMonoSlices(audioUnit: au, frameCount: frameCount) else {
            return sampleBuffer
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let rateTimescale = CMTimeScale(max(1, Int32(asbd.mSampleRate.rounded())))
        let packetDuration = CMTime(value: CMTimeValue(frameCount), timescale: rateTimescale)
        lastRawEndPTS = CMTimeAdd(rawPTS, packetDuration)

        let latencyTime = CMTime(seconds: latencySeconds, preferredTimescale: rateTimescale)
        let compensatedPTS = CMTimeSubtract(rawPTS, latencyTime)

        return makeMonoFloatSampleBuffer(
            frameCount: frameCount,
            presentationTime: compensatedPTS,
            formatDescription: outFormatDesc
        ) ?? sampleBuffer
    }

    /// Marks that the current packet bypassed local `AUSoundIsolation` because macOS Control Center
    /// Voice Isolation is actively processing the microphone route, so resuming later resets filter state.
    func noteBypassedForSystemVoiceIsolation() {
        didBypassForSystemMode = true
    }

    /// Flushes the remaining `latencySeconds` of buffered voice audio when stopping a recording
    /// so the speaker's final syllable is not clipped off.
    func flushTail() -> CMSampleBuffer? {
        guard !isDisabledForCurrentRate,
              !didBypassForSystemMode,
              let au = audioUnit,
              isInitialized,
              let outFormatDesc = outputFormatDescription,
              configuredSampleRate > 0,
              latencySeconds > 0.001,
              lastRawEndPTS.isValid, !lastRawEndPTS.isIndefinite else {
            return nil
        }

        let tailFrames = max(1, Int((latencySeconds * configuredSampleRate).rounded(.up)))
        if monoInputBuffer.count < tailFrames {
            monoInputBuffer = [Float](repeating: 0, count: tailFrames)
        } else {
            monoInputBuffer.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress {
                    memset(base, 0, tailFrames * MemoryLayout<Float>.size)
                }
            }
        }

        guard renderMonoSlices(audioUnit: au, frameCount: tailFrames) else {
            return nil
        }

        let rateTimescale = CMTimeScale(max(1, Int32(configuredSampleRate.rounded())))
        let latencyTime = CMTime(seconds: latencySeconds, preferredTimescale: rateTimescale)
        let tailPTS = CMTimeSubtract(lastRawEndPTS, latencyTime)
        lastRawEndPTS = .invalid

        return makeMonoFloatSampleBuffer(
            frameCount: tailFrames,
            presentationTime: tailPTS,
            formatDescription: outFormatDesc
        )
    }

    private func configure(sampleRate: Double) {
        teardownAudioUnit()
        configuredSampleRate = sampleRate
        isDisabledForCurrentRate = false
        latencySeconds = 0
        usedHighQualityModel = false
        renderedSampleTime = 0
        lastRawEndPTS = .invalid
        outputFormatDescription = nil

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_AUSoundIsolation,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            isDisabledForCurrentRate = true
            return
        }

        var createdUnit: AudioUnit?
        guard AudioComponentInstanceNew(component, &createdUnit) == noErr,
              let au = createdUnit else {
            isDisabledForCurrentRate = true
            return
        }
        self.audioUnit = au

        var monoASBD = AudioStreamBasicDescription(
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
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &monoASBD, asbdSize) == noErr,
              AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &monoASBD, asbdSize) == noErr else {
            teardownAudioUnit()
            isDisabledForCurrentRate = true
            return
        }

        var maxFrames = Self.maxFramesPerSlice
        _ = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )

        var callbackStruct = AURenderCallbackStruct(
            inputProc: { refCon, _, _, _, inNumberFrames, ioData -> OSStatus in
                guard let ioData else { return kAudio_ParamError }
                let processor = Unmanaged<MicrophoneVoiceIsolationProcessor>.fromOpaque(refCon).takeUnretainedValue()
                let abl = UnsafeMutableAudioBufferListPointer(ioData)
                guard !abl.isEmpty else { return kAudio_ParamError }
                let requestedBytes = Int(inNumberFrames) * MemoryLayout<Float>.size
                abl[0].mNumberChannels = 1
                abl[0].mDataByteSize = UInt32(requestedBytes)
                if let dst = abl[0].mData {
                    if let src = processor.activeInputPointer, processor.activeInputFrameCount > 0 {
                        let copyBytes = min(requestedBytes, processor.activeInputFrameCount * MemoryLayout<Float>.size)
                        memcpy(dst, src, copyBytes)
                        if copyBytes < requestedBytes {
                            memset(dst.advanced(by: copyBytes), 0, requestedBytes - copyBytes)
                        }
                    } else {
                        memset(dst, 0, requestedBytes)
                    }
                } else if let src = processor.activeInputPointer, processor.activeInputFrameCount >= Int(inNumberFrames) {
                    abl[0].mData = UnsafeMutableRawPointer(mutating: src)
                } else {
                    return kAudio_ParamError
                }
                return noErr
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        guard AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        ) == noErr else {
            teardownAudioUnit()
            isDisabledForCurrentRate = true
            return
        }

        _ = AudioUnitSetParameter(
            au,
            kAUSoundIsolationParam_WetDryMixPercent,
            kAudioUnitScope_Global,
            0,
            100.0,
            0
        )

        // Prefer Apple's High Quality Voice isolation model (macOS 15+), falling back to standard Voice model.
        let hqStatus = AudioUnitSetParameter(
            au,
            kAUSoundIsolationParam_SoundToIsolate,
            kAudioUnitScope_Global,
            0,
            Float(kAUSoundIsolationSoundType_HighQualityVoice),
            0
        )
        if hqStatus == noErr, AudioUnitInitialize(au) == noErr {
            isInitialized = true
            usedHighQualityModel = true
        } else {
            _ = AudioUnitSetParameter(
                au,
                kAUSoundIsolationParam_SoundToIsolate,
                kAudioUnitScope_Global,
                0,
                Float(kAUSoundIsolationSoundType_Voice),
                0
            )
            guard AudioUnitInitialize(au) == noErr else {
                teardownAudioUnit()
                isDisabledForCurrentRate = true
                return
            }
            isInitialized = true
            usedHighQualityModel = false
        }

        var latency: Float64 = 0
        var latencySize = UInt32(MemoryLayout<Float64>.size)
        if AudioUnitGetProperty(au, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency, &latencySize) == noErr,
           latency.isFinite, latency >= 0 {
            latencySeconds = latency
        }

        var fmtDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &monoASBD,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &fmtDesc
        )
        guard fmtStatus == noErr, let fmtDesc else {
            teardownAudioUnit()
            isDisabledForCurrentRate = true
            return
        }
        outputFormatDescription = fmtDesc
    }

    private func teardownAudioUnit() {
        if let au = audioUnit {
            if isInitialized {
                AudioUnitUninitialize(au)
                isInitialized = false
            }
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
    }

    private func renderMonoSlices(audioUnit au: AudioUnit, frameCount: Int) -> Bool {
        if monoOutputBuffer.count < frameCount {
            monoOutputBuffer = [Float](repeating: 0, count: frameCount)
        }
        let maxSlice = Int(Self.maxFramesPerSlice)
        var offset = 0
        while offset < frameCount {
            let sliceCount = min(maxSlice, frameCount - offset)
            let status: OSStatus = monoInputBuffer.withUnsafeBufferPointer { inBuf in
                guard let inBase = inBuf.baseAddress else { return kAudio_ParamError }
                activeInputPointer = inBase.advanced(by: offset)
                activeInputFrameCount = sliceCount
                defer {
                    activeInputPointer = nil
                    activeInputFrameCount = 0
                }
                var flags: AudioUnitRenderActionFlags = []
                var timestamp = AudioTimeStamp()
                timestamp.mFlags = .sampleTimeValid
                timestamp.mSampleTime = renderedSampleTime
                return sliceOutputBuffer.withUnsafeMutableBytes { outRaw in
                    var outABL = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: 1,
                            mDataByteSize: UInt32(sliceCount * MemoryLayout<Float>.size),
                            mData: outRaw.baseAddress
                        )
                    )
                    return AudioUnitRender(au, &flags, &timestamp, 0, UInt32(sliceCount), &outABL)
                }
            }
            guard status == noErr else { return false }
            monoOutputBuffer.withUnsafeMutableBufferPointer { dst in
                sliceOutputBuffer.withUnsafeBufferPointer { src in
                    if let dstBase = dst.baseAddress, let srcBase = src.baseAddress {
                        memcpy(dstBase.advanced(by: offset), srcBase, sliceCount * MemoryLayout<Float>.size)
                    }
                }
            }
            renderedSampleTime += Float64(sliceCount)
            offset += sliceCount
        }
        return true
    }

    private func makeMonoFloatSampleBuffer(
        frameCount: Int,
        presentationTime: CMTime,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        let byteCount = frameCount * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = monoOutputBuffer.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: frameCount,
            presentationTimeStamp: presentationTime,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        return (createStatus == noErr) ? sampleBuffer : nil
    }
}

// MARK: - Real-Time Stereo Audio Mixer (System Audio + Microphone -> Single Track)

/// Serial-queue real-time mixer that combines asynchronous System Audio and Microphone
/// `CMSampleBuffer` streams into one time-aligned 48 kHz stereo Float32 stream.
///
/// Why this exists: cross-platform players (VLC, IINA, mpv, browsers, YouTube, Slack) only play
/// Audio Track 1 by default. Writing System Audio as Track 1 and Microphone as Track 2 causes
/// silent playback outside QuickTime whenever desktop audio is quiet. Mixing both sources into
/// one stereo track guarantees universal playback while preserving exact lip-sync across
/// `AUSoundIsolation`'s ~92 ms latency compensation.
///
/// Must be accessed exclusively from a single serial queue (`RecordingAssetWriter.writerQueue`).
final class RealtimeStereoAudioMixer {
    enum Source {
        case system
        case microphone
    }

    static let targetSampleRate: Double = 48_000.0
    static let targetTimescale: CMTimeScale = 48_000
    static let emitChunkFrames: Int = 960              // 20 ms @ 48 kHz
    static let maxHoldbackFrames: Int64 = 28_800       // 600 ms (handles USB/wireless mic + ~92 ms AUSoundIsolation latency)
    private static let continuitySnapToleranceFrames: Int64 = 48  // 1 ms @ 48 kHz
    private static let maxAccumulatorFrames: Int = 48_000 * 4     // 4 s safety ceiling

    private var originPTS: CMTime = .invalid
    private var nextEmitSampleIndex: Int64 = 0
    private var systemHighWaterIndex: Int64 = -1
    private var micHighWaterIndex: Int64 = -1
    private var lastSystemEndIndex: Int64 = -1
    private var lastMicEndIndex: Int64 = -1
    private var systemClockOffsetFrames: Int64 = 0
    private var micClockOffsetFrames: Int64 = 0

    // Diagnostic counters (read once on recording finish).
    private(set) var systemPacketsAccepted: Int = 0
    private(set) var micPacketsAccepted: Int = 0
    private(set) var systemExtractFailures: Int = 0
    private(set) var micExtractFailures: Int = 0
    private(set) var systemSkewRescues: Int = 0
    private(set) var micSkewRescues: Int = 0
    private(set) var emittedBuffersCount: Int = 0
    private(set) var lastSystemFormatSummary: String = "none"
    private(set) var lastMicFormatSummary: String = "none"
    private(set) var peakOutputAmplitude: Float = 0

    private var accumLeft: [Float] = []
    private var accumRight: [Float] = []
    private var readOffset: Int = 0

    // Reusable scratch buffers (zero per-packet heap churn on writerQueue).
    private let pcmExtractor = LinearPCMExtractor()
    private var extractLeft: [Float] = []
    private var extractRight: [Float] = []
    private var resampleLeft: [Float] = []
    private var resampleRight: [Float] = []
    private var interleavedOut: [Float] = [Float](repeating: 0, count: emitChunkFrames * 2)
    private let outputFormatDescription: CMAudioFormatDescription?

    init() {
        var stereoASBD = AudioStreamBasicDescription(
            mSampleRate: Self.targetSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        var fmtDesc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &stereoASBD,
            layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &fmtDesc
        )
        self.outputFormatDescription = (status == noErr) ? fmtDesc : nil
    }

    func setOriginPTS(_ pts: CMTime) {
        guard !originPTS.isValid, pts.isValid, !pts.isIndefinite else { return }
        // Round toward +infinity so emitted chunk 0 is guaranteed >= firstVideoPTS.
        originPTS = CMTimeConvertScale(pts, timescale: Self.targetTimescale, method: .roundTowardPositiveInfinity)
    }

    /// Transparent soft limiter: bit-exact linear up to ±0.90, smooth tanh knee above ±0.90 to avoid
    /// harsh digital clipping when loud desktop audio and loud voice peak simultaneously.
    static func softLimit(_ sample: Float) -> Float {
        guard sample.isFinite else { return 0 }
        let absVal = abs(sample)
        if absVal <= 0.90 {
            return sample
        }
        let excess = (absVal - 0.90) / 0.10
        let limited = 0.90 + 0.0999 * tanh(excess)
        return sample < 0 ? -limited : limited
    }

    /// Ingests a native-format `CMSampleBuffer` from either `.system` or `.microphone` and returns
    /// any fully aligned 20 ms mixed stereo `CMSampleBuffer`s that are now ready to encode.
    @discardableResult
    func ingest(_ sampleBuffer: CMSampleBuffer, source: Source) -> [CMSampleBuffer] {
        guard originPTS.isValid else { return [] }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return []
        }

        let asbd = asbdPtr.pointee
        if source == .system {
            if lastSystemFormatSummary == "none" {
                lastSystemFormatSummary = LinearPCMExtractor.formatSummary(asbd)
            }
        } else {
            if lastMicFormatSummary == "none" {
                lastMicFormatSummary = LinearPCMExtractor.formatSummary(asbd)
            }
        }

        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0 else {
            if source == .system { systemExtractFailures += 1 } else { micExtractFailures += 1 }
            return []
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, !pts.isIndefinite else { return [] }
        let deltaSeconds = CMTimeSubtract(pts, originPTS).seconds
        guard deltaSeconds.isFinite else { return [] }

        guard pcmExtractor.extractStereo(
            from: sampleBuffer,
            asbd: asbd,
            frameCount: frameCount,
            left: &extractLeft,
            right: &extractRight
        ) else {
            if source == .system { systemExtractFailures += 1 } else { micExtractFailures += 1 }
            return []
        }

        let outCount: Int
        let useResampled: Bool
        if abs(asbd.mSampleRate - Self.targetSampleRate) > 1.0 {
            outCount = max(1, Int((Double(frameCount) * Self.targetSampleRate / asbd.mSampleRate).rounded()))
            resampleExtracted(fromCount: frameCount, inputSampleRate: asbd.mSampleRate, toCount: outCount)
            useResampled = true
        } else {
            outCount = frameCount
            useResampled = false
        }

        let clockOffset = (source == .system) ? systemClockOffsetFrames : micClockOffsetFrames
        var startIndex = Int64((deltaSeconds * Self.targetSampleRate).rounded()) + clockOffset
        let lastEnd = (source == .system) ? lastSystemEndIndex : lastMicEndIndex
        if lastEnd >= 0 && abs(startIndex - lastEnd) <= Self.continuitySnapToleranceFrames {
            startIndex = lastEnd
        }

        var endIndex = startIndex + Int64(outCount)
        if endIndex <= nextEmitSampleIndex {
            // While nextEmitSampleIndex == 0, packets ending <= 0 are intentional pre-session priming
            // frames (e.g. AUSoundIsolation's initial ~92 ms latency). Once output has advanced past
            // t = 0, rescue a lagging stream (e.g. > 600 ms wireless/USB mic lag or clock skew)
            // so we never silently drop all future audio from that source.
            if nextEmitSampleIndex > 0 {
                let rescueShift = nextEmitSampleIndex - startIndex
                if source == .system {
                    systemClockOffsetFrames += rescueShift
                    systemSkewRescues += 1
                } else {
                    micClockOffsetFrames += rescueShift
                    micSkewRescues += 1
                }
                startIndex = nextEmitSampleIndex
                endIndex = startIndex + Int64(outCount)
            } else {
                if endIndex > lastEnd {
                    if source == .system {
                        lastSystemEndIndex = endIndex
                    } else {
                        lastMicEndIndex = endIndex
                    }
                }
                return []
            }
        }

        var emitted: [CMSampleBuffer] = []

        // Guard against unbounded accumulator growth after a long pause/discontinuity on one source.
        if endIndex - nextEmitSampleIndex > Int64(Self.maxAccumulatorFrames) {
            let forceUntil = max(nextEmitSampleIndex, startIndex - Self.maxHoldbackFrames)
            emitted.append(contentsOf: emitBuffers(upTo: forceUntil, allowPartialTail: false))
            if endIndex - nextEmitSampleIndex > Int64(Self.maxAccumulatorFrames) {
                // Jump timeline directly past extreme silence gap to stay bounded.
                accumLeft.removeAll(keepingCapacity: true)
                accumRight.removeAll(keepingCapacity: true)
                readOffset = 0
                nextEmitSampleIndex = max(nextEmitSampleIndex, startIndex)
            }
        }

        let skip = Int(max(0, nextEmitSampleIndex - startIndex))
        let writeCount = outCount - skip
        guard writeCount > 0 else { return emitted }

        let offset = Int(max(0, startIndex - nextEmitSampleIndex))
        let requiredLength = readOffset + offset + writeCount
        if accumLeft.count < requiredLength {
            let growth = requiredLength - accumLeft.count
            accumLeft.append(contentsOf: repeatElement(Float(0), count: growth))
            accumRight.append(contentsOf: repeatElement(Float(0), count: growth))
        }

        let dstBaseIndex = readOffset + offset
        if useResampled {
            for i in 0..<writeCount {
                accumLeft[dstBaseIndex + i] += resampleLeft[skip + i]
                accumRight[dstBaseIndex + i] += resampleRight[skip + i]
            }
        } else {
            for i in 0..<writeCount {
                accumLeft[dstBaseIndex + i] += extractLeft[skip + i]
                accumRight[dstBaseIndex + i] += extractRight[skip + i]
            }
        }

        switch source {
        case .system:
            lastSystemEndIndex = endIndex
            systemHighWaterIndex = max(systemHighWaterIndex, endIndex)
            systemPacketsAccepted += 1
        case .microphone:
            lastMicEndIndex = endIndex
            micHighWaterIndex = max(micHighWaterIndex, endIndex)
            micPacketsAccepted += 1
        }

        emitted.append(contentsOf: drainReadyBuffers())
        return emitted
    }

    func drainReadyBuffers() -> [CMSampleBuffer] {
        guard originPTS.isValid else { return [] }
        let safeWatermark: Int64
        if systemHighWaterIndex >= 0 && micHighWaterIndex >= 0 {
            safeWatermark = max(
                min(systemHighWaterIndex, micHighWaterIndex),
                max(systemHighWaterIndex, micHighWaterIndex) - Self.maxHoldbackFrames
            )
        } else if systemHighWaterIndex >= 0 || micHighWaterIndex >= 0 {
            safeWatermark = max(systemHighWaterIndex, micHighWaterIndex) - Self.maxHoldbackFrames
        } else {
            return []
        }
        return emitBuffers(upTo: safeWatermark, allowPartialTail: false)
    }

    /// Emits all remaining buffered audio up to the latest high-water mark when stopping a recording.
    func flushRemaining() -> [CMSampleBuffer] {
        guard originPTS.isValid else { return [] }
        let targetEnd = max(systemHighWaterIndex, micHighWaterIndex)
        guard targetEnd > nextEmitSampleIndex else { return [] }
        return emitBuffers(upTo: targetEnd, allowPartialTail: true)
    }

    private func emitBuffers(upTo targetEnd: Int64, allowPartialTail: Bool) -> [CMSampleBuffer] {
        guard let fmtDesc = outputFormatDescription else { return [] }
        var out: [CMSampleBuffer] = []

        while nextEmitSampleIndex < targetEnd {
            let remaining = targetEnd - nextEmitSampleIndex
            let chunk: Int
            if remaining >= Int64(Self.emitChunkFrames) {
                chunk = Self.emitChunkFrames
            } else if allowPartialTail {
                chunk = Int(remaining)
            } else {
                break
            }

            if interleavedOut.count < chunk * 2 {
                interleavedOut = [Float](repeating: 0, count: chunk * 2)
            }

            let available = max(0, accumLeft.count - readOffset)
            let copyCount = min(chunk, available)
            for i in 0..<copyCount {
                let idx = readOffset + i
                let l = Self.softLimit(accumLeft[idx])
                let r = Self.softLimit(accumRight[idx])
                interleavedOut[i * 2] = l
                interleavedOut[i * 2 + 1] = r
                let mag = max(abs(l), abs(r))
                if mag > peakOutputAmplitude {
                    peakOutputAmplitude = mag
                }
            }
            if copyCount < chunk {
                for i in copyCount..<chunk {
                    interleavedOut[i * 2] = 0
                    interleavedOut[i * 2 + 1] = 0
                }
            }

            let pts = CMTimeAdd(originPTS, CMTime(value: nextEmitSampleIndex, timescale: Self.targetTimescale))
            if let sampleBuffer = makeStereoInterleavedSampleBuffer(
                frameCount: chunk,
                presentationTime: pts,
                formatDescription: fmtDesc
            ) {
                out.append(sampleBuffer)
                emittedBuffersCount += 1
            }

            readOffset = min(accumLeft.count, readOffset + chunk)
            nextEmitSampleIndex += Int64(chunk)

            if readOffset >= 4096 {
                accumLeft.removeFirst(readOffset)
                accumRight.removeFirst(readOffset)
                readOffset = 0
            }
        }

        if allowPartialTail && readOffset > 0 {
            accumLeft.removeFirst(min(readOffset, accumLeft.count))
            accumRight.removeFirst(min(readOffset, accumRight.count))
            readOffset = 0
        }

        return out
    }

    private func resampleExtracted(fromCount: Int, inputSampleRate: Double, toCount: Int) {
        if resampleLeft.count < toCount {
            resampleLeft = [Float](repeating: 0, count: toCount)
            resampleRight = [Float](repeating: 0, count: toCount)
        }
        let step = inputSampleRate / Self.targetSampleRate
        let maxSrcIndex = fromCount - 1
        for i in 0..<toCount {
            let pos = Double(i) * step
            let idx0 = min(maxSrcIndex, Int(pos))
            let idx1 = min(maxSrcIndex, idx0 + 1)
            let frac = Float(pos - Double(idx0))
            let l0 = extractLeft[idx0]
            let r0 = extractRight[idx0]
            resampleLeft[i] = l0 + (extractLeft[idx1] - l0) * frac
            resampleRight[i] = r0 + (extractRight[idx1] - r0) * frac
        }
    }

    private func makeStereoInterleavedSampleBuffer(
        frameCount: Int,
        presentationTime: CMTime,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        let byteCount = frameCount * 2 * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = interleavedOut.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: frameCount,
            presentationTimeStamp: presentationTime,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        return (createStatus == noErr) ? sampleBuffer : nil
    }
}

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
    private let mixedAudioInput: AVAssetWriterInput?
    private let systemAudioInput: AVAssetWriterInput?
    private let microphoneAudioInput: AVAssetWriterInput?
    private let audioMixer: RealtimeStereoAudioMixer?
    private let voiceIsolationProcessor: MicrophoneVoiceIsolationProcessor?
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
    private var lastMixedAudioPTS: CMTime = .invalid
    private var lastSystemAudioPTS: CMTime = .invalid
    private var lastMicrophoneAudioPTS: CMTime = .invalid
    private var writtenVideoFrames: Int = 0
    private var mixedAudioAppendedCount: Int = 0
    private var mixedAudioDroppedNotReadyCount: Int = 0
    private var mixedAudioDroppedPTSCount: Int = 0
    private var onFailure: (@Sendable (Error) -> Void)?

    init(
        outputURL: URL,
        fileFormat: RecordingFileFormat,
        encodingSpec: RecordingVideoEncodingSpec,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        enableMicrophoneVoiceIsolation: Bool = true,
        separateAudioTracks: Bool = false,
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

        var stereoChannelLayout = AudioChannelLayout()
        stereoChannelLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let stereoChannelLayoutData = Data(bytes: &stereoChannelLayout, count: MemoryLayout<AudioChannelLayout>.size)

        var monoChannelLayout = AudioChannelLayout()
        monoChannelLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        let monoChannelLayoutData = Data(bytes: &monoChannelLayout, count: MemoryLayout<AudioChannelLayout>.size)

        let stereoAudioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVChannelLayoutKey: stereoChannelLayoutData,
            AVEncoderBitRateKey: 192_000
        ]

        // Voice microphones are typically mono; encoding 1 channel cuts software AAC CPU roughly in half
        // with identical spoken-voice fidelity while keeping system/mixed audio full stereo.
        let microphoneAudioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVChannelLayoutKey: monoChannelLayoutData,
            AVEncoderBitRateKey: 128_000
        ]

        let shouldMixIntoSingleTrack = captureSystemAudio && captureMicrophone && !separateAudioTracks

        var mixedInput: AVAssetWriterInput?
        var sysInput: AVAssetWriterInput?
        var micInput: AVAssetWriterInput?

        if shouldMixIntoSingleTrack {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: stereoAudioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                mixedInput = input
            }
        } else {
            if captureSystemAudio {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: stereoAudioSettings)
                input.expectsMediaDataInRealTime = true
                if writer.canAdd(input) {
                    writer.add(input)
                    sysInput = input
                }
            }

            if captureMicrophone {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: microphoneAudioSettings)
                input.expectsMediaDataInRealTime = true
                if writer.canAdd(input) {
                    writer.add(input)
                    micInput = input
                }
            }
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.mixedAudioInput = mixedInput
        self.systemAudioInput = sysInput
        self.microphoneAudioInput = micInput
        self.audioMixer = (mixedInput != nil) ? RealtimeStereoAudioMixer() : nil
        self.voiceIsolationProcessor = (captureMicrophone && (mixedInput != nil || micInput != nil) && enableMicrophoneVoiceIsolation)
            ? MicrophoneVoiceIsolationProcessor()
            : nil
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

                    flushMicrophoneVoiceIsolationTailOnQueue()
                    flushMixedAudioRemainingOnQueue()
                    if let mixer = audioMixer {
                        let details = "sysIn=\(mixer.systemPacketsAccepted) sysFail=\(mixer.systemExtractFailures) sysFmt=(\(mixer.lastSystemFormatSummary)) sysRescue=\(mixer.systemSkewRescues) micIn=\(mixer.micPacketsAccepted) micFail=\(mixer.micExtractFailures) micFmt=(\(mixer.lastMicFormatSummary)) micRescue=\(mixer.micSkewRescues) emitted=\(mixer.emittedBuffersCount) appended=\(mixedAudioAppendedCount) dropNotReady=\(mixedAudioDroppedNotReadyCount) dropPTS=\(mixedAudioDroppedPTSCount) peak=\(String(format: "%.3f", mixer.peakOutputAmplitude))"
                        DiagnosticLogger.shared.log("recording", "mixedAudioSummary", details: details)
                    }
                    videoInput.markAsFinished()
                    mixedAudioInput?.markAsFinished()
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
            audioMixer?.setOriginPTS(pts)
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
        guard hasStartedSession else { return }
        let useMixedPipeline = (mixedAudioInput != nil && audioMixer != nil)
        guard useMixedPipeline || input != nil else { return }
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
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid, !rawPTS.isIndefinite else { return }
        // Never feed audio captured before the initial video session timestamp.
        guard CMTimeCompare(rawPTS, firstVideoPTS) >= 0 else { return }

        let bufferToAppend: CMSampleBuffer
        if isMicrophone, let processor = voiceIsolationProcessor {
            if AVCaptureDevice.activeMicrophoneMode == .voiceIsolation {
                // macOS Control Center Voice Isolation is already active on this route; avoid double-processing.
                processor.noteBypassedForSystemVoiceIsolation()
                bufferToAppend = sampleBuffer
            } else {
                bufferToAppend = processor.process(sampleBuffer)
            }
        } else {
            bufferToAppend = sampleBuffer
        }

        if useMixedPipeline, let mixer = audioMixer {
            let readyBuffers = mixer.ingest(bufferToAppend, source: isMicrophone ? .microphone : .system)
            appendMixedBuffersOnQueue(readyBuffers)
            return
        }

        guard let input else { return }
        let effectivePTS = CMSampleBufferGetPresentationTimeStamp(bufferToAppend)
        guard effectivePTS.isValid, !effectivePTS.isIndefinite else { return }
        // Initial ~92ms latency-compensated priming buffers fall before `firstVideoPTS` and are skipped cleanly.
        guard CMTimeCompare(effectivePTS, firstVideoPTS) >= 0 else { return }

        let lastPTS = isMicrophone ? lastMicrophoneAudioPTS : lastSystemAudioPTS
        if lastPTS.isValid, CMTimeCompare(effectivePTS, lastPTS) <= 0 {
            return
        }

        guard input.isReadyForMoreMediaData else { return }

        if input.append(bufferToAppend) {
            if isMicrophone {
                lastMicrophoneAudioPTS = effectivePTS
            } else {
                lastSystemAudioPTS = effectivePTS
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

    private func appendMixedBuffersOnQueue(_ buffers: [CMSampleBuffer], waitForReadiness: Bool = false) {
        guard !buffers.isEmpty,
              let mixedInput = mixedAudioInput,
              assetWriter.status == .writing else {
            return
        }
        for buffer in buffers {
            guard case .writing = writerState, assetWriter.status == .writing else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard pts.isValid, !pts.isIndefinite,
                  CMTimeCompare(pts, firstVideoPTS) >= 0 else {
                mixedAudioDroppedPTSCount += 1
                continue
            }
            if lastMixedAudioPTS.isValid, CMTimeCompare(pts, lastMixedAudioPTS) <= 0 {
                mixedAudioDroppedPTSCount += 1
                continue
            }
            if waitForReadiness && !mixedInput.isReadyForMoreMediaData {
                for _ in 0..<50 where !mixedInput.isReadyForMoreMediaData {
                    Thread.sleep(forTimeInterval: 0.001)
                }
            }
            guard mixedInput.isReadyForMoreMediaData else {
                mixedAudioDroppedNotReadyCount += 1
                continue
            }
            if mixedInput.append(buffer) {
                lastMixedAudioPTS = pts
                mixedAudioAppendedCount += 1
            } else if assetWriter.status != .writing || assetWriter.error != nil {
                let err = assetWriter.error ?? NSError(
                    domain: "com.screenscribble.recording",
                    code: -109,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to append mixed audio samples to recording."]
                )
                transitionToFailedOnQueue(err)
                return
            }
        }
    }

    private func flushMicrophoneVoiceIsolationTailOnQueue() {
        guard let processor = voiceIsolationProcessor,
              hasStartedSession,
              assetWriter.status == .writing,
              let tailBuffer = processor.flushTail() else {
            return
        }
        if let mixer = audioMixer, mixedAudioInput != nil {
            let readyBuffers = mixer.ingest(tailBuffer, source: .microphone)
            appendMixedBuffersOnQueue(readyBuffers, waitForReadiness: true)
            return
        }
        guard let micInput = microphoneAudioInput, micInput.isReadyForMoreMediaData else {
            return
        }
        let tailPTS = CMSampleBufferGetPresentationTimeStamp(tailBuffer)
        guard tailPTS.isValid, !tailPTS.isIndefinite,
              CMTimeCompare(tailPTS, firstVideoPTS) >= 0,
              (!lastMicrophoneAudioPTS.isValid || CMTimeCompare(tailPTS, lastMicrophoneAudioPTS) > 0) else {
            return
        }
        if micInput.append(tailBuffer) {
            lastMicrophoneAudioPTS = tailPTS
        }
    }

    private func flushMixedAudioRemainingOnQueue() {
        guard let mixer = audioMixer,
              mixedAudioInput != nil,
              hasStartedSession,
              assetWriter.status == .writing else {
            return
        }
        let remaining = mixer.flushRemaining()
        appendMixedBuffersOnQueue(remaining, waitForReadiness: true)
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

// MARK: - Recording Start/Stop Status Pill HUD (Excluded from Capture)

enum RecordingStatusPillEvent: Equatable, Sendable {
    case started
    case stopped

    var message: String {
        switch self {
        case .started: return "Recording Started"
        case .stopped: return "Recording Stopped"
        }
    }

    var symbolName: String {
        switch self {
        case .started: return "record.circle.fill"
        case .stopped: return "stop.circle.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .started: return .red
        case .stopped: return .secondary
        }
    }
}

@MainActor
@Observable
private final class RecordingStatusPillModel {
    var event: RecordingStatusPillEvent = .started
}

/// Click-through, non-activating, transparent Liquid Glass pill panel shown briefly when recording
/// starts or stops. Explicitly excluded from screen capture via both `sharingType = .none` and
/// `SCContentFilter(display:excludingWindows:)`.
final class RecordingStatusHUDPanel: NSPanel {
    nonisolated static let panelLevel = NSWindow.Level(rawValue: CanvasPanel.floatingOverlayLevel.rawValue + 1)

    fileprivate init(model: RecordingStatusPillModel) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 68),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = Self.panelLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        sharingType = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        ignoresMouseEvents = true
        alphaValue = 0

        contentView = NSHostingView(rootView: RecordingStatusHUDView(model: model))
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct RecordingStatusHUDView: View {
    @Bindable var model: RecordingStatusPillModel

    var body: some View {
        ZStack(alignment: .center) {
            Color.clear

            GlassEffectContainer {
                HStack(spacing: 9) {
                    Image(systemName: model.event.symbolName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(model.event.accentColor)
                    Text(model.event.message)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: Capsule())
                .padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

/// Manages the fading transparent start/stop status pill with zero blocking delay and 0% idle CPU/GPU.
@MainActor
final class RecordingStatusHUDController {
    static let peakAlpha: CGFloat = 0.86
    static let defaultFadeInDuration: TimeInterval = 0.16
    static let defaultHoldDuration: TimeInterval = 1.15
    static let defaultFadeOutDuration: TimeInterval = 0.55

    private let model = RecordingStatusPillModel()
    private(set) var panel: RecordingStatusHUDPanel?
    private(set) var currentEvent: RecordingStatusPillEvent?
    private(set) var isShowing: Bool = false

    private let fadeInDuration: TimeInterval
    private let holdDuration: TimeInterval
    private let fadeOutDuration: TimeInterval

    private var presentationGeneration: UInt64 = 0
    private var lifecycleTask: Task<Void, Never>?

    init(
        fadeInDuration: TimeInterval = RecordingStatusHUDController.defaultFadeInDuration,
        holdDuration: TimeInterval = RecordingStatusHUDController.defaultHoldDuration,
        fadeOutDuration: TimeInterval = RecordingStatusHUDController.defaultFadeOutDuration
    ) {
        self.fadeInDuration = fadeInDuration
        self.holdDuration = holdDuration
        self.fadeOutDuration = fadeOutDuration
    }

    isolated deinit {
        lifecycleTask?.cancel()
        panel?.orderOut(nil)
    }

    /// Pre-creates the `defer: false` panel (while remaining hidden) so its persistent `CGWindowID`
    /// is available for `SCContentFilter` exclusion before capture starts.
    @discardableResult
    func prepareWindowForCaptureExclusion() -> RecordingStatusHUDPanel {
        if let panel {
            return panel
        }
        let created = RecordingStatusHUDPanel(model: model)
        panel = created
        return created
    }

    func excludedWindowNumbers() -> Set<CGWindowID> {
        guard let num = panel?.windowNumber, num > 0 else { return [] }
        return [CGWindowID(num)]
    }

    /// Non-blocking fire-and-forget presentation of the fading transparent pill.
    func show(_ event: RecordingStatusPillEvent, targetDisplayID: CGDirectDisplayID?) {
        presentationGeneration &+= 1
        let expectedGen = presentationGeneration
        lifecycleTask?.cancel()
        lifecycleTask = nil

        model.event = event
        currentEvent = event
        isShowing = true

        let hudPanel = prepareWindowForCaptureExclusion()
        hudPanel.sharingType = .none

        if let screen = Self.resolveScreen(for: targetDisplayID) {
            let targetFrame = Self.pillPanelFrame(for: screen.visibleFrame)
            if hudPanel.frame != targetFrame {
                hudPanel.setFrame(targetFrame, display: true)
            }
        }

        let wasVisible = hudPanel.isVisible
        if !wasVisible {
            hudPanel.alphaValue = 0
            hudPanel.orderFrontRegardless()
        }

        let inDuration = max(0, fadeInDuration)
        if inDuration > 0 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = inDuration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                hudPanel.animator().alphaValue = Self.peakAlpha
            }
        } else {
            hudPanel.alphaValue = Self.peakAlpha
        }

        let hold = max(0, holdDuration)
        let outDuration = max(0, fadeOutDuration)
        lifecycleTask = Task { @MainActor [weak self] in
            if hold > 0 {
                try? await Task.sleep(for: .seconds(hold))
            }
            guard !Task.isCancelled, let self, self.presentationGeneration == expectedGen else { return }
            self.beginFadeOut(generation: expectedGen, duration: outDuration)
        }
    }

    func dismissImmediately() {
        presentationGeneration &+= 1
        lifecycleTask?.cancel()
        lifecycleTask = nil
        isShowing = false
        panel?.alphaValue = 0
        panel?.orderOut(nil)
    }

    private func beginFadeOut(generation expectedGen: UInt64, duration: TimeInterval) {
        guard presentationGeneration == expectedGen, let hudPanel = panel else { return }
        if duration > 0 {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                hudPanel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.presentationGeneration == expectedGen else { return }
                    self.isShowing = false
                    self.panel?.orderOut(nil)
                }
            })
        } else {
            hudPanel.alphaValue = 0
            isShowing = false
            hudPanel.orderOut(nil)
        }
    }

    static func resolveScreen(
        for targetDisplayID: CGDirectDisplayID?,
        screens: [NSScreen] = NSScreen.screens,
        cursorPoint: NSPoint = NSEvent.mouseLocation,
        mainScreen: NSScreen? = NSScreen.main
    ) -> NSScreen? {
        if let targetDisplayID {
            if let exact = screens.first(where: { DisplayInfo.displayID(for: $0) == targetDisplayID }) {
                return exact
            }
            let primary = CGDisplayPrimaryDisplay(targetDisplayID)
            if let mirrored = screens.first(where: { screen in
                let id = DisplayInfo.displayID(for: screen)
                return id == primary
                    || CGDisplayPrimaryDisplay(id) == targetDisplayID
                    || CGDisplayMirrorsDisplay(id) == targetDisplayID
            }) {
                return mirrored
            }
        }
        if let cursorScreen = screens.first(where: { NSMouseInRect(cursorPoint, $0.frame, false) }) {
            return cursorScreen
        }
        return mainScreen ?? screens.first
    }

    nonisolated static func pillPanelFrame(
        for visibleFrame: NSRect,
        panelSize: NSSize = NSSize(width: 340, height: 68),
        topMargin: CGFloat = 22
    ) -> NSRect {
        let width = min(panelSize.width, max(220, visibleFrame.width - 32))
        let height = min(panelSize.height, max(52, visibleFrame.height - 32))
        let x = round(visibleFrame.midX - width * 0.5)
        let y = round(max(visibleFrame.minY + 12, visibleFrame.maxY - height - topMargin))
        return NSRect(x: x, y: y, width: round(width), height: round(height))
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
    private(set) var lastTCCResetMessage: String?
    private(set) var lastTCCResetSucceeded: Bool = false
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
    @ObservationIgnored private var activeTargetDisplayID: CGDirectDisplayID?
    @ObservationIgnored private var sessionGeneration: UInt64 = 0
    @ObservationIgnored let statusHUDController = RecordingStatusHUDController()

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
        statusHUDController.dismissImmediately()
    }

    // MARK: - Permissions & Device Discovery

    func refreshPermissionStatus() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        microphoneAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    @discardableResult
    func requestScreenRecordingPermission() -> Bool {
        PermissionsManager.activateAppForPermissionPrompt()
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

    /// Reveals the running `ScreenScribble.app` in Finder so it can easily be added via `+` or drag-and-drop in System Settings.
    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    /// Returns `true` when the bundle at `url` is ad-hoc signed (`flags & .adhoc != 0`).
    /// Used to restrict automatic `tccutil reset` to ad-hoc builds whose `cdhash` changes on every release.
    nonisolated static func isBundleAdHocSigned(at url: URL = Bundle.main.bundleURL) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return false
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let flags = dict[kSecCodeInfoFlags as String] as? UInt32 else {
            return false
        }
        return (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0
    }

    nonisolated static func tccResetTerminalCommand(
        bundleID: String = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
    ) -> String {
        let safeArg: String
        if !bundleID.isEmpty,
           bundleID.unicodeScalars.allSatisfy({
               ($0.value >= 0x30 && $0.value <= 0x39)
               || ($0.value >= 0x41 && $0.value <= 0x5A)
               || ($0.value >= 0x61 && $0.value <= 0x7A)
               || $0 == "." || $0 == "_" || $0 == "-"
           }) {
            safeArg = bundleID
        } else {
            safeArg = "'\(bundleID.replacingOccurrences(of: "'", with: "'\\''"))'"
        }
        return "tccutil reset ScreenCapture \(safeArg)"
    }

    /// Resets stale `ScreenCapture` TCC entries for the current bundle identifier, waits briefly for `tccd`
    /// to commit removal, and optionally calls `CGRequestScreenCaptureAccess()` to register the current build.
    @discardableResult
    func resetStaleScreenCapturePermission(rePrompt: Bool) async -> Bool {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.screenscribble.app"
        let (exitCode, stderrText): (Int32, String) = await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            proc.arguments = ["reset", "ScreenCapture", bundleID]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            let errPipe = Pipe()
            proc.standardError = errPipe

            let stateLock = OSAllocatedUnfairLock<(resumed: Bool, stderr: Data)>(
                initialState: (false, Data())
            )
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                stateLock.withLock { st in
                    if st.stderr.count < 4096 {
                        st.stderr.append(chunk.prefix(4096 - st.stderr.count))
                    }
                }
            }

            let finishOnce: @Sendable (Int32) -> Void = { code in
                errPipe.fileHandleForReading.readabilityHandler = nil
                let remaining = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
                let payload: (shouldResume: Bool, text: String) = stateLock.withLock { st in
                    guard !st.resumed else { return (false, "") }
                    st.resumed = true
                    if !remaining.isEmpty && st.stderr.count < 4096 {
                        st.stderr.append(remaining.prefix(4096 - st.stderr.count))
                    }
                    let trimmed = String(data: st.stderr, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return (true, trimmed)
                }
                try? errPipe.fileHandleForReading.close()
                if payload.shouldResume {
                    continuation.resume(returning: (code, payload.text))
                }
            }

            proc.terminationHandler = { finished in
                finishOnce(finished.terminationStatus)
            }
            do {
                try proc.run()
            } catch {
                proc.terminationHandler = nil
                finishOnce(-1)
            }
        }

        let succeeded = (exitCode == 0)
        DiagnosticLogger.shared.log(
            "recording",
            "tccResetScreenCapture",
            details: "exit=\(exitCode) rePrompt=\(rePrompt) stderr=\(stderrText)"
        )

        // Allow `tccd` a moment to commit the deletion before re-registering the running binary.
        try? await Task.sleep(for: .milliseconds(150))

        if rePrompt {
            _ = requestScreenRecordingPermission()
            lastTCCResetSucceeded = succeeded
            if succeeded {
                lastTCCResetMessage = "Stale entry cleared and current build registered. Reopen System Settings if it was open, toggle ScreenScribble ON, then click Restart App."
            } else {
                let detail = stderrText.isEmpty ? "exit \(exitCode)" : stderrText
                lastTCCResetMessage = "Automatic reset failed (\(detail)). Copy the Terminal command below, or remove (-) the old entry in System Settings and drag ScreenScribble.app in via Reveal App."
            }
        } else {
            refreshPermissionStatus()
        }
        return succeeded
    }

    func resetStaleScreenCapturePermissionAndRePrompt() async {
        _ = await resetStaleScreenCapturePermission(rePrompt: true)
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
                PermissionsManager.activateAppForPermissionPrompt()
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
            vdManager.enable(
                preset: .hd720,
                autoMirror: configuration.virtualDisplayAutoMirror,
                autoHideMenuBar: configuration.virtualDisplayAutoHideMenuBar,
                autoHideDock: configuration.virtualDisplayAutoHideDock
            )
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

        // 4. Pre-allocate the hidden start/stop status pill window so its persistent CGWindowID is
        //    included in SCShareableContent and excluded from SCContentFilter starting at frame 0.
        statusHUDController.prepareWindowForCaptureExclusion()

        // Query shareable displays & windows (including off-screen app windows so hidden UI chrome
        // like the toolbar or fading status pill is excluded immediately if shown mid-recording).
        let shareableContent: SCShareableContent
        do {
            shareableContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            hasScreenRecordingPermission = true
        } catch {
            guard self.sessionGeneration == expectedGen, self.state == .starting else {
                restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
                return
            }
            if (error as NSError).code == SCStreamError.userDeclined.rawValue {
                hasScreenRecordingPermission = false
            } else {
                refreshPermissionStatus()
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

        // 8. Ensure the selected microphone input is unmuted and at high volume before starting capture.
        let resolvedMicDeviceID: String? = {
            guard useMicrophone,
                  let micID = configuration.microphoneDeviceID,
                  !micID.isEmpty,
                  AVCaptureDevice(uniqueID: micID) != nil else {
                return nil
            }
            return micID
        }()
        var micVolumeLog = "skipped"
        if useMicrophone && configuration.autoBoostMicrophoneVolume {
            let prep = await Task.detached(priority: .userInitiated) {
                MicrophoneInputVolumeController.ensureHighInputVolume(deviceUID: resolvedMicDeviceID)
            }.value
            guard self.sessionGeneration == expectedGen, self.state == .starting else {
                restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
                return
            }
            let prevStr = prep.previousVolume.map { String(format: "%.2f", $0) } ?? "n/a"
            let appliedStr = prep.appliedVolume.map { String(format: "%.2f", $0) } ?? "n/a"
            micVolumeLog = "dev=\(prep.deviceID)(\(prevStr)->\(appliedStr),adjusted=\(prep.didAdjustVolume),unmuted=\(prep.unmuted))"
        }

        // 9. Build color-managed AVAssetWriter pipeline with explicit NCLC color tags + 10-bit HEVC Main10.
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
                enableMicrophoneVoiceIsolation: configuration.enableMicrophoneVoiceIsolation,
                separateAudioTracks: configuration.separateAudioTracks,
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

        // 9. Build SCContentFilter excluding ScreenScribble UI chrome (Toolbar, Settings, Status Pill, etc.)
        //    while keeping CanvasPanel, BoardBackdropPanel, KeystrokeHUDPanel, and CameraOverlayPanel visible.
        let excludedIDs = excludedWindowNumbers().union(statusHUDController.excludedWindowNumbers())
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
        if configuration.captureSystemAudio {
            streamConfig.sampleRate = Int(RealtimeStereoAudioMixer.targetSampleRate)
            streamConfig.channelCount = 2
        }
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.captureMicrophone = useMicrophone
        if useMicrophone, let micID = resolvedMicDeviceID {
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
        self.activeTargetDisplayID = targetDisplay.displayID
        self.activeDisplayName = Self.displayName(for: targetDisplay.displayID, virtualDisplayManager: virtualDisplayManager)
        let bitLabel = encodingSpec.is10BitActive ? "10-bit" : "8-bit"
        self.activeResolutionLabel = "\(pixelSize.label) @ \(configuration.frameRate.framesPerSecond) fps · \(configuration.colorProfile.shortTitle) \(bitLabel)"

        DiagnosticLogger.shared.log(
            "recording",
            "start",
            details: "display=\(targetDisplay.displayID) size=\(pixelSize.label) scale=\(scaleFactor) fps=\(configuration.frameRate.framesPerSecond) codec=\(configuration.codec.rawValue) bitDepth=\(bitLabel) color=\(configuration.colorProfile.rawValue) cq=\(encodingSpec.constantQualityFactor) gop=\(RecordingVideoEncodingSpec.maxKeyFrameIntervalDurationSeconds)s bframes=true sysAudio=\(configuration.captureSystemAudio) mic=\(useMicrophone) mixedAudio=\(configuration.captureSystemAudio && useMicrophone && !configuration.separateAudioTracks) micVol=\(micVolumeLog) voiceIsolation=\(useMicrophone && configuration.enableMicrophoneVoiceIsolation) sysMicMode=\(AVCaptureDevice.activeMicrophoneMode.rawValue)"
        )

        let startedAt = Date()
        state = .recording(startedAt: startedAt, fileURL: outputURL, width: pixelSize.width, height: pixelSize.height)
        elapsedSeconds = 0
        recordedFileSizeBytes = 0
        startElapsedTimer(outputURL: outputURL, generation: expectedGen)
        statusHUDController.show(.started, targetDisplayID: targetDisplay.displayID)
    }

    func stopRecording(showFeedbackPill: Bool = true) async {
        guard isRecording || state == .starting else { return }
        let wasActivelyRecording = isRecording
        let stoppedDisplayID = activeTargetDisplayID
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

        // Capture has stopped immediately; show the fading transparent pill without blocking file flush.
        if showFeedbackPill && wasActivelyRecording {
            statusHUDController.show(.stopped, targetDisplayID: stoppedDisplayID)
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
        let wasActivelyRecording = isRecording
        let stoppedDisplayID = activeTargetDisplayID
        sessionGeneration &+= 1
        state = .stopping
        stopElapsedTimer()

        if wasActivelyRecording {
            statusHUDController.show(.stopped, targetDisplayID: stoppedDisplayID)
        }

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
        activeTargetDisplayID = nil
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
