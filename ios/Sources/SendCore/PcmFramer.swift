// ReplayKit hands audio as CMSampleBuffers of float samples; the wire wants 48 kHz stereo Int16 in
// 5 ms frames, which is what the receivers without an Opus decoder can play.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import LuchProto
import OSLog

final class PcmFramer {
    /// (payload, pts in microseconds)
    var onFrame: (([UInt8], UInt32) -> Void)?
    /// 48 kHz Float frames for the Opus encoder (only when resampling for the Opus fallback).
    var onFloatFrame: (([Float], UInt32) -> Void)?

    private let sampleRate: Int
    private let frameMs: Int
    private let resampleEnabled: Bool
    private let debugName: String
    private let audioLog = Logger(subsystem: "dev.luch.broadcast", category: "audio")
    private let channels = 2
    private var pending: [Float] = []
    private var inputRate: Double = 0
    private let resampleHalfWindow = 8
    private var resampleInput: [Float] = []
    private var resamplePosition: Double = 0
    private var nextPTSUS: UInt32?
    private var diagInputFrames = 0
    private var diagOutputFrames = 0
    private var diagLoggedFormat = false
    private var diagSignals = 0

    private var frameSamples: Int { sampleRate * frameMs / 1000 }

    init(sampleRate: Int = 48_000, frameMs: Int = 5, resample: Bool = false, name: String = "pcm") {
        self.sampleRate = sampleRate
        self.frameMs = frameMs
        resampleEnabled = resample
        debugName = name
    }

    func push(_ sampleBuffer: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
            let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(format)
        else { return }
        let asbd = asbdPointer.pointee
        let rate = asbd.mSampleRate
        let inputChannels = Int(asbd.mChannelsPerFrame)
        guard rate > 0, inputChannels == 1 || inputChannels == 2 else { return }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return }
        if !diagLoggedFormat {
            diagLoggedFormat = true
            audioLog.error("src name=\(self.debugName, privacy: .public) fmt=\(Int(asbd.mFormatID), privacy: .public) rate=\(rate, privacy: .public) ch=\(inputChannels, privacy: .public) flags=\(asbd.mFormatFlags, privacy: .public) bits=\(asbd.mBitsPerChannel, privacy: .public) bpf=\(asbd.mBytesPerFrame, privacy: .public) frames=\(frames, privacy: .public) resample=\(self.resampleEnabled, privacy: .public)")
        }
        diagInputFrames += frames

        let seconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let ptsUS: UInt32 = seconds.isFinite && seconds > 0
            ? UInt32(min(Double(UInt32.max), seconds * 1_000_000)) : 0

        // The AudioBufferList route fails on some ReplayKit audio buffers (their format has no channel layout);
        // the sample's own block buffer still holds the PCM. Fall back to the AudioBufferList if the raw buffer
        // cannot be read.
        if let samples = Self.rawSamples(sampleBuffer, asbd: asbd, frames: frames, channels: inputChannels) {
            process(samples, inputChannels: inputChannels, rate: rate, ptsUS: ptsUS)
            return
        }
        guard let samples = Self.bufferListSamples(sampleBuffer, asbd: asbd, frames: frames,
                                                    channels: inputChannels) else { return }
        process(samples, inputChannels: inputChannels, rate: rate, ptsUS: ptsUS)
    }

    private func process(_ input: [Float], inputChannels: Int, rate: Double, ptsUS: UInt32) {
        var samples = input
        if inputChannels == 1 {
            samples = samples.flatMap { [$0, $0] }
        }
        if resampleEnabled {
            if inputRate != rate {
                inputRate = rate
                resampleInput.removeAll()
                resamplePosition = Double(resampleHalfWindow)
                pending.removeAll()
                nextPTSUS = nil
            }
            if rate != Double(sampleRate) {
                samples = resample(samples, from: rate)
            }
        }
        if nextPTSUS == nil { nextPTSUS = ptsUS }
        if !samples.isEmpty {
            diagSignals += 1
            if diagSignals <= 5 || diagSignals % 400 == 0 {
                var sum: Double = 0
                for s in samples {
                    let v = Double(s)
                    sum += v * v
                }
                audioLog.error("signal name=\(self.debugName, privacy: .public) rms=\(sqrt(sum / Double(samples.count)), privacy: .public) samples=\(samples.count, privacy: .public)")
            }
        }
        pending.append(contentsOf: samples)
        let length = frameSamples * channels
        while pending.count >= length {
            let chunk = Array(pending.prefix(length))
            pending.removeFirst(length)
            var data = Data(capacity: length * 2)
            for sample in chunk {
                var value = Int16(max(-1, min(1, sample)) * 32767).littleEndian
                withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
            }
            let outPTS = nextPTSUS ?? ptsUS
            onFloatFrame?(chunk, outPTS)
            onFrame?([UInt8](data), outPTS)
            nextPTSUS = outPTS &+ UInt32(frameMs * 1000)
            diagOutputFrames += frameSamples
            if diagInputFrames >= 44_100 {
                audioLog.error("pcm name=\(self.debugName, privacy: .public) in=\(self.diagInputFrames, privacy: .public) out=\(self.diagOutputFrames, privacy: .public) ratio=\(Double(self.diagOutputFrames) / Double(self.diagInputFrames), privacy: .public) pts=\(outPTS, privacy: .public)")
                diagInputFrames = 0
                diagOutputFrames = 0
            }
        }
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

    private func resample(_ input: [Float], from rate: Double) -> [Float] {
        let ratio = rate / Double(sampleRate)
        resampleInput.append(contentsOf: input)
        let inputFrames = resampleInput.count / channels
        var output: [Float] = []
        let half = resampleHalfWindow
        while true {
            let center = Int(resamplePosition)
            guard center + half < inputFrames else { break }
            let fraction = resamplePosition - Double(center)
            for channel in 0..<channels {
                var sum: Float = 0
                var weightSum: Float = 0
                for k in -half...half {
                    let x = fraction - Double(k)
                    if abs(x) >= Double(half) { continue }
                    let w = Float(Self.sinc(x) * Self.sinc(x / Double(half)))
                    sum += resampleInput[(center + k) * channels + channel] * w
                    weightSum += w
                }
                output.append(weightSum > 0 ? sum / weightSum : 0)
            }
            resamplePosition += ratio
        }
        let keepFrom = max(0, Int(resamplePosition) - half)
        if keepFrom > 0 {
            resampleInput.removeFirst(keepFrom * channels)
            resamplePosition -= Double(keepFrom)
        }
        return output
    }

    private static func sinc(_ x: Double) -> Double {
        if abs(x) < 1e-12 { return 1 }
        let p = Double.pi * x
        return sin(p) / p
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
