// Parity shards (PROTOCOL.md 4): parity shard j of P is the XOR of the frame's data shards i with i % P == j, the last
// one padded with zeros. One loss in each of the P groups is put back, so a run of up to P lost datagrams is too.
// SPDX-License-Identifier: GPL-3.0-or-later

public enum Fec {
    /// How many parity shards go with a frame of `data` shards: one for each ten, at least one.
    public static func count(data: Int) -> Int { data <= 0 ? 0 : (data + 9) / 10 }

    public static func parity(_ body: [UInt8], count: Int, size: Int = Proto.shardSize) -> [[UInt8]] {
        guard count > 0, !body.isEmpty else { return [] }
        var out = [[UInt8]](repeating: [UInt8](repeating: 0, count: size), count: count)
        body.withUnsafeBytes { from in
            for (i, at) in stride(from: 0, to: from.count, by: size).enumerated() {
                out[i % count].withUnsafeMutableBytes { to in
                    xor(to, UnsafeRawBufferPointer(rebasing: from[at..<min(at + size, from.count)]))
                }
            }
        }
        return out
    }

    /// `to` ^= `from`, eight bytes at a time.
    static func xor(_ to: UnsafeMutableRawBufferPointer, _ from: UnsafeRawBufferPointer) {
        let n = min(to.count, from.count)
        var i = 0
        while i + 8 <= n {
            let v = to.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                ^ from.loadUnaligned(fromByteOffset: i, as: UInt64.self)
            to.storeBytes(of: v, toByteOffset: i, as: UInt64.self)
            i += 8
        }
        while i < n {
            to[i] ^= from[i]
            i += 1
        }
    }
}
