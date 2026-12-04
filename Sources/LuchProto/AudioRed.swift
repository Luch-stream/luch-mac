// Redundant sound (PROTOCOL.md 4, audio; luch-android AudioRed.java is the model, byte for byte): each sound packet
// also carries earlier frames again, exactly as they went out (their own header, their sealed payload), so a frame
// lost on the way is still played from a later packet. With flags bit5 set, after the frame's `frame length` bytes:
// a u8 count, then per copy its 24-byte header and its payload (that header's frame length). Copies are of frames n−2
// and n−4 with 5 ms frames, so that two lost in a row are repaired too, n−1 and n−2 with 10 ms ones, n−1 with longer
// ones: each repair comes 10 to 20 ms after the frame. A copy that does not fit the datagram (raw PCM's 5 ms frames
// never do) is left out. Only to receivers whose welcome has `hw.audio_red`; older ones never look past the frame.
//
// Sealed copies go as the bytes that went the first time: the same nonce over the same plaintext, nothing new for
// anyone to learn.
// SPDX-License-Identifier: GPL-3.0-or-later

extension PacketFlags {
    /// Redundant copies of earlier sound frames follow the frame (audio only).
    public static let red = PacketFlags(rawValue: 1 << 5)
}

public struct AudioRed: Sendable {
    /// The most of a datagram a packet with copies may take: the header and one shard.
    public static let maxDatagram = Proto.headerSize + Proto.shardSize
    /// Frames further back than this are never copies.
    public static let maxBack = 8

    /// Which frames back are copied for frames of `frameMs`.
    public static func distances(frameMs: Int) -> [Int] {
        if frameMs <= 5 { return [2, 4] }
        if frameMs <= 10 { return [1, 2] }
        return [1]
    }

    // MARK: the sender's side

    private let back: [Int]
    /// The packets as they went (header and payload, no copies), by sequence modulo the slots.
    private var sent: [[UInt8]?] = Array(repeating: nil, count: maxBack + 1)
    private var sentSeq: [UInt32?] = Array(repeating: nil, count: maxBack + 1)

    public init(frameMs: Int) {
        back = Self.distances(frameMs: frameMs)
    }

    /// Appends the copies to `packet`, which is frame `seq` as it goes out (its header already has `.red`), and keeps
    /// the frame for later packets.
    public mutating func append(to packet: inout [UInt8], seq: UInt32) {
        let frame = packet
        var copies: [UInt8] = []
        var count: UInt8 = 0
        for d in back {
            // Numbers wrap: the frame d before 0 is 2³² − d, kept only if it was sent.
            guard let c = copy(seq &- UInt32(d)),
                  packet.count + 1 + copies.count + c.count <= Self.maxDatagram else { continue }
            copies += c
            count += 1
        }
        packet.append(count)
        packet += copies
        let slot = Int(seq % UInt32(sent.count))
        sent[slot] = frame
        sentSeq[slot] = seq
    }

    private func copy(_ seq: UInt32) -> [UInt8]? {
        let slot = Int(seq % UInt32(sent.count))
        return sentSeq[slot] == seq ? sent[slot] : nil
    }

    // MARK: the receiver's side

    /// One copy found in a packet: where its header and its payload are.
    public struct Copy: Equatable, Sendable {
        public let header: Range<Int>
        public let payload: Range<Int>
    }

    /// The copies in `datagram` (its frame ending at `frameEnd`, the datagram at `end`). A trailer that does not add
    /// up is ignored from where it stops making sense.
    public static func copies(in datagram: [UInt8], frameEnd: Int, end: Int) -> [Copy] {
        guard frameEnd < end, end <= datagram.count else { return [] }
        let count = Int(datagram[frameEnd])
        var at = frameEnd + 1
        var found: [Copy] = []
        while found.count < count, at + Proto.headerSize <= end {
            let len = Int(datagram.be32(at + 16))
            guard datagram[at] == MediaKind.audio.rawValue, len > 0, len <= end - at - Proto.headerSize else { break }
            found.append(Copy(header: at..<(at + Proto.headerSize),
                              payload: (at + Proto.headerSize)..<(at + Proto.headerSize + len)))
            at += Proto.headerSize + len
        }
        return found
    }
}
