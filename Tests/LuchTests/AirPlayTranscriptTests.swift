// The parity transcript of AirPlay 2's pairing (luch-parity spec/airplay_pairing.json) through HAP.Setup and
// HAP.Verify with its fixed secrets in place of the random ones: SRP's `a` and the X25519 key are given, so every message
// is the transcript's byte for byte; CryptoKit's Ed25519 signs with added randomness, so the signed messages (M5,
// verify M3) are opened and their signatures checked, and only the rest is compared.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import XCTest
@testable import LuchTV

final class AirPlayTranscriptTests: XCTestCase {
    static let code = Array("1234".utf8)
    static let controllerID = "6C756368-0000-4000-8000-0000000000AA"
    static let srpA = "73ff9cf4c8eb0afb1e35a7ff9ccd002a5f7babb9422526e93c75b767063af999"
    static let verifyX25519 = "1257d4f7249e7d12a9d080aa5d4fd834ff2ce7c0ba05a620d861a029047848de"
    static let controllerSeed = "4ad2781f31ed65c3254e8c6645715164b6475ef18590d49bfc13edf94bf11298"
    static let setupM2 = """
        0601020210f5b63999cc2973352f1318e9faf3744e03ffe3e3d477f37d1e58e785042f361523506477647b60d46386cd24bf\
        0da08649148c82a79d939c425cb338bd5a2d93e77c9285604363a77e915575a190d531c7a7bbcc3b5e295e689efa684408d9\
        3f03de1adf6af5b3547b181a690fb3574fe3f07e7e2efd78b90f8f9d7c12f07f73f476a86c2c69802785031fb3612a9fd71b\
        a15b162da74960155f18580df001103eabcd97ad2c36a900d1c641165212abc61fae7087db56befc311877d17ade0ef19ab4\
        b424e9e9c116831c1edf64f1ba677e4ceafa8ae7f29cde96ec0e5def0297a817d292bbd912e58921541b3139d736d9914b71\
        f87b2f47836f982392947f8e448e62c35a698b9f66ed7685cbfd837303815ef886cdbda598eb2448e7d3ab8e3b38b8d74725\
        65600d615953df2cb2e029cdc2edbe19ce55a968487aed0869d879a6c394e6cb161e10b734f7f09a3779a995059a25f8682b\
        333035ce70b1660942d3687592746ad35dd8199195cb786fa4aa6e3c151defd1eb10e3622b95b105a29d83441936e91e7be7\
        0854e78495e860d30e
        """
    static let setupM4 = """
        060104044026c287565c1757c33f7415e1cadd891b4df6f1eb7b01c51bf2b98c61b783809184487ee2520ec5fb4ea06a41b6\
        5146bf3e3edb75d0f526c99fd17fda0319ecad
        """
    static let setupM6 = """
        060106058712fcf4d7b2602cf13c6544029a53d11e33c6347e095b2acd79e090983dd30e3975868fe81991d4830e5ac4194e\
        0e23d789e68e866c0f301ea97c0f92d6d22769bcdbdb01fcbd4128e09d7b8228cee694dd4e6059c06bacb6e52aa2a60dc30a\
        bbf0dcb011d74d6ac73ede96547f3f6c62a568b625907a6b589265bf14f6af1b1da3aad08160e436
        """
    static let verifyM2 = """
        0601020320e57e43e597a46d7a34e76fd8891dc74d482d49936f207c4799783154e49dc50f0565178b40a68c84a03fbc3766\
        fd22b3b53ca4c8c3589dcb230d8ad15d4592da79d2037f15bb3f93dafeed5253bc25fa74a09e3db49ccb569658d792d67e38\
        94563c55e9e1374a9636493af77f570dec5f7ab1e49e6056e1364695fdb3496a87398201d1377df0
        """
    static let wantSetupM3 = """
        06010303ff8e7666e713d724578d26c37e1eb1129621dd333e1ca7407afd7f9e5d0e750d4be8988ae52454dbfa54a1f7f9e5\
        48287a497dc588fe9bb21db01a62aa9031e7b70897a60445d6e72e92ddae664219cbf0ff6629d8481295338f8f69f50552ba\
        a2526c7842e8d72da6d52aedcf278f42cff3b04253bcfc886df5da6e6366c05cf83d6da8f513e722fe69dec361acc20278f1\
        817f6dc67e5a27edf23507fe6ed2e95dbab3688f1d37711b763ea928bb608ac0a2c5333f21072031c304fc85fe97a1aa6f1e\
        a442c919348605a05b4f64ee8893d1c487e2b8d0fc0160086050315c83004c06557bd2acf485ffebe113cf524d1a77d96946\
        5d4cf1cb4bbfb3ec288f0381fc08822e8599a7b37e9431bbabc79442a9efac1b47d5e19f5d3e6777d2e3a976702fb10424e2\
        a37fb6828949ea8d54cd71e68435099d0b857a8b40806b572b43172f97f580c413e6c9c22f1710f7a880b78b0e0f7c2b7c40\
        bed55238da8520f31772a5a8724b18da46b61354f9df98dbffd018a5a0605d7f1b3835b3529bb7beca0440d99c8eaf449505\
        97d2cecb55409ae22d7782e60b69323578ce433fa7adb0c90e17b67fb5cd51fffc31ada2a3a353d5551195e97a15bf8d6f98\
        2fbe8ecd04cbed
        """
    static let wantSRPKey = """
        73336a5b3a41308ef16db9bccc949881bb0c150cbbcb36c8725dfd8e2c72144d41cbe1137858e814be665b303f1049471e1f\
        73eec5ef0c6af3f2fd039ebb651b
        """
    static let wantSetupM5 = """
        060105059a080a8984054ffd35ce5ea1bd2395dc0c7b8b699693eda38e240d15bd243a43b6d045a2763a0f0217aa3ced6bda\
        b246fd360bd4e4910c75ad2dfb90855a898be961ed3f2e343a9299c4c52b5d3e331e86099176385417307c465b87654e2026\
        eee306c573efc83b2a82838356f3cc11b76280b2f65cd48af66d7a6e6fb73685be017099c30d9a90c94a62ae0b5c10c8627c\
        a12b65bf4c57cb33be
        """
    static let wantTVID = "41323a38433a43393a30303a34303a3630"
    static let wantTVKey = "02d058c29181bcc40557f032284e9e524b51114964fab8596bf064c17047184c"
    static let wantControllerPublic = "f49d4de45fa7cfa7b5e953abf0ec428b9aa27ebea0acab9d991c9d913f03bee4"
    static let wantVerifyM1 = "0601010320c4af02b1c28bf4ed2fbb36e469390a02cc5eedaf031df361a37305e0a91a8e15"
    static let wantVerifyM3 = """
        0601030578dcea123f3e61869135d5a3957cdf56a1f3bd02c3ff94f783792e7821810aac924c0147c1798b17432c1f9eb492\
        469da299c735c6b38e1c0d35f6cfaa3771c18f285e4e787672a590222d23b7b16968bc6dd54f629aecf632dc3b8d1eabe7ce\
        01a695a9a2803a55bf2bd70219363dbd26eccbe4e0e16d0d4a
        """
    static let wantVerifyShared = "91ff45282a7cc06fd418c235b93bbd5c9cb6cb53a6cc6ed4357c70d7ea721745"

    func unhex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return out
    }

    func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

    typealias T = AirPlayTranscriptTests

    /// The inner TLV of a sealed message (M5 or verify M3).
    func inner(_ message: [UInt8], key: [UInt8], label: String) throws -> TLV8.Items {
        let sealed = try XCTUnwrap(TLV8.get(try TLV8.read(message), TLV8.encryptedData))
        return try TLV8.read(try HAP.open(key, HAP.label(label), aad: [], sealed))
    }

    /// `ours` sealed again into a message of `state`: the transcript's when `sig` (its signature) replaces ours.
    func resealed(_ items: TLV8.Items, state: UInt8, key: [UInt8], label: String, sig: [UInt8]? = nil) -> [UInt8] {
        let inner = TLV8.write(items.map { ($0.type, $0.type == TLV8.signature ? (sig ?? $0.value) : $0.value) })
        return TLV8.write([(TLV8.state, [state]), (TLV8.encryptedData, HAP.seal(key, HAP.label(label), aad: [], inner))])
    }

    func testPairSetupWithTheTranscriptsSRPNumberIsItsByteForByte() throws {
        let setup = try HAP.Setup(m2: unhex(T.setupM2), code: T.code, aPriv: unhex(T.srpA))
        XCTAssertEqual(hex(setup.m3), T.wantSetupM3)
        let key = try setup.m4(unhex(T.setupM4))
        XCTAssertEqual(hex(key), T.wantSRPKey)

        // M5: the same id and key as the transcript's, each signature good for the same message.
        let m5 = setup.m5(ourID: T.controllerID, seed: unhex(T.controllerSeed))
        let sk = HAP.derive(salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info", key)
        let ours = try inner(m5, key: sk, label: "PS-Msg05")
        let theirs = try inner(unhex(T.wantSetupM5), key: sk, label: "PS-Msg05")
        XCTAssertEqual(ours.map { $0.type }, theirs.map { $0.type })
        XCTAssertEqual(TLV8.get(ours, TLV8.identifier), Array(T.controllerID.utf8))
        XCTAssertEqual(TLV8.get(ours, TLV8.publicKey), unhex(T.wantControllerPublic))
        let x = HAP.derive(salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info", key)
        let signed = x + Array(T.controllerID.utf8) + unhex(T.wantControllerPublic)
        for items in [ours, theirs] {
            XCTAssertTrue(HAP.verifySignature(unhex(T.wantControllerPublic), try XCTUnwrap(TLV8.get(items, TLV8.signature)),
                                              signed))
        }

        // byte for byte but for the signature: the Mac's frame as it was made, then with the transcript's signature
        XCTAssertEqual(resealed(ours, state: 5, key: sk, label: "PS-Msg05"), m5)
        XCTAssertEqual(hex(resealed(ours, state: 5, key: sk, label: "PS-Msg05", sig: TLV8.get(theirs, TLV8.signature))),
                       T.wantSetupM5)

        let pairing = try setup.m6(unhex(T.setupM6), ourID: T.controllerID, seed: unhex(T.controllerSeed))
        XCTAssertEqual(hex(pairing.theirID), T.wantTVID)
        XCTAssertEqual(hex(pairing.theirKey), T.wantTVKey)
    }

    func testPairVerifyWithTheTranscriptsX25519KeyIsItsByteForByte() throws {
        let v = try HAP.Verify(privateKey: unhex(T.verifyX25519))
        XCTAssertEqual(hex(v.m1), T.wantVerifyM1)
        let pairing = HAP.Pairing(ourID: T.controllerID, ourSeed: unhex(T.controllerSeed), theirID: unhex(T.wantTVID),
                                  theirKey: unhex(T.wantTVKey))
        let (m3, secret) = try v.m3(unhex(T.verifyM2), pairing: pairing)
        XCTAssertEqual(hex(secret), T.wantVerifyShared)

        let sk = HAP.derive(salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info", secret)
        let ours = try inner(m3, key: sk, label: "PV-Msg03")
        let theirs = try inner(unhex(T.wantVerifyM3), key: sk, label: "PV-Msg03")
        XCTAssertEqual(ours.map { $0.type }, theirs.map { $0.type })
        XCTAssertEqual(TLV8.get(ours, TLV8.identifier), Array(T.controllerID.utf8))
        let tvPublic = try XCTUnwrap(TLV8.get(try TLV8.read(unhex(T.verifyM2)), TLV8.publicKey))
        let signed = Array(unhex(T.wantVerifyM1).suffix(32)) + Array(T.controllerID.utf8) + tvPublic
        for items in [ours, theirs] {
            XCTAssertTrue(HAP.verifySignature(unhex(T.wantControllerPublic), try XCTUnwrap(TLV8.get(items, TLV8.signature)),
                                              signed))
        }
        XCTAssertEqual(resealed(ours, state: 3, key: sk, label: "PV-Msg03"), m3)
        XCTAssertEqual(hex(resealed(ours, state: 3, key: sk, label: "PV-Msg03", sig: TLV8.get(theirs, TLV8.signature))),
                       T.wantVerifyM3)
    }

    func testAKeyThatIsNoX25519KeyIsRefused() {
        XCTAssertThrowsError(try HAP.Verify(privateKey: [1, 2, 3]))
    }
}
