// One Cast Streaming stream on its way out (Open Screen's `SenderImpl`, cut to what a mirroring sender needs; as
// luchd's cast_stream/sender.rs): each frame gets the next frame id, is encrypted and sent at once, and stays in a
// bounded ring until the receiver ACKs it. What the receiver NACKs is sent again (not before a round trip since its
// last send: the NACK may predate it); when it seems not to know of the newest frame, its last packet is sent again
// (a "kickstart"). A frame that would put too much in flight (more than 120 frame ids, or more media than the playout
// delay can wait for) is dropped, and the picture then waits for a key frame, which is asked for at once. Sender
// Reports go out every 500 ms, and the Receiver Reports' answers to them give the round trip.
//
// The receiver plays a frame at its capture time plus the playout delay: the RTP timestamp comes from the frame's
// capture time on the host clock, and the Sender Report ties that clock to the wall clock, so the delay counts from
// the capture. Times here are µs on the host clock (`hostMicros`), passed in so the tests can drive them.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public final class CastSender: @unchecked Sendable {
    /// The most frame ids between the receiver's checkpoint and the newest frame (`kMaxUnackedFrames`): its feedback
    /// names frames by their low 8 bits.
    public static let maxUnacked: Int64 = 120
    /// The least media in flight before frames are dropped (Open Screen's `kMinSenderInFlight`, 4.9 frames at 60 fps).
    static let minInFlightUS: UInt64 = 81_667
    /// A frame counts at most this long in flight: a still screen sends no frames for seconds.
    static let maxFrameUS: UInt64 = 100_000
    public static let reportEveryUS: UInt64 = 500_000
    /// PLIs keep coming until a key frame arrives; one in flight answers them unless it is this old.
    static let keyInFlightUS: UInt64 = 500_000

    /// How one stream is set up, from the OFFER.
    public struct Config {
        public var ssrc: UInt32
        public var payloadType: UInt8
        public var clock: UInt32
        /// Video frames depend on the one before; sound frames are each a key frame.
        public var video: Bool
        public var key: [UInt8]
        public var mask: [UInt8]
        public var delayMs: Int

        public init(_ s: CastOffer.Stream, delayMs: Int) {
            ssrc = s.ssrc
            payloadType = s.payloadType
            clock = s.clock
            video = s.video
            key = s.key
            mask = s.mask
            self.delayMs = delayMs
        }
    }

    struct Slot {
        var frame: CastRTP.Frame
        var id: Int64
        /// Capture time.
        var at: UInt64
        /// When each packet was last sent.
        var sent: [UInt64]
        var firstSent: UInt64
        /// How long it plays until the next frame (clamped): its share of the media in flight.
        var duration: UInt64 = 0
    }

    /// Running numbers for the menu and `Stats`.
    public struct Counts: Equatable {
        public var frames = 0
        public var retransmits = 0
        public var kickstarts = 0
        public var dropped = 0
        public var plis = 0
        /// From a frame's first send to its ACK, smoothed (ms).
        public var ackLagMs = 0.0
    }

    public let config: Config
    private let lock = NSLock()
    private let cipher: FrameCipher
    private let transmit: ([[UInt8]]) -> Void
    /// Asks the encoder for a key frame.
    var onKeyframe: (() -> Void)?

    private var seq: UInt16
    private var packetCount: UInt32 = 0
    private var octets: UInt32 = 0
    private var nextID: Int64 = 0
    /// Every frame up to this one is complete at the receiver.
    private var checkpoint: Int64 = -1
    /// The newest frame the receiver has shown it knows of.
    private var known: Int64 = -1
    private var inFlight: [Slot] = []
    private var lastKey: (id: Int64, at: UInt64)?
    /// Frames were dropped: deltas wait for the next key frame.
    private var wantKey: Bool
    private let rtpBase: UInt32
    private var lastRTP: (ts: UInt32, at: UInt64)?
    private var delayMs: Int
    /// A new playout delay to announce with the next frame.
    private var announce: UInt16 = 0
    private var receiverDelayMs = 0
    /// Our recent Sender Reports: their ids (middle NTP bits) and when they went.
    private var reports: [(id: UInt32, at: UInt64)] = []
    private var rttUS: UInt64?
    private var counts = Counts()

    /// `transmit` puts packets on the wire, in order; it is called outside the sender's lock.
    public init(_ config: Config, rtpBase: UInt32, transmit: @escaping ([[UInt8]]) -> Void) {
        self.config = config
        self.cipher = FrameCipher(key: config.key, mask: config.mask)
        self.transmit = transmit
        self.rtpBase = rtpBase
        self.seq = UInt16(truncatingIfNeeded: rtpBase)
        self.wantKey = config.video
        // As setDelay: the delay goes into unsigned times (UInt64), so never below 1 ms.
        self.delayMs = min(max(config.delayMs, 1), CastOffer.maxDelayMs)
    }

    /// What one step decided to put on the wire (sent once the lock is let go).
    private struct Out {
        var packets: [[UInt8]] = []
        var askKey = false
    }

    private func put(_ out: Out) {
        if out.askKey { onKeyframe?() }
        if !out.packets.isEmpty { transmit(out.packets) }
    }

    private func step(_ f: () -> Out) {
        lock.lock()
        let out = f()
        lock.unlock()
        put(out)
    }

    /// Sends one encoded frame captured at `atUS`; `key` for an IDR (sound frames always are).
    public func send(_ data: [UInt8], key: Bool, atUS: UInt64, nowUS: UInt64 = hostMicros()) {
        step { enqueue(data, key: key || !config.video, at: atUS, now: nowUS) }
    }

    /// Plays from the next frame on `ms` after capture (the adaptive-latency extension).
    public func setDelay(_ ms: Int) {
        lock.withLock {
            delayMs = min(max(ms, 1), CastOffer.maxDelayMs)
            announce = UInt16(delayMs)
        }
    }

    public var delay: Int { lock.withLock { delayMs } }

    /// The receiver's RTCP, arrived at `nowUS`.
    public func onRTCP(_ items: [CastRTCP.Item], nowUS: UInt64 = hostMicros()) {
        step { feedback(items, now: nowUS) }
    }

    /// Due Sender Reports and kickstarts; called every few ms.
    public func tick(nowUS: UInt64 = hostMicros()) {
        step { tick(now: nowUS) }
    }

    public var numbers: Counts { lock.withLock { counts } }

    /// The stream's part of `Stats`.
    public func stats() -> [String: Any] {
        lock.withLock {
            var v: [String: Any] = ["frames": counts.frames, "in_flight": inFlight.count, "delay_ms": delayMs,
                                    "receiver_delay_ms": receiverDelayMs, "retransmits": counts.retransmits,
                                    "kickstarts": counts.kickstarts, "dropped": counts.dropped, "plis": counts.plis,
                                    "ack_lag_ms": (counts.ackLagMs * 10).rounded() / 10]
            if let rttUS { v["rtt_ms"] = (Double(rttUS) / 100).rounded() / 10 }
            return v
        }
    }

    // MARK: - under the lock

    private func packet(_ frame: CastRTP.Frame, _ id: UInt16) -> [UInt8] {
        let p = frame.packet(id, payloadType: config.payloadType, ssrc: config.ssrc, seq: seq)
        seq &+= 1
        packetCount &+= 1
        // RFC 3550 counts payload octets only; the header is 19 bytes but for the rare delay extension.
        octets &+= UInt32(max(0, p.count - 19))
        return p
    }

    private func enqueue(_ data: [UInt8], key: Bool, at: UInt64, now: UInt64) -> Out {
        var out = Out()
        if wantKey && !key {
            counts.dropped += 1
            return out
        }
        // Rounded: a sound frame's time in whole µs still lands on its exact sample.
        let ticks = UInt32(truncatingIfNeeded: (UInt64(at) &* UInt64(config.clock) &+ 500_000) / 1_000_000)
        var ts = rtpBase &+ ticks
        // Sound in step with the last frame counts its samples from that frame: rounded from the start, a time in
        // whole µs lands a sample early or late when the start sits half a sample off the grid (AAC's 1024 became
        // 1023 or 1025, a click on the TV).
        if !config.video, let last = lastRTP, at > last.at, at - last.at < 1_000_000 {
            let step = ((at - last.at) * UInt64(config.clock) + 500_000) / 1_000_000
            ts = last.ts &+ UInt32(step)
        }
        if let last = lastRTP, Int32(bitPattern: ts &- last.ts) <= 0 { ts = last.ts &+ 1 }
        // Too much in flight: the receiver could not play it in time anyway.
        let gap = inFlight.last.map { at > $0.at ? at - $0.at : 0 } ?? 0
        let queued = inFlight.reduce(0) { $0 + $1.duration } + min(gap, Self.maxFrameUS)
        if nextID - checkpoint > Self.maxUnacked || queued > maxInFlight() {
            counts.dropped += 1
            if config.video {
                wantKey = true
                out.askKey = true
            }
            return out
        }
        if !inFlight.isEmpty { inFlight[inFlight.count - 1].duration = min(gap, Self.maxFrameUS) }
        let id = nextID
        nextID += 1
        var payload = data
        cipher.apply(UInt32(truncatingIfNeeded: id), &payload)
        let frame = CastRTP.Frame(id: UInt32(truncatingIfNeeded: id),
                                  referenced: UInt32(truncatingIfNeeded: key ? id : id - 1), key: key,
                                  rtpTimestamp: ts, newDelayMs: announce, data: payload)
        announce = 0
        guard frame.packets <= CastRTP.maxPackets else {
            counts.dropped += 1
            return out
        }
        if key {
            wantKey = false
            lastKey = (id, now)
        }
        lastRTP = (ts, at)
        counts.frames += 1
        // Before the first answer the receiver needs a report to place frames in time: send one right away.
        if rttUS == nil, reports.last.map({ now - $0.at > 100_000 }) ?? true {
            out.packets.append(report(now))
        }
        let n = frame.packets
        for p in 0..<n { out.packets.append(packet(frame, UInt16(p))) }
        inFlight.append(Slot(frame: frame, id: id, at: at, sent: [UInt64](repeating: now, count: n), firstSent: now))
        return out
    }

    /// Open Screen's window: twice the round trip, at least minInFlight, at most two thirds of the playout delay (a
    /// retransmission then still has a third). Sound decodes frame by frame and may keep the whole delay in flight.
    private func maxInFlight() -> UInt64 {
        let delay = UInt64(delayMs) * 1000
        guard config.video else { return max(delay, Self.minInFlightUS) }
        let cap = max(delay * 2 / 3, Self.minInFlightUS)
        return min(max((rttUS ?? 0) * 2, Self.minInFlightUS), cap)
    }

    /// A Sender Report for now: the newest frame's timestamp moved on to now along the capture clock.
    private func report(_ now: UInt64) -> [UInt8] {
        let rtpNow: UInt32
        if let last = lastRTP {
            let ahead = (now > last.at ? now - last.at : 0) * UInt64(config.clock) / 1_000_000
            rtpNow = last.ts &+ UInt32(truncatingIfNeeded: ahead)
        } else {
            rtpNow = rtpBase
        }
        let ntp = CastRTCP.ntp(Date())
        reports.append((CastRTCP.reportID(ntp), now))
        if reports.count > 8 { reports.removeFirst() }
        return CastRTCP.senderReport(ssrc: config.ssrc, ntp: ntp, rtpTimestamp: rtpNow, packets: packetCount,
                                     octets: octets)
    }

    private func acked(_ id: Int64, _ now: UInt64) {
        guard let i = inFlight.firstIndex(where: { $0.id == id }) else { return }
        let s = inFlight.remove(at: i)
        let lag = Double(now > s.firstSent ? now - s.firstSent : 0) / 1000
        counts.ackLagMs = counts.ackLagMs == 0 ? lag : counts.ackLagMs * 0.9 + lag * 0.1
    }

    private func feedback(_ items: [CastRTCP.Item], now: UInt64) -> Out {
        var out = Out()
        let newest = nextID - 1
        for item in items where item.forStream(config.ssrc) {
            switch item {
            case let .report(_, lastReport, since):
                // The newest with that id: two reports within 15 µs of wall time share one.
                guard let sent = reports.last(where: { $0.id == lastReport }) else { continue }
                let m = min(CastRTCP.roundTripUS(sentUS: sent.at, nowUS: now, since: since), UInt64(max(delayMs, 1)) * 1000)
                // Fast up, slow down, as Open Screen smooths it.
                if let e = rttUS { rttUS = m > e ? (e + m) / 2 : (e * 7 + m) / 8 } else { rttUS = m }
            case .pictureLoss:
                counts.plis += 1
                let keyComing = lastKey.map { $0.id > checkpoint && now - $0.at < Self.keyInFlightUS } ?? false
                if config.video && !keyComing { out.askKey = true }
            case let .feedback(_, low, delay, nacks, acks):
                guard newest >= 0 else { continue }
                receiverDelayMs = Int(delay)
                let cp = CastRTCP.expand(low, newest: newest)
                while checkpoint < cp {
                    checkpoint += 1
                    acked(checkpoint, now)
                }
                known = max(known, cp)
                for a in acks {
                    let id = cp + Int64(a)
                    if id <= newest {
                        acked(id, now)
                        known = max(known, id)
                    }
                }
                // A NACK may have crossed the packet on its way: not again within a round trip of its last send.
                let recent = now - min(now, rttUS ?? 0)
                for n in nacks {
                    guard let id = CastRTCP.after(n.frame, checkpoint: cp), id <= newest else { continue }
                    known = max(known, id)
                    guard let i = inFlight.firstIndex(where: { $0.id == id }) else { continue }
                    let last = UInt16(inFlight[i].sent.count - 1)
                    for p in n.packets(last: last) where inFlight[i].sent[Int(p)] <= recent {
                        inFlight[i].sent[Int(p)] = now
                        out.packets.append(packet(inFlight[i].frame, p))
                        counts.retransmits += 1
                    }
                }
            }
        }
        return out
    }

    private func tick(now: UInt64) -> Out {
        var out = Out()
        if lastRTP != nil, reports.last.map({ now - min(now, $0.at) >= Self.reportEveryUS }) ?? true {
            out.packets.append(report(now))
        }
        // The receiver may not know of the newest frame if all of it was lost: its last packet tells it.
        let newest = nextID - 1
        if known < newest, let i = inFlight.firstIndex(where: { $0.id == newest }) {
            let wait = max(UInt64(delayMs) * 1000 / 20, (rttUS ?? 0) * 2)
            let last = inFlight[i].sent.count - 1
            if now - min(now, inFlight[i].sent[last]) >= wait {
                inFlight[i].sent[last] = now
                out.packets.append(packet(inFlight[i].frame, UInt16(last)))
                counts.kickstarts += 1
            }
        }
        return out
    }
}
