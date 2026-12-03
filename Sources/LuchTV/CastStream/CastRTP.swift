// Cast Streaming's RTP: an encrypted frame is cut into packets, each with the RTP header (version 2, the marker on
// the last packet, payload type, sequence number, timestamp, SSRC) and Cast's own header: key frame and "reference
// frame id follows" bits, the extension count, the frame id's low 8 bits, the packet id, the last packet id and the
// referenced frame's low 8 bits. The first packet of a frame may carry the adaptive-latency extension, the new
// playout delay in ms. Layout as in Open Screen's `rtp_defines.h` and `RtpPacketizer`; as luchd's cast_stream/rtp.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum CastRTP {
    /// The most an RTP packet may be: Ethernet's 1500 minus the IPv4 and UDP headers (Open Screen's choice too).
    public static let maxPacket = 1500 - 20 - 8
    /// RTP header (12) and Cast header with the reference frame id (7).
    static let baseHeader = 12 + 7
    /// The adaptive-latency extension: its type and size (2 bytes), then the delay.
    static let latencyExtension = 4
    /// Payload bytes per packet. Every packet but the last is this full, whether the first carries the extension or
    /// not, so packet `n` always holds the bytes from `n * maxPayload` on.
    public static let maxPayload = maxPacket - baseHeader - latencyExtension
    /// The most packets a frame may have (0xffff means "all of them" in a NACK).
    public static let maxPackets = 0xfffe

    static let version2: UInt8 = 0x80
    static let marker: UInt8 = 0x80
    static let keyFrame: UInt8 = 0x80
    static let hasReference: UInt8 = 0x40
    static let extensionCount: UInt8 = 0x3f
    static let adaptiveLatency: UInt16 = 1
    /// The extension's 16 bits: 6 of type, 10 of size.
    static let sizeBits: UInt16 = 10

    /// A frame as it goes out: encrypted, with its ids.
    public struct Frame {
        public var id: UInt32
        /// The frame it is decoded from; a key frame names itself.
        public var referenced: UInt32
        public var key: Bool
        public var rtpTimestamp: UInt32
        /// A new playout delay for the receiver from this frame on, in ms; 0 for none.
        public var newDelayMs: UInt16
        public var data: [UInt8]

        public init(id: UInt32, referenced: UInt32, key: Bool, rtpTimestamp: UInt32, newDelayMs: UInt16, data: [UInt8]) {
            self.id = id
            self.referenced = referenced
            self.key = key
            self.rtpTimestamp = rtpTimestamp
            self.newDelayMs = newDelayMs
            self.data = data
        }

        /// How many packets it takes: at least one, even for no bytes at all.
        public var packets: Int { max(1, (data.count + maxPayload - 1) / maxPayload) }

        /// Packet `packetID` of the frame with sequence number `seq`.
        public func packet(_ packetID: UInt16, payloadType: UInt8, ssrc: UInt32, seq: UInt16) -> [UInt8] {
            let last = UInt16(packets - 1)
            let latency = packetID == 0 && newDelayMs > 0
            let start = min(Int(packetID) * maxPayload, data.count)
            let end = min(start + maxPayload, data.count)
            var p: [UInt8] = []
            p.reserveCapacity(baseHeader + latencyExtension + end - start)
            p.append(version2)
            p.append((packetID == last ? marker : 0) | payloadType & 0x7f)
            p.append(be: seq)
            p.append(be: rtpTimestamp)
            p.append(be: ssrc)
            p.append((key ? keyFrame : 0) | hasReference | (latency ? 1 : 0))
            p.append(UInt8(truncatingIfNeeded: id))
            p.append(be: packetID)
            p.append(be: last)
            p.append(UInt8(truncatingIfNeeded: referenced))
            if latency {
                p.append(be: adaptiveLatency << sizeBits | 2)
                p.append(be: newDelayMs)
            }
            p.append(contentsOf: data[start..<end])
            return p
        }
    }

    /// One packet as a receiver reads it (the fake receiver's).
    public struct Packet: Equatable {
        public var payloadType: UInt8
        public var seq: UInt16
        public var rtpTimestamp: UInt32
        public var ssrc: UInt32
        public var key: Bool
        /// Low 8 bits of the frame id and of the referenced frame's (the frame before when the packet does not say).
        public var frame: UInt8
        public var referenced: UInt8
        public var packetID: UInt16
        public var lastPacketID: UInt16
        /// From the adaptive-latency extension; 0 when there is none.
        public var newDelayMs: UInt16
        public var payload: [UInt8]
    }

    /// Reads a Cast RTP packet; nil for anything else or a broken one (RTCP, a packet id past the last).
    public static func parse(_ b: [UInt8]) -> Packet? {
        guard b.count >= baseHeader - 1, b[0] == version2, !(200...207).contains(b[1]) else { return nil }
        let flags = b[12]
        let frame = b[13]
        let packetID = b.be16(14), last = b.be16(16)
        guard packetID <= last, Int(last) < maxPackets else { return nil }
        var at = 18
        let referenced: UInt8
        if flags & hasReference != 0 {
            guard b.count > 18 else { return nil }
            referenced = b[18]
            at += 1
        } else {
            referenced = flags & keyFrame != 0 ? frame : frame &- 1
        }
        var newDelay: UInt16 = 0
        for _ in 0..<Int(flags & extensionCount) {
            guard at + 2 <= b.count else { return nil }
            let head = b.be16(at)
            let size = Int(head & ((1 << sizeBits) - 1))
            guard at + 2 + size <= b.count else { return nil }
            if head >> sizeBits == adaptiveLatency && size == 2 { newDelay = b.be16(at + 2) }
            at += 2 + size
        }
        return Packet(payloadType: b[1] & 0x7f, seq: b.be16(2), rtpTimestamp: b.be32(4), ssrc: b.be32(8),
                      key: flags & keyFrame != 0, frame: frame, referenced: referenced, packetID: packetID,
                      lastPacketID: last, newDelayMs: newDelay, payload: Array(b[at...]))
    }
}

extension Array where Element == UInt8 {
    mutating func append<T: FixedWidthInteger>(be v: T) {
        Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) }
    }

    func be16(_ i: Int) -> UInt16 { UInt16(self[i]) << 8 | UInt16(self[i + 1]) }
    func be32(_ i: Int) -> UInt32 { UInt32(be16(i)) << 16 | UInt32(be16(i + 2)) }
    func be64(_ i: Int) -> UInt64 { UInt64(be32(i)) << 32 | UInt64(be32(i + 4)) }
}
