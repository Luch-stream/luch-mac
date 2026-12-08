// A network and an audio device in simulated time, for the playout's tests: a sender playing a 997 Hz tone on a clock
// of its own, packets delayed (Pareto), lost, held in bursts and overtaken, and a device pulling fixed cycles off the
// receiver. All offline: nothing is played on this Mac. The detector is the one the research asks for: 1 ms blocks,
// a phase jump over 0.05 rad or a dip over 1 dB is a discontinuity; THD+N over the whole run. Beside it, luch-latency's
// (tone.rs): a click is a step off the tone's own course, a gap the tone 20 dB down, soft when no click is at its edges.
// SPDX-License-Identifier: GPL-3.0-or-later
import COpus
import CoreMedia
import Foundation
import LuchAudio
import LuchMedia
import LuchPlayout
import LuchProto
import LuchReceive

/// SplitMix64: the same run every time.
struct SimRandom {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    /// Pareto with this mean and standard deviation (netem's `delay 5ms 10ms distribution pareto`).
    mutating func pareto(mean: Double, sd: Double) -> Double {
        guard sd > 0 else { return mean }
        let r = sd / mean
        let alpha = 1 + (1 + 1 / (r * r)).squareRoot()
        let xm = mean * (alpha - 1) / alpha
        return xm / pow(1 - uniform(), 1 / alpha)
    }
}

struct Scenario {
    var name: String
    var seconds = 30.0
    var senderPpm = 0.0
    var loss = 0.0
    /// Lost only from this many seconds in: a network that starts losing while the sound plays.
    var lossFrom = 0.0
    /// Network delay on top of 1 ms, ms.
    var jitterMean = 0.0
    var jitterSd = 0.0
    /// More delay on top, ms: up to this, uniform cubed (most packets much less), as luch-recv's `Net::jitter_us` × 4.
    var jitterMaxMs = 0.0
    /// Each packet swapped with the next this often.
    var swaps = 0.0
    /// Outages: packets sent in them all come at their end.
    var bursts: [(at: Double, length: Double)] = []
    var deviceFrames = 256
    var pcm = false
    var seed: UInt64 = 1
    /// The sender repeats the OpusHead this often (it does with every video IDR).
    var headEvery = 2.0
    /// Each packet carries copies of earlier frames (AudioRed: n−2 and n−4), as to a receiver with `hw.audio_red`.
    var red = false
    /// The sender's frames, ms: 5, or the Mac sender's 20 for Opus (PCM is never more than 5).
    var frameMs = 5
    /// Frames sent at once: 4 for PCM cut from the 20 ms buffers a capture or a 20 ms timer hands over.
    var sendEvery = 1
    /// Each send is this late at most, ms, uniformly: an ordinary macOS timer of a background process fires up to
    /// 9 ms late (a sound check measured 0 to 9 ms on a 20 ms timer).
    var timerLateMs = 0.0
    /// Stalls of a Wi-Fi link, as a Mac's showed them: until `until` seconds in, every 5 to 20 s nothing gets through
    /// for 80 to 250 ms (seeded), and what was held back comes at its end in a burst, in order, 50 µs apart.
    var stalls: (until: Double, seed: UInt64)?
    /// A Mac's Wi-Fi as real runs showed it (seeded; nil: none): nothing through for 40 to 80 ms every 0.3 to 1.2 s,
    /// for 150 to 250 ms every 10 to 20 s, what was held back coming at the end in a burst (luch-recv's `Net::wifi`).
    var wifi: UInt64?
}

struct Packet {
    let seq: UInt32
    let pts: UInt32
    let bytes: [UInt8]
    let config: Bool
    let sent: Double
    /// Earlier frames again, as the datagram carried them.
    var copies: [Packet] = []
}

/// Anything the simulation can drive as a receiver's sound.
protocol SimReceiver: AnyObject {
    func receive(_ p: Packet, now: Double)
    func render(frames: Int) -> [Float]
    /// Frames waiting to be played: the delay a packet arriving now has before the ear.
    var queued: Int { get }
    /// The network thread looking in when nothing has come for a millisecond.
    func tick(now: Double)
}

extension SimReceiver {
    func tick(now: Double) {}
}

/// A click: a sample the tone's own course does not lead to, where (seconds into what was analysed) and how big a
/// step (dB of the tone).
struct Click {
    var at: Double
    var db: Double
}

/// A gap: the tone 20 dB or more down, from `at` for `ms`; soft when no click is at its edges.
struct Gap {
    var at: Double
    var ms: Double
    var soft: Bool
}

struct SimResult {
    var discontinuities = 0
    var clicks: [Click] = []
    var gaps: [Gap] = []
    /// The biggest step off the tone's course, dB of the tone.
    var worstStepDb = -200.0
    /// Where each discontinuity starts, in 1 ms blocks from the start, and what it is: the phase jump (rad) and the
    /// level against the median (dB) of its first block.
    var events: [(block: Int, jump: Double, db: Double)] = []
    var thdnDb = 0.0
    var latencyP50Ms = 0.0
    var latencyP99Ms = 0.0
    var latencyMaxMs = 0.0
    var latencyLastMs = 0.0
    var stats: Playout.Stats?

    var softGaps: Int { gaps.filter(\.soft).count }

    var line: String {
        String(format: "disc %4d  clicks %3d  gaps %3d (%3d soft, %5.0f ms)  THD+N %6.1f dB  latency p50 %6.1f p99 " +
               "%6.1f max %6.1f end %6.1f ms", discontinuities, clicks.count, gaps.count, softGaps,
               gaps.map(\.ms).reduce(0, +), thdnDb, latencyP50Ms, latencyP99Ms, latencyMaxMs, latencyLastMs)
    }
}

enum Sim {
    static let rate = 48_000.0
    static let tone = 997.0
    /// The sender's packets: the tone at 0.5 of full scale, cut and encoded as the Mac sender does.
    static func packets(_ s: Scenario) -> [Packet] {
        let frameMs = s.pcm ? min(s.frameMs, 5) : s.frameMs
        let frame = Int(rate) * frameMs / 1000
        let count = Int(s.seconds * rate) / frame
        let step = (1 + s.senderPpm / 1e6)
        var samples = [Float](repeating: 0, count: count * frame * 2)
        for i in 0..<(count * frame) {
            let v = Float(0.5 * sin(2 * .pi * tone * Double(i) / rate))
            samples[2 * i] = v
            samples[2 * i + 1] = v
        }
        var out: [Packet] = []
        let audio = OpusAudio(frameMs: frameMs, pcm: s.pcm)!
        var seq: UInt32 = 1000
        var nextHead = 0.0
        var current = 0
        var red = AudioRed(frameMs: frameMs)
        var timer = SimRandom(state: s.seed &+ 0x5EED)
        var batch = 0.0
        audio.onPacket = { data, _ in
            if current % max(1, s.sendEvery) == 0 {
                batch = Double(current * frame) / (rate * step) + timer.uniform() * s.timerLateMs / 1000
            }
            let sent = batch
            let pts = UInt32(truncatingIfNeeded: current * frameMs * 1000)
            if !s.pcm, sent >= nextHead {
                out.append(Packet(seq: 0, pts: pts, bytes: [UInt8](audio.head), config: true, sent: sent))
                nextHead += s.headEvery
            }
            var packet = Packet(seq: seq, pts: pts, bytes: [UInt8](data), config: false, sent: sent)
            if s.red {
                // The datagram as the sender makes it, and its copies as the receiver reads them.
                var d = Proto.header(kind: .audio, flags: .red, shard: 0, shards: 1, seq: seq, ptsUS: pts,
                                     frameLen: UInt32(data.count), hostLat: 0) + [UInt8](data)
                red.append(to: &d, seq: seq)
                packet.copies = AudioRed.copies(in: d, frameEnd: Proto.headerSize + data.count, end: d.count).map {
                    Packet(seq: d.be32($0.header.lowerBound + 8), pts: d.be32($0.header.lowerBound + 12),
                           bytes: Array(d[$0.payload]), config: false, sent: sent)
                }
            }
            out.append(packet)
            seq &+= 1
        }
        for k in 0..<count {
            current = k
            audio.emit(Array(samples[(k * frame * 2)..<((k + 1) * frame * 2)]), pts: .zero)
        }
        return out
    }

    /// `Scenario.stalls`' stalls, seconds.
    static func stalls(until: Double, seed: UInt64) -> [(from: Double, to: Double)] {
        var rng = SimRandom(state: seed)
        var out: [(from: Double, to: Double)] = []
        var t = 0.0
        while true {
            t += 5 + 15 * rng.uniform()
            guard t < until else { return out }
            out.append((t, t + 0.08 + 0.17 * rng.uniform()))
        }
    }

    /// `Scenario.wifi`'s stalls over `seconds`, seconds.
    static func wifi(seconds: Double, seed: UInt64) -> [(from: Double, to: Double)] {
        var rng = SimRandom(state: seed)
        var out: [(from: Double, to: Double)] = []
        var t = 0.0, long = 10 * rng.uniform()
        while t < seconds {
            let length: Double
            if t >= long {
                long = t + 10 + 10 * rng.uniform()
                length = 0.15 + 0.1 * rng.uniform()
            } else {
                length = 0.04 + 0.04 * rng.uniform()
            }
            if t > 0 { out.append((t, t + length)) }
            t += length + 0.3 + 0.9 * rng.uniform()
        }
        return out
    }

    /// The network: when each packet arrives (nil: lost).
    static func network(_ packets: [Packet], _ s: Scenario) -> [(Packet, Double)] {
        var rng = SimRandom(state: s.seed)
        var arrivals: [(Packet, Double)] = []
        let stalls = ((s.stalls.map { Self.stalls(until: $0.until, seed: $0.seed) } ?? [])
            + (s.wifi.map { Self.wifi(seconds: s.seconds, seed: $0) } ?? [])).sorted { $0.from < $1.from }
        var burst = 0
        for p in packets {
            if !p.config, p.sent >= s.lossFrom, rng.uniform() < s.loss { continue }
            var at = p.sent + 0.001 + rng.pareto(mean: s.jitterMean, sd: s.jitterSd) / 1000
            if s.jitterMaxMs > 0 { at += s.jitterMaxMs * pow(rng.uniform(), 3) / 1000 }
            for b in s.bursts where p.sent >= b.at && p.sent < b.at + b.length {
                at = max(at, b.at + b.length + 0.00005 * Double(p.seq % 64))
            }
            // Held back by a stall that its way crosses: out at the stall's end, behind those before it.
            if let st = stalls.first(where: { at > $0.from && p.sent < $0.to }) {
                if at < st.to { burst += 1 }
                at = max(at, st.to + 0.001 + s.jitterMean / 1000 + 0.00005 * Double(burst))
            } else {
                burst = 0
            }
            arrivals.append((p, at))
        }
        if s.swaps > 0 {
            var i = 0
            while i + 1 < arrivals.count {
                if !arrivals[i].0.config, !arrivals[i + 1].0.config, rng.uniform() < s.swaps {
                    let t = arrivals[i].1
                    arrivals[i].1 = arrivals[i + 1].1 + 0.0002
                    arrivals[i + 1].1 = t
                    i += 2
                } else {
                    i += 1
                }
            }
        }
        return arrivals.sorted { $0.1 < $1.1 }
    }

    /// The arrivals a sound check recorded (`LuchSoundCheck --trace`, its `p` lines): each packet's own number and
    /// pts at the time it came, counted from the device's start (the `engine` line); the bytes are the tone's, cut
    /// and encoded here as `s` says. The Opus decoder's config goes just before the first packet.
    static func recorded(_ trace: String, _ s: Scenario) -> [(Packet, Double)] {
        let tone = packets(s).filter { !$0.config }
        let head = packets(s).first { $0.config }
        let frameUs = Double((s.pcm ? min(s.frameMs, 5) : s.frameMs) * 1000)
        var start: Double?
        var out: [(Packet, Double)] = []
        for line in trace.split(separator: "\n") {
            let f = line.split(separator: " ")
            if f.first == "engine", f.count > 1 { start = Double(f[1]) }
            guard f.count > 4, f[0] == "p", let seq = UInt32(f[1]), let at = Double(f[2]), let pts = UInt32(f[4]),
                  let t0 = start else { continue }
            let k = Int((Double(pts) / frameUs).rounded())
            guard k < tone.count else { break }
            if out.isEmpty, let head { out.append((head, at - t0)) }
            out.append((Packet(seq: seq, pts: pts, bytes: tone[k].bytes, config: false, sent: at - t0), at - t0))
        }
        return out
    }

    /// Runs a receiver through the scenario; the left channel of what the device played, and the delays seen.
    /// `arrivals` replaces the scenario's network (a recorded run).
    /// `watch` is called after each device cycle, with its time.
    static func run(_ s: Scenario, _ receiver: SimReceiver, playout: Playout? = nil,
                    arrivals given: [(Packet, Double)]? = nil, watch: ((Double) -> Void)? = nil) -> SimResult {
        let arrivals = given ?? network(packets(s), s)
        let cycle = Double(s.deviceFrames) / rate
        var out: [Float] = []
        out.reserveCapacity(Int((s.seconds + 1) * rate))
        var tick = 0.0
        var latencies: [Double] = []
        var i = 0
        let end = s.seconds + 0.5
        var look = 0.0
        var stats: Playout.Stats?
        while tick < end {
            // The numbers as the stream ends, before the half second after it (concealment, then silence).
            if stats == nil, tick >= s.seconds { stats = playout?.stats() }
            while true {
                let arrival = i < arrivals.count ? arrivals[i].1 : .infinity
                if look <= tick, look < arrival {
                    receiver.tick(now: look)
                    look += 0.001
                    continue
                }
                guard arrival <= tick else { break }
                let (p, at) = arrivals[i]
                if !p.config, at > 1 { latencies.append(Double(receiver.queued) / rate * 1000) }
                receiver.receive(p, now: at)
                i += 1
                // As the sinks' network thread does: it looks in when nothing has come for a tick (the socket's
                // receive timeout), never between the packets of a burst.
                look = max(look, at + 0.001)
            }
            let block = receiver.render(frames: s.deviceFrames)
            for f in 0..<s.deviceFrames { out.append(block[2 * f]) }
            watch?(tick)
            tick += cycle
        }
        // `LUCH_SIM_DUMP=file`: what was played, raw 32-bit floats, left channel (the last run's, when several).
        if let path = ProcessInfo.processInfo.environment["LUCH_SIM_DUMP"] {
            out.withUnsafeBytes { try? Data($0).write(to: URL(fileURLWithPath: path)) }
        }
        // The first second (the start) and the last 0.6 s (the run's end, sound still in flight) are not judged.
        var r = out.count > Int(rate * 2) ? analyse(Array(out[Int(rate)..<(out.count - Int(rate * 0.6))])) : SimResult()
        let sorted = latencies.sorted()
        if !sorted.isEmpty {
            r.latencyP50Ms = sorted[sorted.count / 2]
            r.latencyP99Ms = sorted[Int(Double(sorted.count - 1) * 0.99)]
            r.latencyMaxMs = sorted.last!
            r.latencyLastMs = latencies.suffix(200).reduce(0, +) / Double(min(200, latencies.count))
        }
        r.stats = stats
        return r
    }

    /// The discontinuity detector and THD+N over 1 ms blocks.
    static func analyse(_ x: [Float], tone: Double = Sim.tone) -> SimResult {
        let n = 48
        let w = 2 * Double.pi * tone / rate
        var amps: [Double] = []
        var phases: [Double] = []
        var residual = 0.0, total = 0.0
        var b = 0
        // Least squares for a·cos + c·sin + d over each block, on the absolute sample index.
        var cs = [Double](repeating: 0, count: n), sn = [Double](repeating: 0, count: n)
        while (b + 1) * n <= x.count {
            var m00 = 0.0, m01 = 0.0, m02 = 0.0, m11 = 0.0, m12 = 0.0
            var v0 = 0.0, v1 = 0.0, v2 = 0.0
            for k in 0..<n {
                let t = Double(b * n + k)
                let c = cos(w * t), s = sin(w * t), y = Double(x[b * n + k])
                cs[k] = c
                sn[k] = s
                m00 += c * c; m01 += c * s; m02 += c; m11 += s * s; m12 += s
                v0 += c * y; v1 += s * y; v2 += y
            }
            let s = solve3([[m00, m01, m02], [m01, m11, m12], [m02, m12, Double(n)]], [v0, v1, v2])
            for k in 0..<n {
                let y = s[0] * cs[k] + s[1] * sn[k] + s[2]
                let e = Double(x[b * n + k]) - y
                residual += e * e
                total += y * y
            }
            amps.append((s[0] * s[0] + s[1] * s[1]).squareRoot())
            phases.append(atan2(-s[1], s[0]))
            b += 1
        }
        let reference = amps.sorted()[amps.count / 2]
        let floor = reference * pow(10, -1.0 / 20)
        var events = 0
        var where_: [(block: Int, jump: Double, db: Double)] = []
        var inEvent = false
        for i in 1..<amps.count {
            var jump = phases[i] - phases[i - 1]
            while jump > .pi { jump -= 2 * .pi }
            while jump < -.pi { jump += 2 * .pi }
            let bad = abs(jump) > 0.05 || amps[i] < floor
            if bad, !inEvent {
                events += 1
                where_.append((i, jump, 20 * log10(max(1e-12, amps[i] / reference))))
            }
            inEvent = bad
        }
        var r = SimResult()
        r.discontinuities = events
        r.events = where_
        r.thdnDb = 10 * log10(max(1e-20, residual) / max(1e-20, total))
        (r.clicks, r.gaps, r.worstStepDb) = clicksAndGaps(x, tone: tone, level: reference)
        return r
    }

    /// luch-latency's clicks and gaps (tone.rs, Linux e7fec23d). What is heard as a click is a step: a sample that the
    /// tone's own course does not lead to. A sine of the tone's frequency, whatever its level or phase, has x[n+1] =
    /// 2 cos ω x[n] − x[n−1]; what is left is the step. A fade of 5 ms leaves −59 dB of the tone, one of 1 ms −45 dB,
    /// a phase jumping 0.05 rad at once up to −26 dB, a sample cut at once −18 dB: above −30 dB is a click (those within
    /// 10 ms of each other one). A gap is 1 ms blocks whose RMS is 20 dB or more under the tone's (an underrun's fade,
    /// its silence and the fade back); it is soft when no click is within 5 ms of either edge. `level`: the tone's
    /// amplitude.
    static func clicksAndGaps(_ x: [Float], tone: Double = Sim.tone, level: Double)
        -> (clicks: [Click], gaps: [Gap], worstStepDb: Double) {
        let c = 2 * cos(2 * Double.pi * tone / rate)
        var clicks: [Click] = []
        var worst = 0.0
        var last: Int?
        let near = Int(rate) / 100
        if x.count > 2 {
            for n in 1..<(x.count - 1) {
                let e = abs(Double(x[n + 1]) - c * Double(x[n]) + Double(x[n - 1])) / level
                worst = max(worst, e)
                guard e > 0.03 else { continue }
                if let l = last, n - l < near, !clicks.isEmpty {
                    clicks[clicks.count - 1].db = max(clicks[clicks.count - 1].db, 20 * log10(e))
                } else {
                    clicks.append(Click(at: Double(n) / rate, db: 20 * log10(e)))
                }
                last = n
            }
        }
        var gaps: [Gap] = []
        let block = Int(rate) / 1000
        let quiet = level / 2.0.squareRoot() * 0.1
        var from: Int?
        var b = 0
        while b + block <= x.count {
            var sum = 0.0
            for i in b..<(b + block) { sum += Double(x[i]) * Double(x[i]) }
            let low = (sum / Double(block)).squareRoot() < quiet
            if low, from == nil { from = b }
            if !low, let f = from {
                gaps.append(Gap(at: Double(f) / rate, ms: Double(b - f) * 1000 / rate, soft: true))
                from = nil
            }
            b += block
        }
        for i in gaps.indices {
            let end = gaps[i].at + gaps[i].ms / 1000
            gaps[i].soft = !clicks.contains { abs($0.at - gaps[i].at) < 0.005 || abs($0.at - end) < 0.005 }
        }
        return (clicks, gaps, 20 * log10(max(1e-9, worst)))
    }

    private static func solve3(_ a: [[Double]], _ b: [Double]) -> [Double] {
        func det(_ m: [[Double]]) -> Double {
            m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
                + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
        }
        let d = det(a)
        guard abs(d) > 1e-12 else { return [0, 0, 0] }
        return (0..<3).map { c in
            var m = a
            for r in 0..<3 { m[r][c] = b[r] }
            return det(m) / d
        }
    }
}

// MARK: - receivers

/// The new path: LuchPlayout with Opus or PCM.
final class PlayoutReceiver: SimReceiver {
    let playout: Playout
    let opus: OpusCodec?

    init(_ s: Scenario, config: Playout.Config = Playout.Config()) {
        if s.pcm {
            opus = nil
            playout = Playout(codec: PcmCodec(), config: config)
        } else {
            let o = OpusCodec()
            opus = o
            playout = Playout(codec: o, config: config)
        }
        playout.deviceFrames = s.deviceFrames
    }

    func receive(_ p: Packet, now: Double) {
        if p.config {
            if opus?.configure(head: p.bytes) == true { playout.restart() }
            return
        }
        if let opus, !opus.ready { return }
        for c in p.copies {
            playout.pushCopy(seq: c.seq, pts: c.pts, packet: c.bytes, carrier: p.seq, now: now)
        }
        playout.push(seq: p.seq, pts: p.pts, packet: p.bytes, now: now)
    }

    func render(frames: Int) -> [Float] {
        var out = [Float](repeating: 0, count: frames * 2)
        out.withUnsafeMutableBufferPointer { playout.render(frames: frames, into: $0.baseAddress!) }
        return out
    }

    var queued: Int { playout.delayFrames }

    func tick(now: Double) { playout.tick(now: now) }
}

/// The Mac receiver before (AudioSession at pcm-audio): every packet in arrival order straight onto an
/// AVAudioPlayerNode, a lost one's PLC decoded and thrown away, a new decoder (and pre-skip) at every OpusHead, PCM
/// gaps faded over; the player plays buffers back to back and silence when it has none.
final class LegacyMacReceiver: SimReceiver {
    private var decoder: OpaquePointer?
    private var preSkip = 0
    private var lastSeq: UInt32?
    private var lastPCM: [Float] = []
    private var queue: [Float] = []
    private var read = 0
    private let pcm: Bool

    init(_ s: Scenario) { pcm = s.pcm }

    func receive(_ p: Packet, now: Double) {
        if pcm {
            var samples = PcmFrames.samples(p.bytes)
            if let last = lastSeq, p.seq &- last > 1, !lastPCM.isEmpty {
                queue += PcmFrames.fadeOut(lastPCM)
                samples = PcmFrames.fadeIn(samples)
            }
            lastSeq = p.seq
            lastPCM = samples
            queue += samples
            return
        }
        if p.config {
            if let decoder { opus_decoder_destroy(decoder) }
            var e: Int32 = 0
            decoder = opus_decoder_create(48_000, 2, &e)
            preSkip = Int(p.bytes[10]) | Int(p.bytes[11]) << 8
            return
        }
        guard let decoder else { return }
        var pcm = [Float](repeating: 0, count: 5760 * 2)
        if let last = lastSeq {
            let missing = Int(p.seq &- last &- 1)
            if missing > 0, missing <= 5 {
                for _ in 0..<missing { _ = opus_decode_float(decoder, nil, 0, &pcm, 5760, 0) }
            }
        }
        lastSeq = p.seq
        let n = Int(opus_decode_float(decoder, p.bytes, Int32(p.bytes.count), &pcm, 5760, 0))
        guard n > 0 else { return }
        let start = min(n, preSkip)
        preSkip = 0
        queue += pcm[(start * 2)..<(n * 2)]
    }

    func render(frames: Int) -> [Float] {
        var out = [Float](repeating: 0, count: frames * 2)
        let k = min(frames * 2, queue.count - read)
        for i in 0..<k { out[i] = queue[read + i] }
        read += k
        if read > 1 << 20 {
            queue.removeFirst(read)
            read = 0
        }
        return out
    }

    var queued: Int { (queue.count - read) / 2 }
}

/// The iOS receiver before (OpusSink and PcmSink at pcm-audio): packets in arrival order into a ring cut to its limit
/// without a fade, a new decoder at every OpusHead, zeros when it runs dry, no numbers looked at.
final class LegacyIOSReceiver: SimReceiver {
    private var decoder: OpaquePointer?
    private var preSkip = 0
    private var ring: [Float] = []
    private var readIndex = 0
    private let pcm: Bool
    private var targetMs: Int
    private var lastUnderrunAt = -Double.infinity
    private var now = 0.0

    init(_ s: Scenario) {
        pcm = s.pcm
        targetMs = s.pcm ? 50 : 60
    }

    private var ringLimit: Int { 48_000 * 2 * targetMs / 1000 }

    func receive(_ p: Packet, now: Double) {
        self.now = now
        if pcm {
            ring += PcmFrames.samples(p.bytes)
            if ring.count - readIndex > ringLimit {
                underrun()
                readIndex = max(0, ring.count - ringLimit)
            } else if now - lastUnderrunAt > 5, targetMs > 50 {
                targetMs = max(50, targetMs - 10)
                lastUnderrunAt = now
            }
            return
        }
        if p.config {
            if let decoder { opus_decoder_destroy(decoder) }
            var e: Int32 = 0
            decoder = opus_decoder_create(48_000, 2, &e)
            preSkip = Int(p.bytes[10]) | Int(p.bytes[11]) << 8
            return
        }
        guard let decoder else { return }
        var out = [Float](repeating: 0, count: 5760 * 2)
        let n = Int(opus_decode_float(decoder, p.bytes, Int32(p.bytes.count), &out, 5760, 0))
        guard n > 0 else { return }
        let start = min(n, preSkip)
        preSkip = 0
        ring += out[(start * 2)..<(n * 2)]
        if ring.count - readIndex > ringLimit { readIndex = max(0, ring.count - ringLimit) }
    }

    private func underrun() {
        lastUnderrunAt = now
        if targetMs < 200 { targetMs = min(200, targetMs + 20) }
    }

    func render(frames: Int) -> [Float] {
        var out = [Float](repeating: 0, count: frames * 2)
        var missing = false
        for f in 0..<frames {
            if readIndex + 1 < ring.count {
                out[2 * f] = ring[readIndex]
                out[2 * f + 1] = ring[readIndex + 1]
                readIndex += 2
            } else {
                missing = true
            }
        }
        if readIndex > 8192 {
            ring.removeFirst(readIndex)
            readIndex = 0
        }
        if missing, pcm { underrun() }
        return out
    }

    var queued: Int { (ring.count - readIndex) / 2 }
}
