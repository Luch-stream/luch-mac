// What turns a packet into sound for the playout, and makes up sound for one that never came. Called on the network
// thread only, in the stream's order: a concealment stands exactly where the missing packet would have been.
// SPDX-License-Identifier: GPL-3.0-or-later

public protocol PlayoutCodec: AnyObject {
    /// Decodes one packet into interleaved stereo frames at the start of `out` (grown if need be); returns the frames.
    func decode(_ packet: [UInt8], into out: inout [Float]) -> Int
    /// Makes up `frames` frames that carry on from what was played (Opus's own PLC, or a repeated period of PCM).
    func conceal(frames: Int, into out: inout [Float]) -> Int
}

/// Raw PCM (PROTOCOL.md 4: 16-bit little-endian, interleaved stereo). A lost frame is made up by PeriodConcealer.
public final class PcmCodec: PlayoutCodec {
    private let concealer = PeriodConcealer()

    public init() {}

    public func decode(_ packet: [UInt8], into out: inout [Float]) -> Int {
        let frames = packet.count / 4
        if out.count < frames * 2 { out = [Float](repeating: 0, count: frames * 2) }
        packet.withUnsafeBufferPointer { p in
            for i in 0..<(frames * 2) {
                out[i] = Float(Int16(bitPattern: UInt16(p[2 * i]) | UInt16(p[2 * i + 1]) << 8)) / 32768
            }
        }
        concealer.heard(&out, frames: frames)
        return frames
    }

    public func conceal(frames: Int, into out: inout [Float]) -> Int {
        concealer.conceal(frames: frames, into: &out)
    }
}

/// Makes up lost sound from the last period of what was heard, repeated, fading away if the loss goes on; the next
/// sound that comes crossfades in over 3 ms. Sound that has no period (noise) only fades out in the lost frame's place.
/// Interleaved stereo.
public final class PeriodConcealer {
    static let channels = 2
    /// What a period is looked for in: 20 ms.
    static let historyFrames = 960
    static let fadeFrames = 144
    /// Made-up sound at full level for this long, then fading out over as long again.
    static let holdFrames = 480

    private var history: [Float] = []
    /// The made-up sound's continuation, crossfaded into the next real frame.
    private var overlap: [Float] = []
    private var run = 0

    public init() {}

    /// Real sound, `frames` frames at the start of `out`: crossfaded in after a concealment, and remembered.
    public func heard(_ out: inout [Float], frames: Int) {
        if !overlap.isEmpty {
            let n = min(overlap.count / Self.channels, frames)
            for f in 0..<n {
                let g = Float(f + 1) / Float(n + 1)
                for c in 0..<Self.channels {
                    let i = f * Self.channels + c
                    out[i] = overlap[i] * (1 - g) + out[i] * g
                }
            }
            overlap.removeAll(keepingCapacity: true)
        }
        run = 0
        remember(out, frames: frames)
    }

    /// `frames` made-up frames at the start of `out`.
    public func conceal(frames: Int, into out: inout [Float]) -> Int {
        let ch = Self.channels
        if out.count < frames * ch { out = [Float](repeating: 0, count: frames * ch) }
        let made = continuation(frames: frames + Self.fadeFrames)
        for i in 0..<(frames * ch) { out[i] = made[i] }
        overlap = Array(made[(frames * ch)...])
        remember(out, frames: frames)
        run += frames
        return frames
    }

    /// `frames` frames after the history: its last period repeated, at the level the run so far allows.
    private func continuation(frames: Int) -> [Float] {
        let ch = Self.channels
        let have = history.count / ch
        var made = [Float](repeating: 0, count: frames * ch)
        guard have >= 96 else { return made }
        let (period, match) = Self.period(history, frames: have)
        guard match >= 0.5 else {
            // Nothing repeats: the last 5 ms played backwards fade away, which at least starts where it ended.
            for f in 0..<frames {
                let fade = Self.gain(at: run + f) * max(0, 1 - Float(f) / 240)
                guard fade > 0 else { break }
                let src = max(0, have - 1 - (f % min(240, have)))
                for c in 0..<ch { made[f * ch + c] = history[src * ch + c] * fade }
            }
            return made
        }
        // The history and its continuation as one signal, each new sample the one a period before it. The period is
        // a fraction of a sample long, so that point is between samples: Catmull-Rom between the four around it.
        var signal = history
        signal.reserveCapacity((have + frames) * ch)
        for f in 0..<frames {
            let x = Double(have + f) - period
            let j = Int(x.rounded(.down))
            let t = Float(x - Double(j))
            let newest = have + f - 1
            for c in 0..<ch {
                let p0 = signal[max(0, j - 1) * ch + c], p1 = signal[j * ch + c]
                let p2 = signal[min(newest, j + 1) * ch + c], p3 = signal[min(newest, j + 2) * ch + c]
                let a = -0.5 * p0 + 1.5 * p1 - 1.5 * p2 + 0.5 * p3
                let b = p0 - 2.5 * p1 + 2 * p2 - 0.5 * p3
                let d = -0.5 * p0 + 0.5 * p2
                signal.append(p1 + t * (d + t * (b + t * a)))
            }
        }
        for f in 0..<frames {
            let gain = Self.gain(at: run + f)
            guard gain > 0 else { break }
            for c in 0..<ch { made[f * ch + c] = signal[(have + f) * ch + c] * gain }
        }
        return made
    }

    private static func gain(at frame: Int) -> Float {
        if frame < holdFrames { return 1 }
        return max(0, 1 - Float(frame - holdFrames) / Float(holdFrames))
    }

    /// The period of the history's end, 1 to 15 ms, and how well it matches (normalised correlation of the left
    /// channel). The longest of the near-best is taken: several periods of a tone repeat with less phase error. It
    /// is found to a fraction of a sample from the peak's neighbours: a whole number of samples is a whole number of
    /// periods of hardly any note (997 Hz is 48.14 samples), and what it misses by is a phase step at the splice.
    static func period(_ h: [Float], frames: Int) -> (Double, Float) {
        let window = min(240, frames / 2)
        let end = frames
        var scores: [(Int, Float)] = []
        var best: Float = -1
        for lag in stride(from: 48, through: min(720, frames - window), by: 1) {
            var xy: Float = 0, xx: Float = 0, yy: Float = 0
            for k in 0..<window {
                let a = h[(end - window + k) * channels]
                let b = h[(end - window + k - lag) * channels]
                xy += a * b
                xx += a * a
                yy += b * b
            }
            let score = xx > 1e-9 && yy > 1e-9 ? xy / (xx * yy).squareRoot() : 0
            scores.append((lag, score))
            best = max(best, score)
        }
        guard best > 0 else { return (240, 0) }
        // Among lags within 0.1 % of the best, the longest that is still a local peak.
        var chosen = (Double(240), best)
        for i in scores.indices where scores[i].1 >= best - 0.001 {
            let s = scores[i].1
            let left = i > 0 ? scores[i - 1].1 : -1
            let right = i + 1 < scores.count ? scores[i + 1].1 : -1
            guard s >= left, s >= right else { continue }
            // The parabola through the peak and its neighbours: its top is the lag to a fraction of a sample.
            var fraction = 0.0
            if i > 0, i + 1 < scores.count {
                let curve = Double(left - 2 * s + right)
                if curve < 0 { fraction = max(-0.5, min(0.5, 0.5 * Double(left - right) / curve)) }
            }
            chosen = (Double(scores[i].0) + fraction, s)
        }
        return chosen
    }

    private func remember(_ samples: [Float], frames: Int) {
        history.append(contentsOf: samples[0..<(frames * Self.channels)])
        let extra = history.count - Self.historyFrames * Self.channels
        if extra > 0 { history.removeFirst(extra) }
    }
}
