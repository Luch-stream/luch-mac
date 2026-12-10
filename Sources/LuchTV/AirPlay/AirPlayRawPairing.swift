// The raw pairing of Apple's older AirPlay (luch-win's hap.rs `raw`, doubletake's sender, UxPlay's receiver): no TLV8
// and no SRP. `POST /pair-setup` with our Ed25519 key (32 bytes) answers the device's; `POST /pair-verify` (with
// `X-Apple-PD: 1`) is an X25519 exchange whose signatures go under AES-CTR keyed from the shared secret. The secret
// then mixes into FairPlay's stream key (FairPlay.streamKey). A device announces it with feature 27; one without it
// (or that answers its pair-setup with anything but a key) uses FairPlay's key as it is.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

enum AirPlayRawPairing {
    /// The keystream both signatures go under.
    static func cipher(_ shared: [UInt8]) -> FairPlay.Ctr {
        FairPlay.Ctr(key: FairPlay.sha512x16(Array("Pair-Verify-AES-Key".utf8), shared),
                     iv: FairPlay.sha512x16(Array("Pair-Verify-AES-IV".utf8), shared))
    }

    static func publicKey(seed: [UInt8]) -> [UInt8] {
        // swiftlint:disable:next force_try
        Array(try! Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation)
    }

    static func sign(seed: [UInt8], _ data: [UInt8]) -> [UInt8] {
        // swiftlint:disable:next force_try
        Array(try! Curve25519.Signing.PrivateKey(rawRepresentation: seed).signature(for: data))
    }

    static func valid(_ sig: [UInt8], _ data: [UInt8], key: [UInt8]) -> Bool {
        guard let k = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return false }
        return k.isValidSignature(sig, for: data)
    }

    static func shared(_ ours: Curve25519.KeyAgreement.PrivateKey, _ theirs: [UInt8]) throws -> [UInt8] {
        guard let k = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs),
              let s = try? ours.sharedSecretFromKeyAgreement(with: k) else { throw TVError("the device sent a bad key") }
        return s.withUnsafeBytes { Array($0) }
    }

    /// Our side of pair-verify: an X25519 key for this session, our Ed25519 seed.
    struct Verify {
        let ours = Curve25519.KeyAgreement.PrivateKey()
        let seed: [UInt8]
        var publicKey: [UInt8] { Array(ours.publicKey.rawRepresentation) }

        /// The first message (68 bytes): flags 1, our X25519 key, our Ed25519 key.
        var m1: [UInt8] { [1, 0, 0, 0] + publicKey + AirPlayRawPairing.publicKey(seed: seed) }

        /// From the device's answer (its X25519 key, its signature encrypted), checked against `theirKey` (the
        /// Ed25519 key its pair-setup gave): our proof (68 bytes) and the X25519 secret.
        func m3(_ m2: [UInt8], theirKey: [UInt8]) throws -> (m3: [UInt8], shared: [UInt8]) {
            guard m2.count == 96 else { throw TVError("its pair-verify answer is \(m2.count) bytes, not 96") }
            let theirs = Array(m2[..<32])
            let shared = try AirPlayRawPairing.shared(ours, theirs)
            var c = AirPlayRawPairing.cipher(shared)
            var sig = Array(m2[32...])
            c.apply(&sig)
            guard AirPlayRawPairing.valid(sig, theirs + publicKey, key: theirKey) else {
                throw TVError("the device's pair-verify signature does not match its key")
            }
            // The keystream goes on after the device's 64 bytes.
            var mine = AirPlayRawPairing.sign(seed: seed, publicKey + theirs)
            c.apply(&mine)
            return ([0, 0, 0, 0] + mine, shared)
        }
    }

    /// The device's side, for the fake receiver of the tests.
    final class Server {
        let seed: [UInt8]
        /// The sender's Ed25519 key from pair-setup.
        private(set) var theirs: [UInt8]?
        private var state: (theirs: [UInt8], ours: [UInt8], shared: [UInt8])?
        private(set) var secret: [UInt8]?

        init(seed: [UInt8] = HAP.random(32)) { self.seed = seed }

        /// pair-setup: their key in, ours out.
        func setup(_ body: [UInt8]) throws -> [UInt8] {
            guard body.count == 32 else { throw TVError("a raw pair-setup of \(body.count) bytes") }
            theirs = body
            return AirPlayRawPairing.publicKey(seed: seed)
        }

        /// pair-verify, both steps.
        func verify(_ body: [UInt8]) throws -> [UInt8] {
            guard body.count == 68 else { throw TVError("a raw pair-verify of \(body.count) bytes") }
            guard let theirKey = theirs else { throw TVError("pair-verify before pair-setup") }
            switch body[0] {
            case 1:
                guard Array(body[36...]) == theirKey else { throw TVError("pair-verify with another key than pair-setup's") }
                let theirs = Array(body[4..<36])
                let ours = Curve25519.KeyAgreement.PrivateKey()
                let pub = Array(ours.publicKey.rawRepresentation)
                let shared = try AirPlayRawPairing.shared(ours, theirs)
                var sig = AirPlayRawPairing.sign(seed: seed, pub + theirs)
                var c = AirPlayRawPairing.cipher(shared)
                c.apply(&sig)
                state = (theirs, pub, shared)
                return pub + sig
            case 0:
                guard let s = state else { throw TVError("no pair-verify going on") }
                state = nil
                var c = AirPlayRawPairing.cipher(s.shared)
                var skip = [UInt8](repeating: 0, count: 64)
                c.apply(&skip)
                var sig = Array(body[4...])
                c.apply(&sig)
                guard AirPlayRawPairing.valid(sig, s.theirs + s.ours, key: theirKey) else {
                    throw TVError("the sender's signature is wrong")
                }
                secret = s.shared
                return []
            default:
                throw TVError("pair-verify flags \(body[0])")
            }
        }
    }
}
