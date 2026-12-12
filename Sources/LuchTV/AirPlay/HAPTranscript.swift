// A debug build's way in to AirPlay 2's pairing from outside LuchTV, with fixed secrets: luch-parity's Mac driver
// replays spec/airplay_pairing.json's transcript through HAP.Setup and HAP.Verify (SRP's `a` and the X25519 key given
// instead of drawn) and HAP.Channel. Not in a release build (`swift build -c release`, Luch.app): a pairing there
// always draws its own.
// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
public enum HAPTranscript {
    public static func setupM1(transient: Bool) -> [UInt8] { HAP.setupM1(transient: transient) }

    /// The password of a transient pairing (3939).
    public static var transientCode: [UInt8] { HAP.transientCode }

    /// Pair-setup from M2 on, with `aPriv` as SRP's private number.
    public struct Setup {
        let setup: HAP.Setup

        public init(m2: [UInt8], code: [UInt8], aPriv: [UInt8]) throws {
            setup = try HAP.Setup(m2: m2, code: code, aPriv: aPriv)
        }

        public var m3: [UInt8] { setup.m3 }
        /// The SRP key once M4's proof is checked.
        public func m4(_ m4: [UInt8]) throws -> [UInt8] { try setup.m4(m4) }
        public func m5(ourID: String, seed: [UInt8]) -> [UInt8] { setup.m5(ourID: ourID, seed: seed) }
        /// The device's pairing id and key (a signature that does not match is not held against it: HAP.Setup.checkedM6).
        public func m6(_ m6: [UInt8], ourID: String, seed: [UInt8]) throws -> (id: [UInt8], key: [UInt8]) {
            let p = try setup.m6(m6, ourID: ourID, seed: seed)
            return (p.theirID, p.theirKey)
        }
    }

    /// Pair-verify with `privateKey` as our X25519 key.
    public struct Verify {
        let verify: HAP.Verify

        public init(privateKey: [UInt8]) throws { verify = try HAP.Verify(privateKey: privateKey) }

        public var m1: [UInt8] { verify.m1 }
        /// Our M3 and the session's secret, the device's identity in M2 checked against the pairing.
        public func m3(_ m2: [UInt8], ourID: String, seed: [UInt8], theirID: [UInt8],
                       theirKey: [UInt8]) throws -> (m3: [UInt8], secret: [UInt8]) {
            try verify.m3(m2, pairing: HAP.Pairing(ourID: ourID, ourSeed: seed, theirID: theirID, theirKey: theirKey))
        }
    }

    /// The control channel (`events: false`) or the events channel, as the sender sees it.
    public final class Channel {
        let channel: HAP.Channel

        public init(secret: [UInt8], events: Bool) {
            channel = events ? HAP.Channel.events(secret: secret, device: false)
                : HAP.Channel(secret: secret, device: false)
        }

        public func seal(_ data: [UInt8]) -> [UInt8] { channel.seal(data) }
        public func open(_ data: [UInt8]) throws -> [UInt8] { try channel.open(data) }
    }

    /// Why the device said no, in words (nil when it did not).
    public static func deviceError(_ message: [UInt8]) throws -> String? { HAP.deviceError(try TLV8.read(message)) }

    // What a check of a signed message needs (M5 and verify M3: CryptoKit's Ed25519 signs with added randomness).

    public static func derive(salt: String, info: String, _ ikm: [UInt8]) -> [UInt8] {
        HAP.derive(salt: salt, info: info, ikm)
    }

    /// The sealed item of a message (M5, verify M3) opened with `key` and the nonce `label` ("PS-Msg05"...).
    public static func openSealed(_ message: [UInt8], key: [UInt8], label: String) throws -> [(type: UInt8, value: [UInt8])] {
        guard let sealed = TLV8.get(try TLV8.read(message), TLV8.encryptedData) else {
            throw TVError("no sealed item")
        }
        return try TLV8.read(try HAP.open(key, HAP.label(label), aad: [], sealed))
    }

    /// A message of `state` with `items` sealed in it, as HAP.Setup.m5 and HAP.Verify.m3 lay it out.
    public static func sealed(state: UInt8, _ items: [(UInt8, [UInt8])], key: [UInt8], label: String) -> [UInt8] {
        TLV8.write([(TLV8.state, [state]),
                    (TLV8.encryptedData, HAP.seal(key, HAP.label(label), aad: [], TLV8.write(items)))])
    }

    public static func verifySignature(key: [UInt8], _ sig: [UInt8], _ message: [UInt8]) -> Bool {
        HAP.verifySignature(key, sig, message)
    }

    public static func seedPublic(_ seed: [UInt8]) -> [UInt8] { HAP.seedPublic(seed) }

    /// An item of a plain message (the device's key in verify M2), nil when it has none.
    public static func item(_ message: [UInt8], _ type: UInt8) throws -> [UInt8]? { TLV8.get(try TLV8.read(message), type) }

    public static let signature = TLV8.signature
    public static let publicKey = TLV8.publicKey
}
#endif
