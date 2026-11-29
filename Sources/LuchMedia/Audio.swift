// System audio -> Opus: ScreenCaptureKit hands out float PCM in buffers of arbitrary length, the
// receiver wants one Opus packet per datagram with 5 ms frames. The ring buffer cuts exactly 240
// samples (48 kHz, stereo) and `OpusHead` carries the encoder's real pre-skip. For a receiver with no Opus decoder
// (the iOS app) the same frames go out as raw 16-bit PCM instead: no encoder, no OpusHead.
// SPDX-License-Identifier: GPL-3.0-or-later
import COpus
import Darwin
import CoreMedia
import Foundation
import LuchProto

public final class OpusAudio {
    /// (packet, capture time of the buffer this frame came from).
    public var onPacket: ((Data, CMTime) -> Void)?
    /// When the last captured buffer that was not silence came.
    public var lastSoundAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return soundAt
    }
    private var soundAt: Date?

    private var encoder: OpaquePointer?
    /// The capture's queue feeds it; a test tone may come from another thread.
    private let lock = NSLock()
    private var pending: [Float] = []
    private var warnedFormat = false
    private var loggedFormat = false
    private var rmsSum: Double = 0
    private var rmsCount = 0
    public private(set) var preSkip: UInt16 = 312

    public let sampleRate: Int = 48_000
    public let channels: Int = 2
    public let frameMs: Int
    /// Raw PCM, little-endian Int16 interleaved, instead of Opus.
    public let pcm: Bool
    /// What goes into `start`'s audio block.
    public var codec: String { pcm ? Self.pcmCodec : Self.opusCodec }
    public static let opusCodec = "audio/opus"
    public static let pcmCodec = "audio/pcm"
    /// Opus packets need the OpusHead before them; PCM needs nothing.
    public var needsHead: Bool { !pcm }

    private var frameSamples: Int { sampleRate * frameMs / 1000 } // 240

    /// `pcm`: raw PCM in frames of at most 5 ms, so one frame (960 bytes) fits one datagram, which is what a receiver
    /// reading PCM expects. (No in-band FEC: it is SILK's, and the restricted low-delay mode is CELT only.)
    public init?(bitrate: Int = Proto.audioBps, frameMs: Int = Proto.audioFrameMs, pcm: Bool = false) {
        self.pcm = pcm
        self.frameMs = pcm ? min(frameMs, 5) : frameMs
        if pcm {
            log("audio: PCM \(sampleRate) Hz x\(channels), \(self.frameMs) ms frames, no encoder")
            return
        }
        var error: Int32 = 0
        guard let enc = opus_encoder_create(Int32(sampleRate), Int32(channels),
                                            Int32(OPUS_APPLICATION_RESTRICTED_LOWDELAY), &error) else {
            logFailure("audio", "opus_encoder_create failed: \(error)")
            return nil
        }
        self.encoder = enc
        _ = luch_opus_set_bitrate(enc, Int32(bitrate))
        _ = luch_opus_set_vbr(enc, 0)
        var lookahead: Int32 = 0
        _ = luch_opus_lookahead(enc, &lookahead)
        preSkip = UInt16(max(0, min(Int32(UInt16.max), lookahead)))
        log("audio: Opus \(sampleRate) Hz x\(channels), \(frameMs) ms frames, \(bitrate) bps CBR, pre-skip \(preSkip)")
    }

    deinit {
        if let encoder { opus_encoder_destroy(encoder) }
    }

    public var head: Data { pcm ? Data() : Data(Proto.opusHead(preSkip: preSkip)) }

    /// Feeds one ScreenCaptureKit audio buffer.
    public func push(_ sampleBuffer: CMSampleBuffer) {
        guard encoder != nil || pcm, let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { return }
        let asbd = asbdPointer.pointee
        guard Int(asbd.mSampleRate) == sampleRate, Int(asbd.mChannelsPerFrame) == channels else {
            if !warnedFormat {
                warnedFormat = true
                log("audio: unexpected format \(asbd.mSampleRate) Hz x\(asbd.mChannelsPerFrame), skipping")
            }
            return
        }

        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return }
        let list = AudioBufferList.allocate(maximumBuffers: channels)
        defer { free(list.unsafeMutablePointer) }
        var block: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list.unsafeMutablePointer,
            bufferListSize: AudioBufferList.sizeInBytes(maximumBuffers: channels),
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block)
        guard status == noErr else {
            logFailure("audio", "AudioBufferList failed: \(status)")
            return
        }

        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let packed = asbd.mFormatFlags & kAudioFormatFlagIsPacked != 0
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        if !loggedFormat {
            loggedFormat = true
            log("audio: fmt float=\(isFloat) packed=\(packed) noninterleaved=\(nonInterleaved) " +
                "bytesPerFrame=\(asbd.mBytesPerFrame) framesPerPacket=\(asbd.mFramesPerPacket) " +
                "buffers=\(list.count) ch=\(asbd.mChannelsPerFrame) rate=\(asbd.mSampleRate)")
        }
        guard let samples = interleaved(list, isFloat: isFloat, frames: frames) else { return }
        var sum = 0.0
        for sample in samples { sum += Double(sample * sample) }
        rmsSum += (samples.isEmpty ? 0 : (sum / Double(samples.count)).squareRoot())
        // Sound at all, above -80 dBFS: what this Mac's own speakers check their tap against (ThisMac.swift).
        if !samples.isEmpty && sum / Double(samples.count) > 1e-8 {
            lock.lock()
            soundAt = Date()
            lock.unlock()
        }
        rmsCount += 1
        if rmsCount >= 100 {
            let rms = rmsSum / Double(rmsCount)
            log(String(format: "audio: rms %.3f (%.1f dBFS)", rms, 20 * log10(max(1e-6, rms))))
            rmsSum = 0
            rmsCount = 0
        }
        emit(samples, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    /// Cuts interleaved float samples into 5 ms packets. Exposed for tests.
    @discardableResult
    public func emit(_ samples: [Float], pts: CMTime) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        if pcm { return emitPCM(samples, pts: pts) }
        guard let encoder else { return [] }
        // A packet's pts is its first sample's: `pts` is the first new sample's, and what was left over from the
        // buffers before plays just ahead of it.
        let start = CMTimeSubtract(pts, CMTime(value: CMTimeValue(pending.count / channels), timescale: CMTimeScale(sampleRate)))
        var cut = 0
        pending.append(contentsOf: samples)
        var out: [Data] = []
        let need = frameSamples * channels
        var buffer = [UInt8](repeating: 0, count: 4000)
        while pending.count >= need {
            let written = pending.withUnsafeBufferPointer { pointer -> Int32 in
                buffer.withUnsafeMutableBufferPointer { dst in
                    guard let src = pointer.baseAddress, let out = dst.baseAddress else { return -1 }
                    return opus_encode_float(encoder, src, Int32(frameSamples), out, Int32(dst.count))
                }
            }
            pending.removeFirst(need)
            guard written > 0 else {
                logFailure("audio", "opus_encode_float failed: \(written)")
                continue
            }
            let packet = Data(buffer[0..<Int(written)])
            let framePTS = CMTimeAdd(start, CMTime(value: CMTimeValue(cut * frameSamples), timescale: CMTimeScale(sampleRate)))
            cut += 1
            out.append(packet)
            onPacket?(packet, framePTS)
        }
        return out
    }

    /// The same cut into frames, each sent as it is: 16-bit little-endian, interleaved.
    private func emitPCM(_ samples: [Float], pts: CMTime) -> [Data] {
        let start = CMTimeSubtract(pts, CMTime(value: CMTimeValue(pending.count / channels), timescale: CMTimeScale(sampleRate)))
        var cut = 0
        pending.append(contentsOf: samples)
        var out: [Data] = []
        let need = frameSamples * channels
        while pending.count >= need {
            var data = Data(count: need * 2)
            data.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Int16.self)
                for i in 0..<need {
                    dst[i] = Int16(max(-1, min(1, pending[i])) * 32767).littleEndian
                }
            }
            pending.removeFirst(need)
            let framePTS = CMTimeAdd(start, CMTime(value: CMTimeValue(cut * frameSamples), timescale: CMTimeScale(sampleRate)))
            cut += 1
            out.append(data)
            onPacket?(data, framePTS)
        }
        return out
    }

    /// A short tone through the same path as real sound, so a listener can judge the sound's delay by ear.
    @discardableResult
    public func tone(ms: Int = 150, hz: Double = 1000, pts: CMTime) -> [Data] {
        let total = sampleRate * ms / 1000
        var samples = [Float](repeating: 0, count: total * channels)
        for i in 0..<total {
            let v = Float(sin(2 * Double.pi * hz * Double(i) / Double(sampleRate))) * 0.4
            samples[i * channels] = v
            samples[i * channels + 1] = v
        }
        return emit(samples, pts: pts)
    }

    private func interleaved(_ list: UnsafeMutableAudioBufferListPointer, isFloat: Bool, frames: Int) -> [Float]? {
        // Interleaved: one buffer with `channels` channels. Non-interleaved: one buffer per channel.
        if list.count == 1 {
            let buffer = list[0]
            guard let data = buffer.mData else { return nil }
            if isFloat {
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
            }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size
            let ints = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int16.self), count: count)
            return ints.map { Float($0) / 32768.0 }
        }
        guard list.count >= channels, isFloat else {
            if !warnedFormat {
                warnedFormat = true
                log("audio: unsupported layout (\(list.count) buffers, float=\(isFloat))")
            }
            return nil
        }
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for channel in 0..<channels {
            let buffer = list[channel]
            guard let data = buffer.mData else { return nil }
            let count = min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
            let pointer = data.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                if channel == 0 { left[i] = pointer[i] } else { right[i] = pointer[i] }
            }
        }
        var out = [Float](repeating: 0, count: frames * channels)
        for i in 0..<frames {
            out[i * channels] = left[i]
            out[i * channels + 1] = right[i]
        }
        return out
    }
}
