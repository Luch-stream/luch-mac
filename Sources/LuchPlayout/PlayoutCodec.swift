// What turns a packet into sound for the playout, and what is told of one that never came. Called on the network
// thread only, in the stream's order. The playout makes up lost sound itself, from what was played (Playout.swift):
// the decoder is only kept in step.
// SPDX-License-Identifier: GPL-3.0-or-later

public protocol PlayoutCodec: AnyObject {
    /// Decodes one packet into interleaved stereo frames at the start of `out` (grown if need be); returns the frames.
    func decode(_ packet: [UInt8], into out: inout [Float]) -> Int
    /// A packet that never came, in its place in the stream: the decoder's state is kept going as the encoder's did,
    /// nothing of it is heard.
    func lost()
}

/// Raw PCM (PROTOCOL.md 4: 16-bit little-endian, interleaved stereo): nothing to decode, nothing to keep in step.
public final class PcmCodec: PlayoutCodec {
    public init() {}

    public func decode(_ packet: [UInt8], into out: inout [Float]) -> Int {
        let frames = packet.count / 4
        if out.count < frames * 2 { out = [Float](repeating: 0, count: frames * 2) }
        packet.withUnsafeBufferPointer { p in
            for i in 0..<(frames * 2) {
                out[i] = Float(Int16(bitPattern: UInt16(p[2 * i]) | UInt16(p[2 * i + 1]) << 8)) / 32768
            }
        }
        return frames
    }

    public func lost() {}
}
