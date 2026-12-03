// AAC-LC for a TV with Cast that takes no Opus (luchd's cast_stream/aac.rs, here through AudioToolbox's encoder):
// the capture's PCM (48 kHz stereo, 16-bit) in frames of 1024 samples, each out with an ADTS header. Raw AAC crashed
// real receivers (castctl); ADTS carries the profile, rate and channels in every frame.
//
// AAC costs latency Opus does not: a frame is 21.3 ms of sound and the encoder primes with about two frames, so a
// frame leaves some 43 ms after its first sample was captured. Each frame is stamped with the capture time of the
// sound it holds (the priming taken off), so the TV plays it in step with the picture; with a playout delay under
// about 50 ms the sound may come too late to play.
// SPDX-License-Identifier: GPL-3.0-or-later
import AudioToolbox
import Foundation

public final class AACEncoder {
    public static let rate = 48_000
    public static let channels = 2
    public static let bps = 128_000
    /// Samples per channel in one AAC frame.
    public static let frameSamples = 1024
    /// ADTS's sampling frequency index of 48 kHz.
    static let rateIndex: UInt8 = 3

    private var converter: AudioConverterRef?
    /// Interleaved 16-bit samples waiting for a whole frame.
    private var pending: [Int16] = []
    /// The capture time (µs) of the first sample ever pushed: the frames' times count on from it in samples.
    private var origin: UInt64?
    private var made: Int64 = 0
    /// What the encoder puts before the sound (in samples): taken off each frame's time.
    public private(set) var priming = 0
    private var feeding: [Int16] = []

    public init?() {
        var pcm = AudioStreamBasicDescription(
            mSampleRate: Float64(Self.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * Self.channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * Self.channels),
            mChannelsPerFrame: UInt32(Self.channels), mBitsPerChannel: 16, mReserved: 0)
        var aac = AudioStreamBasicDescription(
            mSampleRate: Float64(Self.rate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(Self.frameSamples), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(Self.channels), mBitsPerChannel: 0, mReserved: 0)
        guard AudioConverterNew(&pcm, &aac, &converter) == noErr, let converter else { return nil }
        var bitrate = UInt32(Self.bps)
        AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)
        var prime = AudioConverterPrimeInfo()
        var size = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
        if AudioConverterGetProperty(converter, kAudioConverterPrimeInfo, &size, &prime) == noErr {
            priming = Int(prime.leadingFrames)
        }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        held.deallocate()
    }

    /// The 7-byte ADTS header (MPEG-4, no CRC, AAC-LC, 48 kHz, stereo) of a raw frame of `length` bytes.
    public static func adts(_ length: Int) -> [UInt8] {
        let full = UInt32(length + 7)
        let profile: UInt8 = 1 // object type 2 (LC) minus 1
        let ch = UInt8(channels)
        return [
            0xff, 0xf1, // sync, MPEG-4, layer 0, no CRC
            profile << 6 | rateIndex << 2 | ch >> 2,
            (ch & 3) << 6 | UInt8(truncatingIfNeeded: full >> 11),
            UInt8(truncatingIfNeeded: full >> 3),
            UInt8(truncatingIfNeeded: (full & 7) << 5) | 0x1f, // buffer fullness 0x7ff: variable rate
            0xfc, // ... and one raw data block
        ]
    }

    /// Takes 16-bit little-endian interleaved stereo PCM whose first sample was captured at `ptsUS`; gives back the
    /// ADTS frames it made, each with the capture time of its sound.
    public func push(_ pcm: Data, ptsUS: UInt64) -> [(frame: [UInt8], ptsUS: UInt64)] {
        let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)).map { Int16(littleEndian: $0) } }
        if origin == nil { origin = ptsUS }
        pending += samples
        var out: [(frame: [UInt8], ptsUS: UInt64)] = []
        let whole = Self.frameSamples * Self.channels
        while pending.count >= whole {
            feeding = Array(pending.prefix(whole))
            pending.removeFirst(whole)
            while let raw = encodeOne() {
                // Frame n holds the sound from sample n * 1024 - priming on.
                let first = made * Int64(Self.frameSamples) - Int64(priming)
                made += 1
                let t = Int64(origin!) + first * 1_000_000 / Int64(Self.rate)
                out.append((Self.adts(raw.count) + raw, UInt64(max(0, t))))
            }
        }
        return out
    }

    /// One AAC frame if the encoder has one with what it was fed so far.
    private func encodeOne() -> [UInt8]? {
        guard let converter else { return nil }
        var buffer = [UInt8](repeating: 0, count: 2048)
        var packets: UInt32 = 1
        var desc = AudioStreamPacketDescription()
        let status: OSStatus = buffer.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: UInt32(Self.channels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            let me = Unmanaged.passUnretained(self).toOpaque()
            return AudioConverterFillComplexBuffer(converter, aacInput, me, &packets, &list, &desc)
        }
        // "No more input" is ours (aacInput), not a failure: the encoder waits for the next frame.
        guard status == noErr || status == AACEncoder.drained, packets > 0, desc.mDataByteSize > 0 else { return nil }
        return Array(buffer[Int(desc.mStartOffset)..<Int(desc.mStartOffset) + Int(desc.mDataByteSize)])
    }

    static let drained: OSStatus = 0x6e6f_6d6f // 'nomo'

    fileprivate func supply(_ count: UnsafeMutablePointer<UInt32>, _ list: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        guard !feeding.isEmpty else {
            count.pointee = 0
            return Self.drained
        }
        let frames = feeding.count / Self.channels
        count.pointee = UInt32(frames)
        // The samples must stay where they are until the next call: copied into `held`, which lives with the encoder.
        _ = UnsafeMutableBufferPointer(start: held, count: whole).initialize(from: feeding)
        feeding = []
        list.pointee.mNumberBuffers = 1
        list.pointee.mBuffers = AudioBuffer(mNumberChannels: UInt32(Self.channels),
                                            mDataByteSize: UInt32(frames * 2 * Self.channels), mData: held)
        return noErr
    }

    private let whole = AACEncoder.frameSamples * AACEncoder.channels
    private let held = UnsafeMutablePointer<Int16>.allocate(capacity: AACEncoder.frameSamples * AACEncoder.channels)
}

private let aacInput: AudioConverterComplexInputDataProc = { _, count, list, _, me in
    Unmanaged<AACEncoder>.fromOpaque(me!).takeUnretainedValue().supply(count, list)
}
