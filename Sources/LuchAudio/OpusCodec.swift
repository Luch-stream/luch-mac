import LuchPlayout
import Foundation

// Opus for the playout (LuchPlayout): decodes into stereo, drops the head's pre-skip once, and keeps the decoder in
// step over a packet that never came (the playout makes up its sound). The iOS app compiles this same file (ios/project.yml), with libopus from its
// bridging header instead of the COpus module.
// SPDX-License-Identifier: GPL-3.0-or-later
#if canImport(COpus)
    import COpus
#endif

public final class OpusCodec: PlayoutCodec {
    private var decoder: OpaquePointer?
    private var head: [UInt8] = []
    private var channels = 2
    private var skip = 0
    private var pcm = [Float](repeating: 0, count: 5760 * 2)
    /// The last packet decoded, given again for one that never came.
    private var last: [UInt8] = []
    private var diagDecoded = 0
    private var diagErrors = 0

    public init() {}

    deinit { if let decoder { opus_decoder_destroy(decoder) } }

    public var ready: Bool { decoder != nil }

    /// An OpusHead. The sender sends it again with every video IDR: the same head keeps the decoder as it is (a new
    /// one would lose its state and cut the pre-skip again, a click each time). True when a new decoder was made.
    @discardableResult
    public func configure(head: [UInt8]) -> Bool {
        guard head.count >= 19, String(bytes: head[0..<8], encoding: .utf8) == "OpusHead" else {
            return false
        }
        if decoder != nil, head == self.head { return false }
        if let decoder { opus_decoder_destroy(decoder) }
        self.head = head
        channels = max(1, min(2, Int(head[9])))
        skip = Int(head[10]) | (Int(head[11]) << 8)
        var error: Int32 = 0
        decoder = opus_decoder_create(48_000, Int32(channels), &error)
        return decoder != nil
    }

    public var preSkip: Int { Int(head.count >= 12 ? Int(head[10]) | (Int(head[11]) << 8) : 0) }

    public func decode(_ packet: [UInt8], into out: inout [Float]) -> Int {
        guard let decoder else { return 0 }
        last = packet
        let n = Int(opus_decode_float(decoder, packet, Int32(packet.count), &pcm, 5760, 0))
        if n <= 0 {
            diagErrors += 1
            if diagErrors <= 5 { NSLog("Luch opus decode error n=%d bytes=%lu", n, packet.count) }
        }
        return deliver(n, into: &out)
    }

    /// The decoder is given the last packet again, its output unused: that keeps its state (band energies predicted
    /// from frame to frame, the overlap, the pitch filter) in step with the encoder's, and the packets after the gap
    /// decode as if none was missing. libopus's own concealment (a decode without data) was clean for one loss on a
    /// steady tone, but a second within two packets of it fell to noise, and the packets after came back 10 dB down
    /// for tens of ms (luch-recv's playout.rs, docs/audio.md).
    public func lost() {
        guard let decoder, !last.isEmpty else { return }
        _ = opus_decode_float(decoder, last, Int32(last.count), &pcm, 5760, 0)
    }

    /// The decoder's `n` frames, less what is left of the pre-skip, as interleaved stereo at the start of `out`.
    private func deliver(_ n: Int, into out: inout [Float]) -> Int {
        guard n > 0 else { return 0 }
        let from = min(n, skip)
        skip -= from
        let frames = n - from
        if out.count < frames * 2 { out = [Float](repeating: 0, count: frames * 2) }
        for f in 0..<frames {
            let i = (from + f) * channels
            out[2 * f] = pcm[i]
            out[2 * f + 1] = pcm[i + channels - 1]
        }
        if frames > 0 {
            diagDecoded += 1
            if diagDecoded <= 5 || diagDecoded % 400 == 0 {
                var sum: Double = 0
                for i in 0..<(frames * 2) {
                    let v = Double(out[i])
                    sum += v * v
                }
                NSLog("Luch opus decoded frames=%d rms=%.6f", frames, sqrt(sum / Double(frames * 2)))
            }
        }
        return frames
    }
}
