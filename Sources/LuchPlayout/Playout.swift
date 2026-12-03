// The receiver's sound between the network and the audio device (luch-android sync/AudioPlayout.java is the model):
//
// - The network thread puts packets in order, decodes them and writes the sound into a lock-free ring; the audio thread
//   only copies out of it. Nothing on the audio thread locks, allocates or waits.
// - The ring holds a target taken from arrival: the 95th percentile of how late packets came over the last two seconds
//   (packets that come together counted once, as late as the first of them: JitterWindow), plus one and a half device
//   cycles and a millisecond (the device takes a whole cycle at once). A higher target is reached at once (concealed sound put in); a lower one
//   only by playing at most 0.1 % fast, which is also how the sender's clock is followed against the DAC's. The rate
//   is spread over every sample (Resampler), never a whole frame at once.
// - A packet is waited for until the ring is about to run dry without it (it may only be late, or overtaken), then
//   concealed: Opus's PLC, or a repeated period of PCM. When it comes after all it is dropped, its place played.
// - A copy of a frame in a later packet (PROTOCOL.md 4, redundancy) goes in the frame's place when the frame is not
//   here, before it is concealed. While losses come, the target also covers the wait for those copies.
// - A packet that came too late is held for a minute: the target covers its lateness (up to 5 ms past the quantile).
//   So is a stall of the network (nothing for a while, then all of it at once), up to 250 ms: the next ones like it
//   play through, and the burst after the first one is played after what concealed it rather than dropped.
// - Far too much in the ring is skipped at once, crossfaded over 3 ms on the audio thread.
// - An empty ring ramps to silence from the last sample instead of stopping on it, and the sound fades back in.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os

public final class Playout: @unchecked Sendable {
    public struct Config: Sendable {
        public var rate = 48_000
        public var channels = 2
        /// The quantile of lateness the ring is to cover.
        public var quantile = 0.95
        /// How far back lateness is looked at.
        public var windowSeconds = 2.0
        /// Kept in the ring on top of the quantile and the device's cycles. What is measured is the ring as a
        /// packet comes, anywhere in the device's cycle: its lowest is half a cycle under that, and concealment
        /// keeps half a tick for itself; of these 2 ms, 1.5 are left for a packet later than the quantile. (With 1
        /// ms, half a millisecond was: a sound check concealed packets 1 ms late.)
        public var safetySeconds = 0.002
        public var maxTargetSeconds = 0.3
        /// Beyond the target by this much the ring is skipped down to it at once.
        public var hardSeconds = 0.04
        /// Below the target by this much (past a device cycle) sound is put in at once.
        public var growSeconds = 0.0025
        /// The fastest the sound is played fast or slow: 0.1 %.
        public var maxRate = 0.001
        /// The most two clocks are taken to differ by: 400 ppm (crystals are within ±100 ppm, each).
        public var maxDrift = 0.0004
        public var kp = 0.3
        public var ki = 0.02
        public var fadeSeconds = 0.003
        /// How often the network thread looks in without a packet (`tick`): shorter than a device cycle, so that a
        /// packet concealed when the ring holds less than one cycle is in before the device asks.
        public var tickSeconds = 0.001
        /// Concealed in a row at most: past this the sender has stopped, and the sound fades out instead.
        public var maxConcealSeconds = 0.2
        /// For this long after a gap in the numbers the target also covers the wait for a copy of a lost frame.
        public var copyWaitSeconds = 30.0
        /// A packet that came too late (it was concealed) is covered by the target for this long, as by the Windows
        /// and Android receivers: what was late once comes again (a sender's timer, its card's periods), and past the
        /// quantile it would be concealed every time. Then it falls by `holdFall` seconds a second. Only up to
        /// `holdMax` past the quantile: a long tail is concealment's, not a delay kept for a minute.
        public var holdSeconds = 60.0
        public var holdFall = 0.001
        public var holdMax = 0.005
        /// A stall of the network (nothing for a while, then a burst of all that was held back) is covered as long, up
        /// to this. Over 15 minutes of a Mac's Wi-Fi, stalls were 40 to 80 ms most of the time, one in ten 150 ms or
        /// more, one in a hundred 250 ms or more (up to 420): those are rare enough to conceal, rather than to wait
        /// that long for a minute.
        public var stallMax = 0.25
        public init() {}
    }

    /// The numbers for the receiver's stats.
    public struct Stats: Sendable, Equatable {
        public var underruns = 0
        public var starvedFrames = 0
        public var overflowDropped = 0
        public var plc = 0
        public var late = 0
        public var dropped = 0
        public var repeated = 0
        public var resyncs = 0
        public var packets = 0
        /// Frames played from a copy in a later packet.
        public var repaired = 0
        /// Arrival to the ear, ms: median and 99th percentile of the packets of the last two seconds.
        public var audioMsP50 = 0.0
        public var audioMsP99 = 0.0
        public var targetMs = 0.0
        /// How much faster than its nominal rate the sound is played now, ppm: the sender's clock followed against
        /// the device's, plus the regulator's pull towards the target.
        public var ratePpm = 0.0

        public init() {}

        /// As the receiver's `stats` message carries it (`audio`).
        public var json: [String: Any] {
            ["underruns": underruns, "overflow_dropped": overflowDropped, "plc": plc, "late": late,
             "dropped": dropped, "repeated": repeated, "resyncs": resyncs, "repaired": repaired,
             "audio_ms_p50": (audioMsP50 * 10).rounded() / 10, "audio_ms_p99": (audioMsP99 * 10).rounded() / 10,
             "target_ms": (targetMs * 10).rounded() / 10, "rate_ppm": (ratePpm * 10).rounded() / 10]
        }
    }

    public let config: Config
    public let ring: AudioRing
    private let codec: PlayoutCodec
    private let fadeFrames: Int

    /// The device's cycle in frames: the sink says once it knows.
    public var deviceFrames: Int {
        get { Int(shared.load(S.deviceFrames)) }
        set { shared.store(S.deviceFrames, Int64(max(1, newValue))) }
    }
    /// The output's own latency past the ring, seconds: in `audio_ms`.
    public var outputLatency: Double {
        get { Double(shared.load(S.outputLatencyUs)) / 1e6 }
        set { shared.store(S.outputLatencyUs, Int64(newValue * 1e6)) }
    }
    /// What the ring is aiming at now, seconds.
    public var target: Double { Double(shared.load(S.targetUs)) / 1e6 }
    /// Each decision of the network thread, one line each, for a sound check's per-packet trace: set before the first
    /// packet; nil (always, outside a sound check) costs nothing.
    public var trace: ((String) -> Void)?

    // MARK: shared, lock-free

    private enum S {
        static let underruns = 0, starvedFrames = 1, overflowDropped = 2, plc = 3, late = 4, dropped = 5
        static let repeated = 6, resyncs = 7, packets = 8, skipRequest = 9, starved = 10, deviceFrames = 11
        static let outputLatencyUs = 12, targetUs = 13, repaired = 14, ratePpb = 15, count = 16
    }
    private let shared = AtomicCounters(count: S.count)
    /// Arrival-to-ear samples, for the stats: the network thread writes, the stats thread reads.
    private let latencyLock = OSAllocatedUnfairLock()
    private var latencies = [Double](repeating: 0, count: 512)
    private var latencyTimes = [Double](repeating: 0, count: 512)
    private var latencyCount = 0

    // MARK: network thread

    private struct Waiting {
        let packet: [UInt8]
        let arrival: Double
        let media: Double
    }
    private let jitter: JitterWindow
    private let resampler: Resampler
    /// The number of the packet to play next, and its pts (seconds on the sender's clock).
    private var nextSeq: UInt32?
    private var nextMedia: Double?
    private var waiting: [UInt32: Waiting] = [:]
    private var lastPts: UInt32?
    private var ptsUs: Int64 = 0
    private var lastOffset: Double?
    private var frameFrames: Int
    private var concealRun = 0
    private var decoded: [Float]
    private var resampled: [Float] = []
    private var base: Double?
    private var integral = 0.0
    private var step = 1.0
    private var lastNow: Double?
    private var fadeIn = 0
    private var started = false
    /// The highest number seen, and when a packet last came past a gap: while losses come, the target waits for
    /// copies `copyBack` seconds behind their frame.
    private var highest: UInt32?
    private var lastGap = -Double.infinity
    private var copyBack = 0.0
    /// Packets that came at once (copies aside): when the last of them came, how many, how much sound they brought;
    /// how long nothing came before them, and how much sound the arrival before brought.
    private struct Arrival {
        var at: Double
        var packets: Int
        var sound: Double
        var quiet: Double
        var covered: Double
    }
    private var arrival: Arrival?
    /// The lateness held, of packets that came too late and of stalls, over the last `holdSeconds`: (when, seconds),
    /// each one less than the one before it (one no more than a later one's is of no more use). The held lateness
    /// is the first, and falls from what it was by `holdFall` a second at most.
    private var holds: [(at: Double, lateness: Double)] = []
    private var held = 0.0
    private var heldAt = -Double.infinity
    /// Frames lately put in from a copy, by number modulo the slots: the frame itself coming after all is no repair.
    private var copied = [UInt32?](repeating: nil, count: 64)

    // MARK: audio thread

    private let scratch: UnsafeMutablePointer<Float>
    private let ahead: UnsafeMutablePointer<Float>
    private static let maxRender = 4096
    private var renderFadeIn = 0
    /// The last sample played, per channel, and how far the ramp down from it has gone (fadeFrames: done).
    private let last: UnsafeMutablePointer<Float>
    private var ramp = 0
    private var playing = false

    public init(codec: PlayoutCodec, config: Config = Config()) {
        self.codec = codec
        self.config = config
        ring = AudioRing(channels: config.channels, minimumFrames: config.rate)
        fadeFrames = max(1, Int(Double(config.rate) * config.fadeSeconds))
        ramp = fadeFrames
        jitter = JitterWindow(seconds: config.windowSeconds)
        resampler = Resampler(channels: config.channels)
        frameFrames = config.rate / 200
        decoded = [Float](repeating: 0, count: 5760 * config.channels)
        resampled.reserveCapacity(8192 * config.channels)
        scratch = .allocate(capacity: Self.maxRender * config.channels)
        ahead = .allocate(capacity: Self.maxRender * config.channels)
        last = .allocate(capacity: config.channels)
        last.initialize(repeating: 0, count: config.channels)
        shared.store(S.deviceFrames, Int64(config.rate / 200))
    }

    deinit {
        scratch.deallocate()
        ahead.deallocate()
        last.deallocate()
    }

    private var rate: Double { Double(config.rate) }
    private var frameSeconds: Double { Double(frameFrames) / rate }
    /// Seconds of sound in the ring and in the resampler.
    private var level: Double { Double(ring.available + resampler.held) / rate }

    /// The stream starts over (a new decoder, a new timeline): numbers and pts are forgotten, the sound plays on.
    public func restart() {
        nextSeq = nil
        nextMedia = nil
        waiting.removeAll()
        lastPts = nil
        lastOffset = nil
        jitter.reset()
        highest = nil
        arrival = nil
        holds.removeAll()
        held = 0
        for i in copied.indices { copied[i] = nil }
    }

    /// Nothing has come for longer than concealment goes on: the sound fades out, and whatever comes next starts it
    /// again. The stream is the same: what was learnt of its network is kept (that may have been a long stall).
    private func lose() {
        nextSeq = nil
        nextMedia = nil
        waiting.removeAll()
        for i in copied.indices { copied[i] = nil }
    }

    /// One packet off the network. `pts` is the header's (µs on the sender's clock, nil to count by numbers); `now`
    /// local seconds, monotonic.
    public func push(seq: UInt32, pts: UInt32?, packet: [UInt8], now: Double) {
        shared.add(S.packets)
        let media = mediaTime(pts: pts, seq: seq)
        let offset = now - media
        if let lastOffset, abs(offset - lastOffset) > 1 {
            // A second off: the sender's clock was set anew, not a network. Measured from here.
            jitter.reset()
            holds.removeAll()
            held = 0
        }
        lastOffset = offset
        jitter.add(at: now, offset: offset)
        let lateBy = max(0, offset - jitter.minimum)
        let device = Double(deviceFrames) / rate
        let len = frameSeconds
        if let a = arrival, now - a.at < JitterWindow.together {
            arrival = Arrival(at: now, packets: a.packets + 1, sound: a.sound + len, quiet: a.quiet, covered: a.covered)
        } else {
            arrival = Arrival(at: now, packets: 1, sound: len, quiet: arrival.map { now - $0.at } ?? 0,
                              covered: arrival?.sound ?? 0)
        }
        if let h = highest {
            let ahead = Int32(bitPattern: seq &- h)
            if ahead > 1, ahead <= 64 { lastGap = now }
            if ahead > 0 { highest = seq }
        } else {
            highest = seq
        }
        let quantile = jitter.lateness(quantile: config.quantile)
        let slot = Int(seq % UInt32(copied.count))
        let tooLate: Bool
        if let n = nextSeq, case let behind = Int32(bitPattern: seq &- n), behind < 0, behind >= -64,
           copied[slot] != seq {
            // Too late: its turn went by, it was concealed. Its lateness is held, and covered from this packet on.
            hold(min(lateBy, quantile + config.holdMax), now: now)
            tooLate = true
        } else {
            tooLate = false
        }
        // A stall: a Wi-Fi link that stops sending for a while, then sends all it kept at once. Its packets come
        // after their time was concealed (or after the sound ran dry), and a stall comes again, as long or less: its
        // length is held as a late packet's lateness is, and the stalls after it are played through. It lasted no
        // longer than the quiet before the burst, nor than the burst's lateness and a packet (the first one held up
        // may have been sent up to a packet after it began). It is a stall when several packets come together after
        // nothing came for longer than the sound the arrival before brought, a late packet's hold and a packet: a
        // shorter one cannot be told from a packet late on its own, which the next follows closely.
        var stall = false
        if let a = arrival, a.packets == 2, a.quiet - a.covered > quantile + config.holdMax + len {
            stall = true
            let length = min(jitter.lastLateness + len, a.quiet, config.stallMax)
            hold(length, now: now)
            trace?(String(format: "stall %.4f quiet %.2f held %.2f", now, a.quiet * 1000, length * 1000))
        }
        let copies = now - lastGap < config.copyWaitSeconds ? copyBack : 0
        let late = max(quantile, heldLateness(now: now))
        let target = min(config.maxTargetSeconds, late + 1.5 * device + config.safetySeconds + copies)
        shared.store(S.targetUs, Int64(target * 1e6))
        if let trace {
            trace(String(format: "p %u %.4f pts %u late %.2f level %.2f next %d target %.2f copies %.1f", seq, now,
                         pts ?? 0, lateBy * 1000, level * 1000,
                         nextSeq.map { Int(Int32(bitPattern: seq &- $0)) } ?? 0, target * 1000, copies * 1000))
        }

        // What the ring would hold now for this packet had it and those before it come on time: the ones before it
        // that are still on their way count as if here (they are late, which is lateness, not a short ring).
        var gap: Double {
            guard let n = nextSeq else { return 0 }
            let ahead = Int32(bitPattern: seq &- n)
            return abs(ahead) > 64 ? 0 : Double(ahead) * frameSeconds
        }
        if stall, tooLate {
            // The burst after a stall whose time was concealed: the target now wants that much more in the ring, and
            // the burst is it. It is played from this packet on, after the concealment, instead of dropped as late.
            waiting = waiting.filter { Int32(bitPattern: $0.key &- seq) > 0 }
            nextSeq = seq
            nextMedia = media
            base = nil
            trace?(String(format: "replay %u %.4f", seq, now))
        }
        var measured = level + gap + lateBy
        // Read every time: a device that ran dry before the first packet must not start the sound a second time.
        let starved = shared.exchange(S.starved, 0) != 0
        if !started || starved {
            // Nothing is playing: silence up to the target, and the sound fades in after it.
            started = true
            if target > measured { putSilence(frames: Int((target - measured) * rate)) }
            trace?(String(format: "start %.4f silence %.2f", now, max(0, target - measured) * 1000))
            fadeIn = fadeFrames
            base = nil
            measured = level + gap + lateBy
        } else if target - measured > device + config.growSeconds {
            // The network got worse: more in the ring at once, made up the way a loss is. (A reading up to a device
            // cycle low is only the moment: the device has just taken its cycle.)
            let frames = Int(((target - measured) * rate / 120).rounded(.up)) * 120
            put(frames: codec.conceal(frames: frames, into: &decoded))
            trace?(String(format: "grow %.4f %.2f", now, Double(frames) / rate * 1000))
            measured = level + gap + lateBy
            if let b = base { base = b + Double(frames) / rate }
        }
        if copied[slot] == seq {
            // Its copy came first: not lost after all, and nothing to play twice.
            copied[slot] = nil
            shared.add(S.repaired, -1)
        } else {
            accept(seq: seq, media: media, packet: packet, now: now)
        }
        concealDue(now: now)
        regulate(measured: measured, target: target, now: now)
    }

    /// A copy of frame `seq` that came in packet `carrier` (PROTOCOL.md 4, redundancy): it goes in the frame's place
    /// when the frame is not here and its turn has not gone by. Call before `push` of the packet that carried it.
    public func pushCopy(seq: UInt32, pts: UInt32?, packet: [UInt8], carrier: UInt32, now: Double) {
        // Copies are of the eight frames before their packet at most (AudioRed.maxBack).
        let back = Int32(bitPattern: carrier &- seq)
        guard started, back > 0, back <= 8 else { return }
        copyBack = max(copyBack, Double(back) * frameSeconds)
        guard let n = nextSeq else { return }
        let ahead = Int32(bitPattern: seq &- n)
        guard ahead >= 0, ahead <= 64, waiting[seq] == nil else { return }
        waiting[seq] = Waiting(packet: packet, arrival: now, media: mediaTime(pts: pts, seq: seq))
        copied[Int(seq % UInt32(copied.count))] = seq
        trace?(String(format: "copy %u %.4f", seq, now))
        shared.add(S.repaired)
        drain(now: now)
    }

    /// The network thread looks in between packets (every `tickSeconds`): a packet that is due and not here is
    /// concealed before the device runs dry.
    public func tick(now: Double) {
        concealDue(now: now)
    }

    /// Holds `lateness` from `now` on, for `holdSeconds`.
    private func hold(_ lateness: Double, now: Double) {
        while let last = holds.last, last.lateness <= lateness { holds.removeLast() }
        holds.append((now, lateness))
    }

    /// The held lateness now: the most of the last `holdSeconds`, falling from what it was by `holdFall` a second
    /// at most.
    private func heldLateness(now: Double) -> Double {
        while let first = holds.first, now - first.at > config.holdSeconds { holds.removeFirst() }
        held = max(holds.first?.lateness ?? 0, held - config.holdFall * max(0, now - heldAt))
        heldAt = now
        return held
    }

    private func mediaTime(pts: UInt32?, seq: UInt32) -> Double {
        guard let pts else { return Double(seq) * frameSeconds }
        if let lastPts { ptsUs += Int64(Int32(bitPattern: pts &- lastPts)) } else { ptsUs = Int64(pts) }
        lastPts = pts
        return Double(ptsUs) / 1e6
    }

    /// Puts the packet in the stream's order: played when its turn comes, kept while one before it is missing,
    /// dropped when its turn has gone by.
    private func accept(seq: UInt32, media: Double, packet: [UInt8], now: Double) {
        if let expected = nextSeq {
            let ahead = Int32(bitPattern: seq &- expected)
            let current = nextMedia.map { media >= $0 - frameSeconds / 2 } ?? false
            if ahead < 0, !current {
                trace?(String(format: "late %u %.4f", seq, now))
                shared.add(S.late)
                return
            }
            if ahead < 0 || ahead > 64 {
                // The sender started over or stopped for a while (its pts is current, its number is not), or a long
                // outage: nothing to wait for.
                waiting.removeAll()
                nextSeq = seq
            }
        } else {
            nextSeq = seq
        }
        waiting[seq] = Waiting(packet: packet, arrival: now, media: media)
        drain(now: now)
    }

    /// Plays the waiting packets whose turn it is.
    private func drain(now: Double) {
        while let n = nextSeq, let w = waiting.removeValue(forKey: n) {
            let frames = play(w.packet)
            noteLatency(level - Double(frames) / rate + (now - w.arrival) + outputLatency, at: w.arrival)
            nextSeq = nextSeq.map { $0 &+ 1 }
            nextMedia = w.media + frameSeconds
            concealRun = 0
        }
    }

    /// The next packet is concealed when the device's next cycle would run the ring dry without it.
    private func concealDue(now: Double) {
        guard started, nextSeq != nil else { return }
        let due = Double(deviceFrames) / rate + config.tickSeconds / 2
        while level < due {
            guard Double(concealRun) / rate < config.maxConcealSeconds else {
                // The sender has stopped, or a long stall: let the sound fade out, and start again from whatever comes.
                lose()
                return
            }
            let n = codec.conceal(frames: frameFrames, into: &decoded)
            trace?(String(format: "plc %u %.4f level %.2f", nextSeq ?? 0, now, level * 1000))
            shared.add(S.plc)
            put(frames: n)
            concealRun += n
            nextSeq = nextSeq.map { $0 &+ 1 }
            nextMedia = nextMedia.map { $0 + frameSeconds }
            drain(now: now)
        }
    }

    /// Decodes and writes one packet; its frames.
    @discardableResult
    private func play(_ packet: [UInt8]) -> Int {
        let n = codec.decode(packet, into: &decoded)
        guard n > 0 else { return 0 }
        frameFrames = n
        put(frames: n)
        return n
    }

    private func putSilence(frames: Int) {
        guard frames > 0 else { return }
        if decoded.count < frames * config.channels { decoded = [Float](repeating: 0, count: frames * config.channels) }
        for i in 0..<(frames * config.channels) { decoded[i] = 0 }
        put(frames: frames)
    }

    /// `decoded`'s first `frames` frames through the regulator into the ring.
    private func put(frames: Int) {
        guard frames > 0 else { return }
        if fadeIn > 0 {
            for f in 0..<min(frames, fadeIn) {
                let g = Float(fadeFrames - fadeIn + f + 1) / Float(fadeFrames + 1)
                for c in 0..<config.channels { decoded[f * config.channels + c] *= g }
            }
            fadeIn = max(0, fadeIn - frames)
        }
        resampled.removeAll(keepingCapacity: true)
        decoded.withUnsafeBufferPointer { resampler.process($0.baseAddress!, frames: frames, step: step, into: &resampled) }
        shared.store(S.dropped, Int64(resampler.dropped))
        shared.store(S.repeated, Int64(resampler.repeated))
        let out = resampled.count / config.channels
        let took = resampled.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: out) }
        if took < out { shared.add(S.overflowDropped, Int64(out - took)) }
    }

    /// The PI regulator on what the ring holds for an on-time packet (seconds, smoothed here) against the target.
    private func regulate(measured: Double, target: Double, now: Double) {
        let dt = lastNow.map { min(0.1, max(0, now - $0)) } ?? 0
        lastNow = now
        let smoothed = base.map { $0 + (measured - $0) * (1 - exp(-dt / 0.3)) } ?? measured
        base = smoothed
        let error = smoothed - target
        if error > config.hardSeconds, shared.load(S.skipRequest) == 0 {
            // Far too much (a burst after a stall): down to the target at once, crossfaded on the audio thread.
            shared.store(S.skipRequest, Int64(error * rate))
            trace?(String(format: "skip %.4f %.2f", now, error * 1000))
            base = target
            integral = 0
            return
        }
        // The integral carries the clocks' drift, which is a few hundred ppm at most: held to that, it cannot wind up
        // on a while of too much or too little and then take half a minute to unwind.
        let drift = config.maxDrift / config.ki
        integral = max(-drift, min(drift, integral + error * dt))
        let p = abs(error) < 0.0002 ? 0 : config.kp * error
        step = 1 + max(-config.maxRate, min(config.maxRate, p + config.ki * integral))
        shared.store(S.ratePpb, Int64(((step - 1) * 1e9).rounded()))
    }

    private func noteLatency(_ seconds: Double, at time: Double) {
        latencyLock.withLock {
            let i = latencyCount % latencies.count
            latencies[i] = seconds * 1000
            latencyTimes[i] = time
            latencyCount += 1
        }
    }

    // MARK: audio thread

    /// Fills `frames` interleaved frames. Real-time safe: no locks, no allocation.
    public func render(frames: Int, into out: UnsafeMutablePointer<Float>) {
        var done = 0
        while done < frames {
            let n = min(Self.maxRender, frames - done)
            renderChunk(n)
            (out + done * config.channels).update(from: scratch, count: n * config.channels)
            done += n
        }
    }

    /// Fills deinterleaved buffers (what AVAudioSourceNode hands out); `right` nil for one channel.
    public func render(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>?) {
        var done = 0
        let ch = config.channels
        while done < frames {
            let n = min(Self.maxRender, frames - done)
            renderChunk(n)
            for f in 0..<n {
                left[done + f] = scratch[f * ch]
                right?[done + f] = scratch[f * ch + min(1, ch - 1)]
            }
            done += n
        }
    }

    private func renderChunk(_ n: Int) {
        let ch = config.channels
        let available = ring.available
        let skip = Int(shared.exchange(S.skipRequest, 0))
        if skip > 0, available >= skip + n {
            // Crossfade from where the sound is to where it should be.
            let fade = min(fadeFrames, n)
            ring.peek(offset: 0, into: ahead, frames: fade)
            ring.peek(offset: skip, into: scratch, frames: n)
            for f in 0..<fade {
                let g = Float(f + 1) / Float(fade + 1)
                for c in 0..<ch { scratch[f * ch + c] = ahead[f * ch + c] * (1 - g) + scratch[f * ch + c] * g }
            }
            ring.advance(skip + n)
            shared.add(S.overflowDropped, Int64(skip))
            shared.add(S.resyncs)
            finish(n)
            return
        }
        let k = min(available, n)
        ring.peek(offset: 0, into: scratch, frames: k)
        ring.advance(k)
        if k > 0 {
            if renderFadeIn > 0 {
                let m = min(k, renderFadeIn)
                for f in 0..<m {
                    let g = Float(fadeFrames - renderFadeIn + f + 1) / Float(fadeFrames + 1)
                    for c in 0..<ch { scratch[f * ch + c] *= g }
                }
                renderFadeIn -= m
            }
            for c in 0..<ch { last[c] = scratch[(k - 1) * ch + c] }
            ramp = 0
        }
        if k < n {
            // Nothing more to play: from the last sample down to silence over 3 ms (across cycles), not a step.
            for f in k..<n {
                ramp = min(fadeFrames, ramp + 1)
                let g = Float(fadeFrames - ramp) / Float(fadeFrames)
                for c in 0..<ch { scratch[f * ch + c] = last[c] * g }
            }
            if playing {
                shared.add(S.underruns)
                playing = false
            }
            shared.add(S.starvedFrames, Int64(n - k))
            shared.store(S.starved, 1)
            renderFadeIn = fadeFrames
        } else {
            playing = true
        }
    }

    private func finish(_ n: Int) {
        for c in 0..<config.channels { last[c] = scratch[(n - 1) * config.channels + c] }
        ramp = 0
        playing = true
    }

    // MARK: any thread

    public func stats() -> Stats {
        var s = Stats()
        s.underruns = Int(shared.load(S.underruns))
        s.starvedFrames = Int(shared.load(S.starvedFrames))
        s.overflowDropped = Int(shared.load(S.overflowDropped))
        s.plc = Int(shared.load(S.plc))
        s.late = Int(shared.load(S.late))
        s.dropped = Int(shared.load(S.dropped))
        s.repeated = Int(shared.load(S.repeated))
        s.resyncs = Int(shared.load(S.resyncs))
        s.packets = Int(shared.load(S.packets))
        s.repaired = Int(shared.load(S.repaired))
        s.targetMs = target * 1000
        s.ratePpm = Double(shared.load(S.ratePpb)) / 1000
        let recent = latencyLock.withLock { () -> [Double] in
            let n = min(latencyCount, latencies.count)
            guard n > 0 else { return [] }
            let since = latencyTimes[(latencyCount - 1) % latencies.count] - config.windowSeconds
            return (0..<n).compactMap { latencyTimes[$0] >= since ? latencies[$0] : nil }
        }.sorted()
        if !recent.isEmpty {
            s.audioMsP50 = recent[recent.count / 2]
            s.audioMsP99 = recent[min(recent.count - 1, Int(Double(recent.count - 1) * 0.99 + 0.5))]
        }
        return s
    }
}
