// Unsigned big integers for SRP-6a (SRP.swift): only what it needs, which is bytes in and out, add, subtract,
// multiply, a remainder, and powers modulo an odd number. CryptoKit has no big integers and Security.framework's are
// not public, so this is ours. Powers use Montgomery multiplication on 64-bit limbs (CIOS); a remainder is plain
// shift-and-subtract, which is slow but needed only a few times per pairing. Not constant-time: the pairing code a TV
// shows is good for one try, and nothing here runs for long enough to be timed from the network.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

struct BigUInt: Equatable, Comparable, CustomStringConvertible, Sendable {
    /// Little-endian 64-bit limbs, no zero limbs at the top (zero is no limbs).
    private(set) var limbs: [UInt64]

    init(limbs: [UInt64]) {
        self.limbs = limbs
        normalize()
    }

    init(_ v: UInt64) {
        self.init(limbs: [v])
    }

    /// From big-endian bytes.
    init<B: Collection>(bytes: B) where B.Element == UInt8 {
        let b = Array(bytes)
        var out = [UInt64](repeating: 0, count: (b.count + 7) / 8)
        for (i, byte) in b.reversed().enumerated() {
            out[i / 8] |= UInt64(byte) << (UInt64(i % 8) * 8)
        }
        self.init(limbs: out)
    }

    /// From hex digits; spaces and line breaks are skipped.
    init?(hex: String) {
        let digits = hex.filter { !$0.isWhitespace }
        guard !digits.isEmpty, digits.allSatisfy(\.isHexDigit) else { return nil }
        let padded = digits.count % 2 == 1 ? "0" + digits : digits
        var bytes: [UInt8] = []
        var i = padded.startIndex
        while i < padded.endIndex {
            let j = padded.index(i, offsetBy: 2)
            bytes.append(UInt8(padded[i..<j], radix: 16)!)
            i = j
        }
        self.init(bytes: bytes)
    }

    private mutating func normalize() {
        while limbs.last == 0 { limbs.removeLast() }
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 64 + (64 - top.leadingZeroBitCount)
    }

    func bit(_ i: Int) -> Bool {
        let l = i / 64
        return l < limbs.count && (limbs[l] >> UInt64(i % 64)) & 1 == 1
    }

    /// Big-endian bytes without leading zeros (zero is no bytes), as SRP hashes A, B and S.
    var bytes: [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(limbs.count * 8)
        for l in limbs.reversed() {
            for s in stride(from: 56, through: 0, by: -8) { out.append(UInt8(truncatingIfNeeded: l >> UInt64(s))) }
        }
        return Array(out.drop { $0 == 0 })
    }

    /// Big-endian bytes, zeros in front up to `length`.
    func bytes(padded length: Int) -> [UInt8] {
        let b = bytes
        return [UInt8](repeating: 0, count: max(0, length - b.count)) + b
    }

    var description: String { bytes.map { String(format: "%02X", $0) }.joined() }

    static func < (a: BigUInt, b: BigUInt) -> Bool { compare(a.limbs, b.limbs) < 0 }

    private static func compare(_ a: [UInt64], _ b: [UInt64]) -> Int {
        let (na, nb) = (significant(a), significant(b))
        if na != nb { return na < nb ? -1 : 1 }
        var i = na - 1
        while i >= 0 {
            if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
            i -= 1
        }
        return 0
    }

    private static func significant(_ a: [UInt64]) -> Int {
        var n = a.count
        while n > 0 && a[n - 1] == 0 { n -= 1 }
        return n
    }

    static func + (a: BigUInt, b: BigUInt) -> BigUInt {
        var out = [UInt64](repeating: 0, count: max(a.limbs.count, b.limbs.count) + 1)
        var carry: UInt64 = 0
        for i in 0..<(out.count - 1) {
            let x = i < a.limbs.count ? a.limbs[i] : 0
            let y = i < b.limbs.count ? b.limbs[i] : 0
            let (s1, o1) = x.addingReportingOverflow(y)
            let (s2, o2) = s1.addingReportingOverflow(carry)
            out[i] = s2
            carry = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        out[out.count - 1] = carry
        return BigUInt(limbs: out)
    }

    /// `a - b`; `a` must not be smaller.
    static func - (a: BigUInt, b: BigUInt) -> BigUInt {
        precondition(a >= b, "BigUInt subtraction below zero")
        var out = a.limbs
        subtract(&out, b.limbs)
        return BigUInt(limbs: out)
    }

    /// `a -= b` in place over limbs, `a >= b`.
    private static func subtract(_ a: inout [UInt64], _ b: [UInt64]) {
        var borrow: UInt64 = 0
        for i in 0..<a.count {
            let y = i < b.count ? b[i] : 0
            let (d1, o1) = a[i].subtractingReportingOverflow(y)
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            a[i] = d2
            borrow = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
    }

    static func * (a: BigUInt, b: BigUInt) -> BigUInt {
        if a.isZero || b.isZero { return BigUInt(0) }
        var out = [UInt64](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            for j in 0..<b.limbs.count {
                let (hi, lo) = a.limbs[i].multipliedFullWidth(by: b.limbs[j])
                let (s1, o1) = lo.addingReportingOverflow(out[i + j])
                let (s2, o2) = s1.addingReportingOverflow(carry)
                out[i + j] = s2
                carry = hi &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
            }
            out[i + b.limbs.count] = carry
        }
        return BigUInt(limbs: out)
    }

    /// The remainder of `self` divided by `m` (bit by bit).
    func mod(_ m: BigUInt) -> BigUInt {
        precondition(!m.isZero, "BigUInt remainder by zero")
        if self < m { return self }
        var r = [UInt64](repeating: 0, count: m.limbs.count + 1)
        for i in stride(from: bitWidth - 1, through: 0, by: -1) {
            // r = r * 2 + bit i
            var carry: UInt64 = bit(i) ? 1 : 0
            for k in 0..<r.count {
                let next = r[k] >> 63
                r[k] = r[k] << 1 | carry
                carry = next
            }
            if Self.compare(r, m.limbs) >= 0 { Self.subtract(&r, m.limbs) }
        }
        return BigUInt(limbs: r)
    }

    /// `self ^ e mod m`, `m` odd.
    func power(_ e: BigUInt, modulo m: BigUInt) -> BigUInt {
        Montgomery(m).power(self.mod(m), e)
    }
}

/// Multiplication modulo an odd `m` in Montgomery form (R = 2^(64·n)).
struct Montgomery: Sendable {
    let m: [UInt64]
    let n: Int
    /// -m⁻¹ mod 2^64.
    let inv: UInt64
    /// R² mod m: what takes a number into the form.
    let r2: [UInt64]

    init(_ modulus: BigUInt) {
        precondition(modulus.limbs.first.map { $0 & 1 == 1 } ?? false, "Montgomery needs an odd modulus")
        m = modulus.limbs
        n = m.count
        // Newton's iteration doubles the correct low bits each time: 3 (an odd number is its own inverse mod 8),
        // then 6, 12, 24, 48, 96.
        var x = m[0]
        for _ in 0..<5 { x = x &* (2 &- m[0] &* x) }
        inv = 0 &- x
        var big = [UInt64](repeating: 0, count: 2 * n + 1)
        big[2 * n] = 1
        r2 = Self.pad(BigUInt(limbs: big).mod(modulus).limbs, n)
    }

    static func pad(_ a: [UInt64], _ n: Int) -> [UInt64] {
        a.count >= n ? Array(a.prefix(n)) : a + [UInt64](repeating: 0, count: n - a.count)
    }

    /// a·b·R⁻¹ mod m, for a and b below m (n limbs each).
    func multiply(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var t = [UInt64](repeating: 0, count: n + 2)
        t.withUnsafeMutableBufferPointer { t in
            a.withUnsafeBufferPointer { a in
                b.withUnsafeBufferPointer { b in
                    m.withUnsafeBufferPointer { m in
                        for i in 0..<n {
                            var c: UInt64 = 0
                            let bi = b[i]
                            for j in 0..<n {
                                let (hi, lo) = a[j].multipliedFullWidth(by: bi)
                                let (s1, o1) = lo.addingReportingOverflow(t[j])
                                let (s2, o2) = s1.addingReportingOverflow(c)
                                t[j] = s2
                                c = hi &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
                            }
                            let (s, o) = t[n].addingReportingOverflow(c)
                            t[n] = s
                            t[n + 1] = o ? 1 : 0
                            let q = t[0] &* inv
                            let (hi0, lo0) = q.multipliedFullWidth(by: m[0])
                            let (_, z) = lo0.addingReportingOverflow(t[0])
                            c = hi0 &+ (z ? 1 : 0)
                            for j in 1..<n {
                                let (hi, lo) = q.multipliedFullWidth(by: m[j])
                                let (s1, o1) = lo.addingReportingOverflow(t[j])
                                let (s2, o2) = s1.addingReportingOverflow(c)
                                t[j - 1] = s2
                                c = hi &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
                            }
                            let (s3, o3) = t[n].addingReportingOverflow(c)
                            t[n - 1] = s3
                            t[n] = t[n + 1] &+ (o3 ? 1 : 0)
                        }
                    }
                }
            }
        }
        // Below 2m now: once more m off when it is not below m.
        var out = Array(t[0...n])
        var ge = out[n] != 0
        if !ge {
            ge = true
            for i in stride(from: n - 1, through: 0, by: -1) where out[i] != m[i] {
                ge = out[i] > m[i]
                break
            }
        }
        if ge {
            var borrow: UInt64 = 0
            for i in 0...n {
                let y = i < n ? m[i] : 0
                let (d1, o1) = out[i].subtractingReportingOverflow(y)
                let (d2, o2) = d1.subtractingReportingOverflow(borrow)
                out[i] = d2
                borrow = (o1 ? 1 : 0) + (o2 ? 1 : 0)
            }
        }
        return Array(out.prefix(n))
    }

    /// base^e mod m, `base` below m.
    func power(_ base: BigUInt, _ e: BigUInt) -> BigUInt {
        let one = Self.pad([1], n)
        var result = multiply(one, r2) // R mod m: 1 in the form
        let b = multiply(Self.pad(base.limbs, n), r2)
        // Four bits at a time: 16 powers of the base first.
        var table = [result, b]
        for _ in 2..<16 { table.append(multiply(table.last!, b)) }
        let bits = e.bitWidth
        var i = ((bits + 3) / 4) * 4 - 4
        while i >= 0 {
            for _ in 0..<4 { result = multiply(result, result) }
            var w = 0
            for k in 0..<4 where e.bit(i + k) { w |= 1 << k }
            if w != 0 { result = multiply(result, table[w]) }
            i -= 4
        }
        return BigUInt(limbs: multiply(result, one))
    }
}
