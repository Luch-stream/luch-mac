// ReplayKit (and ScreenCaptureKit) hand audio as CMSampleBuffers in whatever format the system has; the wire wants
// 48 kHz stereo in 5 ms frames (PROTOCOL.md 4, Audio). This reads the samples out; LuchScreenSend's AudioFramer
// resamples and frames them, its clock started again after a gap.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import LuchProto
import LuchScreenSend

/// One caller's thread only (the audio queue).
final class PcmFramer {
    /// (960-byte PCM frame, the same samples as floats for Opus, pts in microseconds)
    var onFrame: (([UInt8], [Float], UInt32) -> Void)? {
        get { framer.onFrame }
        set { framer.onFrame = newValue }
    }

    private let framer = AudioFramer()

    /// `clock`: the capture's seconds to the session's microseconds (the same clock as the picture's).
    func push(_ sampleBuffer: CMSampleBuffer, clock: (Double) -> Int64) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
            let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(format)
        else { return }
        let asbd = asbdPointer.pointee
        let rate = asbd.mSampleRate
        let inputChannels = Int(asbd.mChannelsPerFrame)
        guard rate > 0, inputChannels == 1 || inputChannels == 2 else { return }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return }
        let seconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard seconds.isFinite, seconds > 0 else { return }
        // The AudioBufferList route fails on some ReplayKit audio buffers (their format has no channel layout);
        // the sample's own block buffer still holds the PCM.
        guard var samples = Self.rawSamples(sampleBuffer, asbd: asbd, frames: frames, channels: inputChannels)
            ?? Self.bufferListSamples(sampleBuffer, asbd: asbd, frames: frames, channels: inputChannels)
        else { return }
        if inputChannels == 1 { samples = samples.flatMap { [$0, $0] } }
        framer.push(samples, rate: rate, ptsUS: clock(seconds))
    }

    /// Reads the sample's PCM straight from its CMBlockBuffer. Handles interleaved and non-interleaved LPCM.
    private static func rawSamples(_ sampleBuffer: CMSampleBuffer, asbd: AudioStreamBasicDescription,
                                   frames: Int, channels: Int) -> [Float]? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let totalLength = CMBlockBufferGetDataLength(block)
        guard totalLength > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: totalLength)
        let copyStatus = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: totalLength,
                                       destination: $0.baseAddress!)
        }
        guard copyStatus == noErr else { return nil }
        let bytesPerSample = Int(asbd.mBitsPerChannel / 8)
        guard bytesPerSample > 0 else { return nil }
        let frameStride = bytesPerSample * channels
        let availableFrames = min(frames, totalLength / frameStride)
        guard availableFrames > 0 else { return nil }
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        return bytes.withUnsafeBytes { rawBuffer in
            let raw = rawBuffer.baseAddress!
            func value(at offset: Int) -> Float {
                if isFloat {
                    if bytesPerSample == 4 {
                        let bits = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                        return Float(bitPattern: bigEndian ? UInt32(bigEndian: bits) : bits)
                    }
                    if bytesPerSample == 8 {
                        let bits = raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                        return Float(Double(bitPattern: bigEndian ? UInt64(bigEndian: bits) : bits))
                    }
                    return 0
                }
                if bytesPerSample == 2 {
                    let v = raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                    return Float(bigEndian ? Int16(bigEndian: v) : v) / 32768.0
                }
                if bytesPerSample == 4 {
                    let v = raw.loadUnaligned(fromByteOffset: offset, as: Int32.self)
                    return Float(bigEndian ? Int32(bigEndian: v) : v) / 2_147_483_648.0
                }
                return 0
            }
            var samples: [Float] = []
            samples.reserveCapacity(availableFrames * channels)
            for frame in 0..<availableFrames {
                for channel in 0..<channels {
                    let sourceFrame = nonInterleaved ? channel * availableFrames + frame : frame
                    let sourceChannel = nonInterleaved ? 0 : channel
                    let offset = sourceFrame * (nonInterleaved ? bytesPerSample : frameStride)
                        + sourceChannel * bytesPerSample
                    samples.append(value(at: offset))
                }
            }
            return samples
        }
    }

    /// The older route: ReplayKit's AudioBufferList. Kept for sample buffers whose raw block cannot be read.
    private static func bufferListSamples(_ sampleBuffer: CMSampleBuffer, asbd: AudioStreamBasicDescription,
                                          frames: Int, channels: Int) -> [Float]? {
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        var block: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list.unsafeMutablePointer,
            bufferListSize: AudioBufferList.sizeInBytes(maximumBuffers: 2),
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block)
        guard status == noErr else { return nil }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        var samples: [Float] = []
        if list.count == 1, let data = list[0].mData {
            let bytes = Int(list[0].mDataByteSize)
            if isFloat {
                let count = bytes / MemoryLayout<Float>.size
                samples = Array(
                    UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
            } else {
                let count = bytes / MemoryLayout<Int16>.size
                let ints = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int16.self), count: count)
                samples = ints.map { Float(bigEndian ? Int16(bigEndian: $0) : $0) / 32768.0 }
            }
        } else {
            var channelsData = [[Float]](repeating: [], count: channels)
            for (channel, buffer) in list.enumerated() where channel < channels {
                guard let data = buffer.mData else { continue }
                if isFloat {
                    let count = min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
                    channelsData[channel] = Array(
                        UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
                } else {
                    let count = min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size)
                    let ints = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int16.self), count: count)
                    channelsData[channel] = ints.map { Float(bigEndian ? Int16(bigEndian: $0) : $0) / 32768.0 }
                }
            }
            for index in 0..<frames {
                for channel in 0..<channels {
                    samples.append(channel < channelsData[channel].count ? channelsData[channel][index] : 0)
                }
            }
        }
        return samples
    }

}

/// libopus encoder for the broadcast extension: 48 kHz stereo, 5 ms frames, with the OpusHead the receiver needs.
final class OpusEncoder {
    private var encoder: OpaquePointer?
    let head: [UInt8]

    init?() {
        var error: Int32 = 0
        guard let enc = opus_encoder_create(
            48_000, 2, OPUS_APPLICATION_RESTRICTED_LOWDELAY, &error) else { return nil }
        encoder = enc
        _ = luch_opus_set_bitrate(enc, Int32(Proto.audioBps))
        _ = luch_opus_set_vbr(enc, 0)
        var lookahead: Int32 = 0
        _ = luch_opus_lookahead(enc, &lookahead)
        let preSkip = UInt16(max(0, min(Int32(UInt16.max), lookahead)))
        head = Proto.opusHead(preSkip: preSkip)
    }

    deinit {
        if let encoder { opus_encoder_destroy(encoder) }
    }

    func encode(_ samples: [Float]) -> [UInt8]? {
        guard let encoder, samples.count >= 480 else { return nil }
        var output = [UInt8](repeating: 0, count: 4000)
        let written = samples.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                guard let src = source.baseAddress, let dst = destination.baseAddress else { return Int32(-1) }
                return opus_encode_float(encoder, src, 240, dst, Int32(destination.count))
            }
        }
        guard written > 0 else { return nil }
        return Array(output[0..<Int(written)])
    }
}
