// MS-MICE's DTLS 1.2 client (DTLS.swift) as luchd's dtls.rs tests it: the PRF against its known vector, a whole
// handshake with a cookie round (and with a certificate request split in fragments) against the test server, sealed
// messages both ways and a tampered one refused, a sink whose key exchange is signed wrong refused, and the
// certificate keys read and checked for ECDSA and RSA (PKCS #1 and PSS).
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Security
import XCTest
@testable import LuchTV

final class DTLSTests: XCTestCase {
    /// RFC 5246's PRF with SHA-256, against the vector circulated on the TLS list (and used by Go's tests).
    func testThePRFMatchesItsTestVector() {
        let secret: [UInt8] = [0x9b, 0xbe, 0x43, 0x6b, 0xa9, 0x40, 0xf0, 0x17, 0xb1, 0x76, 0x52, 0x84, 0x9a, 0x71,
                               0xdb, 0x35]
        let seed: [UInt8] = [0xa0, 0xba, 0x9f, 0x93, 0x6c, 0xda, 0x31, 0x18, 0x27, 0xa6, 0xf7, 0x96, 0xff, 0xd5,
                             0x19, 0x8c]
        let out = DTLS.prf(secret, "test label", seed, 100)
        XCTAssertEqual(Array(out.prefix(16)), [0xe3, 0xf2, 0x29, 0xba, 0x72, 0x7b, 0xe1, 0x7b, 0x8d, 0x12, 0x26, 0x20,
                                               0x55, 0x7c, 0xd4, 0x53])
        XCTAssertEqual(out.count, 100)
    }

    /// Client and server talking until both are done.
    func run(askCert: Bool) throws -> (DTLS.Session, DTLS.Session) {
        let c = DTLS.Client(name: "Office PC")
        let s = DTLSServer(askCert: askCert)
        var toServer = c.start()
        var serverDone: DTLS.Session?
        for _ in 0..<6 {
            let (back, sd) = try s.handle(toServer)
            serverDone = serverDone ?? sd
            var next: [UInt8] = []
            for d in back {
                let (out, cd) = try c.handle(d)
                if let cd { return (cd, try XCTUnwrap(serverDone)) }
                next += out.flatMap { $0 }
            }
            toServer = next
        }
        throw DTLS.Failure("the handshake did not end")
    }

    func testAHandshakeWithACookieAgreesOnKeysBothWays() throws {
        for askCert in [false, true] {
            let (c, s) = try run(askCert: askCert)
            XCTAssertEqual(c.export("EXPORTER-test", 32), s.export("EXPORTER-test", 32))
            let sealed = c.seal(Array("source ready".utf8))
            XCTAssertNil(Data(sealed).range(of: Data("source ready".utf8)), "sealed, not in the clear")
            XCTAssertEqual(try s.open(sealed), Array("source ready".utf8))
            let back = s.seal(Array("pin response".utf8))
            XCTAssertEqual(try c.open(back), Array("pin response".utf8))
            // Tampered: one bit of the tag, or of the header the tag covers.
            var broken = s.seal(Array("pin response".utf8))
            broken[broken.count - 1] ^= 1
            XCTAssertThrowsError(try c.open(broken))
            var header = s.seal(Array("pin response".utf8))
            header[0] = DTLS.ctHandshake
            XCTAssertThrowsError(try c.open(header))
        }
    }

    func testASinkWithAWrongSignatureIsRefused() throws {
        let c = DTLS.Client(name: "Office PC")
        let s = DTLSServer(askCert: false)
        let (hv, _) = try s.handle(c.start())
        let (again, _) = try c.handle(hv[0])
        var (flight, _) = try s.handle(again[0])
        // The last byte of the ServerKeyExchange's signature sits just before ServerHelloDone's record.
        let doneRecord = flight[0].count - 13 - 12
        flight[0][doneRecord - 1] ^= 0x55
        XCTAssertThrowsError(try c.handle(flight[0])) { e in
            XCTAssertTrue("\(e)".contains("signature"), "\(e)")
        }
    }

    func testAForgedFinishedIsRefused() throws {
        let c = DTLS.Client(name: "Office PC")
        let s = DTLSServer(askCert: false)
        let (hv, _) = try s.handle(c.start())
        let (again, _) = try c.handle(hv[0])
        let (flight, _) = try s.handle(again[0])
        let (fin, _) = try c.handle(flight[0])
        var (last, _) = try s.handle(fin[0])
        last[0][last[0].count - 1] ^= 1
        XCTAssertThrowsError(try c.handle(last[0]))
    }

    func testACertificateKeyIsFound() throws {
        let id = DTLS.Identity(name: "Office PC")
        let (oid, key) = try DTLS.certKey(id.cert)
        XCTAssertEqual(oid, DTLS.oidEC)
        XCTAssertEqual(key.count, 65)
        let sig = id.sign(Array("hello".utf8))
        XCTAssertNoThrow(try DTLS.verify(cert: id.cert, alg: DTLS.ecdsaSHA256, msg: Array("hello".utf8), sig: sig))
        XCTAssertThrowsError(try DTLS.verify(cert: id.cert, alg: DTLS.ecdsaSHA256, msg: Array("hellp".utf8), sig: sig))
        XCTAssertThrowsError(try DTLS.verify(cert: id.cert, alg: DTLS.rsaPKCS1SHA256, msg: Array("hello".utf8), sig: sig),
                             "an RSA scheme with an EC key")
    }

    /// A sink with an RSA certificate signs its key exchange with PKCS #1 or PSS; both are checked with its key.
    func testRSASignaturesAreCheckedWithTheCertificatesKey() throws {
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        let priv = try XCTUnwrap(SecKeyCreateRandomKey(attrs as CFDictionary, nil))
        let pub = try XCTUnwrap(SecKeyCopyPublicKey(priv))
        let pkcs1 = [UInt8](try XCTUnwrap(SecKeyCopyExternalRepresentation(pub, nil)) as Data)
        let rsaAlg = DTLS.seq(DTLS.der(0x06, DTLS.oidRSA), [0x05, 0x00])
        let name = DTLS.seq(DTLS.der(0x31, DTLS.seq(DTLS.der(0x06, DTLS.oidCommonName),
                                                   DTLS.der(0x0c, Array("Living room TV".utf8)))))
        let validity = DTLS.seq(DTLS.der(0x17, Array("260101000000Z".utf8)), DTLS.der(0x17, Array("360101000000Z".utf8)))
        let tbs = DTLS.seq(DTLS.der(0xa0, DTLS.der(0x02, [2])), DTLS.der(0x02, [1]), rsaAlg, name, validity, name,
                           DTLS.seq(rsaAlg, DTLS.der(0x03, [0] + pkcs1)))
        let cert = DTLS.seq(tbs, rsaAlg, DTLS.der(0x03, [0, 0]))
        let msg = Array("client random, server random, params".utf8)
        for (alg, scheme) in [(DTLS.rsaPKCS1SHA256, SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA256),
                              (DTLS.rsaPSSSHA256, SecKeyAlgorithm.rsaSignatureMessagePSSSHA256)] {
            let sig = [UInt8](try XCTUnwrap(SecKeyCreateSignature(priv, scheme, Data(msg) as CFData, nil)) as Data)
            XCTAssertNoThrow(try DTLS.verify(cert: cert, alg: alg, msg: msg, sig: sig))
            XCTAssertThrowsError(try DTLS.verify(cert: cert, alg: alg, msg: msg + [0], sig: sig))
        }
    }

    func testFragmentsAreReassembledInAnyOrder() throws {
        var a = DTLS.Layer()
        let body: [UInt8] = Array(0..<40)
        func fragment(_ off: Int, _ n: Int) -> [UInt8] {
            let f = [DTLS.htCertificate] + DTLS.be24(body.count) + DTLS.be16(0) + DTLS.be24(off) + DTLS.be24(n)
                + Array(body[off..<off + n])
            return [DTLS.ctHandshake] + DTLS.version + [0, 0, 0, 0, 0, 0, 0, 0] + DTLS.be16(f.count) + f
        }
        var app: [[UInt8]] = []
        XCTAssertTrue(try a.takeIn(fragment(25, 15), app: &app).isEmpty)
        XCTAssertTrue(try a.takeIn(fragment(0, 10), app: &app).isEmpty)
        let done = try a.takeIn(fragment(5, 20), app: &app)
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(Array(done[0].1[12...]), body)
        XCTAssertThrowsError(try a.takeIn(fragment(0, 10) + [1], app: &app), "a record past its datagram")
    }
    /// A fragment's header is the other side's word: a message longer than any handshake, one far ahead of the next,
    /// or fragments that disagree on the type hold no memory and do not get in.
    func testReassemblyHoldsOnlyWhatTheHandshakeNeeds() throws {
        func fragment(_ ht: UInt8, len: Int, seq: Int, _ bytes: [UInt8]) -> [UInt8] {
            let f = [ht] + DTLS.be24(len) + DTLS.be16(seq) + DTLS.be24(0) + DTLS.be24(bytes.count) + bytes
            return [DTLS.ctHandshake] + DTLS.version + [0, 0, 0, 0, 0, 0, 0, 0] + DTLS.be16(f.count) + f
        }
        var app: [[UInt8]] = []
        var a = DTLS.Layer()
        XCTAssertThrowsError(try a.takeIn(fragment(DTLS.htCertificate, len: 0xff_ffff, seq: 0, [1]), app: &app),
                             "16 MB for one message")
        XCTAssertTrue(a.partial.isEmpty)
        for seq in [DTLS.Layer.window, 1000, 0xffff] {
            XCTAssertTrue(try a.takeIn(fragment(DTLS.htCertificate, len: 4, seq: seq, [1]), app: &app).isEmpty)
        }
        XCTAssertTrue(a.partial.isEmpty, "messages past the window are dropped")
        XCTAssertTrue(try a.takeIn(fragment(DTLS.htCertificate, len: 4, seq: 1, [1]), app: &app).isEmpty)
        XCTAssertEqual(a.partial.count, 1)
        XCTAssertThrowsError(try a.takeIn(fragment(DTLS.htServerKeyExchange, len: 4, seq: 1, [2]), app: &app),
                             "the same message as another type")
        XCTAssertThrowsError(try a.takeIn(fragment(DTLS.htCertificate, len: 5, seq: 1, [2]), app: &app))
    }

    /// A certificate's lengths are the sink's word too: a length of more than 3 bytes, none (0x80), or an element
    /// longer than the one holding it is refused, and no cut of a good certificate traps.
    func testACertificatesLengthsAreChecked() throws {
        let good = DTLS.Identity(name: "Office PC").cert
        for n in 0..<good.count {
            XCTAssertThrowsError(try DTLS.certKey(Array(good[0..<n])), "cut at \(n)")
        }
        XCTAssertThrowsError(try DTLS.certKey([0x30, 0x84, 0, 0, 0, 1, 0]), "4 bytes of length")
        XCTAssertThrowsError(try DTLS.certKey([0x30, 0x89, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]))
        XCTAssertThrowsError(try DTLS.certKey([0x30, 0x80, 0x30, 0x00, 0x00, 0x00]), "no length is not DER")
        // The certificate says 4 bytes, its first element 0x7f: past its parent, though not past the bytes.
        XCTAssertThrowsError(try DTLS.certKey([0x30, 0x04, 0x30, 0x7f] + [UInt8](repeating: 0, count: 200)))
    }
}
