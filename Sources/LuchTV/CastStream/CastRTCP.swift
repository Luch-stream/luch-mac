// Cast Streaming's RTCP (Open Screen's `rtp_defines.h`, `compound_rtcp_parser.cc`; luchd's cast_stream/rtcp.rs). The
// sender sends Sender Reports, which tie RTP timestamps to its clock (the receiver plays a frame at that time plus the
// playout delay); the receiver answers with compound packets: a Receiver Report whose block says which of our reports
// it saw last and how long it held it (the round trip), Cast feedback (the checkpoint: every frame up to it is
// complete; NACKs of packets or whole frames still missing; CST2 ACKs of later frames; its playout delay) and Picture
// Loss Indications. Frame ids travel as their low 8 bits; `expand` brings them back next to the ids the sender knows.
// The receiver's side (feedback, pictureLoss, receiverReport, parseSenderReport) is here for the fake receiver.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum CastRTCP {
    static let version2: UInt8 = 0x80
    static let senderReportType: UInt8 = 200
    static let receiverReportType: UInt8 = 201
    static let payloadSpecific: UInt8 = 206
    static let pictureLossFormat: UInt8 = 1
    static let feedbackFormat: UInt8 = 15
    static let cast: [UInt8] = Array("CAST".utf8)
    static let cst2: [UInt8] = Array("CST2".utf8)
    /// A NACK's packet id for "every packet of this frame".
    public static let allPackets: UInt16 = 0xffff
    static let ntpUnixOffset: UInt64 = 2_208_988_800

    /// A wall-clock time as a 64-bit NTP timestamp.
    public static func ntp(_ t: Date) -> UInt64 {
        let s = max(0, t.timeIntervalSince1970)
        let secs = UInt64(s)
        let frac = UInt64((s - Double(secs)) * 4_294_967_296.0)
        return (secs + ntpUnixOffset) << 32 | min(frac, 0xffff_ffff)
    }

    /// The middle 32 bits of an NTP timestamp: how a Receiver Report names the Sender Report it saw last.
    public static func reportID(_ ntp: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: ntp >> 16) }

    /// A Sender Report without report blocks.
    public static func senderReport(ssrc: UInt32, ntp: UInt64, rtpTimestamp: UInt32, packets: UInt32,
                                    octets: UInt32) -> [UInt8] {
        var b: [UInt8] = [version2, senderReportType]
        b.append(be: UInt16(6)) // length in words, minus one
        b.append(be: ssrc)
        b.append(be: ntp)
        b.append(be: rtpTimestamp)
        b.append(be: packets)
        b.append(be: octets)
        return b
    }

    /// A NACK: packet `packet` of frame `frame` (low 8 bits) is missing, and so is `packet + 1 + n` for each bit `n`
    /// of `more`; `packet` allPackets means the whole frame.
    public struct Nack: Equatable {
        public var frame: UInt8
        public var packet: UInt16
        public var more: UInt8

        public init(frame: UInt8, packet: UInt16, more: UInt8) {
            self.frame = frame
            self.packet = packet
            self.more = more
        }

        /// The packet ids it names, in a frame whose last packet id is `last`.
        public func packets(last: UInt16) -> [UInt16] {
            if packet == allPackets { return Array(0...last) }
            let ids = [Int(packet)] + (0..<8).filter { more & (1 << $0) != 0 }.map { Int(packet) + 1 + $0 }
            return ids.filter { $0 <= Int(last) }.map { UInt16($0) }
        }
    }

    public enum Item: Equatable {
        /// A Receiver Report's block about stream `to`: our report it saw last and how long ago (1/65536 s).
        case report(to: UInt32, lastReport: UInt32, since: UInt32)
        case pictureLoss(sender: UInt32)
        /// Frames after the checkpoint already complete, as offsets from it (2 and up), in `acks`.
        case feedback(sender: UInt32, checkpoint: UInt8, delayMs: UInt16, nacks: [Nack], acks: [UInt32])

        /// Whether it is about our stream `ssrc`.
        public func forStream(_ ssrc: UInt32) -> Bool {
            switch self {
            case .report(let to, _, _): return to == ssrc
            case .pictureLoss(let s), .feedback(let s, _, _, _, _): return s == ssrc
            }
        }
    }

    /// What a compound packet says; parts we do not use (extended reports, receiver logs) and broken ones are skipped.
    public static func parse(_ data: [UInt8]) -> [Item] {
        var out: [Item] = []
        var at = 0
        while data.count - at >= 4, data[at] & 0xc0 == version2 {
            let size = (Int(data.be16(at + 2)) + 1) * 4
            guard at + size <= data.count else { break }
            let p = Array(data[at..<at + size])
            at += size
            func be32(_ i: Int) -> UInt32? { i + 4 <= p.count ? p.be32(i) : nil }
            switch (p[1], p[0] & 0x1f) {
            case (receiverReportType, let n) where n >= 1:
                if let to = be32(8), let last = be32(24), let since = be32(28) {
                    out.append(.report(to: to, lastReport: last, since: since))
                }
            case (payloadSpecific, pictureLossFormat):
                if let s = be32(8) { out.append(.pictureLoss(sender: s)) }
            case (payloadSpecific, feedbackFormat) where p.count >= 20 && Array(p[12..<16]) == cast:
                let count = Int(p[17])
                var i = 20
                var nacks: [Nack] = []
                for _ in 0..<count {
                    guard i + 4 <= p.count else { break }
                    nacks.append(Nack(frame: p[i], packet: p.be16(i + 1), more: p[i + 3]))
                    i += 4
                }
                var acks: [UInt32] = []
                if i + 4 <= p.count, Array(p[i..<i + 4]) == cst2 {
                    let n = i + 5 < p.count ? Int(p[i + 5]) : 0
                    let bits = p[min(i + 6, p.count)..<min(i + 6 + n, p.count)]
                    for (k, byte) in bits.enumerated() {
                        for bit in 0..<8 where byte & (1 << bit) != 0 { acks.append(UInt32(2 + k * 8 + bit)) }
                    }
                }
                out.append(.feedback(sender: be32(8) ?? 0, checkpoint: p[16], delayMs: p.be16(18), nacks: nacks,
                                     acks: acks))
            default:
                break
            }
        }
        return out
    }

    /// The full frame id with low bits `low` that is `newest` or the closest before it.
    public static func expand(_ low: UInt8, newest: Int64) -> Int64 {
        newest - Int64(UInt8(truncatingIfNeeded: newest) &- low)
    }

    /// The full frame id with low bits `low` that comes after `checkpoint` (a NACK's or an ACK's frame), within 255.
    public static func after(_ low: UInt8, checkpoint: Int64) -> Int64? {
        let n = low &- UInt8(truncatingIfNeeded: checkpoint)
        return n == 0 ? nil : checkpoint + Int64(n)
    }

    /// The round trip (µs) from a report sent at `sentUS` that the receiver held `since` (1/65536 s) before answering
    /// at `nowUS`; at least 75 µs.
    public static func roundTripUS(sentUS: UInt64, nowUS: UInt64, since: UInt32) -> UInt64 {
        let held = UInt64(since) * 1_000_000 / 65_536
        let elapsed = nowUS > sentUS ? nowUS - sentUS : 0
        return max(75, elapsed > held ? elapsed - held : 0)
    }

    // MARK: - the receiver's side, for a test receiver

    /// Cast feedback from `receiver` to stream `sender`, with ACKs of frames `checkpoint + n` for each `n` in `acks`
    /// (2 and up).
    public static func feedback(receiver: UInt32, sender: UInt32, checkpoint: UInt8, delayMs: UInt16, nacks: [Nack],
                                acks: [UInt32]) -> [UInt8] {
        var b: [UInt8] = [version2 | feedbackFormat, payloadSpecific, 0, 0]
        b.append(be: receiver)
        b.append(be: sender)
        b += cast
        b.append(checkpoint)
        b.append(UInt8(nacks.count))
        b.append(be: delayMs)
        for n in nacks {
            b.append(n.frame)
            b.append(be: n.packet)
            b.append(n.more)
        }
        if let top = acks.max() {
            // Bit n is frame checkpoint + 2 + n; 2 bytes, then 4 at a time: the packet stays a whole number of words.
            var bits = [UInt8](repeating: 0, count: max(2, (Int(top) - 2) / 8 + 1))
            while bits.count > 2 && (bits.count - 2) % 4 != 0 { bits.append(0) }
            for n in acks.map({ Int($0) - 2 }) { bits[n / 8] |= 1 << (n % 8) }
            b += cst2
            b.append(0)
            b.append(UInt8(bits.count))
            b += bits
        }
        let words = UInt16(b.count / 4 - 1)
        b[2] = UInt8(words >> 8)
        b[3] = UInt8(words & 0xff)
        return b
    }

    public static func pictureLoss(receiver: UInt32, sender: UInt32) -> [UInt8] {
        var b: [UInt8] = [version2 | pictureLossFormat, payloadSpecific, 0, 2]
        b.append(be: receiver)
        b.append(be: sender)
        return b
    }

    /// A Receiver Report with one block: `lastReport` seen `since` (1/65536 s) ago.
    public static func receiverReport(receiver: UInt32, to: UInt32, lastReport: UInt32, since: UInt32) -> [UInt8] {
        var b: [UInt8] = [version2 | 1, receiverReportType, 0, 7]
        b.append(be: receiver)
        b.append(be: to)
        b += [UInt8](repeating: 0, count: 12) // loss, highest sequence, jitter
        b.append(be: lastReport)
        b.append(be: since)
        return b
    }

    /// A Sender Report's SSRC, NTP time and RTP timestamp.
    public static func parseSenderReport(_ b: [UInt8]) -> (ssrc: UInt32, ntp: UInt64, rtp: UInt32)? {
        guard b.count >= 28, b[0] & 0xc0 == version2, b[1] == senderReportType else { return nil }
        return (b.be32(4), b.be64(8), b.be32(16))
    }
}
