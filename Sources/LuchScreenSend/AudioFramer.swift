// The phone's sound as the wire wants it (PROTOCOL.md 4, Audio): 48 kHz stereo in 5 ms frames, whatever rate the
// capture gives (ReplayKit's app audio is often 44.1 kHz). One framer feeds both formats: `audio/pcm` takes its
// 960-byte frames, `audio/opus` encodes its float frames.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Not thread-safe: one caller (the extension's audio queue) pushes and gets its frames back on the same thread.
public final class AudioFramer {
    public static let rate = 48_000
    public static let channels = 2
    /// 5 ms at 48 kHz: 240 samples per channel.
    public static let frameSamples = 240
    public static let frameUS: UInt32 = 5_000
    /// 240 × 2 channels × 2 bytes.
    public static let pcmBytes = frameSamples * channels * 2

    /// One frame: its 16-bit little-endian PCM (960 bytes), the same samples as floats (for Opus), and its pts in
    /// microseconds (the first sample's, on the capture's clock).
    public var onFrame: ((_ pcm: [UInt8], _ floats: [Float], _ ptsUS: UInt32) -> Void)?

    /// A buffer that starts further than this from where the last one ended is a gap (or an overlap): what is
    /// pending is dropped and the clock starts again at the buffer's own pts.
    public let resyncUS: Int64

    private var pending: [Float] = []
    private var nextPTS: Int64?
    /// Where the next input buffer should start, from the last one's pts and length; nil before the first.
    private var expectedInputPTS: Int64?
    private var inputRate: Double = 0
    private let halfWindow = 8
    private var resampleInput: [Float] = []
    private var resamplePosition: Double = 0

    public init(resyncUS: Int64 = 20_000) {
        self.resyncUS = resyncUS
    }

    /// `samples`: interleaved stereo floats at `rate` (a mono buffer is to be doubled by the caller), `ptsUS` the
    /// first sample's time.
    public func push(_ samples: [Float], rate: Double, ptsUS: Int64) {
        guard rate > 0, samples.count >= Self.channels else { return }
        let frames = samples.count / Self.channels
        if inputRate != rate {
            inputRate = rate
            reset()
        }
        if let expected = expectedInputPTS, abs(ptsUS - expected) > resyncUS {
            // ReplayKit dropped buffers (or the app went silent and came back): the frames go on from this buffer's
            // own time, not from a clock that ran on without sound.
            reset()
        }
        expectedInputPTS = ptsUS + Int64((Double(frames) * 1_000_000 / rate).rounded())
        if nextPTS == nil {
            // The first output sample stands for the first input sample (the resampler's own delay is a few samples).
            nextPTS = ptsUS
        }
        let resampled = rate == Double(Self.rate) ? Array(samples.prefix(frames * Self.channels)) : resample(samples, from: rate)
        pending.append(contentsOf: resampled)
        let length = Self.frameSamples * Self.channels
        var start = 0
        while pending.count - start >= length {
            let chunk = Array(pending[start..<start + length])
            start += length
            var bytes = [UInt8]()
            bytes.reserveCapacity(Self.pcmBytes)
            for sample in chunk {
                let value = Int16(max(-1, min(1, sample)) * 32767)
                let bits = UInt16(bitPattern: value)
                bytes.append(UInt8(bits & 0xff))
                bytes.append(UInt8(bits >> 8))
            }
            let pts = nextPTS ?? ptsUS
            onFrame?(bytes, chunk, UInt32(truncatingIfNeeded: max(0, pts)))
            nextPTS = pts + Int64(Self.frameUS)
        }
        if start > 0 { pending.removeFirst(start) }
    }

    /// Drops what is pending: the next buffer starts the clock again.
    public func reset() {
        pending.removeAll(keepingCapacity: true)
        resampleInput.removeAll(keepingCapacity: true)
        resamplePosition = Double(halfWindow)
        nextPTS = nil
        expectedInputPTS = nil
    }

    /// Windowed-sinc resampling to 48 kHz, carrying its input across calls.
    private func resample(_ input: [Float], from rate: Double) -> [Float] {
        let channels = Self.channels
        let ratio = rate / Double(Self.rate)
        if resampleInput.isEmpty {
            // Silence in front, so the first samples have their window and are not lost.
            resampleInput = [Float](repeating: 0, count: halfWindow * channels)
        }
        resampleInput.append(contentsOf: input.prefix((input.count / channels) * channels))
        let inputFrames = resampleInput.count / channels
        var output: [Float] = []
        output.reserveCapacity(Int(Double(input.count) / ratio) + channels * 2)
        let half = halfWindow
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
}
