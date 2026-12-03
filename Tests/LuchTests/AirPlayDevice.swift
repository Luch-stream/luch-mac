// The device's side of HomeKit pairing, for the fake AirPlay receiver (FakeAirPlay.swift) and the pairing tests: what
// an Apple TV answers to pair-setup and pair-verify. As luchd's hap.rs `device` module.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
@testable import LuchTV

enum AirPlayDevice {
    /// A controller that paired: its id and long-term public key.
    struct Controller: Equatable {
        var id: [UInt8]
        var key: [UInt8]
    }

    /// Answers pair-setup with `code` (3939 when transient) and its own identity.
    final class SetupServer {
        let code: [UInt8]
        let id: [UInt8]
        let seed: [UInt8]
        private var srp: (server: SRP.Server, salt: [UInt8])?
        var key: [UInt8]?
        var transient = false

        init(code: [UInt8], id: [UInt8], seed: [UInt8]) {
            self.code = code
            self.id = id
            self.seed = seed
        }

        /// One message in, the answer out; a paired controller after M5.
        func step(_ body: [UInt8]) -> (answer: [UInt8], paired: Controller?) {
            let items = try! TLV8.read(body)
            let g = SRP.group3072
            switch TLV8.get(items, TLV8.state) {
            case [1]:
                transient = TLV8.get(items, TLV8.flags) == [TLV8.transient]
                let salt = HAP.random(16)
                let s = SRP.Server(g, user: HAP.user, password: transient ? HAP.transientCode : code, salt: salt,
                                   bPriv: HAP.random(32))
                srp = (s, salt)
                return (TLV8.write([(TLV8.state, [2]), (TLV8.salt, salt), (TLV8.publicKey, s.bPub)]), nil)
            case [3]:
                let a = TLV8.get(items, TLV8.publicKey)!
                let m1 = TLV8.get(items, TLV8.proof)!
                guard let (k, m2) = srp!.server.verify(g, user: HAP.user, aPub: a, m1: m1) else {
                    return (TLV8.write([(TLV8.state, [4]), (TLV8.error, [TLV8.errAuthentication])]), nil)
                }
                key = k
                return (TLV8.write([(TLV8.state, [4]), (TLV8.proof, m2)]), nil)
            case [5]:
                let k = key!
                let sk = HAP.derive(salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info", k)
                let inner = try! TLV8.read(try! HAP.open(sk, HAP.label("PS-Msg05"), aad: [],
                                                          TLV8.get(items, TLV8.encryptedData)!))
                let cid = TLV8.get(inner, TLV8.identifier)!
                let cpk = TLV8.get(inner, TLV8.publicKey)!
                let x = HAP.derive(salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info", k)
                precondition(HAP.verifySignature(cpk, TLV8.get(inner, TLV8.signature)!, x + cid + cpk),
                             "the controller's signature")
                let ax = HAP.derive(salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info", k)
                let me = HAP.signingKey(seed)
                let pk = Array(me.publicKey.rawRepresentation)
                let sig = Array(try! me.signature(for: ax + id + pk))
                let mine = TLV8.write([(TLV8.identifier, id), (TLV8.publicKey, pk), (TLV8.signature, sig)])
                let out = TLV8.write([(TLV8.state, [6]),
                                      (TLV8.encryptedData, HAP.seal(sk, HAP.label("PS-Msg06"), aad: [], mine))])
                return (out, Controller(id: cid, key: cpk))
            default:
                return (TLV8.write([(TLV8.state, [2]), (TLV8.error, [1])]), nil)
            }
        }
    }

    /// Answers pair-verify, knowing its paired controllers.
    final class VerifyServer {
        let id: [UInt8]
        let seed: [UInt8]
        private var state: (theirs: [UInt8], ours: [UInt8], shared: [UInt8])?
        var secret: [UInt8]?

        init(id: [UInt8], seed: [UInt8]) {
            self.id = id
            self.seed = seed
        }

        func step(_ body: [UInt8], known: [Controller]) -> [UInt8] {
            let items = try! TLV8.read(body)
            switch TLV8.get(items, TLV8.state) {
            case [1]:
                let theirs = TLV8.get(items, TLV8.publicKey)!
                let mine = Curve25519.KeyAgreement.PrivateKey()
                let pub = Array(mine.publicKey.rawRepresentation)
                let shared = try! HAP.agree(mine, theirs)
                let sk = HAP.derive(salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info", shared)
                let sig = Array(try! HAP.signingKey(seed).signature(for: pub + id + theirs))
                let inner = TLV8.write([(TLV8.identifier, id), (TLV8.signature, sig)])
                state = (theirs, pub, shared)
                return TLV8.write([(TLV8.state, [2]), (TLV8.publicKey, pub),
                                   (TLV8.encryptedData, HAP.seal(sk, HAP.label("PV-Msg02"), aad: [], inner))])
            case [3]:
                let (theirs, pub, shared) = state!
                state = nil
                let sk = HAP.derive(salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info", shared)
                let inner = try! TLV8.read(try! HAP.open(sk, HAP.label("PV-Msg03"), aad: [],
                                                          TLV8.get(items, TLV8.encryptedData)!))
                let cid = TLV8.get(inner, TLV8.identifier)!
                let sig = TLV8.get(inner, TLV8.signature)!
                let ok = known.contains { $0.id == cid && HAP.verifySignature($0.key, sig, theirs + cid + pub) }
                guard ok else { return TLV8.write([(TLV8.state, [4]), (TLV8.error, [TLV8.errAuthentication])]) }
                secret = shared
                return TLV8.write([(TLV8.state, [4])])
            default:
                return TLV8.write([(TLV8.state, [2]), (TLV8.error, [1])])
            }
        }
    }
}
