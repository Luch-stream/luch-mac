// AirPlay's pairing crypto against its standards' vectors, as luchd's srp.rs, hap.rs and tlv.rs tests: RFC 5054's SRP
// values, RFC 8439's ChaCha20-Poly1305, HKDF-SHA512, TLV8 as pyatv writes it, and whole pairings with the device's
// side (AirPlayDevice.swift).
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import XCTest
@testable import LuchTV

func apHex(_ s: String) -> [UInt8] {
    let d = s.filter(\.isHexDigit)
    var out: [UInt8] = []
    var i = d.startIndex
    while i < d.endIndex {
        let j = d.index(i, offsetBy: 2)
        out.append(UInt8(d[i..<j], radix: 16)!)
        i = j
    }
    return out
}

final class AirPlayCryptoTests: XCTestCase {
    func n(_ s: String) -> BigUInt { BigUInt(hex: s)! }

    /// The code an AirPlay TV shows is as long as the TV makes it: 4 digits on an LG (GlitchTip 196) or an Apple TV,
    /// 6 or 8 on others; spaces and dashes typed between them go; letters, fewer than 4 or more than 8 do not.
    func testAnAirPlayCodeIsFourToEightDigits() {
        XCTAssertEqual(AirPlayCodes.clean("1234"), "1234")
        XCTAssertEqual(AirPlayCodes.clean(" 12 34\n"), "1234")
        XCTAssertEqual(AirPlayCodes.clean("123-456"), "123456")
        XCTAssertEqual(AirPlayCodes.clean("1234 5678"), "12345678")
        XCTAssertEqual(AirPlayCodes.clean("12\r\n34"), "1234")
        for bad in ["", " ", "123", "123456789", "12a4", "12.34", "１２３４"] {
            XCTAssertNil(AirPlayCodes.clean(bad), bad)
        }
    }

    /// The hint says 4 digits where the TV is known to show 4, and nothing else.
    func testTheCodeHintIsFourDigitsOnTVsKnownToShowFour() {
        XCTAssertEqual(AirPlayCodes.hint(model: "AppleTV11,1", manufacturer: "Apple Inc.", thirdPartyTV: false), 4)
        XCTAssertEqual(AirPlayCodes.hint(model: "OLED55C1", manufacturer: "", thirdPartyTV: true), 4)
        XCTAssertEqual(AirPlayCodes.hint(model: "", manufacturer: "LG Electronics", thirdPartyTV: false), 4)
        XCTAssertEqual(AirPlayCodes.hint(model: "", manufacturer: "Roku", thirdPartyTV: false), 4)
        XCTAssertNil(AirPlayCodes.hint(model: "Mac16,10", manufacturer: "Apple Inc.", thirdPartyTV: false))
        XCTAssertNil(AirPlayCodes.hint(model: "", manufacturer: "Lgx", thirdPartyTV: false))
        XCTAssertNil(AirPlayCodes.hint(model: "", manufacturer: "", thirdPartyTV: false))
    }

    func testBigIntegersAddMultiplyAndReduce() {
        let a = n("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF")
        XCTAssertEqual((a + BigUInt(1)).bytes, [1] + [UInt8](repeating: 0, count: 16))
        XCTAssertEqual((a * a).description, "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFE00000000000000000000000000000001")
        XCTAssertEqual(n("123456789ABCDEF0123").mod(n("FEDCBA987")), n("98230aba4"))
        // 3^1000 mod (2^127 - 1): worked out with Python's pow(3, 1000, 2**127 - 1).
        let m = n("7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF")
        XCTAssertEqual(BigUInt(3).power(BigUInt(1000), modulo: m), n("741dd636fced9af3211f927e6e87a273"))
        XCTAssertEqual(BigUInt(7).power(BigUInt(0), modulo: m), BigUInt(1))
        XCTAssertEqual(BigUInt(0).bytes, [])
        XCTAssertEqual(BigUInt(5).bytes(padded: 3), [0, 0, 5])
    }

    /// RFC 5054 appendix B: the 1024-bit group with SHA-1, I = "alice", P = "password123".
    func testSRPAgainstRFC5054() throws {
        let g = SRP.Group(n: n("""
            EEAF0AB9 ADB38DD6 9C33F80A FA8FC5E8 60726187 75FF3C0B 9EA2314C 9C256576 D674DF74 96EA81D3 383B4813
            D692C6E0 E0D5D8E2 50B98BE4 8E495C1D 6089DAD1 5DC7D7B4 6154D6B6 CE8EF4AD 69B15D49 82559B29 7BCF1885
            C529F566 660E57EC 68EDBC3C 05726CC0 2FD4CBF4 976EAA9A FD5138FE 8376435B 9FC61D2F C0EB06E3
            """), g: BigUInt(2), hash: { parts in
                var h = Insecure.SHA1()
                for p in parts { h.update(data: p) }
                return Array(h.finalize())
            })
        let salt = n("BEB25379 D1A8581E B5A72767 3A2441EE").bytes
        XCTAssertEqual(g.k, n("7556AA04 5AEF2CDD 07ABAF0F 665C3E81 8913186F"))
        XCTAssertEqual(g.x(salt: salt, user: "alice", password: Array("password123".utf8)),
                       n("94B7555A ABE9127C C58CCF49 93DB6CF8 4D16C124"))
        let a = n("60975527 035CF2AD 1989806F 0407210B C81EDC04 E2762A56 AFD529DD DA2D4393")
        let b = n("E487CB59 D31AC550 471E81F0 0F6928E0 1DDA08E9 74A004F4 9E61F5D1 05284D20")
        let bigA = n("""
            61D5E490 F6F1B795 47B0704C 436F523D D0E560F0 C64115BB 72557EC4 4352E890 3211C046 92272D8B 2D1A5358
            A2CF1B6E 0BFCF99F 921530EC 8E393561 79EAE45E 42BA92AE ACED8251 71E1E8B9 AF6D9C03 E1327F44 BE087EF0 6530E69F
            66615261 EEF54073 CA11CF58 58F0EDFD FE15EFEA B349EF5D 76988A36 72FAC47B 0769447B
            """)
        let bigB = n("""
            BD0C6151 2C692C0C B6D041FA 01BB152D 4916A1E7 7AF46AE1 05393011 BAF38964 DC46A067 0DD125B9 5A981652
            236F99D9 B681CBF8 7837EC99 6C6DA044 53728610 D0C6DDB5 8B318885 D7D82C7F 8DEB75CE 7BD4FBAA 37089E6F 9C6059F3
            88838E7A 00030B33 1EB76840 910440B1 B27AAEAE EB4012B7 D7665238 A8E3FB00 4B117B58
            """)
        let s = n("""
            B0DC82BA BCF30674 AE450C02 87745E79 90A3381F 63B387AA F271A10D 233861E3 59B48220 F7C4693C 9AE12B0A
            6F67809F 0876E2D0 13800D6C 41BB59B6 D5979B5C 00A172B4 A2A5903A 0BDCAF8A 709585EB 2AFAFA8F 3499B200 210DCC1F
            10EB3394 3CD67FC8 8A2F39A4 BE5BEC4E C0A3212D C346D7E4 74B29EDE 8A469FFE CA686E5A
            """)
        XCTAssertEqual(g.pow(g.g, a), bigA)
        XCTAssertEqual(g.u(bigA, bigB), n("CE38B959 3487DA98 554ED47D 70A7AE5F 462EF019"))
        let server = SRP.Server(g, user: "alice", password: Array("password123".utf8), salt: salt, bPriv: b.bytes)
        XCTAssertEqual(server.bPub, bigB.bytes)
        let c = try SRP.Client(g, user: "alice", password: Array("password123".utf8), salt: salt, bPub: bigB.bytes,
                               aPriv: a.bytes)
        XCTAssertEqual(c.key, g.h(s.bytes), "the premaster secret is RFC 5054's")
        let v = try XCTUnwrap(server.verify(g, user: "alice", aPub: c.aPub, m1: c.m1))
        XCTAssertEqual(v.key, c.key)
        XCTAssertTrue(c.check(v.m2))
    }

    func testAWrongCodeIsFoundOutOnBothSides() throws {
        let g = SRP.group3072
        let salt = [UInt8](repeating: 3, count: 16)
        let server = SRP.Server(g, user: HAP.user, password: HAP.transientCode, salt: salt,
                                bPriv: [UInt8](repeating: 0x42, count: 32))
        let ok = try SRP.Client(g, user: HAP.user, password: HAP.transientCode, salt: salt, bPub: server.bPub,
                                aPriv: [UInt8](repeating: 0x17, count: 32))
        let v = try XCTUnwrap(server.verify(g, user: HAP.user, aPub: ok.aPub, m1: ok.m1))
        XCTAssertEqual(v.key.count, 64)
        XCTAssertTrue(ok.check(v.m2))
        let wrong = try SRP.Client(g, user: HAP.user, password: Array("1234".utf8), salt: salt, bPub: server.bPub,
                                   aPriv: [UInt8](repeating: 0x17, count: 32))
        XCTAssertNil(server.verify(g, user: HAP.user, aPub: wrong.aPub, m1: wrong.m1))
        XCTAssertFalse(wrong.check(v.m2))
        XCTAssertThrowsError(try SRP.Client(g, user: HAP.user, password: HAP.transientCode, salt: salt,
                                            bPub: g.n.bytes, aPriv: [1]))
    }

    /// RFC 8439 2.8.2, through CryptoKit with the RFC's nonce, and our 4+8 layout around it.
    func testChaCha20Poly1305IsRFC8439s() throws {
        let k = apHex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f")
        let text = Array("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".utf8)
        let box = try ChaChaPoly.seal(text, using: SymmetricKey(data: k),
                                      nonce: ChaChaPoly.Nonce(data: apHex("070000004041424344454647")),
                                      authenticating: apHex("50515253c0c1c2c3c4c5c6c7"))
        XCTAssertEqual(Array(box.ciphertext.prefix(16)), apHex("d31a8d34648e60db7b86afbc53ef7ec2"))
        XCTAssertEqual(Array(box.tag), apHex("1ae10b594f09e26a7e902ecbd0600691"))
        let sealed = HAP.seal(k, HAP.label("PV-Msg02"), aad: [], Array("hi".utf8))
        XCTAssertEqual(try HAP.open(k, HAP.label("PV-Msg02"), aad: [], sealed), Array("hi".utf8))
        XCTAssertThrowsError(try HAP.open(k, HAP.label("PV-Msg03"), aad: [], sealed))
    }

    /// HKDF-SHA512 of RFC 5869's test case 1 inputs, worked out with Python's hmac and hashlib (luchd's vector).
    func testHKDFSHA512() {
        let out = HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: [UInt8](repeating: 0x0b, count: 22)),
                                         salt: apHex("000102030405060708090a0b0c"), info: apHex("f0f1f2f3f4f5f6f7f8f9"),
                                         outputByteCount: 32)
        XCTAssertEqual(out.withUnsafeBytes { Array($0) },
                       apHex("832390086cda71fb47625bb5ceb168e4c8e26a1a16ed34d9fc7fe92c14815793"))
    }

    func testTLV8SplitsAndJoinsLongValues() throws {
        let key = [UInt8](repeating: 0x5a, count: 384)
        let b = TLV8.write([(TLV8.state, [1]), (TLV8.publicKey, key), (TLV8.proof, [UInt8](repeating: 9, count: 64))])
        // As pyatv's write_tlv: 06 01 01, then 03 ff (255 bytes), 03 81 (129 bytes), then 04 40.
        XCTAssertEqual(Array(b[0..<5]), [6, 1, 1, 3, 255])
        XCTAssertEqual(Array(b[(5 + 255)..<(5 + 257)]), [3, 129])
        XCTAssertEqual(b.count, 3 + 2 + 255 + 2 + 129 + 2 + 64)
        let items = try TLV8.read(b)
        XCTAssertEqual(TLV8.get(items, TLV8.state), [1])
        XCTAssertEqual(TLV8.get(items, TLV8.publicKey), key)
        XCTAssertEqual(TLV8.get(items, TLV8.proof)?.count, 64)
        XCTAssertThrowsError(try TLV8.read([6, 2, 1]))
        XCTAssertEqual(try TLV8.read([1, 1, 7, 1, 1, 8]).count, 2, "two short values of one type stay two")
    }

    func testTheChannelSealsInBlocksAndOpensInAnyPieces() throws {
        let secret = [UInt8](repeating: 9, count: 64)
        let us = HAP.Channel(secret: secret, device: false)
        let dev = HAP.Channel(secret: secret, device: true)
        let msg = (0..<3000).map { UInt8(truncatingIfNeeded: $0) }
        let sealed = us.seal(msg)
        XCTAssertEqual(sealed.count, 3000 + 3 * (2 + 16))
        XCTAssertEqual(Array(sealed[0..<2]), [0, 4], "1024, little endian")
        var got: [UInt8] = []
        var i = 0
        while i < sealed.count {
            got += try dev.open(Array(sealed[i..<min(i + 7, sealed.count)]))
            i += 7
        }
        XCTAssertEqual(got, msg)
        let back = dev.seal(Array("RTSP/1.0 200 OK\r\n\r\n".utf8))
        XCTAssertEqual(try us.open(back), Array("RTSP/1.0 200 OK\r\n\r\n".utf8))
        XCTAssertEqual(try dev.open(us.seal([0x78])), [0x78])
        var tampered = us.seal([0x79])
        tampered[3] ^= 1
        XCTAssertThrowsError(try dev.open(tampered))
    }

    func testTransientAndCodePairingsEndToEnd() throws {
        let devID = Array("A2:8C:C9:00:40:60".utf8)
        let devSeed = HAP.random(32)
        // Transient: M1-M4, both sides with the same secret.
        var server = AirPlayDevice.SetupServer(code: Array("1234".utf8), id: devID, seed: devSeed)
        var setup = try HAP.Setup(m2: server.step(HAP.setupM1(transient: true)).answer, code: HAP.transientCode)
        let secret = try setup.m4(server.step(setup.m3).answer)
        XCTAssertEqual(secret, server.key)

        // With a code: M1-M6 and a pairing, then pair-verify with it.
        server = AirPlayDevice.SetupServer(code: Array("1234".utf8), id: devID, seed: devSeed)
        setup = try HAP.Setup(m2: server.step(HAP.setupM1(transient: false)).answer, code: Array("1234".utf8))
        _ = try setup.m4(server.step(setup.m3).answer)
        let (ourID, ourSeed) = HAP.newIdentity()
        let (m6, controller) = server.step(setup.m5(ourID: ourID, seed: ourSeed))
        let pairing = try setup.m6(m6, ourID: ourID, seed: ourSeed)
        XCTAssertEqual(pairing.theirKey, HAP.seedPublic(devSeed))
        let known = [try XCTUnwrap(controller)]
        XCTAssertEqual(known[0], AirPlayDevice.Controller(id: Array(ourID.utf8), key: HAP.seedPublic(ourSeed)))

        var vs = AirPlayDevice.VerifyServer(id: devID, seed: devSeed)
        var v = HAP.Verify()
        let (m3, shared) = try v.m3(vs.step(v.m1, known: known), pairing: pairing)
        try HAP.Verify.m4(vs.step(m3, known: known))
        XCTAssertEqual(vs.secret, shared)

        // A wrong code: the device says so at M4, in words.
        server = AirPlayDevice.SetupServer(code: Array("1234".utf8), id: devID, seed: devSeed)
        setup = try HAP.Setup(m2: server.step(HAP.setupM1(transient: false)).answer, code: Array("9999".utf8))
        XCTAssertThrowsError(try setup.m4(server.step(setup.m3).answer)) {
            XCTAssertEqual(($0 as? TVError)?.message, "the code or password is wrong")
        }

        // A device that forgot us refuses pair-verify; another device under the same address is found out.
        vs = AirPlayDevice.VerifyServer(id: devID, seed: devSeed)
        v = HAP.Verify()
        let (m3b, _) = try v.m3(vs.step(v.m1, known: known), pairing: pairing)
        XCTAssertThrowsError(try HAP.Verify.m4(vs.step(m3b, known: [])))
        let other = AirPlayDevice.VerifyServer(id: devID, seed: HAP.random(32))
        v = HAP.Verify()
        XCTAssertThrowsError(try v.m3(other.step(v.m1, known: known), pairing: pairing)) {
            XCTAssertEqual(($0 as? TVError)?.message, "the TV is not the one paired with")
        }
    }

    /// M6 the way each fault makes it: a signature that does not match is a warning and the pairing is kept (LG's
    /// AirPlay SDK; pyatv does not check it); no identifier, or a seal that does not open, is no pairing.
    func testM6KeepsAPairingWithAWrongSignatureAndNothingElseWrong() throws {
        let devID = Array("A2:8C:C9:00:40:60".utf8)
        let devSeed = HAP.random(32)
        func m6(_ fault: AirPlayDevice.Fault) throws -> (pairing: HAP.Pairing, warning: String?) {
            let server = AirPlayDevice.SetupServer(code: Array("1234".utf8), id: devID, seed: devSeed)
            server.fault = fault
            let setup = try HAP.Setup(m2: server.step(HAP.setupM1(transient: false)).answer, code: Array("1234".utf8))
            _ = try setup.m4(server.step(setup.m3).answer)
            let (ourID, ourSeed) = HAP.newIdentity()
            return try setup.checkedM6(server.step(setup.m5(ourID: ourID, seed: ourSeed)).answer, ourID: ourID,
                                       seed: ourSeed)
        }
        let (p, warning) = try m6(.m6BadSignature)
        XCTAssertEqual(warning, "the TV's signature does not match its key")
        XCTAssertEqual(p.theirID, devID)
        XCTAssertEqual(p.theirKey, HAP.seedPublic(devSeed))
        XCTAssertThrowsError(try m6(.m6NoIdentifier)) {
            XCTAssertEqual(($0 as? TVError)?.message,
                           "the TV did not confirm itself at the last step: it sent no identifier")
        }
        XCTAssertThrowsError(try m6(.m6Undecryptable)) {
            XCTAssertEqual(($0 as? TVError)?.message,
                           "the TV did not confirm itself at the last step: its answer did not open")
        }
    }
}
