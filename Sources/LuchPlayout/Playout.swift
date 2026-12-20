// The receiver's sound between the network and the audio device: the same algorithm as luch-recv's playout.rs (and
// the web receiver's, the Android receiver's group playout), see docs/audio.md.
//
// - The network thread keeps the packets in order and decodes each when its turn comes (when the ring holds less than a
//   device cycle and `leadSeconds` without it, as luch-recv decodes when the card pulls), writing the sound into a
//   lock-free ring; the audio thread only copies out of it. Nothing on the audio thread locks, allocates or waits. So
//   the jitter buffer is packets, not sound: what the regulator leaves out or skips is still to be decoded.
// - **How long to wait.** Each packet's lag behind its pts is measured against the floor, the lag of the fastest packets
//   (JitterWindow). The target covers the larger of the 95th percentile of that lateness over the last 2 s and, as
//   WebRTC's NetEq keeps it, the 95th percentile of the latest arrival of each half second over the last 30 s; never
//   more than 30 ms (`maxWaitSeconds`). Then one and a half device cycles (the device takes a whole cycle at once), 2
//   ms, and the 2 ms of sound kept back for a splice. It grows at once and shrinks by at most 1 % of the time passed.
//   The minute-long holds of late packets and of stalls are gone: on a Mac's Wi-Fi they kept 250 to 300 ms of delay.
// - **Keeping to it.** As each packet is decoded its own wait (when its first sample is heard, less its pts and the
//   floor) is compared with the target. A PI regulator turns the error into a rate, at most 0.1 % fast or slow,
//   spread over every sample (Resampler). Later than the target by a whole period of the sound and a millisecond, one
//   period (10 to 15 ms) is left out, cross-faded, at most every 100 ms (every 30 ms beyond 50 ms late): NetEq's
//   "accelerate". Beyond 120 ms it skips at once, cross-faded; too soon by 20 ms, it fades out and waits in silence.
// - **A packet not there in time.** With nothing at all here (a stall, or a loss with nothing after it yet), the sound
//   is stretched a whole period at a time from the sound before it (NetEq's "expand"), and what comes is played, not
//   dropped: what that added is caught up by leaving periods out. With packets after it here, it is concealed for its
//   own length and skipped, and the decoder is told (PlayoutCodec.lost). The concealment repeats a stretch 10 to 15 ms
//   back that matches the last 5 ms, at full level for 30 ms, then fading out by 90 ms, when the sound stops (an
//   underrun) to start again at the target. Within 40 ms of a start (or one packet, if longer) a stall fades out
//   instead: the history is then the decoder's first milliseconds and the fade in, no period to go on from.
// - **No step.** The gain moves by 1/240 a sample at most: every start, stop, skip and concealment's fade takes 5 ms
//   or more, every jump is a cross-fade from the sound's continuation. The last 2 ms written are kept back from the ring
//   (`pending`), so that a continuation's start can be blended in over them.
// - **Copies.** A copy of a frame in a later packet (PROTOCOL.md 4, redundancy) goes in the frame's place when the
//   frame is not here, before it is concealed. While losses come (a copy that came before its frame, in the last 30
//   s), the target also covers the wait for the nearest copy, and a lost frame whose nearest copy's packet has not
//   come (nor any after it) is waited for, stretched, as when nothing is here: the target grows at once but the sound
//   follows it slowly, and meanwhile the copy came a few ms after the frame was concealed and was thrown away.
// - An empty ring (the network thread late) ramps to silence from the last sample instead of stopping on it, and the
//   sound fades back in.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os

public final class Playout: @unchecked Sendable {
    public struct Config: Sendable {
        public var rate = 48_000
        public var frameMs = 5
        public var channels = 2
        /// The quantile of lateness the ring is to cover.
        public var quantile = 0.95
        /// How far back lateness is looked at.
        public var windowSeconds = 2.0
        /// The longer memory: the latest arrival of each slot, the last `slots` of them (30 s). A Wi-Fi link that
        /// stalls for 40 to 80 ms every second or so has a stall in most slots, so the target covers them; one late
        /// packet or one long stall a minute is in too few, so it is concealed instead of kept as a delay.
        public var slotSeconds = 0.5
        public var slots = 60
        /// The network's part of the wait is never more than this: what a longer stall leaves is stretched over, then
        /// caught up. ITU-R BT.1359 allows sound up to about 100 ms behind the picture before it is noticed.
        public var maxWaitSeconds = 0.03
        /// Kept in the ring on top of the quantile and the device's cycles. What is measured is the ring as a
        /// packet comes, anywhere in the device's cycle: its lowest is half a cycle under that, and concealment
        /// keeps half a tick for itself; of these 2 ms, 1.5 are left for a packet later than the quantile.
        public var safetySeconds = 0.002
        /// How fast the target falls, a share of the time passed (1 %: 10 ms a second).
        public var shrink = 0.01
        /// While stopped the target also waits this share of the quantile more: the start's quantile is of a few
        /// arrivals, and the seconds after often lie higher. Shed as the target falls.
        public var startShare = 0.1
        /// Later than this, the sound skips at once (cross-faded); sooner by `hardEarlySeconds`, it fades out and
        /// waits in silence.
        public var hardLateSeconds = 0.12
        public var hardEarlySeconds = 0.02
        /// At most one period left out this often, while the sound is late by less than `fastLateSeconds`; beyond,
        /// every `accelFastSeconds`.
        public var accelEverySeconds = 0.1
        public var accelFastSeconds = 0.03
        public var fastLateSeconds = 0.05
        /// The fastest the sound is played fast or slow: 0.1 %.
        public var maxRate = 0.001
        /// The most two clocks are taken to differ by: 400 ppm (crystals are within ±100 ppm, each).
        public var maxDrift = 0.0004
        public var kp = 0.3
        public var ki = 0.02
        /// The audio thread's ramp when the ring runs dry, and its fade back in.
        public var fadeSeconds = 0.005
        /// How often the network thread looks in without a packet (`tick`): shorter than a device cycle, so that a
        /// packet concealed when the ring holds less than one cycle is in before the device asks.
        public var tickSeconds = 0.001
        /// A packet here is decoded once the ring holds less than a device cycle and this: the sound ready ahead of
        /// the device, should the network thread be late to look in. (One that is not here is waited for, or
        /// concealed, only when the ring holds less than the cycle and half a tick.)
        public var leadSeconds = 0.005
        /// For this long after a loss (a copy that came before its frame) the target also covers the wait for a copy.
        public var copyWaitSeconds = 30.0
        public init() {}
    }

    /// The numbers for the receiver's stats.
    public struct Stats: Sendable, Equatable {
        /// Times the sound ran dry and faded out.
        public var underruns = 0
        public var starvedFrames = 0
        /// Packets left out: skipped to catch up, or waited too long at a start.
        public var overflowDropped = 0
        /// Packets concealed: lost, later than the target allowed, or waited for (`stretched`).
        public var plc = 0
        /// Of `plc`, periods stretched while nothing at all was here: the packet awaited was played after them.
        public var stretched = 0
        /// Packets that came after their turn.
        public var late = 0
        /// Samples dropped and repeated by the regulator.
        public var dropped = 0
        public var repeated = 0
        /// Jumps of more than 20 ms (skips and silences, with fades).
        public var resyncs = 0
        /// Periods of the sound left out to catch up (each 10 to 15 ms, cross-faded).
        public var accelerated = 0
        public var packets = 0
        /// Frames played from a copy in a later packet.
        public var repaired = 0
        /// Arrival to the ear, ms: median and 99th percentile of the packets of the last two seconds.
        public var audioMsP50 = 0.0
        public var audioMsP99 = 0.0
        public var targetMs = 0.0
        /// The network's part of the target (the larger of the two quantiles, before the cap), ms.
        public var jitterMs = 0.0
        /// How much faster than its nominal rate the sound is played now, ppm: the sender's clock followed against
        /// the device's, plus the regulator's pull towards the target.
        public var ratePpm = 0.0

        public init() {}

        /// As the receiver's `stats` message carries it (`audio`).
        public var json: [String: Any] {
            ["underruns": underruns, "overflow_dropped": overflowDropped, "plc": plc, "stretched": stretched,
             "late": late, "dropped": dropped, "repeated": repeated, "resyncs": resyncs, "accelerated": accelerated,
             "repaired": repaired,
             "audio_ms_p50": (audioMsP50 * 10).rounded() / 10, "audio_ms_p99": (audioMsP99 * 10).rounded() / 10,
             "target_ms": (targetMs * 10).rounded() / 10, "jitter_ms": (jitterMs * 10).rounded() / 10,
             "rate_ppm": (ratePpm * 10).rounded() / 10]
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
        static let repeated = 6, resyncs = 7, packets = 8, stopped = 9, deviceFrames = 11
        static let outputLatencyUs = 12, targetUs = 13, repaired = 14, ratePpb = 15, accelerated = 16
        static let stretched = 17, jitterUs = 18, count = 19
    }
    private let shared = AtomicCounters(count: S.count)
    /// Arrival-to-ear samples, for the stats: the network thread writes, the stats thread reads.
    private let latencyLock = OSAllocatedUnfairLock()
    private var latencies = [Double](repeating: 0, count: 512)
    private var latencyTimes = [Double](repeating: 0, count: 512)
    private var latencyCount = 0

    // MARK: network thread

    /// 5 ms at 48 kHz: the unit the concealment's lengths are counted in.
    private static let frame = 240
    /// The gain moves at most this many samples from silence to whole: every start, end, jump and concealment's fade
    /// takes 5 ms at least. Steps of a sample or a few, as when a fade had only what was left of a packet, were clicks.
    private static let fade = frame
    /// Samples concealed in a row, with nothing waiting, before the sound stops: 90 ms, when the concealment has
    /// faded out (`plcGain`).
    private static let starve = 18 * frame
    /// The samples a continuation's start is overlapped with (2 ms: a quarter of a period of 125 Hz), and kept back
    /// from the ring for it.
    private static let splice = 96
    /// Real sound needed since a start before a stall is stretched over: less, and the period found is of the
    /// decoder's first milliseconds and the fade in (on real runs, a stall just after a start then repeated a step
    /// every period, or played the history back and forth). It fades out instead: a soft gap.
    private static let heardEnough = 8 * frame
    /// The concealment's search: the last 20 ms kept; lags of 10 to 15 ms, so that the frame and the 5 ms after it are
    /// one stretch of the past, not a short period repeated (whose error would add up); some whole number of pitch
    /// periods of any voice or note falls there. The stretch matched: the last 5 ms.
    private static let history = 4 * frame
    private static let minLag = 2 * frame
    private static let maxLag = 3 * frame
    private static let match = frame

    private struct Waiting {
        let packet: [UInt8]
        let arrival: Double
        let media: Double
        /// From a copy in a later packet.
        let copy: Bool
    }
    /// What the regulator makes of a packet about to be played.
    private enum Act {
        case play
        /// Too far behind: this packet and those after it, so many in all, are skipped, and so many frames of the
        /// first one played after them (the rest of the error, less than a packet) are left out.
        case skip(Int, Int)
        /// Too far ahead: this many frames of silence before it.
        case silence(Int)
    }
    private let jitter: JitterWindow
    private let resampler: Resampler
    /// The number of the packet to play next, and its pts (seconds on the sender's clock); nil while stopped.
    private var nextSeq: UInt32?
    private var nextMedia: Double?
    /// The last frame played or concealed: a copy of it or one before is of no use, also while stopped.
    private var fed: UInt32?
    private var waiting: [UInt32: Waiting] = [:]
    private var lastPts: UInt32?
    private var ptsUs: Int64 = 0
    /// The last packet's length in frames: how long one that never came is.
    private var frameFrames: Int
    private var targetSeconds = 0.0
    private var targetAt: Double?
    private var integral = 0.0
    private var step = 1.0
    private var base: Double?
    private var lastNow: Double?
    private var lastAccel: Double?
    /// The highest number seen, and which of the 64 before it came in their own packets (bit k: `highest` − k).
    private var highest: UInt32?
    private var seen: UInt64 = 0
    /// How far behind its packet the nearest copy comes (0 before any), and when a copy last came before its frame.
    private var redWait = 0.0
    private var lastGap = -Double.infinity
    /// Frames lately played from a copy, by number modulo the slots: the frame itself coming after all is no repair.
    private var copied = [UInt32?](repeating: nil, count: 64)
    /// The decoded stream's last `history` frames (as decoded or concealed, before any gain), for the concealment.
    private var hist: [Float] = []
    /// Frames concealed in a row, and real frames since the start.
    private var concealed = 0
    private var heard = 0
    /// The concealment's (or a skip's) continuation, faded into the next real frame.
    private var tail: [Float] = []
    /// The gain the sound goes out with: it heads for 1, for the concealment's level while concealing, for 0 before a
    /// silence, by 1/`fade` a sample at most. The next real frame's first `trim` frames are left out.
    private var gain = 0.0
    private var trim = 0
    /// The sound written last, not yet in the ring (`splice` frames at most), with its gain.
    private var pending: [Float] = []
    private var frame: [Float]
    private var spare: [Float]
    private var resampled: [Float] = []

    // MARK: audio thread

    private let scratch: UnsafeMutablePointer<Float>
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
        jitter = JitterWindow(seconds: config.windowSeconds, quantile: config.quantile, slotSeconds: config.slotSeconds,
                              slots: config.slots)
        resampler = Resampler(channels: config.channels)
        frameFrames = config.rate * config.frameMs / 1000
        frame = [Float](repeating: 0, count: 5760 * config.channels)
        spare = [Float](repeating: 0, count: 5760 * config.channels)
        resampled.reserveCapacity(8192 * config.channels)
        pending.reserveCapacity(8192 * config.channels)
        hist.reserveCapacity((Self.history + 5760) * config.channels)
        scratch = .allocate(capacity: Self.maxRender * config.channels)
        last = .allocate(capacity: config.channels)
        last.initialize(repeating: 0, count: config.channels)
        shared.store(S.deviceFrames, Int64(config.rate / 200))
        shared.store(S.stopped, 1)
    }

    deinit {
        scratch.deallocate()
        last.deallocate()
    }

    private var ch: Int { config.channels }
    private var rate: Double { Double(config.rate) }
    private var frameSeconds: Double { Double(frameFrames) / rate }
    /// Frames written and not yet played: the ring, the resampler's look ahead and what is kept back for a splice.
    public var queuedFrames: Int { ring.available + resampler.held + pending.count / config.channels }
    public var debugState: String {
        "gain=\(gain) queued=\(queuedFrames) ring=\(ring.available) pending=\(pending.count / config.channels) next=\(nextSeq ?? 0) target=\(targetSeconds) frame=\(frameFrames)"
    }
    /// The delay before the ear of a packet that would come now, the newest, in frames: what is written, and the
    /// packets before it (here or still to come). Network thread only.
    public var delayFrames: Int {
        guard let n = nextSeq, let h = highest else { return queuedFrames }
        return queuedFrames + max(0, Int(Int32(bitPattern: h &- n)) + 1) * frameFrames
    }
    private var queued: Double { Double(queuedFrames) / rate }

    /// The stream starts over (a new decoder, a new timeline): what is playing fades out, numbers and pts are
    /// forgotten, and the next packet starts the sound again.
    public func restart() {
        if nextSeq != nil { stop() }
        waiting.removeAll()
        fed = nil
        lastPts = nil
        jitter.reset()
        targetAt = nil
        highest = nil
        seen = 0
        redWait = 0
        lastGap = -.infinity
        for i in copied.indices { copied[i] = nil }
    }

    /// One packet off the network. `pts` is the header's (µs on the sender's clock, nil to count by numbers); `now`
    /// local seconds, monotonic.
    public func push(seq: UInt32, pts: UInt32?, packet: [UInt8], now: Double) {
        shared.add(S.packets)
        let media = mediaTime(pts: pts, seq: seq)
        if let h = highest {
            let d = Int32(bitPattern: seq &- h)
            if d > 0 {
                seen = (d < 64 ? seen << UInt64(d) : 0) | 1
                highest = seq
            } else if d > -64 {
                seen |= 1 << UInt64(-d)
            }
        } else {
            highest = seq
            seen = 1
        }
        // Late ones count most: they are the jitter the target has to cover.
        measure(offset: now - media, now: now)
        if let trace {
            trace(String(format: "p %u %.4f pts %u late %.2f level %.2f next %d target %.2f", seq, now, pts ?? 0,
                         max(0, now - media - jitter.floor(at: now)) * 1000, queued * 1000,
                         nextSeq.map { Int(Int32(bitPattern: seq &- $0)) } ?? 0, targetSeconds * 1000))
        }
        if let n = nextSeq {
            let ahead = Int32(bitPattern: seq &- n)
            let current = nextMedia.map { media >= $0 - frameSeconds / 2 } ?? false
            if ahead < 0, ahead >= -64, !current {
                let slot = Int(seq % UInt32(copied.count))
                if copied[slot] == seq {
                    // Played from its copy: not lost after all.
                    copied[slot] = nil
                    shared.add(S.repaired, -1)
                } else {
                    trace?(String(format: "late %u %.4f", seq, now))
                    shared.add(S.late)
                }
                service(now: now, conceal: false)
                return
            }
            if ahead < 0 || ahead > 64 {
                // The sender started over or stopped for a while (its pts is current, its number is not), or a long
                // outage: nothing to wait for.
                waiting.removeAll()
                nextSeq = seq
                nextMedia = media
            }
        }
        // Over its copy, if that came first: then it was not lost after all.
        waiting[seq] = Waiting(packet: packet, arrival: now, media: media, copy: false)
        if nextSeq == nil { start(now: now) }
        service(now: now, conceal: false)
    }

    /// A copy of frame `seq` that came in packet `carrier` (PROTOCOL.md 4, redundancy): it waits in the frame's place
    /// unless the frame is here already or its turn has gone by. It is not measured as jitter: it was meant to come
    /// late. Call before `push` of the packet that carried it.
    public func pushCopy(seq: UInt32, pts: UInt32?, packet: [UInt8], carrier: UInt32, now: Double) {
        // Copies are of the eight frames before their packet at most (AudioRed.maxBack).
        let back = Int32(bitPattern: carrier &- seq)
        guard let h = highest, back > 0, back <= 8 else { return }
        let wait = Double(back) * frameSeconds
        redWait = redWait > 0 ? min(redWait, wait) : wait
        // The copy came before its frame: that one was lost (or comes later than its copy), and copies are worth
        // waiting for. A gap in the numbers alone is not a loss: packets reordered on the way fill it.
        let behind = Int32(bitPattern: h &- seq)
        if behind >= 0, behind < 64, seen & (1 << UInt64(behind)) == 0 { lastGap = now }
        guard behind > -64, behind < 64 else { return }
        if let n = nextSeq, Int32(bitPattern: seq &- n) < 0 { return }
        if let f = fed, Int32(bitPattern: seq &- f) <= 0 { return }
        guard waiting[seq] == nil else { return }
        waiting[seq] = Waiting(packet: packet, arrival: now, media: mediaTime(pts: pts, seq: seq), copy: true)
        trace?(String(format: "copy %u %.4f", seq, now))
        service(now: now, conceal: false)
    }

    /// The network thread looks in between packets (every `tickSeconds`): the packet whose turn it is is decoded, or,
    /// not here, concealed (or waited for) before the device runs dry.
    public func tick(now: Double) {
        service(now: now, conceal: true)
    }

    private func mediaTime(pts: UInt32?, seq: UInt32) -> Double {
        guard let pts else { return Double(seq) * frameSeconds }
        if let lastPts { ptsUs += Int64(Int32(bitPattern: pts &- lastPts)) } else { ptsUs = Int64(pts) }
        lastPts = pts
        return Double(ptsUs) / 1e6
    }

    /// The lateness of a packet arriving now, and the target from it.
    private func measure(offset: Double, now: Double) {
        guard jitter.add(at: now, offset: offset) else { return }
        let q = jitter.recent
        let network = max(q, jitter.slow)
        // While losses come, a lost frame's copy is waited for too.
        let red = now - lastGap < config.copyWaitSeconds ? redWait : 0
        // Before the sound starts, the quantile is of a few arrivals, and the seconds after often lie higher.
        let starting = nextSeq == nil ? config.startShare * q : 0
        let want = min(network, config.maxWaitSeconds) + 1.5 * Double(deviceFrames) / rate + config.safetySeconds
            + Double(Self.splice) / rate + red + starting
        // Until the sound plays there is nothing to keep steady: the target is what this moment wants.
        if nextSeq == nil {
            targetSeconds = want
        } else {
            let shrunk = targetAt.map { targetSeconds - config.shrink * max(0, now - $0) } ?? 0
            targetSeconds = max(want, shrunk)
        }
        targetAt = now
        shared.store(S.targetUs, Int64(targetSeconds * 1e6))
        shared.store(S.jitterUs, Int64(network * 1e6))
    }

    /// How long the packet of `media` has waited by `time`, beyond the fastest packets' lag.
    private func waited(_ media: Double, at time: Double) -> Double {
        time - media - jitter.floor(at: time)
    }

    /// Starts from the first packet waiting: what waited a packet longer than the target goes, what the first waited
    /// beyond it is left out of its start, and what it is short of it is silence before it. The gain rises from where
    /// it is (0 after a fade out).
    private func start(now: Double) {
        while let h = highest,
              let (s, w) = waiting.min(by: { Int32(bitPattern: $0.key &- h) < Int32(bitPattern: $1.key &- h) })
                .map({ ($0.key, $0.value) }) {
            let e = waited(w.media, at: now + queued) - targetSeconds
            if e >= frameSeconds {
                // Gone, and a copy of it coming later is of no use either. The decoder still decodes it, unheard, as
                // a skip's: after a stall the packet started from would come out of a decoder that missed the
                // burst before it (a click, on a Wi-Fi take of 10 ms Opus).
                waiting.removeValue(forKey: s)
                _ = codec.decode(w.packet, into: &spare)
                shared.add(S.overflowDropped)
                fed = s
                continue
            }
            nextSeq = s
            nextMedia = w.media
            // The history before the silence is no sound to go on from: a period found across the two would not be one.
            hist.removeAll(keepingCapacity: true)
            tail.removeAll(keepingCapacity: true)
            concealed = 0
            heard = 0
            integral = 0
            step = 1
            base = nil
            lastNow = nil
            var silence = Int(max(0, -e) * rate)
            trim = Int(max(0, e) * rate)
            // This starts at a packet, not when the device asks (luch-recv starts as the card pulls, the burst after a
            // stall all there): what it leaves in the ring must last the device's next cycle, as the packet after
            // it may come a moment later. Less of the packet is left out, else silence goes before it; the sound is
            // that much later than the target, which the regulator takes up. (Otherwise the device ran dry in its
            // first cycle: a click, on a Wi-Fi take.)
            let short = Double(deviceFrames) + config.tickSeconds / 2 * rate
                - Double(ring.available + resampler.held + pending.count / ch + silence + frameFrames - trim - Self.splice)
            if short > 0 {
                let less = min(trim, Int(short.rounded(.up)))
                trim -= less
                silence += Int(short.rounded(.up)) - less
            }
            putSilence(frames: silence)
            shared.store(S.stopped, 0)
            trace?(String(format: "start %u %.4f silence %.2f trim %.2f", s, now, Double(silence) / rate * 1000,
                          Double(trim) / rate * 1000))
            return
        }
    }

    /// Decodes the packet whose turn it is into the stream, after the regulator has had its say.
    private func feed(seq: UInt32, _ w: Waiting, now: Double) {
        var n = codec.decode(w.packet, into: &frame)
        let length = n > 0 ? n : frameFrames
        let trimmed = Double(trim) / rate
        switch regulate(media: w.media + trimmed, at: now + queued, length: length, now: now) {
        case .skip(let k, let cut):
            // A cross-fade: the sound before goes on (extrapolated) into the first of the packet played next, which
            // takes over from it. From this packet's start, after what is already left out of it; or the next's.
            tail = continuation(tailLength)
            trim = k > 0 ? cut : trim + cut
            if k > 0 {
                // The decoder still decodes them, unheard: its state goes on as the encoder's did, and the packet
                // played next decodes as if nothing was left out. (This one already was.)
                for i in 1..<k {
                    if let q = waiting.removeValue(forKey: seq &+ UInt32(i)) {
                        _ = codec.decode(q.packet, into: &spare)
                    } else {
                        codec.lost()
                    }
                }
                shared.add(S.overflowDropped, Int64(k))
                nextSeq = seq &+ UInt32(k)
                nextMedia = w.media + Double(k * length) / rate
                fed = seq &+ UInt32(k - 1)
                trace?(String(format: "skip %u %.4f packets %d frames %d", seq, now, k, cut))
                return
            }
            trace?(String(format: "accel %u %.4f frames %d", seq, now, cut))
        case .silence(let frames):
            // Faded out (the sound before goes on as it fades), the rest silent, and the gain rises again with the
            // packet.
            let faded = fadeOut()
            hist.removeAll(keepingCapacity: true)
            putSilence(frames: frames - faded)
            trace?(String(format: "silence %u %.4f %.2f", seq, now, Double(frames) / rate * 1000))
        case .play:
            break
        }
        var plc: Int?
        if n == 0 {
            plc = concealed
            n = conceal(expand: false).frames
            concealed += n
        } else {
            frameFrames = n
            concealed = 0
        }
        if w.copy {
            shared.add(S.repaired)
            copied[Int(seq % UInt32(copied.count))] = seq
        }
        noteLatency(queued + (now - w.arrival) + outputLatency, at: w.arrival)
        nextSeq = seq &+ 1
        nextMedia = w.media + Double(n) / rate
        fed = seq
        write(frames: n, plc: plc)
    }

    /// Feeds the ring: the packet whose turn it is is decoded when the ring holds less than a device cycle and the
    /// lead; not here, it is concealed (or waited for) when the device's next cycle would run the ring dry without it.
    /// That only between packets (`tick`), as luch-recv decides only when the card pulls: a packet is not given up on
    /// while the one after it is being read (the packets of a burst come microseconds apart).
    private func service(now: Double, conceal mayConceal: Bool) {
        let due = Double(deviceFrames) + config.tickSeconds / 2 * rate
        while let seq = nextSeq {
            let have = Double(ring.available + resampler.held)
            if have < due + config.leadSeconds * rate, let w = waiting.removeValue(forKey: seq) {
                feed(seq: seq, w, now: now)
                continue
            }
            guard mayConceal, have < due else { return }
            if waiting.isEmpty, concealed >= max(Self.starve, 2 * frameFrames) || heard < min(Self.heardEnough, frameFrames) {
                // Nothing for 90 ms (two packets, if longer), or nothing here this soon after a start: the sound
                // fades out the rest of the way, over 5 ms at most; it starts again at the target when packets come.
                shared.add(S.underruns)
                trace?(String(format: "underrun %u %.4f concealed %.2f heard %.2f", seq, now,
                              Double(concealed) / rate * 1000, Double(heard) / rate * 1000))
                stop()
                return
            }
            shared.add(S.plc)
            // Nothing at all is here: the packet is late (a stall), or lost with nothing after it yet. It is waited
            // for, the sound stretched by a whole period at a time (NetEq's "expand"), so that whatever comes is
            // played, not thrown away as late; what that adds is caught up after by leaving periods out. With
            // packets after it here, it was lost (or comes later than they): concealed for its length, and skipped;
            // unless copies are sent and its copy is still on the way (`copyToCome`): that is waited for the same way.
            let before = concealed
            let (n, stretch) = conceal(expand: waiting.isEmpty || copyToCome(seq))
            concealed += n
            if stretch {
                shared.add(S.stretched)
                trace?(String(format: "stretch %u %.4f %d level %.2f", seq, now, n, queued * 1000))
            } else {
                trace?(String(format: "plc %u %.4f level %.2f", seq, now, queued * 1000))
                // The decoder is told of the one it misses (not of a stretch: the packet it misses is still to come).
                codec.lost()
                nextSeq = seq &+ 1
                nextMedia = nextMedia.map { $0 + frameSeconds }
                fed = seq
            }
            write(frames: n, plc: before)
        }
    }

    /// With copies sent (`redWait`: the nearest one's distance), whether frame `seq` may still come as a copy: the
    /// packet that carries its nearest copy has not come, nor any after it. The target covers that wait only while
    /// losses come, and once the regulator has followed it (0.1 % at most): until then, with a few ms of jitter, the
    /// packets right behind the lost one are here before its turn, and it was concealed, its copy coming a few ms
    /// later and thrown away (2 of 14 such losses in the test; luch-recv lost 19 of 19). The first loss of a stream
    /// is waited for too. Waited for no longer than the copy's distance and the most the network's part of the target
    /// may be (10 + 30 ms; the concealment holds its full level for 30 ms), so a carrier lost as well, or a network
    /// gone quiet, ends in a concealment, not an endless stretch.
    private func copyToCome(_ seq: UInt32) -> Bool {
        guard redWait > 0, let h = highest,
              Double(concealed) / rate < redWait + config.maxWaitSeconds else { return false }
        let carrier = seq &+ UInt32(max(1, (redWait / frameSeconds).rounded()))
        return Int32(bitPattern: h &- carrier) < 0
    }

    /// The sound stops: what is written fades out from where it is, all of it goes to the ring, and the next packet
    /// starts the sound again.
    private func stop() {
        nextSeq = nil
        nextMedia = nil
        fadeOut()
        flush(keep: 0)
        shared.store(S.stopped, 1)
    }

    /// `frame`'s first `frames` frames into the stream (a real frame's first `trim` left out, a concealment's
    /// continuation mended into it), the gain heading for the concealment's level (`plc`: frames concealed before
    /// these) or for 1.
    private func write(frames: Int, plc: Int?) {
        let cut = plc == nil ? min(trim, max(0, frames - 1)) : 0
        trim = 0
        let count = frames - cut
        guard count > 0 else { return }
        if plc == nil { mend(from: cut, count: count) }
        // The history is the sound as decoded or concealed, before any gain: what it goes on from has no fade in it.
        hist.append(contentsOf: frame[(cut * ch)..<(frames * ch)])
        let extra = hist.count - Self.history * ch
        if extra > 0 { hist.removeFirst(extra) }
        if plc == nil { heard += frames }
        for i in 0..<count {
            let want = plc.map { Self.plcGain($0 + i) } ?? 1
            gain = Self.stepGain(gain, want)
            for c in 0..<ch { pending.append(frame[(cut + i) * ch + c] * Float(gain)) }
        }
        flush(keep: Self.splice)
    }

    private func putSilence(frames: Int) {
        guard frames > 0 else { return }
        pending.append(contentsOf: repeatElement(0, count: frames * ch))
        flush(keep: Self.splice)
    }

    /// What is kept back, but its last `keep` frames, through the regulator into the ring.
    private func flush(keep: Int) {
        let frames = pending.count / ch - keep
        guard frames > 0 else { return }
        resampled.removeAll(keepingCapacity: true)
        pending.withUnsafeBufferPointer { resampler.process($0.baseAddress!, frames: frames, step: step, into: &resampled) }
        pending.removeFirst(frames * ch)
        shared.store(S.dropped, Int64(resampler.dropped))
        shared.store(S.repeated, Int64(resampler.repeated))
        let out = resampled.count / ch
        let took = resampled.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: out) }
        if took < out { shared.add(S.overflowDropped, Int64(out - took)) }
    }

    /// The concealment's level after `k` frames concealed in a row: whole for 30 ms, then down to silence by 90 ms.
    /// A few pitch periods repeated are not heard as such, a long buzz is.
    private static func plcGain(_ k: Int) -> Double {
        max(0, 1 - Double(max(0, k - 6 * frame)) / Double(12 * frame))
    }

    /// The gain a sample on from `g`, heading for `want`: never more than 1/`fade` a sample.
    private static func stepGain(_ g: Double, _ want: Double) -> Double {
        let d = 1 / Double(fade)
        return want > g ? min(g + d, want) : max(g - d, want)
    }

    /// The sound goes on (extrapolated) as the gain falls to 0, by 1/`fade` a sample: the frames it took.
    @discardableResult
    private func fadeOut() -> Int {
        let n = Int((gain * Double(Self.fade)).rounded(.up))
        let more = continuation(n)
        for f in 0..<n {
            gain = Self.stepGain(gain, 0)
            for c in 0..<ch { pending.append(more[f * ch + c] * Float(gain)) }
        }
        gain = 0
        tail.removeAll(keepingCapacity: true)
        flush(keep: Self.splice)
        return n
    }

    /// How much of the sound before a real frame fades into it: 5 ms, 10 ms before packets of 20 ms or more, whose
    /// decoder takes longer to come back after a gap.
    private var tailLength: Int { min(max(frameFrames / 2, Self.frame), 2 * Self.frame) }

    /// The error of the packet of `media`, `length` frames long, first heard `at`: the rate from it, or a jump: whole
    /// packets skipped, or the part of one that is too much, or silence.
    private func regulate(media: Double, at: Double, length: Int, now: Double) -> Act {
        let e = waited(media, at: at) - targetSeconds
        if e > config.hardLateSeconds || e < -config.hardEarlySeconds {
            shared.add(S.resyncs)
            resetRegulator()
            if e > 0 {
                // Whole packets, and the rest from the start of the next: to the sample, whatever their length.
                let len = Double(length) / rate
                let k = (e / len).rounded(.down)
                return .skip(Int(k), Int((e - k * len) * rate))
            }
            return .silence(Int(-e * rate))
        }
        // Too late by a whole period of the sound or more: one period is left out, the sound before going on
        // (extrapolated) into the sound a period later, which for any steady pitch is the same. As NetEq's
        // "accelerate", at most one every `accelEverySeconds` (10 to 15 % faster; 30 to 50 % beyond
        // `fastLateSeconds`): what a stall left behind is played and caught up within a second, where the regulator's
        // 0.1 % took a minute.
        // (No lag is shorter than `minLag`: the search is spared below that.)
        let every = e > config.fastLateSeconds ? config.accelFastSeconds : config.accelEverySeconds
        if e > Double(Self.minLag) / rate + config.safetySeconds / 2, lastAccel.map({ at - $0 >= every }) ?? true,
           let lag = lag()?.rounded(),
           e > lag / rate + config.safetySeconds / 2 {
            lastAccel = at
            shared.add(S.accelerated)
            resetRegulator()
            // This packet's start (what is already left out of it, and the period), or the next ones'.
            let cut = trim + Int(lag)
            return cut < length ? .skip(0, Int(lag)) : .skip(cut / length, cut % length)
        }
        // The PI regulator on the wait, smoothed here (it is read anywhere in the device's cycle), against the target.
        let measured = e + targetSeconds
        let dt = lastNow.map { min(0.1, max(0, now - $0)) } ?? 0
        lastNow = now
        let smoothed = base.map { $0 + (measured - $0) * (1 - exp(-dt / 0.3)) } ?? measured
        base = smoothed
        let error = smoothed - targetSeconds
        // The integral carries the clocks' drift, which is a few hundred ppm at most: held to that, it cannot wind up
        // on a while of too much or too little and then take half a minute to unwind.
        let drift = config.maxDrift / config.ki
        integral = max(-drift, min(drift, integral + error * dt))
        let p = abs(error) < 0.0002 ? 0 : config.kp * error
        step = 1 + max(-config.maxRate, min(config.maxRate, p + config.ki * integral))
        shared.store(S.ratePpb, Int64(((step - 1) * 1e9).rounded()))
        return .play
    }

    private func resetRegulator() {
        integral = 0
        step = 1
        base = nil
        lastNow = nil
        shared.store(S.ratePpb, 0)
    }

    /// A real frame after a concealment: the concealment goes on over its first half, then fades into it. An Opus
    /// decoder that missed a packet blends the sound before the gap into the first 2.5 ms it decodes after it (the
    /// codec's overlap); that half is not heard.
    private func mend(from: Int, count: Int) {
        defer { tail.removeAll(keepingCapacity: true) }
        guard !tail.isEmpty, count > 0 else { return }
        let n = min(tail.count / ch, count)
        let hold = n / 2
        for i in 0..<n {
            let g = Float(max(0, i + 1 - hold)) / Float(n - hold + 1)
            for c in 0..<ch {
                let at = (from + i) * ch + c
                frame[at] = tail[i * ch + c] * (1 - g) + frame[at] * g
            }
        }
    }

    /// A frame for a packet that never came, into `frame`, from the sound before it: the stretch one lag back, the lag
    /// whose past best matches the last 5 ms. Its level is the gain's (`plcGain`), not the frame's. Its continuation
    /// is kept to fade into the next real frame. `expand`: nothing else is here, so it is a stretch of a whole lag (a
    /// whole number of the sound's periods) in place of a packet (the packet still to come); a frame put in alone
    /// (5 ms: 4.99 periods of 997 Hz) leaves the sound after it out of phase.
    private func conceal(expand: Bool) -> (frames: Int, stretch: Bool) {
        let lag = lag()
        let n: Int, stretch: Bool
        if expand, let lag {
            (n, stretch) = (Int(lag.rounded()), true)
        } else {
            (n, stretch) = (frameFrames, false)
        }
        splice(lag)
        let ext = extrapolate(lag, frames: n + tailLength)
        if frame.count < n * ch { frame = [Float](repeating: 0, count: n * ch) }
        for i in 0..<(n * ch) { frame[i] = ext[i] }
        tail = Array(ext[(n * ch)...])
        return (n, stretch)
    }

    /// The history's left and right summed at frame `i`.
    private func mono(_ i: Int) -> Double {
        var s = 0.0
        for c in 0..<ch { s += Double(hist[i * ch + c]) }
        return s
    }

    /// The lag (10 to 15 ms) whose past best matches the last 5 ms of the history, to a twentieth of a sample; nil
    /// while the history is shorter.
    private func lag() -> Double? {
        let len = hist.count / ch
        guard len >= Self.maxLag + Self.match else { return nil }
        let m = (0..<len).map(mono)
        // The latest samples count most: the continuation starts from them.
        let weights = (0..<Self.match).map { pow(Double($0 + 1) / Double(Self.match), 2) }
        func score(_ l: Int) -> Double {
            var xy = 0.0, yy = 0.0
            for k in 0..<Self.match {
                let i = len - Self.match + k
                let y = m[i - l]
                xy += weights[k] * m[i] * y
                yy += weights[k] * y * y
            }
            return yy > 0 ? xy / yy.squareRoot() : 0
        }
        let last = min(Self.maxLag, len - Self.match)
        let scores = (Self.minLag...last).map(score)
        var k = 0
        for i in scores.indices where scores[i] > scores[k] { k = i }
        // The lag to a fraction of a sample, from the peak's neighbours: a whole number of samples is a whole number
        // of periods of hardly any note (997 Hz is 48.14 samples).
        var fraction = 0.0
        if k > 0, k + 1 < scores.count {
            let (a, b, c) = (scores[k - 1], scores[k], scores[k + 1])
            let d = a - 2 * b + c
            if d < 0 { fraction = max(-0.5, min(0.5, 0.5 * (a - c) / d)) }
        }
        // Then to a twentieth of a sample, the history read between its samples: the parabola alone missed by up to
        // a third of a sample, a step that a stretch of several periods repeats each period.
        func at(_ x: Double) -> Double {
            let j = Int(x.rounded(.down))
            let t = x - Double(j)
            let (p0, p1, p2, p3) = (m[j - 1], m[j], m[j + 1], m[min(j + 2, len - 1)])
            return p1 + 0.5 * t * (p2 - p0 + t * (2 * p0 - 5 * p1 + 4 * p2 - p3 + t * (3 * (p1 - p2) + p3 - p0)))
        }
        func fine(_ l: Double) -> Double {
            var xy = 0.0, yy = 0.0
            for k in 0..<Self.match {
                let i = len - Self.match + k
                let y = at(Double(i) - l)
                xy += weights[k] * m[i] * y
                yy += weights[k] * y * y
            }
            return yy > 0 ? xy / yy.squareRoot() : 0
        }
        let rough = Double(Self.minLag + k) + fraction
        var best = rough, bestScore = -Double.infinity
        for d in -10...10 {
            let l = max(Double(Self.minLag), min(Double(last) - 2, rough + Double(d) * 0.05))
            let s = fine(l)
            if s > bestScore { (best, bestScore) = (l, s) }
        }
        return best
    }

    /// `n` frames that go on from the history: the best lag's, or with no lag (the history short, as just after a
    /// start) the history backwards from its end, which has no step either. Silence would.
    private func continuation(_ n: Int) -> [Float] {
        let lag = lag()
        splice(lag)
        return extrapolate(lag, frames: n)
    }

    /// Readies the sound kept back for a continuation one `lag` back: its last `splice` frames (not heard yet) blend
    /// into the sound one lag before them, which the continuation goes on from, as G.711 Appendix I overlaps the last
    /// quarter period. Where the history is not quite periodic (just after a cross-fade, or in music) the continuation
    /// would start off its course by a step, and a stretch of several periods repeat it each period.
    private func splice(_ lag: Double?) {
        guard let lag else { return }
        let len = hist.count / ch
        let kept = pending.count / ch
        let k = min(Self.splice, kept, max(0, len - (Int(lag) + 3)))
        let g = Float(gain)
        for i in 0..<k {
            let w = Float(i + 1) / Float(k + 1)
            let x = Double(len - k + i) - lag
            let j = Int(x.rounded(.down))
            let t = x - Double(j)
            for c in 0..<ch {
                let p0 = Double(hist[(j - 1) * ch + c]), p1 = Double(hist[j * ch + c])
                let p2 = Double(hist[(j + 1) * ch + c]), p3 = Double(hist[(j + 2) * ch + c])
                let v = Float(p1 + 0.5 * t * (p2 - p0 + t * (2 * p0 - 5 * p1 + 4 * p2 - p3 + t * (3 * (p1 - p2) + p3 - p0))))
                let h = (len - k + i) * ch + c
                hist[h] = hist[h] * (1 - w) + v * w
                let f = (kept - k + i) * ch + c
                pending[f] = pending[f] * (1 - w) + v * g * w
            }
        }
    }

    private func extrapolate(_ lag: Double?, frames n: Int) -> [Float] {
        let len = hist.count / ch
        guard let lag else {
            var v = [Float](repeating: 0, count: n * ch)
            guard len > 0 else { return v }
            for i in 0..<n {
                // Back and forth over the history: len-1, len-2, ... 0, 0, 1, ...
                let k = i % (2 * len)
                let at = k < len ? len - 1 - k : k - len
                for c in 0..<ch { v[i * ch + c] = hist[at * ch + c] }
            }
            return v
        }
        // The history and its continuation as one signal, each new sample the one `lag` before it (Catmull-Rom
        // between the samples around that point).
        var sig = hist.map(Double.init)
        sig.reserveCapacity((len + n) * ch)
        for i in 0..<n {
            let x = Double(len + i) - lag
            let j = Int(x.rounded(.down))
            let t = x - Double(j)
            let newest = len + i - 1
            for c in 0..<ch {
                let p0 = sig[min(j - 1, newest) * ch + c], p1 = sig[min(j, newest) * ch + c]
                let p2 = sig[min(j + 1, newest) * ch + c], p3 = sig[min(j + 2, newest) * ch + c]
                sig.append(p1 + 0.5 * t * (p2 - p0 + t * (2 * p0 - 5 * p1 + 4 * p2 - p3 + t * (3 * (p1 - p2) + p3 - p0))))
            }
        }
        return sig[(len * ch)...].map { Float($0) }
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
        let k = min(ring.available, n)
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
            // Nothing more to play: from the last sample down to silence (across cycles), not a step. After the
            // network thread's own fade out (a stop) that is silence already, and no underrun of its own.
            for f in k..<n {
                ramp = min(fadeFrames, ramp + 1)
                let g = Float(fadeFrames - ramp) / Float(fadeFrames)
                for c in 0..<ch { scratch[f * ch + c] = last[c] * g }
            }
            if playing {
                if shared.load(S.stopped) == 0 { shared.add(S.underruns) }
                playing = false
            }
            shared.add(S.starvedFrames, Int64(n - k))
            renderFadeIn = fadeFrames
        } else {
            playing = true
        }
    }

    // MARK: any thread

    public func stats() -> Stats {
        var s = Stats()
        s.underruns = Int(shared.load(S.underruns))
        s.starvedFrames = Int(shared.load(S.starvedFrames))
        s.overflowDropped = Int(shared.load(S.overflowDropped))
        s.plc = Int(shared.load(S.plc))
        s.stretched = Int(shared.load(S.stretched))
        s.late = Int(shared.load(S.late))
        s.dropped = Int(shared.load(S.dropped))
        s.repeated = Int(shared.load(S.repeated))
        s.resyncs = Int(shared.load(S.resyncs))
        s.accelerated = Int(shared.load(S.accelerated))
        s.packets = Int(shared.load(S.packets))
        s.repaired = Int(shared.load(S.repaired))
        s.targetMs = target * 1000
        s.jitterMs = Double(shared.load(S.jitterUs)) / 1000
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
