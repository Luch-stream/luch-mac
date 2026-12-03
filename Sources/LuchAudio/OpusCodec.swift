// Opus for the playout (LuchPlayout): decodes into stereo, drops the head's pre-skip once, and makes up a lost packet
// with libopus's own concealment. The iOS app compiles this same file (ios/project.yml), with libopus from its
// bridging header instead of the COpus module.
// SPDX-License-Identifier: GPL-3.0-or-later
#if canImport(COpus)
import COpus
#endif
import LuchPlayout

public final class OpusCodec: PlayoutCodec {
    private var decoder: OpaquePointer?
    private var head: [UInt8] = []
    private var channels = 2
    private var skip = 0
    private var pcm = [Float](repeating: 0, count: 5760 * 2)

    public init() {}

    deinit { if let decoder { opus_decoder_destroy(decoder) } }

    public var ready: Bool { decoder != nil }

    /// An OpusHead. The sender sends it again with every video IDR: the same head keeps the decoder as it is (a new
    /// one would lose its state and cut the pre-skip again, a click each time). True when a new decoder was made.
    @discardableResult
    public func configure(head: [UInt8]) -> Bool {
        guard head.count >= 19, String(bytes: head[0..<8], encoding: .utf8) == "OpusHead" else { return false }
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
        let n = Int(opus_decode_float(decoder, packet, Int32(packet.count), &pcm, 5760, 0))
        return deliver(n, into: &out)
    }

    public func conceal(frames: Int, into out: inout [Float]) -> Int {
        guard let decoder else {
            if out.count < frames * 2 { out = [Float](repeating: 0, count: frames * 2) }
            for i in 0..<(frames * 2) { out[i] = 0 }
            return frames
        }
        // Opus conceals in whole 2.5 ms steps.
        let asked = max(120, min(5760, (frames + 119) / 120 * 120))
        let n = Int(opus_decode_float(decoder, nil, 0, &pcm, Int32(asked), 0))
        return deliver(n, into: &out)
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
        return frames
    }
}
