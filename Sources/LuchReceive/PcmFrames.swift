// Raw PCM sound as a receiver plays it (PROTOCOL.md 4: 16-bit little-endian, interleaved, 48 kHz stereo, one frame of
// at most 5 ms a datagram, no head). PCM has no decoder to conceal a lost frame, so the receiver does it: the last frame
// heard fades out in the lost one's place and the next fades in, a short dip instead of a click.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum PcmFrames {
    public static let codec = "audio/pcm"
    public static let channels = 2
    /// The fade in after a gap: 1 ms, short enough not to be heard as one.
    public static let fadeInFrames = 48

    /// A frame's samples, interleaved, in -1...1. A trailing odd byte is no sample and is dropped.
    public static func samples(_ bytes: [UInt8]) -> [Float] {
        (0..<bytes.count / 2).map { i in
            Float(Int16(bitPattern: UInt16(bytes[2 * i]) | UInt16(bytes[2 * i + 1]) << 8)) / 32768
        }
    }

    /// What plays in place of a lost frame: `last` (the frame heard before it) fading out to silence over its length.
    public static func fadeOut(_ last: [Float]) -> [Float] {
        let frames = last.count / channels
        guard frames > 1 else { return [Float](repeating: 0, count: last.count) }
        return last.enumerated().map { i, s in s * Float(frames - 1 - i / channels) / Float(frames - 1) }
    }

    /// `samples` with their first millisecond rising from silence: the frame after a gap.
    public static func fadeIn(_ samples: [Float]) -> [Float] {
        let n = min(fadeInFrames, samples.count / channels)
        var out = samples
        for f in 0..<n {
            for c in 0..<channels { out[f * channels + c] *= Float(f) / Float(n) }
        }
        return out
    }
}
