// HomeKit-style pairing as AirPlay 2 devices ask for it (pair-setup and pair-verify over `/pair-setup` and
// `/pair-verify`), and the sealed RTSP channel that follows; ported from luchd's airplay/hap.rs onto CryptoKit
// (Curve25519 for X25519 and Ed25519, ChaChaPoly, HKDF<SHA512>).
//
// - Transient pair-setup (M1-M4 with flag 0x10 and the code 3939): the SRP key is the session's secret, nothing is
//   kept. What an iPhone does with a TV or speaker that lets anyone on the network play.
// - Pair-setup with the code an Apple TV shows after `/pair-pin-start`, or with the device's AirPlay password (M1-M6):
//   both sides swap long-term Ed25519 keys, kept by Luch; each later session runs pair-verify (an X25519 exchange
//   signed with those keys) and needs no code.
//
// Then every RTSP message is sealed: blocks of at most 1024 bytes, each `len (2 bytes LE) | ChaCha20-Poly1305(block) |
// tag`, the length as the AAD, a counter per direction as the nonce, keys from HKDF-SHA512 of the secret with
// "Control-Salt" and "Control-Write-Encryption-Key" / "Control-Read-Encryption-Key" (pyatv's HAPSession).
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Security

/// The code an AirPlay TV shows after `/pair-pin-start`, as the person types it. As long as the TV makes it: 4 digits on
/// an Apple TV and on LG, Samsung and Roku TVs (GlitchTip 196 was an LG webOS TV), so a few more are let through and
/// the TV judges them (a wrong code is its "the code or password is wrong"). A password is no code: taken as typed.
public enum AirPlayCodes {
    public static let digits = 4...8

    /// Its digits alone (spaces and dashes typed between them dropped), or nil when it cannot be the TV's code.
    public static func clean(_ typed: String) -> String? {
        // By scalars: a pasted CR LF is one Character, and is dropped as luchd drops it.
        let d = String(String.UnicodeScalarView(typed.unicodeScalars.filter { !" -\t\n\r".unicodeScalars.contains($0) }))
        return digits.contains(d.unicodeScalars.count) && d.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) ? d : nil
    }

    /// How many digits the code is likely to have, for the field's hint only (never a limit: nothing in the protocol
    /// says it, the code is SRP's password): 4 for an Apple TV (`model` AppleTV...) and for the AirPlay 2 TVs of other
    /// makers (their SDK's feature bits, or a `manufacturer` of LG, Samsung, Sony, Vizio, Roku); nil when not known.
    public static func hint(model: String, manufacturer: String, thirdPartyTV: Bool) -> Int? {
        let maker = manufacturer.trimmingCharacters(in: .whitespaces).lowercased()
        let tvMaker = ["lg", "samsung", "sony", "vizio", "roku"].contains {
            maker == $0 || maker.hasPrefix($0 + " ") || maker.hasPrefix($0 + ",")
        }
        return model.hasPrefix("AppleTV") || thirdPartyTV || tvMaker ? 4 : nil
    }

    /// The hint for a device as announced.
    public static func hint(_ info: AirPlayInfo) -> Int? {
        hint(model: info.model, manufacturer: "", thirdPartyTV: AirPlayDNS.thirdParty(info.features))
    }
}

enum HAP {
    static let user = "Pair-Setup"
    static let transientCode = Array("3939".utf8)

    /// HKDF-SHA512 of `ikm` to 32 bytes.
    static func derive(salt: String, info: String, _ ikm: [UInt8]) -> [UInt8] {
        let k = HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: Data(salt.utf8),
                                       info: Data(info.utf8), outputByteCount: 32)
        return k.withUnsafeBytes { Array($0) }
    }

    static func random(_ n: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: n)
        // Keys and nonces come from here: zeros instead would be no secret at all.
        precondition(SecRandomCopyBytes(kSecRandomDefault, n, &b) == errSecSuccess, "no random bytes from the system")
        return b
    }

    /// The 12-byte nonce: four zero bytes, then 8 (a counter in little endian, or a label such as "PV-Msg02").
    static func nonce(_ n: [UInt8]) -> ChaChaPoly.Nonce {
        try! ChaChaPoly.Nonce(data: [0, 0, 0, 0] + n)
    }

    static func le(_ n: UInt64) -> [UInt8] { withUnsafeBytes(of: n.littleEndian, Array.init) }
    static func label(_ s: String) -> [UInt8] { Array(s.utf8) }

    /// The ciphertext and its 16-byte tag.
    static func seal(_ key: [UInt8], _ n: [UInt8], aad: [UInt8], _ data: [UInt8]) -> [UInt8] {
        let box = try! ChaChaPoly.seal(data, using: SymmetricKey(data: key), nonce: nonce(n), authenticating: aad)
        return Array(box.ciphertext) + Array(box.tag)
    }

    static func open(_ key: [UInt8], _ n: [UInt8], aad: [UInt8], _ data: [UInt8]) throws -> [UInt8] {
        guard data.count >= 16 else { throw TVError("a message that does not open (too short)") }
        do {
            let box = try ChaChaPoly.SealedBox(nonce: nonce(n), ciphertext: data.dropLast(16), tag: data.suffix(16))
            return Array(try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad))
        } catch {
            throw TVError("a message that does not open (wrong key)")
        }
    }

    // MARK: - the sealed channel

    /// Seals what goes out and opens what comes in, block by block.
    final class Channel {
        static let block = 1024
        private let outKey: [UInt8]
        private let inKey: [UInt8]
        private var outN: UInt64 = 0
        private var inN: UInt64 = 0
        private var pending: [UInt8] = []

        /// The control connection's, from the shared secret, as the sender sees it (a device swaps them).
        convenience init(secret: [UInt8], device: Bool) {
            self.init(secret: secret, what: "Control", swap: device)
        }

        /// The events connection: the same with "Events-Salt", whose keys the sender uses the other way round (it
        /// reads what the device writes).
        static func events(secret: [UInt8], device: Bool) -> Channel {
            Channel(secret: secret, what: "Events", swap: !device)
        }

        init(secret: [UInt8], what: String, swap: Bool) {
            let w = derive(salt: "\(what)-Salt", info: "\(what)-Write-Encryption-Key", secret)
            let r = derive(salt: "\(what)-Salt", info: "\(what)-Read-Encryption-Key", secret)
            (outKey, inKey) = swap ? (r, w) : (w, r)
        }

        func seal(_ data: [UInt8]) -> [UInt8] {
            var out: [UInt8] = []
            out.reserveCapacity(data.count + (data.count / Self.block + 1) * 18)
            var i = 0
            while i < data.count {
                let n = min(Self.block, data.count - i)
                let len = [UInt8(n & 0xff), UInt8(n >> 8)]
                out += len + HAP.seal(outKey, le(outN), aad: len, Array(data[i..<(i + n)]))
                outN += 1
                i += n
            }
            return out
        }

        /// Takes bytes as they come; returns what whole blocks opened to (maybe nothing yet).
        func open(_ incoming: [UInt8]) throws -> [UInt8] {
            pending += incoming
            var out: [UInt8] = []
            var at = 0
            while pending.count - at >= 2 {
                let n = Int(pending[at]) | Int(pending[at + 1]) << 8
                guard n <= Self.block else { throw TVError("a sealed block longer than 1024 bytes") }
                guard pending.count - at >= 2 + n + 16 else { break }
                out += try HAP.open(inKey, le(inN), aad: Array(pending[at..<(at + 2)]),
                                    Array(pending[(at + 2)..<(at + 2 + n + 16)]))
                inN += 1
                at += 2 + n + 16
            }
            pending.removeFirst(at)
            return out
        }
    }

    // MARK: - what a pairing leaves behind

    /// A long-term pairing with one device: our identity for it and its key.
    struct Pairing: Equatable, Codable {
        /// Our pairing id (a UUID) and Ed25519 seed.
        var ourID: String
        var ourSeed: [UInt8]
        /// The device's pairing id and Ed25519 public key.
        var theirID: [UInt8]
        var theirKey: [UInt8]
    }

    /// Why a device said no, in words, from its error item.
    static func deviceError(_ items: TLV8.Items) -> String? {
        guard let e = TLV8.get(items, TLV8.error)?.first else { return nil }
        switch e {
        case TLV8.errAuthentication: return "the code or password is wrong"
        case TLV8.errBackoff, TLV8.errMaxTries: return "it refuses new tries for a while after wrong codes"
        case TLV8.errMaxPeers: return "it cannot take more paired devices"
        case TLV8.errUnavailable: return "it does not pair now"
        case TLV8.errBusy: return "it is busy pairing with another device"
        default: return "it refused to pair"
        }
    }

    static func expect(_ items: TLV8.Items, state: UInt8) throws {
        if let e = deviceError(items) { throw TVError(e) }
        guard TLV8.get(items, TLV8.state) == [state] else {
            throw TVError("the TV answered out of turn (not M\(state))")
        }
    }

    static func signingKey(_ seed: [UInt8]) -> Curve25519.Signing.PrivateKey {
        try! Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    }

    static func verifySignature(_ key: [UInt8], _ sig: [UInt8], _ message: [UInt8]) -> Bool {
        guard let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return false }
        return pk.isValidSignature(sig, for: message)
    }

    // MARK: - pair-setup, our side

    /// M1: method 0 (pair setup); transient asks for no code and keeps nothing.
    static func setupM1(transient: Bool) -> [UInt8] {
        transient ? TLV8.write([(TLV8.method, [0]), (TLV8.state, [1]), (TLV8.flags, [TLV8.transient])])
            : TLV8.write([(TLV8.method, [0]), (TLV8.state, [1])])
    }

    /// After M2: the SRP exchange with the device's salt and key, and our M3.
    struct Setup {
        let srp: SRP.Client
        let m3: [UInt8]

        init(m2: [UInt8], code: [UInt8]) throws {
            try self.init(m2: m2, code: code, aPriv: random(32))
        }

        /// With our SRP private number given instead of drawn: for the tests' fixed transcript only (luch-parity's
        /// spec/airplay_pairing.json, HAPTranscript in debug builds).
        init(m2: [UInt8], code: [UInt8], aPriv: [UInt8]) throws {
            let items = try TLV8.read(m2)
            try expect(items, state: 2)
            guard let salt = TLV8.get(items, TLV8.salt) else {
                throw TVError("the TV did not start the pairing: it sent no salt")
            }
            guard let b = TLV8.get(items, TLV8.publicKey) else {
                throw TVError("the TV did not start the pairing: it sent no key")
            }
            srp = try SRP.Client(SRP.group3072, user: user, password: code, salt: salt, bPub: b, aPriv: aPriv)
            m3 = TLV8.write([(TLV8.state, [3]), (TLV8.publicKey, srp.aPub), (TLV8.proof, srp.m1)])
        }

        /// M4: the device proves it knew the code too. The session's secret (what a transient pairing uses).
        func m4(_ m4: [UInt8]) throws -> [UInt8] {
            let items = try TLV8.read(m4)
            try expect(items, state: 4)
            guard let proof = TLV8.get(items, TLV8.proof), srp.check(proof) else {
                throw TVError("the TV could not prove it knows the code")
            }
            return srp.key
        }

        /// M5: our long-term identity, signed and sealed.
        func m5(ourID: String, seed: [UInt8]) -> [UInt8] {
            let k = srp.key
            let x = derive(salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info", k)
            let key = signingKey(seed)
            let ltpk = Array(key.publicKey.rawRepresentation)
            let sig = Array(try! key.signature(for: x + Array(ourID.utf8) + ltpk))
            let inner = TLV8.write([(TLV8.identifier, Array(ourID.utf8)), (TLV8.publicKey, ltpk), (TLV8.signature, sig)])
            let sk = derive(salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info", k)
            return TLV8.write([(TLV8.state, [5]), (TLV8.encryptedData, seal(sk, label("PS-Msg05"), aad: [], inner))])
        }

        /// M6: the device's long-term identity (its signature not held against it: `checkedM6`).
        func m6(_ m6: [UInt8], ourID: String, seed: [UInt8]) throws -> Pairing {
            try checkedM6(m6, ourID: ourID, seed: seed).pairing
        }

        /// M6: the device's long-term identity, and, when its signature over it does not check out, why (for a
        /// warning in the log): the pairing is kept all the same.
        ///
        /// Interop with LG's AirPlay SDK ("AirPlay;2.3.1-f.1", statusFlags 0x244): a TV built on it took the code (M4
        /// proved it) and then sent an M6 whose Ed25519 signature did not verify against the key it sent with it.
        /// pyatv, which pairs with those TVs, does not verify M6 at all (`hap_srp.py` step4: "TODO: verify signature
        /// here"). Nothing is lost by going on: M6 is sealed with the key of the SRP exchange the code just proved, so
        /// only the device that knows the code can have sent it; and every later session's pair-verify checks the
        /// device's signature with the key kept here (strict, as pyatv's `verify1`), so a wrong key fails there, at
        /// V2, and is paired again. What M6 must have: a seal that opens, the device's identifier and its key.
        func checkedM6(_ m6: [UInt8], ourID: String, seed: [UInt8]) throws -> (pairing: Pairing, warning: String?) {
            let items = try TLV8.read(m6)
            try expect(items, state: 6)
            let k = srp.key
            let sk = derive(salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info", k)
            let last = "the TV did not confirm itself at the last step"
            guard let sealed = TLV8.get(items, TLV8.encryptedData) else { throw TVError("\(last): it sent nothing sealed") }
            guard let opened = try? open(sk, label("PS-Msg06"), aad: [], sealed) else {
                throw TVError("\(last): its answer did not open")
            }
            let inner = try TLV8.read(opened)
            guard let id = TLV8.get(inner, TLV8.identifier), !id.isEmpty else {
                throw TVError("\(last): it sent no identifier")
            }
            guard let ltpk = TLV8.get(inner, TLV8.publicKey), ltpk.count == 32 else {
                throw TVError("\(last): it sent no key")
            }
            let x = derive(salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info", k)
            var warning: String?
            if let sig = TLV8.get(inner, TLV8.signature) {
                if !verifySignature(ltpk, sig, x + id + ltpk) { warning = "the TV's signature does not match its key" }
            } else {
                warning = "the TV sent no signature"
            }
            return (Pairing(ourID: ourID, ourSeed: seed, theirID: id, theirKey: ltpk), warning)
        }
    }

    // MARK: - pair-verify, our side

    struct Verify {
        private let ours: Curve25519.KeyAgreement.PrivateKey
        var m1: [UInt8] { TLV8.write([(TLV8.state, [1]), (TLV8.publicKey, publicKey)]) }
        private var publicKey: [UInt8] { Array(ours.publicKey.rawRepresentation) }

        init() { ours = Curve25519.KeyAgreement.PrivateKey() }

        /// With our X25519 key given instead of made: for the tests' fixed transcript only (as `Setup`'s `aPriv`).
        init(privateKey: [UInt8]) throws {
            guard let k = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey) else {
                throw TVError("not an X25519 key")
            }
            ours = k
        }

        /// From M2 (the device's key and its signed identity): our M3 and the session's secret.
        func m3(_ m2: [UInt8], pairing p: Pairing) throws -> (m3: [UInt8], secret: [UInt8]) {
            let items = try TLV8.read(m2)
            try expect(items, state: 2)
            guard let theirs = TLV8.get(items, TLV8.publicKey) else { throw TVError("the TV sent no key") }
            guard let sealed = TLV8.get(items, TLV8.encryptedData) else { throw TVError("the TV sent nothing sealed") }
            let shared = try agree(ours, theirs)
            let sk = derive(salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info", shared)
            guard let opened = try? open(sk, label("PV-Msg02"), aad: [], sealed) else {
                throw TVError("the TV's answer did not open")
            }
            let inner = try TLV8.read(opened)
            guard let id = TLV8.get(inner, TLV8.identifier) else { throw TVError("the TV sent no identifier") }
            guard let sig = TLV8.get(inner, TLV8.signature) else { throw TVError("the TV sent no signature") }
            guard id == p.theirID else { throw TVError("another device answers at this address") }
            // Strict, unlike M6 (Setup.checkedM6): this is the check that the TV is the one paired with, and pyatv
            // makes it too (`verify1`: "signature error").
            guard verifySignature(p.theirKey, sig, theirs + id + publicKey) else {
                throw TVError("the TV is not the one paired with")
            }
            let ourSig = Array(try! signingKey(p.ourSeed).signature(for: publicKey + Array(p.ourID.utf8) + theirs))
            let mine = TLV8.write([(TLV8.identifier, Array(p.ourID.utf8)), (TLV8.signature, ourSig)])
            let m3 = TLV8.write([(TLV8.state, [3]), (TLV8.encryptedData, seal(sk, label("PV-Msg03"), aad: [], mine))])
            return (m3, shared)
        }

        /// M4: the TV took our proof; an error here is a TV that forgot our key (reset, or paired with too many).
        static func m4(_ m4: [UInt8]) throws {
            let items = try TLV8.read(m4)
            if TLV8.get(items, TLV8.error) != nil { throw TVError("the TV refused this Mac's key") }
            try expect(items, state: 4)
        }
    }

    /// The X25519 secret of our key and theirs.
    static func agree(_ ours: Curve25519.KeyAgreement.PrivateKey, _ theirs: [UInt8]) throws -> [UInt8] {
        guard let pk = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs),
              let s = try? ours.sharedSecretFromKeyAgreement(with: pk) else { throw TVError("the device sent a bad key") }
        return s.withUnsafeBytes { Array($0) }
    }

    /// A new identity for a pairing: a UUID and an Ed25519 seed.
    static func newIdentity() -> (id: String, seed: [UInt8]) {
        (UUID().uuidString, random(32))
    }

    static func seedPublic(_ seed: [UInt8]) -> [UInt8] {
        Array(signingKey(seed).publicKey.rawRepresentation)
    }
}
