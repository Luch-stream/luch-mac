// The clock regulator's hands: plays the input `1 + s` times as fast, s at most ±0.1 %, by cubic interpolation
// (Catmull-Rom). A whole frame dropped or repeated is a phase step a pure tone shows (0.13 rad at 1 kHz); spread over
// every frame it is a pitch change of at most 1.7 cents, which nobody hears. At s = 0 on a whole position it copies.
// SPDX-License-Identifier: GPL-3.0-or-later

final class Resampler {
    let channels: Int
    /// Input not yet used up, interleaved: one frame before the read position and what comes after it.
    private var input: [Float] = []
    /// The read position in `input`, in frames.
    private var position = 1.0
    private var started = false
    /// Input frames used minus frames given out: each whole step either way is a frame dropped or repeated.
    private var slip = 0.0
    private var slipWhole = 0
    private(set) var dropped = 0
    private(set) var repeated = 0

    init(channels: Int) {
        self.channels = channels
        input.reserveCapacity(8192 * channels)
    }

    /// Frames of input held back for the interpolation (two after the position).
    var held: Int { max(0, input.count / channels - Int(position)) }

    /// Feeds `frames` input frames and appends the output frames to `out`; `step` is 1 + s.
    func process(_ source: UnsafePointer<Float>, frames: Int, step: Double, into out: inout [Float]) {
        guard frames > 0 else { return }
        if !started {
            // The frame before the first is taken to be the first.
            started = true
            input.append(contentsOf: UnsafeBufferPointer(start: source, count: channels))
        }
        input.append(contentsOf: UnsafeBufferPointer(start: source, count: frames * channels))
        let total = input.count / channels
        input.withUnsafeBufferPointer { x in
            while true {
                let i = Int(position)
                guard i + 2 < total else { break }
                let t = Float(position - Double(i))
                if t == 0 {
                    for c in 0..<channels { out.append(x[i * channels + c]) }
                } else {
                    for c in 0..<channels {
                        let p0 = x[(i - 1) * channels + c], p1 = x[i * channels + c]
                        let p2 = x[(i + 1) * channels + c], p3 = x[(i + 2) * channels + c]
                        let a = -0.5 * p0 + 1.5 * p1 - 1.5 * p2 + 0.5 * p3
                        let b = p0 - 2.5 * p1 + 2 * p2 - 0.5 * p3
                        let d = -0.5 * p0 + 0.5 * p2
                        out.append(p1 + t * (d + t * (b + t * a)))
                    }
                }
                position += step
                slip += step - 1
                let whole = Int(slip.rounded(.towardZero))
                if whole > slipWhole { dropped += whole - slipWhole } else if whole < slipWhole { repeated += slipWhole - whole }
                slipWhole = whole
            }
        }
        // Keep one frame before the position.
        let keepFrom = max(0, Int(position) - 1)
        if keepFrom > 0 {
            input.removeFirst(min(keepFrom, total) * channels)
            position -= Double(keepFrom)
        }
    }
}
