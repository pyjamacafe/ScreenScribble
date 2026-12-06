import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import Observation
import os
@preconcurrency import ScreenCaptureKit
import Security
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
    private var monoInputBuffer: [Float] = []
    private var monoOutputBuffer: [Float] = []
    private var sliceOutputBuffer: [Float] = [Float](repeating: 0, count: Int(maxFramesPerSlice))
    private var ablScratch: UnsafeMutableRawPointer?
    private var ablScratchCapacity: Int = 0

    // Transient slice view read synchronously inside `AudioUnitRender`'s `inputProc`.
    private var activeInputPointer: UnsafePointer<Float>?
    private var activeInputFrameCount: Int = 0

    deinit {
        teardownAudioUnit()
        ablScratch?.deallocate()
        ablScratch = nil
        ablScratchCapacity = 0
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
              asbd.mChannelsPerFrame > 0,
              (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0 else {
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

        guard extractMonoFloat(from: sampleBuffer, asbd: asbd, frameCount: frameCount) else {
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

    private func extractMonoFloat(
        from sampleBuffer: CMSampleBuffer,
        asbd: AudioStreamBasicDescription,
        frameCount: Int
    ) -> Bool {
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
            return false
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
        guard getStatus == noErr else { return false }
        defer { _ = retainedBlock }

        if monoInputBuffer.count < frameCount {
            monoInputBuffer = [Float](repeating: 0, count: frameCount)
        }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let channels = Int(asbd.mChannelsPerFrame)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let invChannels = 1.0 / Float(max(1, channels))

        if isFloat && asbd.mBitsPerChannel == 32 {
            if isNonInterleaved {
                guard buffers.count >= channels else { return false }
                if channels == 1 {
                    guard let src = buffers[0].mData,
                          Int(buffers[0].mDataByteSize) >= frameCount * MemoryLayout<Float>.size else {
                        return false
                    }
                    monoInputBuffer.withUnsafeMutableBytes { dst in
                        if let dstBase = dst.baseAddress {
                            memcpy(dstBase, src, frameCount * MemoryLayout<Float>.size)
                        }
                    }
                    return true
                }
                for ch in 0..<channels {
                    guard buffers[ch].mData != nil,
                          Int(buffers[ch].mDataByteSize) >= frameCount * MemoryLayout<Float>.size else {
                        return false
                    }
                }
                monoInputBuffer.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    let ch0 = buffers[0].mData!.assumingMemoryBound(to: Float.self)
                    for i in 0..<frameCount { dstBase[i] = ch0[i] }
                    for ch in 1..<channels {
                        let ptr = buffers[ch].mData!.assumingMemoryBound(to: Float.self)
                        for i in 0..<frameCount { dstBase[i] += ptr[i] }
                    }
                    for i in 0..<frameCount { dstBase[i] *= invChannels }
                }
                return true
            } else {
                guard !buffers.isEmpty,
                      let raw = buffers[0].mData,
                      Int(buffers[0].mDataByteSize) >= frameCount * channels * MemoryLayout<Float>.size else {
                    return false
                }
                let src = raw.assumingMemoryBound(to: Float.self)
                monoInputBuffer.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    if channels == 1 {
                        memcpy(dstBase, src, frameCount * MemoryLayout<Float>.size)
                    } else {
                        for i in 0..<frameCount {
                            var sum: Float = 0
                            let base = i * channels
                            for ch in 0..<channels { sum += src[base + ch] }
                            dstBase[i] = sum * invChannels
                        }
                    }
                }
                return true
            }
        }

        if isSignedInt && asbd.mBitsPerChannel == 16 {
            let scale = invChannels / 32768.0
            if isNonInterleaved {
                guard buffers.count >= channels else { return false }
                for ch in 0..<channels {
                    guard buffers[ch].mData != nil,
                          Int(buffers[ch].mDataByteSize) >= frameCount * MemoryLayout<Int16>.size else {
                        return false
                    }
                }
                monoInputBuffer.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        for ch in 0..<channels {
                            let ptr = buffers[ch].mData!.assumingMemoryBound(to: Int16.self)
                            sum += Float(ptr[i])
                        }
                        dstBase[i] = sum * scale
                    }
                }
                return true
            } else {
                guard !buffers.isEmpty,
                      let raw = buffers[0].mData,
                      Int(buffers[0].mDataByteSize) >= frameCount * channels * MemoryLayout<Int16>.size else {
                    return false
                }
                let src = raw.assumingMemoryBound(to: Int16.self)
                monoInputBuffer.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        let base = i * channels
                        for ch in 0..<channels { sum += Float(src[base + ch]) }
                        dstBase[i] = sum * scale
                    }
                }
                return true
            }
        }

        if isSignedInt && asbd.mBitsPerChannel == 32 {
            let scale = invChannels / 2_147_483_648.0
            if isNonInterleaved {
                guard buffers.count >= channels else { return false }
                for ch in 0..<channels {
                    guard buffers[ch].mData != nil,
                          Int(buffers[ch].mDataByteSize) >= frameCount * MemoryLayout<Int32>.size else {
                        return false
                    }
                }
                monoInputBuffer.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        for ch in 0..<channels {
                            let ptr = buffers[ch].mData!.assumingMemoryBound(to: Int32.self)
                            sum += Float(ptr[i])
                        }
                        dstBase[i] = sum * scale
                    }
                }
                return true
            } else {
                guard !buffers.isEmpty,
                      let raw = buffers[0].mData,
                      Int(buffers[0].mDataByteSize) >= frameCount * channels * MemoryLayout<Int32>.size else {
                    return false
                }
                let src = raw.assumingMemoryBound(to: Int32.self)
                monoInputBuffer.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        let base = i * channels
                        for ch in 0..<channels { sum += Float(src[base + ch]) }
                        dstBase[i] = sum * scale
                    }
                }
                return true
            }
        }

        return false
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
        enableMicrophoneVoiceIsolation: Bool = true,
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
        self.voiceIsolationProcessor = (micInput != nil && enableMicrophoneVoiceIsolation)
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

    private func flushMicrophoneVoiceIsolationTailOnQueue() {
        guard let micInput = microphoneAudioInput,
              let processor = voiceIsolationProcessor,
              hasStartedSession,
              assetWriter.status == .writing,
              micInput.isReadyForMoreMediaData,
              let tailBuffer = processor.flushTail() else {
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

// MARK: - Desktop Chrome Auto-Hide Controller (Menu Bar & Dock)

struct DesktopChromeMenuBarState: Equatable, Sendable {
    /// Live WindowServer menu bar auto-hide flag (`CGSGetMenuBarAutohideEnabled`).
    var isAutoHideEnabled: Bool
    /// Persisted `.GlobalPreferences` `_HIHideMenuBar` value (`nil` if key was absent).
    var hideMenuBarPreference: Bool?
    /// Persisted `.GlobalPreferences` `AppleMenuBarVisibleInFullscreen` value (`nil` if key was absent).
    var visibleInFullscreenPreference: Bool?
}

struct DesktopChromeSystemBackend: Sendable {
    var getDockAutoHide: @Sendable () -> Bool?
    var setDockAutoHide: @Sendable (Bool) -> Bool
    var getMenuBarState: @Sendable () -> DesktopChromeMenuBarState?
    var setMenuBarState: @Sendable (DesktopChromeMenuBarState) -> Bool

    private static let hideMenuBarPrefKey = "_HIHideMenuBar"
    private static let visibleInFullscreenPrefKey = "AppleMenuBarVisibleInFullscreen"
    private static let menuBarHidingChangedNotification = Notification.Name("AppleInterfaceMenuBarHidingChangedNotification")

    private enum DynamicSymbols {
        typealias CoreDockGetAutoHideFn = @convention(c) () -> DarwinBoolean
        typealias CoreDockSetAutoHideFn = @convention(c) (DarwinBoolean) -> Void
        typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
        typealias CGSGetMenuBarAutohideFn = @convention(c) (Int32, UnsafeMutablePointer<UInt8>) -> Int32
        typealias CGSSetMenuBarAutohideFn = @convention(c) (Int32, UInt32) -> Int32

        private static func openFramework(_ path: String) -> UnsafeMutableRawPointer? {
            dlopen(path, RTLD_LAZY | RTLD_NOLOAD) ?? dlopen(path, RTLD_LAZY)
        }

        private static func resolve<T>(_ symbolNames: [String], in paths: [String], as type: T.Type) -> T? {
            for path in paths {
                guard let handle = openFramework(path) else { continue }
                for name in symbolNames {
                    if let sym = dlsym(handle, name) {
                        return unsafeBitCast(sym, to: type)
                    }
                }
            }
            return nil
        }

        private static let appServicesPath = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        private static let skyLightPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"

        static let coreDockGetAutoHide: CoreDockGetAutoHideFn? = resolve(
            ["CoreDockGetAutoHideEnabled"],
            in: [appServicesPath],
            as: CoreDockGetAutoHideFn.self
        )
        static let coreDockSetAutoHide: CoreDockSetAutoHideFn? = resolve(
            ["CoreDockSetAutoHideEnabled"],
            in: [appServicesPath],
            as: CoreDockSetAutoHideFn.self
        )
        static let mainConnectionID: CGSMainConnectionIDFn? = resolve(
            ["CGSMainConnectionID", "SLSMainConnectionID"],
            in: [appServicesPath, skyLightPath],
            as: CGSMainConnectionIDFn.self
        )
        static let getMenuBarAutohide: CGSGetMenuBarAutohideFn? = resolve(
            ["CGSGetMenuBarAutohideEnabled", "SLSGetMenuBarAutohideEnabled"],
            in: [appServicesPath, skyLightPath],
            as: CGSGetMenuBarAutohideFn.self
        )
        static let setMenuBarAutohide: CGSSetMenuBarAutohideFn? = resolve(
            ["CGSSetMenuBarAutohideEnabled", "SLSSetMenuBarAutohideEnabled"],
            in: [appServicesPath, skyLightPath],
            as: CGSSetMenuBarAutohideFn.self
        )
    }

    private static func readGlobalBoolPreference(forKey key: String) -> Bool? {
        guard let raw = CFPreferencesCopyValue(
            key as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else {
            return nil
        }
        return (raw as? NSNumber)?.boolValue
    }

    private static func writeGlobalBoolPreference(_ value: Bool?, forKey key: String) {
        let cfValue: CFPropertyList? = value.map { $0 ? kCFBooleanTrue : kCFBooleanFalse }
        CFPreferencesSetValue(
            key as CFString,
            cfValue,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    static let live = DesktopChromeSystemBackend(
        getDockAutoHide: {
            DynamicSymbols.coreDockGetAutoHide?().boolValue
        },
        setDockAutoHide: { enabled in
            guard let setDock = DynamicSymbols.coreDockSetAutoHide else { return false }
            setDock(DarwinBoolean(enabled))
            return true
        },
        getMenuBarState: {
            guard let mainConn = DynamicSymbols.mainConnectionID,
                  let getMenuBar = DynamicSymbols.getMenuBarAutohide else {
                return nil
            }
            var enabledByte: UInt8 = 0
            guard getMenuBar(mainConn(), &enabledByte) == 0 else {
                return nil
            }
            return DesktopChromeMenuBarState(
                isAutoHideEnabled: enabledByte != 0,
                hideMenuBarPreference: readGlobalBoolPreference(forKey: hideMenuBarPrefKey),
                visibleInFullscreenPreference: readGlobalBoolPreference(forKey: visibleInFullscreenPrefKey)
            )
        },
        setMenuBarState: { target in
            guard let mainConn = DynamicSymbols.mainConnectionID,
                  let setMenuBar = DynamicSymbols.setMenuBarAutohide else {
                return false
            }
            let prevHidePref = readGlobalBoolPreference(forKey: hideMenuBarPrefKey)
            let prevFullscreenPref = readGlobalBoolPreference(forKey: visibleInFullscreenPrefKey)
            let didChangeHidePref = (prevHidePref != target.hideMenuBarPreference)
            let didChangeFullscreenPref = (prevFullscreenPref != target.visibleInFullscreenPreference)

            if didChangeHidePref {
                writeGlobalBoolPreference(target.hideMenuBarPreference, forKey: hideMenuBarPrefKey)
            }
            if didChangeFullscreenPref {
                writeGlobalBoolPreference(target.visibleInFullscreenPreference, forKey: visibleInFullscreenPrefKey)
            }
            if didChangeHidePref || didChangeFullscreenPref {
                CFPreferencesSynchronize(
                    kCFPreferencesAnyApplication,
                    kCFPreferencesCurrentUser,
                    kCFPreferencesAnyHost
                )
            }

            let status = setMenuBar(mainConn(), target.isAutoHideEnabled ? 1 : 0)
            guard status == 0 else {
                if didChangeHidePref {
                    writeGlobalBoolPreference(prevHidePref, forKey: hideMenuBarPrefKey)
                }
                if didChangeFullscreenPref {
                    writeGlobalBoolPreference(prevFullscreenPref, forKey: visibleInFullscreenPrefKey)
                }
                if didChangeHidePref || didChangeFullscreenPref {
                    CFPreferencesSynchronize(
                        kCFPreferencesAnyApplication,
                        kCFPreferencesCurrentUser,
                        kCFPreferencesAnyHost
                    )
                }
                return false
            }

            DistributedNotificationCenter.default().postNotificationName(
                menuBarHidingChangedNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            return true
        }
    )
}

/// Temporarily enables system-wide macOS menu bar and/or Dock auto-hide while a screen recording
/// is active (so they stay hidden even when switching to other apps), and idempotently restores
/// each to its exact prior state when recording stops, fails, cancels, or the app terminates.
@MainActor
final class RecordingDesktopChromeController {
    struct ApplyResult: Equatable, Sendable {
        let didHideMenuBar: Bool
        let didHideDock: Bool
    }

    struct RestoreResult: Equatable, Sendable {
        let didRestoreMenuBar: Bool
        let didRestoreDock: Bool
    }

    private let backend: DesktopChromeSystemBackend
    private var previousMenuBarState: DesktopChromeMenuBarState?
    private var previousDockAutoHide: Bool?
    private var activeGeneration: UInt64?

    var hasPendingRestore: Bool {
        previousMenuBarState != nil || previousDockAutoHide != nil
    }

    init(backend: DesktopChromeSystemBackend = .live) {
        self.backend = backend
    }

    @discardableResult
    func apply(
        autoHideMenuBar: Bool,
        autoHideDock: Bool,
        generation: UInt64
    ) -> ApplyResult {
        var didHideMenuBar = false
        var didHideDock = false

        if autoHideMenuBar {
            if previousMenuBarState == nil, let current = backend.getMenuBarState() {
                let needsDesktopHide = !current.isAutoHideEnabled
                let needsFullscreenHide = (current.visibleInFullscreenPreference == true)
                if needsDesktopHide || needsFullscreenHide {
                    let target = DesktopChromeMenuBarState(
                        isAutoHideEnabled: true,
                        hideMenuBarPreference: needsDesktopHide ? true : current.hideMenuBarPreference,
                        visibleInFullscreenPreference: needsFullscreenHide ? false : current.visibleInFullscreenPreference
                    )
                    if backend.setMenuBarState(target) {
                        previousMenuBarState = current
                        didHideMenuBar = true
                    }
                }
            }
        } else if let prevMenuBar = previousMenuBarState {
            previousMenuBarState = nil
            _ = backend.setMenuBarState(prevMenuBar)
        }

        if autoHideDock {
            if previousDockAutoHide == nil,
               let currentDock = backend.getDockAutoHide(),
               !currentDock {
                if backend.setDockAutoHide(true) {
                    previousDockAutoHide = currentDock
                    didHideDock = true
                }
            }
        } else if let prevDock = previousDockAutoHide {
            previousDockAutoHide = nil
            _ = backend.setDockAutoHide(prevDock)
        }

        activeGeneration = hasPendingRestore ? generation : nil
        return ApplyResult(didHideMenuBar: didHideMenuBar, didHideDock: didHideDock)
    }

    @discardableResult
    func restoreIfNeeded(forGeneration generation: UInt64? = nil) -> RestoreResult {
        if let generation, activeGeneration != generation {
            return RestoreResult(didRestoreMenuBar: false, didRestoreDock: false)
        }
        var didRestoreMenuBar = false
        var didRestoreDock = false

        if let prevMenuBar = previousMenuBarState {
            previousMenuBarState = nil
            didRestoreMenuBar = backend.setMenuBarState(prevMenuBar)
        }
        if let prevDock = previousDockAutoHide {
            previousDockAutoHide = nil
            didRestoreDock = backend.setDockAutoHide(prevDock)
        }
        activeGeneration = nil
        return RestoreResult(didRestoreMenuBar: didRestoreMenuBar, didRestoreDock: didRestoreDock)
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
    @ObservationIgnored private let desktopChromeController = RecordingDesktopChromeController()
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?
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
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.restoreDesktopChromeIfNeeded()
            }
        }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            refreshPermissionStatus()
            refreshMicrophones()
        }
    }

    isolated deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
        elapsedTask?.cancel()
        microphoneDiscoveryTask?.cancel()
        restoreDesktopChromeIfNeeded()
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
        if useMicrophone, let micID = resolvedMicDeviceID {
            streamConfig.microphoneCaptureDeviceID = micID
        }

        let bridge = RecordingStreamBridge(writer: writer) { [weak self] error in
            Task { @MainActor [weak self] in
                await self?.handleStreamDidStop(error: error, generation: expectedGen)
            }
        }

        let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: bridge)
        var chromeResult = RecordingDesktopChromeController.ApplyResult(didHideMenuBar: false, didHideDock: false)

        do {
            try newStream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: writer.writerQueue)
            if configuration.captureSystemAudio {
                try newStream.addStreamOutput(bridge, type: .audio, sampleHandlerQueue: writer.writerQueue)
            }
            if useMicrophone {
                try newStream.addStreamOutput(bridge, type: .microphone, sampleHandlerQueue: writer.writerQueue)
            }
            if configuration.autoHideMenuBar || configuration.autoHideDock {
                chromeResult = desktopChromeController.apply(
                    autoHideMenuBar: configuration.autoHideMenuBar,
                    autoHideDock: configuration.autoHideDock,
                    generation: expectedGen
                )
            }
            try await newStream.startCapture()
        } catch {
            _ = await writer.finish()
            guard self.sessionGeneration == expectedGen, self.state == .starting else {
                restoreDesktopChromeIfNeeded(forGeneration: expectedGen)
                restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
                return
            }
            restoreDesktopChromeIfNeeded(forGeneration: expectedGen)
            restoreAutoVirtualDisplayIfNeeded(forGeneration: expectedGen)
            failStart(message: "Failed to start recording: \(error.localizedDescription)")
            return
        }

        guard self.sessionGeneration == expectedGen, self.state == .starting else {
            try? await newStream.stopCapture()
            _ = await writer.finish()
            restoreDesktopChromeIfNeeded(forGeneration: expectedGen)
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
            details: "display=\(targetDisplay.displayID) size=\(pixelSize.label) scale=\(scaleFactor) fps=\(configuration.frameRate.framesPerSecond) codec=\(configuration.codec.rawValue) bitDepth=\(bitLabel) color=\(configuration.colorProfile.rawValue) cq=\(encodingSpec.constantQualityFactor) gop=\(RecordingVideoEncodingSpec.maxKeyFrameIntervalDurationSeconds)s bframes=true sysAudio=\(configuration.captureSystemAudio) mic=\(useMicrophone) micVol=\(micVolumeLog) voiceIsolation=\(useMicrophone && configuration.enableMicrophoneVoiceIsolation) sysMicMode=\(AVCaptureDevice.activeMicrophoneMode.rawValue) autoHideMenuBar=\(configuration.autoHideMenuBar)(applied=\(chromeResult.didHideMenuBar)) autoHideDock=\(configuration.autoHideDock)(applied=\(chromeResult.didHideDock))"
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

    private func restoreDesktopChromeIfNeeded(forGeneration generation: UInt64? = nil) {
        let result = desktopChromeController.restoreIfNeeded(forGeneration: generation)
        if result.didRestoreMenuBar || result.didRestoreDock {
            DiagnosticLogger.shared.log(
                "recording",
                "desktopChromeRestored",
                details: "menuBar=\(result.didRestoreMenuBar) dock=\(result.didRestoreDock)"
            )
        }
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
        restoreDesktopChromeIfNeeded()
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
