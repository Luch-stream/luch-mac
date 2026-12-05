// The UDP side of AirPlay's sound and its clock, as luchd's airplay/rtp.rs and screen.rs (pyatv's packets.py, OwnTone's
// rtp_common.c, tvpipe's spec §8):
//
// - sound to the device's data port: RTP, payload type 0x60, a sequence number, the RTP time (one tick per sample),
//   the SSRC, then 352 frames; AirPlay 2 seals the payload with ChaCha20-Poly1305 under the stream key `shk` sent in
//   SETUP, bytes 4..12 of the header (time and SSRC) as the AAD, the nonce's last 8 bytes after the tag;
// - sync (0xd4) from our control port to the device's once a second: "RTP time a plays at NTP time t";
// - timing (0xd2 asked by the device, 0xd3 answered): NTP-style exchanges on our timing port, from which the device
//   learns our clock;
// - resend (0xd5 asked on our control port, 0xd6 answered with the old packet inside).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum AirPlayRTP {
    static let rate: UInt32 = 44_100
    static let frames = 352
    static let frameBytes = 4
    static let payload = frames * frameBytes

    /// NTP seconds from 1900 to 1970.
    static let ntpUnix: UInt64 = 0x83aa_7e80

    /// Our clock as the devices see it: NTP time, moving with the host clock (`hostMicros`, the one capture times are
    /// on) from where the wall clock was at the start; a wall clock step later does not jump it.
    struct Clock: Sendable {
        let startUS: UInt64
        let startNTP: UInt64

        init() {
            startUS = hostMicros()
            var t = timespec()
            clock_gettime(CLOCK_REALTIME, &t)
            startNTP = (UInt64(t.tv_sec) + ntpUnix) << 32 | (UInt64(t.tv_nsec) << 32) / 1_000_000_000
        }

        /// The NTP time (32.32 seconds) of host time `us`.
        func at(us: UInt64) -> UInt64 {
            us >= startUS ? startNTP &+ ntp(micros: us - startUS) : startNTP &- ntp(micros: startUS - us)
        }

        func now() -> UInt64 { at(us: hostMicros()) }

        func ntp(micros: UInt64) -> UInt64 {
            (micros / 1_000_000) << 32 | ((micros % 1_000_000) << 32) / 1_000_000
        }
    }

    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }
    static func be32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.bigEndian, Array.init) }
    static func be64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.bigEndian, Array.init) }
    static func u16(_ b: [UInt8], _ at: Int) -> UInt16 { UInt16(b[at]) << 8 | UInt16(b[at + 1]) }
    static func u32(_ b: [UInt8], _ at: Int) -> UInt32 { b[at..<(at + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
    static func u64(_ b: [UInt8], _ at: Int) -> UInt64 { b[at..<(at + 8)].reduce(0) { $0 << 8 | UInt64($1) } }

    /// The 12-byte RTP header of a sound packet; `first` sets the marker.
    static func header(first: Bool, seq: UInt16, time: UInt32, ssrc: UInt32) -> [UInt8] {
        [0x80, first ? 0xe0 : 0x60] + be16(seq) + be32(time) + be32(ssrc)
    }

    /// A sound packet of an AirPlay 2 stream: the header, the payload sealed with `key` and the header's time and
    /// SSRC as AAD, then the nonce (`n` little endian).
    static func sealed(_ header: [UInt8], _ payload: [UInt8], key: [UInt8], n: UInt64) -> [UInt8] {
        header + HAP.seal(key, HAP.le(n), aad: Array(header[4..<12]), payload) + HAP.le(n)
    }

    /// What a device does with a sealed packet: its payload, if the key and the header are right.
    static func open(_ packet: [UInt8], key: [UInt8]) throws -> [UInt8] {
        guard packet.count >= 12 + 16 + 8 else { throw TVError("a packet too short") }
        let nonce = Array(packet.suffix(8))
        return try HAP.open(key, nonce, aad: Array(packet[4..<12]), Array(packet[12..<(packet.count - 8)]))
    }

    /// A sync packet: frame `play` is heard at NTP time `ntp`; `head` is the newest frame sent; `flags` 7 for a
    /// realtime stream (the device adds 11025 frames for it, as iTunes sent it), 4 for a mirroring session's sound.
    static func sync(first: Bool, play: UInt32, ntp: UInt64, head: UInt32, flags: UInt16 = 7) -> [UInt8] {
        [first ? 0x90 : 0x80, 0xd4] + be16(flags) + be32(play) + be64(ntp) + be32(head)
    }

    /// The answer to a device's timing request: its send time back, our receive and send times.
    static func timingReply(_ req: [UInt8], received: UInt64, now: UInt64) -> [UInt8]? {
        guard req.count == 32, req[0] == 0x80, req[1] & 0x7f == 0x52 else { return nil }
        return [0x80, 0xd3] + req[2..<4] + [0, 0, 0, 0] + req[24..<32] + be64(received) + be64(now)
    }

    /// The answers to a resend request (`0x80 0xd5 id first count`, tvpipe §8.6): each kept packet behind `0x80 0xd6
    /// id`, and at the first one gone the 8-byte "expired" answer, which ends it.
    static func resendAnswers(_ req: [UInt8], kept: (UInt16) -> [UInt8]?) -> [[UInt8]] {
        guard req.count == 8, req[0] == 0x80, req[1] & 0x7f == 0x55 else { return [] }
        let id = Array(req[2..<4])
        let first = u16(req, 4)
        let count = min(u16(req, 6), 513)
        var out: [[UInt8]] = []
        for i in 0..<count {
            let seq = first &+ i
            guard let p = kept(seq) else {
                out.append([0x80, 0xd6] + id + be16(seq) + [0, 0])
                break
            }
            out.append([0x80, 0xd6] + id + p)
        }
        return out
    }

    /// One ALAC frame of 352 stereo samples stored as they are ("verbatim", tvpipe §8.7): what every AirPlay device
    /// decodes without an encoder here. `pcm` is 16-bit big-endian stereo.
    static func alacVerbatim(_ pcm: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(pcm.count + 12)
        var acc: UInt64 = 0
        var n = 0
        func put(_ v: UInt64, _ bits: Int) {
            acc = acc << UInt64(bits) | (v & ((1 << UInt64(bits)) - 1))
            n += bits
            while n >= 8 {
                n -= 8
                out.append(UInt8(truncatingIfNeeded: acc >> UInt64(n)))
            }
        }
        // A channel pair, instance 0, 12 unused bits, the sample count follows, no shift, not compressed.
        put(1, 3); put(0, 4); put(0, 12); put(1, 1); put(0, 2); put(1, 1)
        put(UInt64(pcm.count / 4), 32)
        var i = 0
        while i + 1 < pcm.count {
            put(UInt64(pcm[i]) << 8 | UInt64(pcm[i + 1]), 16)
            i += 2
        }
        put(7, 3)
        if n > 0 { put(0, 8 - n) }
        return out
    }

    /// When each captured frame was heard, from the times chunks arrive: the earliest arrival seen lately less the
    /// frames before it. A chunk comes a little after its sound was captured, more or less late each time; the
    /// earliest is the truest, and following it over a few seconds lets the sound card's clock drift from ours.
    struct Heard {
        private var window: [(at: UInt64, start: Double)] = []
        var keepUS: UInt64 = 3_000_000
        /// The times given are exact (a capture's pts), not arrivals: the newest is the one to follow.
        var exact = false

        /// A chunk whose first frame is frame `n` of the stream arrived (or was captured) at host time `us`.
        mutating func arrived(_ n: UInt64, at us: UInt64) {
            if exact { window.removeAll() }
            window.append((us, Double(n) / Double(AirPlayRTP.rate)))
            window.removeAll { us > $0.at && us - $0.at > keepUS }
        }

        /// When frame `n` was heard, in host µs.
        func when(_ n: UInt64) -> UInt64? {
            guard let base = window.min(by: { Double($0.at) - $0.start * 1e6 < Double($1.at) - $1.start * 1e6 })
            else { return nil }
            let d = (Double(n) / Double(AirPlayRTP.rate) - base.start) * 1e6
            return UInt64(max(0, Double(base.at) + d))
        }
    }
}

/// Answers the device's timing requests while a session is set up (an LG TV answers no `SETUP` until its clock is
/// answered); `stop()` once the session's own thread reads them.
final class AirPlayEarlyClock: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true

    init(_ timing: UDPSocket, _ clock: AirPlayRTP.Clock) {
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                guard let (req, from) = timing.recvFrom(timeout: 0.1) else { continue }
                if let reply = AirPlayRTP.timingReply(req, received: clock.now(), now: clock.now()) {
                    timing.send(reply, to: from)
                }
            }
        }
    }

    func stop() { lock.withLock { running = false } }
}
