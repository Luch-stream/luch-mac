// FairPlay SAP, the sender's side, against doubletake's vectors as luch-win's fairplay.rs tests carry them
// (`fairplay_vectors_test.go`, `fairplay_key_test.go`, `fpsap_test.go`, `fairplay_streamkey_test.go`), byte for byte;
// some are its authors' from the C playfair reference. Then a receiver's end and ours agreeing, the picture's one
// AES-CTR keystream and the sound's CBC.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import XCTest
@testable import LuchTV

final class FairPlayTests: XCTestCase {
    typealias FP = FairPlay

    func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
    func sha256(_ b: [UInt8]) -> String { hex(Array(SHA256.hash(data: b))) }

    /// A receiver SAP from the playfair_decrypt reference vector.
    let referenceReceiverSAP = apHex(
        "0001cc342a5e5b1a6773c20e21b8224df862481864ef810aae2e3703c8819c23"
            + "539de5f5d749bc5b7a266c496283ce7f03937ae1f616de0c15ff338ccaffb09e"
            + "aabbe40f5d5f558fb97f1731f8f7da60a0ec6579c33ea98312c3b67135a6694f"
            + "f82305d9ba5c615fa254d2b1834583cee42d4426c835a7a5f6c8421c0da3f1c7")

    /// A sender SAP from doubletake's old emulator snapshot.
    let referenceLocalSAP = apHex(
        "0001e4e3dd688293e6fa66b95ba41768e587c65f750218ff1be21543d573cefb"
            + "087bd36e0c6363c3c8242f4abcfa6d660b801032015405eb4ab04dda7aeff38f"
            + "fb36f4cfa48f0b5d92ae363f68b45925bbe6413ab6bdc4968f548d21e67d20f"
            + "1912b6820e53f1013cde29df7350a9b9fa7c51320aea62d2949786c87642e34ba")

    func testM3(_ mode: UInt8) -> [UInt8] {
        var m3 = FP.newRecord(kind: 3, len: 152)
        m3[12] = mode
        for i in 13..<m3.count { m3[i] = UInt8(truncatingIfNeeded: i * 7 + 3) }
        return m3
    }

    func testReceiverSAP(_ seed: UInt8) -> [UInt8] {
        var sap = [UInt8](repeating: 0, count: 128)
        sap[1] = 1
        for i in 2..<128 { sap[i] = UInt8(truncatingIfNeeded: i * 11) ^ seed }
        return sap
    }

    func rampMessage(_ mode: UInt8) -> [UInt8] {
        var m = [UInt8](repeating: 0, count: 164)
        m[12] = mode
        for i in 16..<144 { m[i] = UInt8(truncatingIfNeeded: i * 5 + 7) }
        return m
    }

    let entropy = (0..<126).map { UInt8($0 + 1) }

    func testPrimitiveVectors() {
        let block = (0..<64).map { UInt8(truncatingIfNeeded: $0 * 3 + 1) }
        let key = (0..<16).map { UInt8($0) }
        XCTAssertEqual(hex(FP.bytesLE(FP.md5Compress(FP.wordsLE(key), block, .kdf))), "f6f728cb5a4397b675664f9291b859aa")
        XCTAssertEqual(hex(FP.sapHash(block)), "75498a4e218773030e9cdf04f0c49367")
    }

    func testSAPHashCorpus() {
        var all: [UInt8] = []
        var state: UInt64 = 0x6a09_e667_f3bc_c909
        for _ in 0..<64 {
            let block = (0..<64).map { _ -> UInt8 in
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                return UInt8(truncatingIfNeeded: state)
            }
            all += FP.sapHash(block)
        }
        XCTAssertEqual(sha256(all), "36ad2a7920076af59452d9f0c91e3b7d1aebc53f9143bd6819e39119d4535c92")
    }

    func testMessageVectors() throws {
        let cases: [(UInt8, String, String)] = [
            (0, "b66a3295ffa6b56e02ed1b3d67fef74b90fe148570de65e6773669126a4905d8405644cae0b2f5ed6109c099c7aea7398dac8d623fbd69b87242b374d98f89502bb5a63e29c46a8ed0e98466966191ec1e6c8675087fde21337db1c8fab4c21db824026335f6fc37e2e5b6f53357d06994bd383d6029a0aff654fb1521bcdde4", "f7dd1ccb9e745f7951a6e325d73a1f5f"),
            (1, "0f95c6ddc8987eda18577da2db074e7c04715af8b3914a73be1b3d6c111953017ee0a39dfcab3e0d57f2f9fbd59c5e18101788c2ab8e3cbb403bcb48b53f3e5bf74f949e79fa5ca679df4bfcb33a69b1442675d03f948fe5bd0c5ffb64b73a5ab58f46d6baae097b599624147c2487991163ecffc4d966240f9526346a10fdb0", "b44ad891396f097aa309bc132f5b8889"),
            (2, "40f18751b44d733e0aa0416401a7d3f40375fad3ce56900602578bca14660909820e6ef3a5e943cafef5370f72c52177d9b82278b414811201a3d99202bedcca26a4d1ad08bc2669f4bae6ca54b8a120d0425edb6082f51f5aecdb547bfdb319099c9ea2729ae6a1c4480827ce9991e273843cf1c7d74ebbebc2657659bcea9f", "d38cd8efecdb20f333273c4312d9b236"),
            (3, "70a3c30edf0e1dfa1785ce4336ed547062672a47f714a0c1f89a83d95691103dfe5cf653d4cb8299793faf33fd0d4482ef5333b41ab094a90e1baf996bcf4989783f6918397fbacddaf00a2b97556dd8099841578bc5eb1444912b47298eaf356fdd6701bb3f64e725a80eb4c6f3556195de35c93e7cc703bdd24351468e9847", "769e2fe4c5ad7fbe6fd6772d00f529f4"),
        ]
        for (mode, decrypted, key) in cases {
            let message = rampMessage(mode)
            let plain = FP.decryptMessage(message)
            XCTAssertEqual(hex(plain), decrypted, "mode \(mode)")
            XCTAssertEqual(try FP.encryptMessage(mode, plain), Array(message[16..<144]), "mode \(mode)")
            XCTAssertEqual(hex(FP.wrappingKey(referenceReceiverSAP, message)), key, "mode \(mode)")
        }
    }

    func testKeyUnwrapVector() {
        let ekey = (0..<72).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) }
        XCTAssertEqual(hex(FP.unwrapRaw(referenceReceiverSAP, rampMessage(3), ekey)), "903e5be94732428e9965afb262b193a4")
    }

    func testKeyWrapRoundTrip() throws {
        for mode: UInt8 in 0...3 {
            let m3 = testM3(mode)
            let receiver = testReceiverSAP(mode)
            let raw: [UInt8] = [0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98, 0xa9, 0xba, 0xcb, 0xdc, 0xed, 0xfe, mode]
            let mask = (0..<16).map { UInt8($0 + 1) }
            let ekey = try FP.wrapKey(receiver, m3, raw: raw, mask: mask)
            XCTAssertEqual(ekey.count, 72)
            XCTAssertEqual(hex(Array(ekey[..<16])), "46504c59010201000000003c00000000")
            XCTAssertEqual(Array(ekey[32..<36]), [0, 0, 0, 16])
            XCTAssertEqual(Array(ekey[16..<32]), mask)
            // unwrap checks the HMAC as well.
            XCTAssertEqual(try FP.unwrap(receiver, m3, ekey), raw)
            XCTAssertEqual(FP.unwrapRaw(receiver, m3, ekey), raw)
            var bad = ekey
            bad[40] ^= 1
            XCTAssertThrowsError(try FP.unwrap(receiver, m3, bad))
        }
    }

    func testKeyWrapRejectsBadInput() {
        let receiver = testReceiverSAP(3)
        XCTAssertThrowsError(try FP.wrapKey(receiver, [UInt8](repeating: 0, count: 143), raw: [UInt8](repeating: 0, count: 16),
                                            mask: [UInt8](repeating: 0, count: 16)))
        var m3 = testM3(3)
        m3[12] = 4
        XCTAssertThrowsError(try FP.wrapKey(receiver, m3, raw: [UInt8](repeating: 0, count: 16),
                                            mask: [UInt8](repeating: 0, count: 16)))
    }

    func testAlternateMACVector() throws {
        let m2 = apHex("46504c5903010200000000820201cf32a25714b2524f8aa0ad7af164e37bcf4424e200047efc0ad67afcd95ded1c2730bb591b962ed63a9c4ded88ba8fc78de64d91ccfd5c7b56da88e31f5cceafc7431995a01665a54e1939d25b94db64b9e45d8d063e1e6af07e9656162b0efa404275ea5a44d9591c7256b9fbe6513898b80227721988571650942ad946688a")
        let m3 = apHex("46504c590301030000000098018f1a9c5b9228300aafe0b41f28b66a62a6cd62bf84eb623273dead10b1f034a8d568126faa133f6ad5ab91acda3839817b4d9530b679fee43ac9e950f6e7aaf1381bd2d3d5198a03bf5648890d19234270a3583e4651893be09c6c75463c42e544fec9abc9f7722a2cc254364365ef91ded76b8c00f9674b08920fb9401e4be6d52a33f2f9ed6fadb672be45c3cde5ad94f3fea5b32ee4")
        let raw = apHex("000102030405060708090a0b0c0d0e0f")
        let mask = apHex("c853e777b9b65e7652d768d97c974f15")
        let receiver = try FP.decryptBody(m2[13], Array(m2[14...]))
        XCTAssertEqual(receiver, referenceReceiverSAP)
        let ekey = try FP.wrapKey(receiver, m3, raw: raw, mask: mask)
        XCTAssertEqual(hex(Array(ekey[..<56])),
                       "46504c59010201000000003c00000000c853e777b9b65e7652d768d97c974f15000000102a53a0008888fe26bfb1e1f825f38f50d6730059")
        XCTAssertEqual(hex(FP.descriptor(FP.decryptMessage(m3), receiver)), "2fd95dc2c23122bc77c57b983a9188c4760db322")
    }

    func testKeyDecryptVector() {
        let m3 = apHex("46504c590301030000000098018f1a9c7d0af257b31f21f5c2d2bc814c032d457835ad0b06250574bbc7ab4a58cca6eead2c911d7f3e1e7ed4c058955dff3d5ceef014387a985bdb34995015e3dfbdacc56047cb926e093b13e9fdb5e1eee317c018bbc87fc5453c7671647da686da3d564875d03f8aea9d60092de06110bc7be0c16f391c369c75344ae47f33acfcf10e63a9b58bfce215e96001c49e4be967c5067f2a")
        let ekey = apHex("46504c59010201000000003c0000000088e4f82c8178c18b4751ac24b27c0c2a00000010c899dc6965c1081de6a9d966e2ba3e34548cdbc651c322db18dc22f58fe154a60aecee18")
        XCTAssertEqual(Array(ekey[32..<36]), [0, 0, 0, 16])
        XCTAssertEqual(hex(FP.unwrapRaw(referenceReceiverSAP, m3, ekey)), "8e1214398d46d72e7b1b8e32f80c8bf0")
    }

    func testTheStreamKeyIsMixedWithThePairingOnlyAfterOne() {
        let raw = [UInt8](repeating: 0xa5, count: 16), secret = [UInt8](repeating: 0x5a, count: 32)
        let mixed = FP.sha512x16(raw, secret)
        XCTAssertEqual(FP.streamKey(raw, secret: nil), raw)
        XCTAssertEqual(FP.streamKey(raw, secret: []), raw)
        XCTAssertEqual(FP.streamKey(raw, secret: secret), mixed)
        XCTAssertNotEqual(mixed, raw)
    }

    func testTableData() {
        var all = FP.T.FIRST_INPUT_MASK
        for t in [FP.firstTables, FP.secondTables] {
            for bank in 0..<9 { for i in 0..<16 { all += (0...255).map { t.round(bank, i, UInt8($0)) } } }
            for inp in 0..<4 { for v in 0...255 { all += (0..<4).map { t.mix(inp, $0, UInt8(v)) } } }
            for i in 0..<16 { all += (0...255).map { t.last(i, UInt8($0)) } }
        }
        XCTAssertEqual(all.count, 90128)
        XCTAssertEqual(sha256(all), "28d0986abebe30458348dfa2957aa1d52d6f3ad5a9468c5d8a9c4139b7ca2b43")
    }

    func testExchangeGoldenVectors() throws {
        let captured = apHex("46504c59030102000000008202034a114c26b77d4e2eec2c8f89fdb653b5b32d3576bc176816d110a14c3f53c08dbb936183bfdfe0a4f3c12e85216003b46f738c40c54da6c436d29d1b342d63c7b314309ae79a33bb1787709ef077cbfe4190117a3423e270fd1a2eac44da1a7934f59dc681d1b70783f228c4d077c2d495f5285c3bf8df586fc2ebfe17fb5b65")
        func sparse(_ i: Int) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: 128)
            p[i] = 0x42
            return p
        }
        let cases: [([UInt8], String)] = [
            ([UInt8](repeating: 0, count: 128), "6f627565f3e77f5b5ede91beee7baf92e4241e0b"),
            ([UInt8](repeating: 0xff, count: 128), "dc2cc74f2ed55484f59f95b96082f0f5c017dd17"),
            (Array(captured[14..<142]), "4b911e48af23d8406368aeafbb61bfcd569e3e55"),
            (sparse(0), "9bfb9556b8659c2ac94b7ef9e587d71e159ea624"),
            (sparse(63), "150d9fa4eb456e73ba48de5779c5c996b16b3b23"),
            (sparse(64), "a167db30424ff8890d085c0f1c92b2c5cc06fc45"),
            (sparse(127), "d246ec5e7adc8118994b8df77146529486ac7caf"),
        ]
        for (payload, want) in cases {
            let remote = try FP.decryptBody(3, payload)
            XCTAssertEqual(hex(FP.exchange(referenceLocalSAP, remote)), want)
        }
    }

    func testDescriptorVectors() throws {
        var one = [UInt8](repeating: 0, count: 128)
        one[0] = 1
        for (payload, want) in [([UInt8](repeating: 0, count: 128), "7e38958ffe4ed433743919fe7eb16376afa4eb9e"),
                                (one, "ea46797d726c6a9be43ffa72385ff97ce1c54f1b")] {
            let remote = try FP.decryptBody(3, payload)
            XCTAssertEqual(hex(FP.descriptor(referenceLocalSAP, remote)), want)
        }
    }

    func testASessionExchange() throws {
        var m2 = FP.newRecord(kind: 2, len: 130)
        m2[12] = 2
        m2[13] = 3
        let s = FP.Sap(entropy: entropy)
        XCTAssertEqual(hex(s.m1), "46504c590301010000000004020003bb")
        let m3 = try s.m3(m2)
        XCTAssertEqual(m3.count, 164)
        XCTAssertEqual(Array(m3[..<4]), Array("FPLY".utf8))
        let local = [0, 1] + entropy
        XCTAssertEqual(FP.decryptMessage(m3), local)
        let remote = try FP.decryptBody(3, [UInt8](repeating: 0, count: 128))
        XCTAssertEqual(s.remote, remote)
        XCTAssertEqual(Array(m3[144...]), FP.exchange(local, remote))
        let raw = (0..<16).map { UInt8($0) }
        let ekey = try s.wrap(raw, mask: [UInt8](repeating: 0x5a, count: 16))
        XCTAssertEqual(FP.unwrapRaw(remote, m3, ekey), raw)
        XCTAssertThrowsError(try s.m3(Array(m2[..<141])))
        for mode: UInt8 in [4, 0xff] {
            var bad = m2
            bad[13] = mode
            XCTAssertThrowsError(try s.m3(bad))
        }
        let other = try FP.Sap(entropy: [UInt8](repeating: 0xa5, count: 126)).m3(m2)
        XCTAssertNotEqual(Array(m3[16..<144]), Array(other[16..<144]))
    }

    func testTheReceiverPicksTheMode() throws {
        var receiver = [UInt8](repeating: 0, count: 128)
        receiver[1] = 1
        for i in 2..<128 { receiver[i] = UInt8(truncatingIfNeeded: i * 7 + 3) }
        let local = [0, 1] + entropy
        for mode: UInt8 in 0...3 {
            var m2 = FP.newRecord(kind: 2, len: 130)
            m2[12] = 2
            m2[13] = mode
            m2.replaceSubrange(14..., with: try FP.encryptMessage(mode, receiver))
            let s = FP.Sap(entropy: entropy)
            let m3 = try s.m3(m2)
            XCTAssertEqual(m3[12], mode)
            XCTAssertEqual(FP.decryptMessage(m3), local)
            XCTAssertEqual(s.remote, receiver)
            XCTAssertEqual(Array(m3[144...]), FP.exchange(local, receiver))
        }
    }

    func testM4ConfirmsM3() throws {
        var m3 = [UInt8](repeating: 0, count: 164)
        for i in 144..<164 { m3[i] = UInt8(i) }
        var m4 = FP.newRecord(kind: 4, len: 20)
        m4.replaceSubrange(12..., with: m3[144...])
        let s = FP.Sap(entropy: entropy)
        XCTAssertThrowsError(try s.m4(m4), "m4 before m3")
        XCTAssertThrowsError(try s.wrap([UInt8](repeating: 0, count: 16)), "a key before m3")
        s.m3 = m3
        XCTAssertNoThrow(try s.m4(m4))
        m4[31] ^= 1
        XCTAssertThrowsError(try s.m4(m4))
    }

    func testAReceiverAndASenderAgree() throws {
        for mode: UInt8 in 0...3 {
            let r = FP.DeviceSap(mode: mode)
            let s = FP.Sap()
            let m2 = try r.m2(s.m1)
            let m3 = try s.m3(m2)
            try s.m4(try r.m4(m3))
            let raw = HAP.random(16)
            XCTAssertEqual(try r.unwrap(try s.wrap(raw)), raw)
        }
    }

    func testThePictureIsOneKeystreamHoweverItIsCut() {
        let (key, iv) = FP.videoKeys([UInt8](repeating: 7, count: 16), id: 123_456_789)
        XCTAssertEqual(key, FP.sha512x16(Array("AirPlayStreamKey123456789".utf8), [UInt8](repeating: 7, count: 16)))
        XCTAssertEqual(iv, FP.sha512x16(Array("AirPlayStreamIV123456789".utf8), [UInt8](repeating: 7, count: 16)))
        let data = (0..<1000).map { UInt8(truncatingIfNeeded: $0 * 13) }
        var whole = data
        var c1 = FP.Ctr(key: key, iv: iv)
        c1.apply(&whole)
        var c = FP.Ctr(key: key, iv: iv)
        var cut: [UInt8] = []
        var at = 0
        for n in [5, 11, 16, 1, 100, 300, 567] {
            var part = Array(data[at..<at + n])
            c.apply(&part)
            cut += part
            at += n
        }
        XCTAssertEqual(whole, cut)
        XCTAssertNotEqual(whole, data)
        // The counter runs over the whole block, big-endian, as Go's cipher.NewCTR.
        var wrap = [UInt8](repeating: 0, count: 32)
        var cw = FP.Ctr(key: key, iv: [UInt8](repeating: 0xff, count: 16))
        cw.apply(&wrap)
        XCTAssertEqual(Array(wrap[16...]), FP.aesBlock(key, [UInt8](repeating: 0, count: 16), encrypt: true))
    }

    func testSoundPacketsEncryptWholeBlocksOnly() {
        let (key, iv) = ([UInt8](repeating: 3, count: 16), [UInt8](repeating: 9, count: 16))
        let plain = (0..<1415).map { UInt8(truncatingIfNeeded: $0) }
        var p = plain
        FP.cbcEncrypt(key, iv: iv, &p)
        XCTAssertEqual(Array(p[1408...]), Array(plain[1408...]))
        XCTAssertNotEqual(Array(p[..<16]), Array(plain[..<16]))
        FP.cbcDecrypt(key, iv: iv, &p)
        XCTAssertEqual(p, plain)
    }
}
