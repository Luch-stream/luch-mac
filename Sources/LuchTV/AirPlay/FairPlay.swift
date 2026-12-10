// FairPlay SAP, the sender's side, and the AES of Apple's older AirPlay, ported from luch-win's
// src/tvs/airplay/fairplay.rs (luchd af200b7d): what an Apple TV 3, a Roku or a projector's AirPlay receiver (XGIMI's)
// needs before it mirrors.
//
// 1. `POST /fp-setup` m1 (16 bytes, `X-Apple-ET: 32`) answers m2 (142): the receiver's 128-byte SAP, encrypted in one
//    of four modes; m3 (164) carries ours, encrypted the same way, and a 20-byte exchange value of both; m4 (32)
//    repeats that value.
// 2. The stream's AES key is ours, random; `ekey` (72 bytes) wraps it for the receiver: a header, a random mask, the
//    key's length, an HMAC-SHA1 under a key of both SAPs, and the masked key under an AES key from m3 and the
//    receiver's SAP. `eiv` is our random IV. Both go at the root of the session's `SETUP` with `et` 32.
// 3. After the raw pair-verify (AirPlayRawPairing) the receiver hashes the key with the X25519 secret,
//    SHA-512(key || secret)[:16]; without it, it uses the key as it is (`streamKey`).
// 4. The picture: AES-128-CTR, one keystream over all frames, its key and IV SHA-512("AirPlayStreamKey<id>" || key)
//    and SHA-512("AirPlayStreamIV<id>" || key), first 16 bytes (`videoKeys`, `Ctr`). The sound: AES-128-CBC of each
//    packet's whole 16-byte blocks (`cbcEncrypt`).
//
// Ported from doubletake (https://github.com/omarroth/doubletake, `internal/airplay/fairplay*.go`, `fpsap*.go`, and
// its tests' vectors), Copyright Omar Roth, LGPL-3.0-or-later (Luch is GPL-3.0-or-later). doubletake says of itself
// that it rests on the reverse engineering of many others, UxPlay (https://github.com/FDH2/UxPlay) and the projects
// before it ("this project would not be possible without them").
// SPDX-License-Identifier: GPL-3.0-or-later
import CommonCrypto
import CryptoKit
import Foundation

private extension UInt8 {
    func wrappingAdd(_ o: UInt8) -> UInt8 { self &+ o }
    func wrappingSub(_ o: UInt8) -> UInt8 { self &- o }
    func wrappingMul(_ o: UInt8) -> UInt8 { self &* o }
    func wrappingNeg() -> UInt8 { 0 &- self }
}

enum FairPlay {
    // MARK: - the SAP hash: FairPlay's own, not a standard one

    static func rot(_ x: UInt8, _ n: UInt8) -> UInt8 {
        let s = n % 8
        return s == 0 ? x : x << s | x >> (8 - s)
    }

    static func rotateOrZero(_ x: UInt8, _ n: UInt8) -> UInt8 { n == 0 ? 0 : rot(x, n) }

    static func wideSeed(_ input: UInt8, _ count: UInt8) -> UInt8 {
        if count == 0 { return sapSeed[0] }
        let i = Int(input), c = Int(count)
        let right = c > 8 ? 0 : i >> (8 - c)
        return sapSeed[((i << c) | right) % sapSeed.count]
    }

    static func majority(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 { a ^ ((a ^ b) & (a ^ c)) }
    static func selectBits(_ mask: UInt8, _ ifSet: UInt8, _ ifClear: UInt8) -> UInt8 {
        ifClear ^ ((ifSet ^ ifClear) & mask)
    }
    static func square(_ v: UInt8) -> UInt8 { v &* v }
    static func cube(_ v: UInt8) -> UInt8 { v &* v &* v }

    static let sapHash0: [UInt8] = [
        0x96, 0x5f, 0xc6, 0x53, 0xf8, 0x46, 0xcc, 0x18, 0xdf, 0xbe, 0xb2, 0xf8, 0x38, 0x62, 0xec, 0x22,
        0x93, 0xd1, 0x20, 0x8f,
    ]
    static let sapMatrix0: [UInt8] = [
        0x43, 0x54, 0x62, 0x7a, 0x18, 0xc3, 0xd6, 0xb3, 0x9a, 0x56, 0xf6, 0x1c, 0x14, 0x3f, 0x0c, 0x1d,
        0x3b, 0x36, 0x83, 0xb1, 0x39, 0x51, 0x4a, 0xaa, 0x09, 0x3e, 0xfe, 0x44, 0xaf, 0xde, 0xc3, 0x20,
        0x9d, 0x42, 0xb8,
    ]
    static let sapSeed: [UInt8] = [
        0xed, 0x25, 0xd1, 0xbb, 0xbc, 0x27, 0x9f, 0x02, 0xa2, 0xa9, 0x11, 0x00, 0x0c, 0xb3, 0x52, 0xc0,
        0xbd, 0xe3, 0x1b, 0x49, 0xc7,
    ]

    /// The SAP hash of the 64-byte block at `off`.
    static func sapHash(_ block: [UInt8], at off: Int = 0) -> [UInt8] {
        var hash = sapHash0
        var matrix = sapMatrix0
        var aux = [UInt8](repeating: 0, count: 10)
        var work = [UInt8](repeating: 0, count: 210)
        // The input in reversed four-byte groups, repeated.
        for i in 0..<210 { work[i] = block[off + ((i & 63) ^ 3)] }
        // The index's u32 underflow changes the first of the four passes.
        for i in UInt32(0)..<840 {
            func at(_ d: UInt32) -> Int { Int((i &- d) % 210) }
            let (x, y, z, w) = (work[at(155)], work[at(57)], work[at(13)], work[Int(i % 210)])
            work[Int(i % 210)] = (rot(y, 5) &+ (rot(z, 3) ^ w)) &- rot(x, 7)
        }
        nonlinearCircuit(&hash, &matrix, &aux, &work)
        var out = [UInt8](repeating: 0, count: 16)
        out.replaceSubrange(0..<3, with: aux[0..<3])
        out.replaceSubrange(4..<11, with: aux[3...])
        for i in 0..<16 { out[i] = out[i] &+ 0xe1 }
        out[3] = 0x3d
        out[11] = 0x3c
        out[10] ^= aux[3] ^ 133
        for (i, w) in work.enumerated() {
            var v = w
            if i < matrix.count { v ^= matrix[i] }
            if i < hash.count { v ^= hash[i] }
            out[i & 15] ^= v
        }
        for i in 0..<256 {
            let v = rot(out[(i + 16 - 7) & 15], 1) ^ rot(out[(i + 16 - 5) & 15], 6) ^ rot(out[(i + 16 - 1) & 15], 5)
            out[i & 15] ^= v
        }
        return out
    }

    /// The hash's nonlinear part. Byte arithmetic wraps unless widened before a division or an index (as the Go it was
    /// ported from: its operator precedence is spelled out in parentheses, so Swift's reads it the same).
    // swiftlint:disable:next function_body_length
    static func nonlinearCircuit(_ hash: inout [UInt8], _ matrix: inout [UInt8], _ aux: inout [UInt8],
                                 _ work: inout [UInt8]) {
        func si(_ i: UInt8) -> UInt8 { sapSeed[Int(i) % 21] }
        func hi(_ i: UInt8) -> UInt8 { hash[Int(i) % 20] }
        func h(_ i: Int) -> UInt8 { hi(work[i]) }
        func m(_ i: Int) -> UInt8 { matrix[Int(work[i]) % 35] }
        func s(_ i: Int) -> UInt8 { si(work[i]) }
        func ma(_ i: Int) -> UInt8 { matrix[Int(aux[i]) % 35] }
        let (selectBits, rotateOrZero, wideSeed, majority) = (Self.selectBits, Self.rotateOrZero, Self.wideSeed,
                                                              Self.majority)
        let (rot, square, cube) = (Self.rot, Self.square, Self.cube)
        var v: UInt8 = 0
        v = selectBits(92, work[64], work[99] / 3) & wideSeed(s(206), 4)
        matrix[12] = UInt8(0x14).wrappingAdd(v)
        work[4] = UInt8(2).wrappingMul(square(work[99] / 5))
        v = square(m(203)).wrappingMul(work[190])
        work[153] ^= v
        hash[3] = 0x13 ^ ((s(205) >> 1) & 0x10)
        v = s(36) & ~9
        work[33] = work[33].wrappingSub(v)
        aux[5] = ((m(67) & ~2) | 1 | ((h(181) >> 6) & 2) | (hash[3] & 0x10)).wrappingSub(15)
        matrix[12] = 0x07
        work[2] = work[2].wrappingSub(64)
        hash[19] = s(58)
        aux[4] = UInt8(92).wrappingSub(m(32))
        aux[9] = m(15).wrappingAdd(0x9e)
        v = si(aux[9]) / 5
        work[34] = work[34].wrappingAdd(v)
        v = 0xe6 ^ ((hi(aux[9]) >> 1) & 0x66)
        hash[19] = hash[19].wrappingAdd(v)
        v = UInt8(3)
            .wrappingMul(rotateOrZero(work[72], s(190).wrappingNeg() & 7))
            .wrappingSub(UInt8(9).wrappingMul(s(126)))
        work[15] ^= v
        v = cube(m(181))
        hash[15] ^= v
        matrix[4] ^= work[202] / 3
        v = cube(majority(UInt8(92).wrappingSub(hi(aux[4])), ~work[105], 0xc6))
        matrix[1] = matrix[1].wrappingAdd(v)
        v = UInt8(truncatingIfNeeded: Int64(224 | (s(92) & 27)) * Int64(m(41)) / 3)
        hash[19] ^= v
        v = rotateOrZero(92, work[5].wrappingNeg() & 7)
        work[140] = work[140].wrappingAdd(v)
        v = majority(~work[4] ^ m(12), work[182], 192)
        matrix[12] = matrix[12].wrappingAdd(v)
        work[36] = work[36].wrappingAdd(125)
        work[124] = rot(majority(majority(work[138], hash[15], 74), h(43), 95), 4)
        let auxHash = hi(aux[9])
        aux[1] = 0x4c & ~(auxHash & (s(68) << 1))
        aux[2] = UInt8(222).wrappingSub(majority(
            UInt8(truncatingIfNeeded: (Int64(work[177]) + Int64(s(79))) >> 1),
            UInt8(truncatingIfNeeded: 3 * Int64(work[148]) / 5),
            matrix[1],
        ))
        v = ((ma(4) & ~0x60) | auxHash | 8).wrappingSub(rot(work[33], 2) | 128)
        matrix[16] = matrix[16].wrappingAdd(v)
        v = ma(2)
        hash[14] ^= v
        v = majority(
            rotateOrZero(si(h(201)), (m(112) << 1) & 6),
            ((h(208) & ~0x7c) | (h(164) & 0x7c)) / 5,
            37,
        )
        work[19] = work[19].wrappingAdd(v)
        matrix[8] = rotateOrZero(140, square(s(45)).wrappingNeg() & 7) ^ aux[4]
        work[190] = 56
        work[53] = ~((h(83) | 204) / 5)
        v = h(41)
        hash[13] = hash[13].wrappingAdd(v)
        hash[10] = majority(ma(4), work[2], aux[2]) / 15
        aux[3] = UInt8(92).wrappingSub(square(0x28 | (ma(1) & (0x12 | (s(2) & 4)))))
        let seedBits = si(aux[4])
        matrix[13] ^= seedBits
        aux[6] = UInt8(92).wrappingAdd(square(majority(m(179).wrappingSub(38), aux[2], 177)))
        let expansionBits = majority(aux[3].wrappingAdd(aux[4] & 74), ~seedBits, 121)
        v = m(89).wrappingAdd(majority(expansionBits ^ 0xa6, aux[4], 4))
        work[47] ^= v
        aux[7] = (seedBits / 3)
            .wrappingSub(ma(9))
            .wrappingSub(0x14 | (work[151] & ((aux[4] & 0x88) | 0x62)) | (aux[4] & 0x22))
        let expandedSelector = expansionBits ^ ((aux[4] & 0xca) >> 1) ^ 75
        v =
            0x80 | (majority(aux[7], work[151], 0x20) & 0x64) | (seedBits & 0x44) | (ma(9) & 0x1b)
        aux[9] = aux[9].wrappingAdd(v)
        matrix[33] ^= work[26]
        matrix[30] = ((aux[9] / 3).wrappingSub((aux[4] & ~8) | 0x13)) ^ h(122)
        work[22] = (m(90) & 0x1b) | 0x44
        let wide = Int64(selectBits(71, matrix[Int(expandedSelector) % 35], si(aux[5])))
        matrix[18] = matrix[18].wrappingAdd(UInt8(truncatingIfNeeded: (wide * wide * wide) >> 1))
        v = s(92)
        matrix[5] = matrix[5].wrappingSub(v)
        v = selectBits(aux[3], ma(3), selectBits(16, m(183), work[41]))
            .wrappingMul(selectBits(expandedSelector, h(59), work[17]))
        matrix[18] ^= v
        matrix[22] = majority(
            selectBits(hash[14] | 28, (work[7] & 28) | 0x82, h(93)),
            rotateOrZero(
                ma(4),
                rotateOrZero(work[11], m(28).wrappingNeg() & 7) & 7,
            ),
            matrix[33],
        )
        .wrappingAdd(74)
        v = majority(majority(aux[3], aux[4], 214), si(h(39) ^ 217), aux[6])
        hash[15] = hash[15].wrappingSub(v)
        let hash9 = hi(aux[9])
        let indexedHash = hi(((aux[4] / 3).wrappingSub(aux[9] | work[22]))
            ^ aux[6]
            ^ (((m(57) | hash9) & (0x52 | (aux[9] & 0x0d))) | (((m(57) & hash9) | aux[9]) & 0x20)))
        aux[6] = square(square(h(99))) | ma(9)
        v = rotateOrZero(h(151) | s(202), h(50) & 7).wrappingAdd(majority(
            h(4),
            UInt8(truncatingIfNeeded: (Int64(selectBits(matrix[16], indexedHash, m(138)))
                + Int64(selectBits(17, work[33], s(39)))) / 5),
            147,
        ))
        aux[1] = aux[1].wrappingAdd(v)
        aux[0] = selectBits(
            hash[10] & 7,
            ma(6) & h(209),
            selectBits(0x47, rotateOrZero(s(127), ma(6) & 7), si(ma(5)) << 1),
        )
        let selectedSquare = selectBits(198, square(m(14)), h(145) ^ aux[0])
        let seed9 = si(aux[9])
        let hash3 = hi(aux[3])
        v = ((hash3 << 1) & ((work[25] & 0x96) | (seed9 & 8))) | (seed9 & 0x40)
        matrix[2] = matrix[2].wrappingAdd(v)
        v = selectBits(34, work[97], ma(3) & (aux[0] ^ m(100)))
        matrix[14] = matrix[14].wrappingSub(v)
        v = majority(majority(s(17), hash3, aux[0]), work[50] / 3, 0x76) << 1
        work[23] ^= v
        hash[17] = 115
        hash[13] = ((majority(hi(aux[7]), work[10], 82) >> 1) & 0x68) | (h(39) & 0x17)
        v = work[113] & 9
        matrix[33] = matrix[33].wrappingSub(v)
        v = (aux[3] & ~0x20) | ((work[110] >> 1) & 0x20)
        matrix[28] = matrix[28].wrappingSub(v)
        work[95] = si(aux[3])
        hash[15] = majority(work[95].wrappingSub(48), ~work[184], 189)
            & cube(majority(aux[7], si(aux[1]), 0xaa))
        matrix[22] = matrix[22].wrappingAdd(work[183])
        v = UInt8(3).wrappingMul(s(1))
        aux[4] ^= v
        v = UInt8(198)
            .wrappingMul(majority(s(178), ma(1), 209))
            .wrappingMul(h(13))
            .wrappingMul(s(26) >> 1)
        aux[5] = aux[5].wrappingAdd(v)
        aux[8] = selectBits(10, ma(3), ma(9))
        v = selectBits(hash[15], aux[5] / 15, cube(hi(aux[6]) | 81))
        matrix[18] = matrix[18].wrappingSub(v)
        v = (si(hi(aux[1])) / 3).wrappingSub(h(160))
        aux[1] = aux[1].wrappingAdd(v)
        hash[16] = UInt8(147).wrappingSub(majority(
            aux[0],
            majority(
                s(69),
                work[172],
                aux[2].wrappingSub(selectedSquare).wrappingAdd(77),
            ),
            0xc2 | (aux[0] & 5),
        ))
        v = wideSeed(
            majority(s(155), work[105], 141),
            majority(s(168), h(29), 6) & 7,
        )
        hash[3] = hash[3].wrappingSub(v)
        work[5] = rotateOrZero(0x38, (h(61) / 5).wrappingNeg() & 7) ^ ((~ma(8)) / 5)
        work[198] = work[198].wrappingAdd(work[3])
        let wide2 = Int64(162 | ma(9))
        work[164] = work[164].wrappingAdd(UInt8(truncatingIfNeeded: wide2 * wide2 / 5))
        aux[2] = majority(
            rotateOrZero(139, aux[5].wrappingNeg() & 6),
            hi(aux[3]),
            12,
        ) | selectBits(95, cube(seed9), hi(aux[7]))
        v = (16 | ((work[103] | 60) & (aux[2] | (work[103] & 32)))) / 3
        matrix[12] = matrix[12].wrappingAdd(v)
        v = 0x12
            | (selectBits(aux[9], selectBits(matrix[8], work[35], aux[7]), aux[8] / 3)
                & (0x4d | ((work[172] >> 1) & 0x20)))
        work[143] = work[143].wrappingSub(v)
        matrix[29] = 162
        v = majority(
            m(149) ^ square(work[43]),
            selectBits(95, h(125), si(aux[1])) >> 1,
            115,
        )
        hash[15] = hash[15].wrappingAdd(v)
        v = hi(aux[7])
        aux[9] = aux[9].wrappingSub(v)
        v = square(rotateOrZero(
            ma(5),
            m(17).wrappingNeg().wrappingMul(m(17) & 1),
        ))
        hash[7] = hash[7].wrappingSub(v)
        v = cube(s(202)).wrappingSub(work[184])
        matrix[8] = matrix[8].wrappingAdd(v)
        hash[16] = (m(102) << 1) & 0x84
        aux[6] ^= si(aux[7]) >> 1
        v = h(191).wrappingSub(selectBits(177, si(si(aux[1])), s(80) << 1))
        hash[7] = hash[7].wrappingSub(v)
        hash[6] = h(119)
        hash[12] = (hi(aux[8]) ^ m(71).wrappingAdd(m(15)))
            & majority((work[118] & ~0x2c) | 2, square(hi(aux[9])), 27)
        let digestIndex = selectBits(
            0xa9,
            s(57).wrappingMul(231),
            majority(work[32], ma(1), 23),
        ) / 5
        let seedSample = si(aux[6])
        aux[5] = majority(
            (seedSample & 0x1c) | (h(82) & 0xa2) | (si(digestIndex) & 0x41),
            majority(cube(hi(aux[7])), work[82], 92),
            192,
        ) ^ digestIndex
        v = UInt8(2)
            .wrappingMul(hi(aux[9]))
            .wrappingMul(work[5])
            .wrappingSub(rotateOrZero(aux[4], seedSample & 7) & aux[3].wrappingAdd(110))
        matrix[25] ^= v
    }

    // MARK: - FairPlay's MD5: the standard rounds, big-endian words, the schedule changed after round 31

    enum Mutation { case swap, cycle, kdf }

    static let md5Shift: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9,
        14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15,
        21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ]

    static let md5K: [UInt32] = [
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
        0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
        0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
        0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
        0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
        0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
        0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
    ]

    static func be32(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(b[at]) << 24 | UInt32(b[at + 1]) << 16 | UInt32(b[at + 2]) << 8 | UInt32(b[at + 3])
    }

    static func le32(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }

    static func md5Compress(_ state: [UInt32], _ block: [UInt8], at off: Int = 0, _ mutation: Mutation) -> [UInt32] {
        var msg = (0..<16).map { be32(block, off + $0 * 4) }
        var (a, b, c, d) = (state[0], state[1], state[2], state[3])
        for round in 0..<64 {
            let f: UInt32, word: Int
            switch round {
            case 0..<16: (f, word) = ((b & c) | (~b & d), round)
            case 16..<32: (f, word) = ((d & b) | (~d & c), (5 * round + 1) & 15)
            case 32..<48: (f, word) = (b ^ c ^ d, (3 * round + 5) & 15)
            default: (f, word) = (c ^ (b | ~d), (7 * round) & 15)
            }
            let sum = a &+ f &+ md5K[round] &+ msg[word]
            let s = md5Shift[round]
            let rotated = sum << s | sum >> (32 - s)
            (a, b, c, d) = (d, b &+ rotated, b, c)
            if round == 31 { mutate(&msg, a, b, c, d, mutation) }
        }
        return [state[0] &+ a, state[1] &+ b, state[2] &+ c, state[3] &+ d]
    }

    static func mutate(_ msg: inout [UInt32], _ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ mutation: Mutation) {
        // Spelled out: as one array literal of shifts and masks the compiler gave up type-checking it in time.
        let low: [UInt32] = [a & 15, b & 15, c & 15, d & 15]
        let high: [UInt32] = [(a >> 4) & 15, (b >> 4) & 15, (c >> 4) & 15, (d >> 4) & 15]
        let nibbles: [Int] = (low + high).map { Int($0) }
        switch mutation {
        case .swap:
            for (i, j) in nibbles.enumerated() { msg.swapAt(i, j) }
        case .cycle:
            let first = msg[nibbles[0]]
            for i in 0..<nibbles.count - 1 { msg[nibbles[i]] = msg[nibbles[i + 1]] }
            msg[nibbles[7]] = first
        case .kdf:
            msg.swapAt(Int(a & 15), Int(b & 15))
            msg.swapAt(Int(c & 15), Int(d & 15))
            for shift: UInt32 in [4, 8, 12] { msg.swapAt(Int(a >> shift & 15), Int(b >> shift & 15)) }
        }
    }

    static func wordsLE(_ b: [UInt8]) -> [UInt32] { (0..<4).map { le32(b, $0 * 4) } }

    static func bytesBE(_ w: [UInt32]) -> [UInt8] {
        w.flatMap { [UInt8($0 >> 24), UInt8($0 >> 16 & 0xff), UInt8($0 >> 8 & 0xff), UInt8($0 & 0xff)] }
    }

    static func bytesLE(_ w: [UInt32]) -> [UInt8] {
        w.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8 & 0xff), UInt8($0 >> 16 & 0xff), UInt8($0 >> 24)] }
    }

    // MARK: - the SAP messages: inverse AES rounds with FairPlay's own middle round keys, CBC over 8 blocks

    static func gfMul(_ a0: UInt8, _ b0: UInt8) -> UInt8 {
        var (a, b, p): (UInt8, UInt8, UInt8) = (a0, b0, 0)
        while b != 0 {
            if b & 1 != 0 { p ^= a }
            let high = a & 0x80
            a <<= 1
            if high != 0 { a ^= 0x1b }
            b >>= 1
        }
        return p
    }

    static func xor16(_ s: inout [UInt8], _ k: [UInt8], at off: Int = 0) {
        for i in 0..<16 { s[i] ^= k[off + i] }
    }

    static func shiftRows(_ s: inout [UInt8], inverse: Bool) {
        let prev = s
        for row in 0..<4 {
            for col in 0..<4 {
                let from = inverse ? (col + 4 - row) & 3 : (col + row) & 3
                s[4 * col + row] = prev[4 * from + row]
            }
        }
    }

    static func mixColumns(_ s: inout [UInt8], inverse: Bool) {
        let m: [UInt8] = inverse ? [14, 11, 13, 9] : [2, 3, 1, 1]
        for col in 0..<4 {
            let o = col * 4
            let v = Array(s[o..<o + 4])
            for r in 0..<4 { s[o + r] = (0..<4).reduce(0) { $0 ^ gfMul(v[$1], m[($1 + 4 - r) & 3]) } }
        }
    }

    static let sbox: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 256)
        for (enc, plain) in T.INV_SBOX.enumerated() { t[Int(plain)] = UInt8(enc) }
        return t
    }()

    static func middleKey(_ mode: Int, _ round: Int) -> Int { (mode * 9 + round) * 16 }

    static func decryptBlock(_ s: inout [UInt8], mode: Int) {
        xor16(&s, T.MESSAGE_KEY10)
        for round in stride(from: 9, through: 1, by: -1) {
            shiftRows(&s, inverse: true)
            for i in 0..<16 { s[i] = T.INV_SBOX[Int(s[i])] }
            xor16(&s, T.MESSAGE_MIDDLE_KEYS, at: middleKey(mode, round - 1))
            mixColumns(&s, inverse: true)
        }
        shiftRows(&s, inverse: true)
        for i in 0..<16 { s[i] = T.INV_SBOX[Int(s[i])] }
        xor16(&s, T.MESSAGE_KEY0)
    }

    static func encryptBlock(_ s: inout [UInt8], mode: Int) {
        xor16(&s, T.MESSAGE_KEY0)
        for i in 0..<16 { s[i] = sbox[Int(s[i])] }
        shiftRows(&s, inverse: false)
        for round in 0..<9 {
            mixColumns(&s, inverse: false)
            xor16(&s, T.MESSAGE_MIDDLE_KEYS, at: middleKey(mode, round))
            for i in 0..<16 { s[i] = sbox[Int(s[i])] }
            shiftRows(&s, inverse: false)
        }
        xor16(&s, T.MESSAGE_KEY10)
    }

    static let modes = 4

    /// The 128 bytes of a SAP message's body (bytes 16..144 of `message`, its mode at byte 12), decrypted.
    static func decryptMessage(_ message: [UInt8]) -> [UInt8] {
        let mode = Int(message[12])
        var out = [UInt8](repeating: 0, count: 128)
        for block in 0..<8 {
            let start = 16 + block * 16
            var s = Array(message[start..<start + 16])
            decryptBlock(&s, mode: mode)
            for i in 0..<16 {
                out[block * 16 + i] = s[i] ^ (block == 0 ? T.MESSAGE_IV[mode * 16 + i] : message[start - 16 + i])
            }
        }
        return out
    }

    /// A SAP value encrypted in `mode`: the body of a message.
    static func encryptMessage(_ mode: UInt8, _ plain: [UInt8]) throws -> [UInt8] {
        let mode = Int(mode)
        guard mode < modes else { throw TVError("FairPlay mode \(mode) is unknown") }
        var out: [UInt8] = []
        var chain = Array(T.MESSAGE_IV[mode * 16..<mode * 16 + 16])
        for block in 0..<8 {
            var s = Array(plain[block * 16..<block * 16 + 16])
            xor16(&s, chain)
            encryptBlock(&s, mode: mode)
            out += s
            chain = s
        }
        return out
    }

    static func decryptBody(_ mode: UInt8, _ body: [UInt8]) throws -> [UInt8] {
        guard Int(mode) < modes else { throw TVError("FairPlay mode \(mode) is unknown") }
        var m = [UInt8](repeating: 0, count: 16) + body
        m[12] = mode
        return decryptMessage(m)
    }

    // MARK: - the key's wrapping

    static let sessionKey0: [UInt8] = [
        0xdc, 0xdc, 0xf3, 0xb9, 0x0b, 0x74, 0xdc, 0xfb, 0x86, 0x7f, 0xf7, 0x60, 0x16, 0x72, 0x90, 0x51,
    ]
    static let kdfPrefix: [UInt8] = [
        0xfa, 0x9c, 0xad, 0x4d, 0x4b, 0x68, 0x26, 0x8c, 0x7f, 0xf3, 0x88, 0x99, 0xde, 0x92, 0x2e, 0x95, 0x1e,
    ]
    static let kdfSuffix: [UInt8] = [
        0xec, 0x4e, 0x27, 0x5e, 0xfd, 0xf2, 0xe8, 0x30, 0x97, 0xae, 0x70, 0xfb, 0xe0, 0x00, 0x3f, 0x1c, 0x39,
    ]

    /// prefix || a || b || suffix, MD5-padded to 320 bytes.
    static func padded(_ prefix: [UInt8], _ a: [UInt8], _ b: [UInt8], _ suffix: [UInt8]) -> [UInt8] {
        var p = prefix + a + b + suffix
        let bits = UInt64(p.count) * 8
        p.append(0x80)
        p += [UInt8](repeating: 0, count: 312 - p.count)
        p += (0..<8).map { UInt8(bits >> (8 * UInt64($0)) & 0xff) }
        return p
    }

    /// The AES key that wraps ours: of the sender's SAP in `m3` and the receiver's.
    static func wrappingKey(_ receiverSAP: [UInt8], _ m3: [UInt8]) -> [UInt8] {
        let material = padded(kdfPrefix, decryptMessage(m3), receiverSAP, kdfSuffix)
        var state = wordsLE(sessionKey0)
        for off in stride(from: 0, to: material.count, by: 64) {
            let modified = md5Compress(state, material, at: off, .kdf)
            let hashed = wordsLE(sapHash(material, at: off))
            state = (0..<4).map { modified[$0] &+ hashed[$0] }
        }
        return bytesBE(state)
    }

    static let ekeyHeader: [UInt8] = Array("FPLY".utf8) + [1, 2, 1, 0, 0, 0, 0, 0x3c, 0, 0, 0, 0]

    static func hmacSHA1(_ key: [UInt8], _ msg: [UInt8]) -> [UInt8] {
        Array(HMAC<Insecure.SHA1>.authenticationCode(for: msg, using: SymmetricKey(data: key)))
    }

    /// The 72-byte `ekey` of `raw`: header, `mask`, length 16, HMAC-SHA1, AES(raw ^ mask).
    static func wrapKey(_ receiverSAP: [UInt8], _ m3: [UInt8], raw: [UInt8], mask: [UInt8]) throws -> [UInt8] {
        do { try record(m3, kind: 3, len: 152) } catch { throw TVError("m3: \(error.localizedDescription)") }
        guard Int(m3[12]) < modes else { throw TVError("FairPlay mode \(m3[12]) is unknown") }
        var ekey = ekeyHeader + mask + [0, 0, 0, 16]
        let mac = hmacSHA1(descriptor(decryptMessage(m3), receiverSAP), ekey + raw)
        ekey += mac
        ekey += aesBlock(wrappingKey(receiverSAP, m3), (0..<16).map { raw[$0] ^ mask[$0] }, encrypt: true)
        return ekey
    }

    // MARK: - the SAP exchange: a white-box network over both SAPs

    static let m1Payload: [UInt8] = [0x02, 0x00, 0x03, 0xbb]
    static let m3Label: [UInt8] = [0x8f, 0x1a, 0x9c]
    static let descriptorPrefix: [UInt8] = [
        0xa0, 0x44, 0x9c, 0x4d, 0x09, 0xe4, 0xbd, 0x7f, 0x6e, 0xc5, 0xd0, 0xcc, 0x35, 0x9d, 0xa7, 0x46, 0x7a,
    ]
    static let descriptorSuffix: [UInt8] = [
        0x97, 0xb5, 0x0f, 0x84, 0xe2, 0x15, 0x5a, 0x9c, 0x24, 0x99, 0x1c, 0xf4, 0x3a, 0x09, 0x63, 0x55, 0x47,
    ]
    static let fixedBlock: [UInt8] = [
        0xaf, 0xc2, 0x2b, 0xa0, 0x49, 0xef, 0xfc, 0xfb, 0xfe, 0x67, 0xac, 0x5e, 0xbe, 0xf6, 0xfb, 0xcb,
    ]
    static let firstPositions = [0, 5, 10, 15, 4, 9, 14, 3, 8, 13, 2, 7, 12, 1, 6, 11]
    static let secondPositions = [0, 13, 10, 7, 4, 1, 14, 11, 8, 5, 2, 15, 12, 9, 6, 3]

    /// One of the network's byte tables: `base[value ^ input] ^ output`, three bytes in a flat table at `at`.
    static func substitute(_ t: [UInt8], _ at: Int, _ v: UInt8) -> UInt8 {
        T.SUBSTITUTION_BASES[Int(t[at]) * 256 + Int(v ^ t[at + 1])] ^ t[at + 2]
    }

    static func mix(_ t: [UInt8], _ at: Int, _ v: UInt8) -> UInt8 {
        T.MIX_BASES[Int(t[at]) * 256 + Int(v ^ t[at + 1])] ^ t[at + 2]
    }

    /// A network's tables: `round` 9x16, `mix` 4x4 (input, output), `last` 16, each entry three bytes.
    struct Network {
        let round: [UInt8], mix: [UInt8], last: [UInt8]
        func round(_ bank: Int, _ i: Int, _ v: UInt8) -> UInt8 { FairPlay.substitute(round, (bank * 16 + i) * 3, v) }
        func mix(_ inp: Int, _ out: Int, _ v: UInt8) -> UInt8 { FairPlay.mix(mix, (inp * 4 + out) * 3, v) }
        func last(_ i: Int, _ v: UInt8) -> UInt8 { FairPlay.substitute(last, i * 3, v) }
    }

    static let firstTables = Network(round: T.FIRST_TABLES_ROUND, mix: T.FIRST_TABLES_MIX, last: T.FIRST_TABLES_LAST)
    static let secondTables = Network(round: T.SECOND_TABLES_ROUND, mix: T.SECOND_TABLES_MIX,
                                      last: T.SECOND_TABLES_LAST)

    /// The 20-byte value of both SAPs (the m3 SAP first): the HMAC key of `ekey`, and the seed of the exchange.
    static func descriptor(_ m3SAP: [UInt8], _ m2SAP: [UInt8]) -> [UInt8] {
        let p = padded(descriptorPrefix, m3SAP, m2SAP, descriptorSuffix)
        var state = wordsLE(sessionKey0)
        var firstFinal: [UInt32] = [0, 0, 0, 0]
        let blocks = p.count / 64
        for n in 0..<blocks {
            let add = wordsLE(sapHash(p, at: n * 64))
            state = (0..<4).map { state[$0] &+ add[$0] }
            state = md5Compress(state, p, at: n * 64, .cycle)
            if n == blocks - 1 {
                firstFinal = state
                state = md5Compress(state, p, at: n * 64, .cycle)
            }
        }
        return Array(bytesBE(firstFinal).prefix(4)) + bytesBE(state)
    }

    static func masks(_ seed: [UInt8]) -> [[UInt8]] {
        let state: [UInt32] = [0x1d4a4587, 0x92f39fcc, 0x1d87d836, 0xcdc86697]
        let suffix: [UInt8] = [0x57, 0xd8, 0xee, 0xcb, 0xde, 0xfb, 0xcf, 0x59, 0x1c, 0x27, 0xa2, 0xcf, 0xbe, 0xb0, 0x89]
        return (0..<9).map { i in
            var block = seed + [UInt8(i)] + suffix + [0x80]
            block += [UInt8](repeating: 0, count: 64 - block.count)
            block.replaceSubrange(56..<60, with: bytesLE([0x320]))
            return bytesBE(md5Compress(state, block, .swap))
        }
    }

    static func digest32(_ left: [UInt8], _ right: [UInt8]) -> [UInt8] {
        var block = left + right + [0x80]
        block += [UInt8](repeating: 0, count: 64 - block.count)
        block.replaceSubrange(56..<60, with: bytesLE([0x100]))
        return bytesBE(md5Compress([0xb9f3dcdc, 0xfbdc740b, 0x60f77f86, 0x51907216], block, .swap))
    }

    static func networkMix(_ t: Network, _ state: inout [UInt8], _ sub: [UInt8]) {
        for word in 0..<4 {
            let o = word * 4
            for out in 0..<4 { state[o + out] = (0..<4).reduce(0) { $0 ^ t.mix($1, out, sub[o + $1]) } }
        }
    }

    static func firstNetwork(_ masks: [[UInt8]]) -> [UInt8] {
        var state = fixedBlock
        xor16(&state, T.FIRST_INPUT_MASK)
        for (bank, mask) in masks.enumerated() {
            var sub = [UInt8](repeating: 0, count: 16)
            for (out, inp) in firstPositions.enumerated() { sub[out] = firstTables.round(bank, inp, state[inp]) }
            networkMix(firstTables, &state, sub)
            xor16(&state, mask)
        }
        return firstPositions.map { firstTables.last($0, state[$0]) }
    }

    static func secondNetwork(_ start: [UInt8], _ masks: [[UInt8]]) -> [UInt8] {
        var state = start
        for bank in stride(from: 8, through: 0, by: -1) {
            var sub = [UInt8](repeating: 0, count: 16)
            for (out, inp) in secondPositions.enumerated() {
                sub[out] = secondTables.round(bank, out, state[inp]) ^ masks[bank][out]
            }
            networkMix(secondTables, &state, sub)
        }
        return secondPositions.enumerated().map { out, inp in
            secondTables.last(out, state[inp]) ^ T.SECOND_OUTPUT_MASK[out]
        }
    }

    /// The exchange value at the end of m3 (and all of m4's payload).
    static func exchange(_ m3SAP: [UInt8], _ m2SAP: [UInt8]) -> [UInt8] {
        let masks = masks(descriptor(m3SAP, m2SAP))
        let intermediate = firstNetwork(masks)
        let left = digest32(intermediate, fixedBlock)
        let white = secondNetwork(left, masks)
        return Array(white.prefix(4)) + digest32(left, white)
    }

    /// Checks an `FPLY` record of `kind` with a payload of `len` bytes.
    static func record(_ r: [UInt8], kind: UInt8, len: Int) throws {
        guard r.count == 12 + len else { throw TVError("\(r.count) bytes, not \(12 + len)") }
        guard r.prefix(4).elementsEqual("FPLY".utf8) else { throw TVError("no FPLY") }
        guard Array(r[4..<8]) == [3, 1, kind, 0] else { throw TVError("version or type \(Array(r[4..<8]))") }
        guard Int(be32(r, 8)) == len else { throw TVError("a wrong length inside") }
    }

    static func newRecord(kind: UInt8, len: Int) -> [UInt8] {
        Array("FPLY".utf8) + [3, 1, kind, 0] + [UInt8(len >> 24 & 0xff), UInt8(len >> 16 & 0xff), UInt8(len >> 8 & 0xff),
                                                 UInt8(len & 0xff)] + [UInt8](repeating: 0, count: len)
    }

    /// One FairPlay SAP handshake, the sender's end: our SAP (00 01 and 126 random bytes) from m1 to the key's wrapping.
    final class Sap {
        let local: [UInt8]
        private(set) var remote = [UInt8](repeating: 0, count: 128)
        var m3: [UInt8]?

        init(entropy: [UInt8] = HAP.random(126)) {
            local = [0, 1] + entropy
        }

        /// `FPLY 03 01 01 00, 4, 02 00 03 bb`: every capability; the receiver picks the mode in m2.
        var m1: [UInt8] { Array(FairPlay.newRecord(kind: 1, len: 4).prefix(12)) + FairPlay.m1Payload }

        /// m3 for the receiver's m2: our SAP in its mode, and the exchange value.
        func m3(_ m2: [UInt8]) throws -> [UInt8] {
            do { try FairPlay.record(m2, kind: 2, len: 130) } catch { throw TVError("m2: \(error.localizedDescription)") }
            guard m2[12] == 2 else { throw TVError("m2: marker \(m2[12])") }
            let mode = m2[13]
            let remote = try FairPlay.decryptBody(mode, Array(m2[14..<142]))
            var m3 = Array(FairPlay.newRecord(kind: 3, len: 152).prefix(12)) + [mode] + FairPlay.m3Label
            m3 += try FairPlay.encryptMessage(mode, local)
            m3 += FairPlay.exchange(local, remote)
            self.remote = remote
            self.m3 = m3
            return m3
        }

        /// m4 repeats m3's exchange value.
        func m4(_ m4: [UInt8]) throws {
            guard let m3 else { throw TVError("m4 before m3") }
            do { try FairPlay.record(m4, kind: 4, len: 20) } catch { throw TVError("m4: \(error.localizedDescription)") }
            guard m4[12...].elementsEqual(m3[144...]) else { throw TVError("m4 does not confirm m3") }
        }

        /// `ekey` of our stream key `raw`, with a random mask.
        func wrap(_ raw: [UInt8], mask: [UInt8] = HAP.random(16)) throws -> [UInt8] {
            guard let m3 else { throw TVError("the key before m3") }
            return try FairPlay.wrapKey(remote, m3, raw: raw, mask: mask)
        }
    }

    /// The key the receiver plays with: ours as `ekey` wraps it, or (after the raw pair-verify) SHA-512 of it and the
    /// pairing's X25519 secret, first 16 bytes.
    static func streamKey(_ raw: [UInt8], secret: [UInt8]?) -> [UInt8] {
        guard let secret, !secret.isEmpty else { return raw }
        return sha512x16(raw, secret)
    }

    /// SHA-512 of the parts, first 16 bytes.
    static func sha512x16(_ parts: [UInt8]...) -> [UInt8] {
        var h = SHA512()
        for p in parts { h.update(data: p) }
        return Array(h.finalize().prefix(16))
    }

    /// The picture's AES-CTR key and IV for stream `id`.
    static func videoKeys(_ key: [UInt8], id: UInt64) -> (key: [UInt8], iv: [UInt8]) {
        (sha512x16(Array("AirPlayStreamKey\(id)".utf8), key), sha512x16(Array("AirPlayStreamIV\(id)".utf8), key))
    }

    // MARK: - AES

    /// AES-128 of whole 16-byte blocks, each on its own (ECB): what the modes here are made of.
    static func aesBlock(_ key: [UInt8], _ data: [UInt8], encrypt: Bool) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        let status = CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                             CCOptions(kCCOptionECBMode), key, key.count, nil, data, data.count, &out, out.count,
                             &moved)
        precondition(status == kCCSuccess && moved == data.count, "AES-128 of whole blocks")
        return out
    }

    /// AES-128-CTR, the counter the whole 16-byte block big-endian (as Go's `cipher.NewCTR`): one keystream for all
    /// that goes through it, as the receiver keeps one for the picture's frames.
    struct Ctr {
        let key: [UInt8]
        var counter: [UInt8]
        var stream: [UInt8] = []
        var used = 0

        init(key: [UInt8], iv: [UInt8]) {
            self.key = key
            counter = iv
        }

        /// Encrypts (or decrypts) `data`, going on from where the last call stopped.
        mutating func apply(_ data: inout [UInt8], from: Int = 0) {
            var i = from
            while i < data.count {
                if used == stream.count {
                    // The keystream for what is left, at once.
                    let blocks = min((data.count - i + 15) / 16, 4096)
                    var counters = [UInt8]()
                    counters.reserveCapacity(blocks * 16)
                    for _ in 0..<blocks {
                        counters += counter
                        for k in stride(from: 15, through: 0, by: -1) {
                            counter[k] = counter[k] &+ 1
                            if counter[k] != 0 { break }
                        }
                    }
                    stream = FairPlay.aesBlock(key, counters, encrypt: true)
                    used = 0
                }
                let n = min(stream.count - used, data.count - i)
                for k in 0..<n { data[i + k] ^= stream[used + k] }
                used += n
                i += n
            }
        }
    }

    /// AES-128-CBC of `data`'s whole 16-byte blocks from `iv`, from `from` on; the rest stays as it is (a sound
    /// packet's).
    static func cbcEncrypt(_ key: [UInt8], iv: [UInt8], _ data: inout [UInt8], from: Int = 0) {
        var chain = iv
        var at = from
        while at + 16 <= data.count {
            var b = Array(data[at..<at + 16])
            for k in 0..<16 { b[k] ^= chain[k] }
            chain = aesBlock(key, b, encrypt: true)
            data.replaceSubrange(at..<at + 16, with: chain)
            at += 16
        }
    }

    /// The inverse of `cbcEncrypt`: what a receiver does.
    static func cbcDecrypt(_ key: [UInt8], iv: [UInt8], _ data: inout [UInt8], from: Int = 0) {
        var chain = iv
        var at = from
        while at + 16 <= data.count {
            let next = Array(data[at..<at + 16])
            var b = aesBlock(key, next, encrypt: false)
            for k in 0..<16 { b[k] ^= chain[k] }
            data.replaceSubrange(at..<at + 16, with: b)
            chain = next
            at += 16
        }
    }

    // MARK: - the receiver's end, for the fake receiver of the tests

    /// What a receiver does with the sender's FairPlay messages: m2 of its SAP, a check of m3, m4, and the key out of
    /// `ekey` (with a check of its HMAC).
    final class DeviceSap {
        let sap: [UInt8]
        let mode: UInt8
        private var m3: [UInt8]?

        init(mode: UInt8) {
            sap = [0, 1] + HAP.random(126)
            self.mode = mode
        }

        /// m2 for an m1 (checked).
        func m2(_ m1: [UInt8]) throws -> [UInt8] {
            try FairPlay.record(m1, kind: 1, len: 4)
            guard m1[12] == 2, m1[15] == 0xbb else { throw TVError("m1 payload \(Array(m1[12...]))") }
            return Array(FairPlay.newRecord(kind: 2, len: 130).prefix(12)) + [2, mode]
                + (try FairPlay.encryptMessage(mode, sap))
        }

        /// m4 for an m3 whose exchange value is right.
        func m4(_ m3: [UInt8]) throws -> [UInt8] {
            try FairPlay.record(m3, kind: 3, len: 152)
            guard m3[12] == mode, Array(m3[13..<16]) == FairPlay.m3Label else {
                throw TVError("m3 head \(Array(m3[12..<16]))")
            }
            guard Array(m3[144...]) == FairPlay.exchange(FairPlay.decryptMessage(m3), sap) else {
                throw TVError("m3's exchange value is wrong")
            }
            self.m3 = m3
            return Array(FairPlay.newRecord(kind: 4, len: 20).prefix(12)) + Array(m3[144...])
        }

        /// The sender's key out of `ekey`.
        func unwrap(_ ekey: [UInt8]) throws -> [UInt8] {
            guard let m3 else { throw TVError("ekey before m3") }
            return try FairPlay.unwrap(sap, m3, ekey)
        }
    }

    /// The key in `ekey` without checking its HMAC.
    static func unwrapRaw(_ receiverSAP: [UInt8], _ m3: [UInt8], _ ekey: [UInt8]) -> [UInt8] {
        let k = aesBlock(wrappingKey(receiverSAP, m3), Array(ekey[56..<72]), encrypt: false)
        return (0..<16).map { k[$0] ^ ekey[16 + $0] }
    }

    static func unwrap(_ receiverSAP: [UInt8], _ m3: [UInt8], _ ekey: [UInt8]) throws -> [UInt8] {
        guard ekey.count == 72, Array(ekey[..<16]) == ekeyHeader, Array(ekey[32..<36]) == [0, 0, 0, 16] else {
            throw TVError("an ekey of \(ekey.count) bytes")
        }
        let key = unwrapRaw(receiverSAP, m3, ekey)
        let mac = hmacSHA1(descriptor(decryptMessage(m3), receiverSAP), Array(ekey[..<36]) + key)
        guard mac == Array(ekey[36..<56]) else { throw TVError("ekey's HMAC is wrong") }
        return key
    }
}
