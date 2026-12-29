// Puts frames together from their shards, whatever order the network brings them in (PROTOCOL.md 4), a missing one
// from the parity shards. Two frames may be under way at once: a late datagram of the first does not break either.
// SPDX-License-Identifier: GPL-3.0-or-later

public struct FrameAssembler {
    public struct Frame {
        /// A header of the frame, for its seal (which leaves the index and the parity bit out).
        public var header: [UInt8]
        public var body: [UInt8]
        public var seq: UInt32
        public var idr: Bool
        /// Frames before this one never came whole.
        public var gap: Bool
        /// Shards put back from the parity.
        public var repaired: Int
    }

    private struct Partial {
        let seq: UInt32
        let header: [UInt8]
        let shards: Int
        let parity: Int
        let length: Int
        var body: [UInt8]
        var have: [Bool]
        var missing: Int
        var spare: [[UInt8]?]
        var idr = false
    }

    static let maxShards = 4096
    private var parts: [Partial] = []
    private var last: UInt32?
    private var before: UInt32?
    /// Frames given up unfinished because newer ones needed the room.
    public private(set) var evicted = 0

    public init() {}

    /// The frame just given did not open: a forged one must not move the numbers on.
    public mutating func refuse() { last = before }

    /// Whether `a` comes after `b` (the numbers wrap at 2^32).
    static func after(_ a: UInt32, _ b: UInt32) -> Bool {
        let ahead = a &- b
        return ahead != 0 && ahead < 1 << 31
    }

    /// A video datagram of `count` bytes; the frame it completes, if any.
    public mutating func take(_ d: [UInt8], count: Int) -> Frame? {
        guard count > Proto.headerSize, count <= d.count else { return nil }
        func be16(_ i: Int) -> Int { Int(d[i]) << 8 | Int(d[i + 1]) }
        func be32(_ i: Int) -> UInt32 { UInt32(be16(i)) << 16 | UInt32(be16(i + 2)) }
        let flags = PacketFlags(rawValue: d[1])
        let isParity = flags.contains(.parity)
        let (index, shards, parity, seq) = (be16(2), be16(4), be16(6), be32(8))
        let length = Int(be32(16))
        let size = Proto.shardSize
        guard shards > 0, shards <= Self.maxShards, parity <= shards, index < (isParity ? parity : shards),
              length > 0, length <= shards * size, length > (shards - 1) * size
        else { return nil }
        let n = count - Proto.headerSize
        // Every shard is full but the last: a short one would leave zeros in the middle of the picture.
        guard n >= (isParity || index < shards - 1 ? size : length - index * size) else { return nil }
        if let l = last, !Self.after(seq, l) {
            // Late, or a copy; from far behind it is a new numbering (a group's new timeline starts from 0).
            guard l &- seq > 256 else { return nil }
            last = nil
            parts = []
        }

        let at: Int
        if let i = parts.firstIndex(where: { $0.seq == seq }) {
            at = i
        } else {
            if parts.count >= 2 {
                let oldest = parts.indices.reduce(0) { Self.after(parts[$0].seq, parts[$1].seq) ? $1 : $0 }
                guard Self.after(seq, parts[oldest].seq) else { return nil }
                parts.remove(at: oldest)
                evicted += 1
            }
            parts.append(Partial(
                seq: seq, header: Array(d[0..<Proto.headerSize]), shards: shards, parity: parity, length: length,
                body: [UInt8](repeating: 0, count: shards * size), have: [Bool](repeating: false, count: shards),
                missing: shards, spare: [[UInt8]?](repeating: nil, count: parity)))
            at = parts.count - 1
        }
        guard parts[at].shards == shards, parts[at].parity == parity, parts[at].length == length else { return nil }
        if flags.contains(.idr) { parts[at].idr = true }
        if isParity {
            guard parts[at].spare[index] == nil else { return nil }
            parts[at].spare[index] = Array(d[Proto.headerSize..<(Proto.headerSize + size)])
        } else {
            guard !parts[at].have[index] else { return nil }
            parts[at].have[index] = true
            parts[at].missing -= 1
            let bytes = min(size, length - index * size)
            parts[at].body.withUnsafeMutableBytes { to in
                d.withUnsafeBytes { from in
                    UnsafeMutableRawBufferPointer(rebasing: to[(index * size)..<(index * size + bytes)])
                        .copyMemory(from: UnsafeRawBufferPointer(
                            rebasing: from[Proto.headerSize..<(Proto.headerSize + bytes)]))
                }
            }
        }
        var repaired = 0
        if parts[at].missing > 0 {
            guard parity > 0, let back = Self.repair(&parts[at]) else { return nil }
            repaired = back
        }
        let done = parts.remove(at: at)
        // An older one still under way can no longer be shown.
        parts.removeAll { !Self.after($0.seq, seq) }
        let gap = last.map { seq != $0 &+ 1 } ?? false
        before = last
        last = seq
        var body = done.body
        body.removeLast(body.count - length)
        return Frame(header: done.header, body: body, seq: seq, idr: done.idr, gap: gap, repaired: repaired)
    }

    /// Puts the missing shards back when every group lacks at most one and has its parity; how many, or nil.
    private static func repair(_ p: inout Partial) -> Int? {
        let size = Proto.shardSize
        guard p.missing <= p.parity else { return nil }
        let lost = p.have.indices.filter { !p.have[$0] }
        guard Set(lost.map { $0 % p.parity }).count == lost.count,
              lost.allSatisfy({ p.spare[$0 % p.parity] != nil })
        else { return nil }
        for i in lost {
            guard var shard = p.spare[i % p.parity] else { return nil }
            shard.withUnsafeMutableBytes { to in
                p.body.withUnsafeBytes { from in
                    for k in stride(from: i % p.parity, to: p.shards, by: p.parity) where k != i {
                        Fec.xor(to, UnsafeRawBufferPointer(rebasing: from[(k * size)..<((k + 1) * size)]))
                    }
                }
            }
            p.body.replaceSubrange((i * size)..<((i + 1) * size), with: shard)
            p.have[i] = true
        }
        p.missing = 0
        return lost.count
    }
}
