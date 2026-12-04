// SRP-6a as HomeKit and AirPlay 2 pair with it (RFC 5054's way), ported from luchd's airplay/srp.rs: the 3072-bit
// group of RFC 5054 appendix A, g = 5, SHA-512, user "Pair-Setup", k = H(N | PAD(g)), u = H(PAD(A) | PAD(B)),
// x = H(s | H(I ":" P)), K = H(S), M1 = H(H(N) xor H(g) | H(I) | s | A | B | K), M2 = H(A | M1 | K), with A, B and S
// unpadded there: what OwnTone's pair_ap and pyatv do with real devices. The password is the code a device shows, its
// AirPlay password, or 3939 for a transient pairing. The device's side is here too, for the fake receiver of the
// tests.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

enum SRP {
    struct Group: Sendable {
        let n: BigUInt
        let g: BigUInt
        let hash: @Sendable ([[UInt8]]) -> [UInt8]
        let mont: Montgomery

        init(n: BigUInt, g: BigUInt, hash: @escaping @Sendable ([[UInt8]]) -> [UInt8]) {
            self.n = n
            self.g = g
            self.hash = hash
            mont = Montgomery(n)
        }

        var length: Int { (n.bitWidth + 7) / 8 }
        func pad(_ x: BigUInt) -> [UInt8] { x.bytes(padded: length) }
        func h(_ parts: [UInt8]...) -> [UInt8] { hash(parts) }
        func hn(_ parts: [UInt8]...) -> BigUInt { BigUInt(bytes: hash(parts)) }
        func pow(_ b: BigUInt, _ e: BigUInt) -> BigUInt { mont.power(b.mod(n), e) }

        var k: BigUInt { hn(n.bytes, pad(g)) }
        func u(_ a: BigUInt, _ b: BigUInt) -> BigUInt { hn(pad(a), pad(b)) }
        func x(salt: [UInt8], user: String, password: [UInt8]) -> BigUInt {
            hn(salt, h(Array(user.utf8) + Array(":".utf8) + password))
        }

        func m1(user: String, salt: [UInt8], a: BigUInt, b: BigUInt, key: [UInt8]) -> [UInt8] {
            let xor = zip(h(n.bytes), h(g.bytes)).map { $0 ^ $1 }
            return h(xor, h(Array(user.utf8)), salt, a.bytes, b.bytes, key)
        }

        func m2(a: BigUInt, m1: [UInt8], key: [UInt8]) -> [UInt8] { h(a.bytes, m1, key) }
    }

    /// RFC 5054 appendix A, 3072 bits.
    static let n3072 = BigUInt(hex: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD\
        EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F\
        24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED52907\
        7096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF69558\
        17183995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7D\
        B3970F85A6E1E4C7ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200CBBE1\
        17577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
        """)!

    static func sha512(_ parts: [[UInt8]]) -> [UInt8] {
        var h = SHA512()
        for p in parts { h.update(data: p) }
        return Array(h.finalize())
    }

    /// The group every AirPlay 2 device pairs in (made once: its Montgomery constants take a moment).
    static let group3072 = Group(n: n3072, g: BigUInt(5), hash: sha512)

    /// The pairing's outcome on our side: what we send in M3, what the device must prove in M4, and the shared key.
    struct Client {
        let aPub: [UInt8]
        let m1: [UInt8]
        private let m2: [UInt8]
        let key: [UInt8]

        /// From the device's salt and B (M2), our private `a` (random) and the password.
        init(_ g: Group, user: String, password: [UInt8], salt: [UInt8], bPub: [UInt8], aPriv: [UInt8]) throws {
            let b = BigUInt(bytes: bPub)
            guard !b.mod(g.n).isZero else { throw TVError("the device sent a bad key") }
            let a = BigUInt(bytes: aPriv)
            let bigA = g.pow(g.g, a)
            let u = g.u(bigA, b)
            guard !u.isZero else { throw TVError("the device sent a bad key") }
            let x = g.x(salt: salt, user: user, password: password)
            let kgx = (g.k * g.pow(g.g, x)).mod(g.n)
            let base = (b.mod(g.n) + g.n - kgx).mod(g.n)
            let s = g.pow(base, a + u * x)
            key = g.h(s.bytes)
            m1 = g.m1(user: user, salt: salt, a: bigA, b: b, key: key)
            m2 = g.m2(a: bigA, m1: m1, key: key)
            aPub = bigA.bytes
        }

        /// Whether the device's proof (M4) shows it knew the password.
        func check(_ proof: [UInt8]) -> Bool {
            proof.count == m2.count && zip(proof, m2).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
        }
    }

    /// The device's side: its B for a verifier, then the check of the sender's proof.
    struct Server {
        let bPub: [UInt8]
        private let b: BigUInt
        private let v: BigUInt
        private let salt: [UInt8]

        init(_ g: Group, user: String, password: [UInt8], salt: [UInt8], bPriv: [UInt8]) {
            v = g.pow(g.g, g.x(salt: salt, user: user, password: password))
            b = BigUInt(bytes: bPriv)
            bPub = (g.k * v + g.pow(g.g, b)).mod(g.n).bytes
            self.salt = salt
        }

        /// The shared key and M2 when the sender's M1 is right, else nil.
        func verify(_ g: Group, user: String, aPub: [UInt8], m1: [UInt8]) -> (key: [UInt8], m2: [UInt8])? {
            let a = BigUInt(bytes: aPub)
            let bigB = BigUInt(bytes: bPub)
            let u = g.u(a, bigB)
            let s = g.pow((a * g.pow(v, u)).mod(g.n), b)
            let key = g.h(s.bytes)
            guard g.m1(user: user, salt: salt, a: a, b: bigB, key: key) == m1 else { return nil }
            return (key, g.m2(a: a, m1: m1, key: key))
        }
    }
}
