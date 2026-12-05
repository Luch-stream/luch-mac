// DTLS 1.2 (RFC 6347) for MS-MICE's security handshake, ported from luchd/src/tv/wfd/dtls.rs. The datagrams travel
// in SECURITY_HANDSHAKE messages on the 7250 connection, not over UDP, so there is no loss to recover from and no
// retransmission here; and macOS's own DTLS (Network.framework) only runs over its own UDP sockets, which is why this
// exists. Sans I/O: each call takes the datagram that came and gives the ones to send.
//
// MS-MICE names DTLS but no cipher suite; we offer ECDHE with ECDSA or RSA and AES-128-GCM (RFC 5289), what any DTLS
// 1.2 stack has. Nobody's certificate is trusted: both are self-signed, and the person's PIN is what proves the sink
// (MS-MICE 3.1.5.6). The record layer and key schedule follow RFC 5246 and RFC 5288.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Security

enum DTLS {
    static let version: [UInt8] = [0xfe, 0xfd]

    static let ctCCS: UInt8 = 20
    static let ctAlert: UInt8 = 21
    static let ctHandshake: UInt8 = 22
    static let ctApp: UInt8 = 23

    static let htClientHello: UInt8 = 1
    static let htServerHello: UInt8 = 2
    static let htHelloVerify: UInt8 = 3
    static let htCertificate: UInt8 = 11
    static let htServerKeyExchange: UInt8 = 12
    static let htCertificateRequest: UInt8 = 13
    static let htServerHelloDone: UInt8 = 14
    static let htCertificateVerify: UInt8 = 15
    static let htClientKeyExchange: UInt8 = 16
    static let htFinished: UInt8 = 20

    /// TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256 and TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256.
    static let ecdheECDSA: UInt16 = 0xc02b
    static let ecdheRSA: UInt16 = 0xc02f
    static let secp256r1: UInt16 = 23
    static let ecdsaSHA256: UInt16 = 0x0403
    static let rsaPKCS1SHA256: UInt16 = 0x0401
    static let rsaPSSSHA256: UInt16 = 0x0804

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ s: String) { description = "DTLS: " + s }
    }

    /// TLS 1.2's PRF with SHA-256 (RFC 5246 5).
    static func prf(_ secret: [UInt8], _ label: String, _ seed: [UInt8], _ len: Int) -> [UInt8] {
        let key = SymmetricKey(data: secret)
        func mac(_ m: [UInt8]) -> [UInt8] { Array(HMAC<SHA256>.authenticationCode(for: m, using: key)) }
        let ls = Array(label.utf8) + seed
        var a = mac(ls)
        var out: [UInt8] = []
        while out.count < len {
            out += mac(a + ls)
            a = mac(a)
        }
        return Array(out.prefix(len))
    }

    static func random(_ n: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return b
    }

    // MARK: - bytes

    static func u16(_ b: [UInt8], _ at: Int) throws -> Int {
        guard at >= 0, at + 2 <= b.count else { throw Failure("cut short") }
        return Int(b[at]) << 8 | Int(b[at + 1])
    }

    static func u24(_ b: [UInt8], _ at: Int) throws -> Int {
        guard at >= 0, at + 3 <= b.count else { throw Failure("cut short") }
        return Int(b[at]) << 16 | Int(b[at + 1]) << 8 | Int(b[at + 2])
    }

    static func be16(_ n: Int) -> [UInt8] { [UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] }
    static func be24(_ n: Int) -> [UInt8] { [UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] }

    /// A length-prefixed vector: `w` bytes of length, then the bytes; and where the next field starts.
    static func vec(_ b: [UInt8], _ at: Int, _ w: Int) throws -> ([UInt8], Int) {
        let n: Int
        switch w {
        case 1:
            guard at < b.count else { throw Failure("cut short") }
            n = Int(b[at])
        case 2: n = try u16(b, at)
        default: n = try u24(b, at)
        }
        guard at + w + n <= b.count else { throw Failure("a vector past its message") }
        return (Array(b[at + w..<at + w + n]), at + w + n)
    }

    static func putVec(_ out: inout [UInt8], _ w: Int, _ v: [UInt8]) {
        switch w {
        case 1: out.append(UInt8(v.count))
        case 2: out += be16(v.count)
        default: out += be24(v.count)
        }
        out += v
    }

    // MARK: - records

    /// One direction's record protection: AES-128-GCM with the explicit nonce as epoch and sequence (RFC 5288 3).
    struct Cipher {
        let key: SymmetricKey
        let salt: [UInt8]

        init(key: [UInt8], salt: [UInt8]) {
            self.key = SymmetricKey(data: key)
            self.salt = salt
        }

        static func aad(_ es: [UInt8], _ ct: UInt8, _ len: Int) -> [UInt8] { es + [ct] + version + be16(len) }

        func seal(_ es: [UInt8], _ ct: UInt8, _ plain: [UInt8]) -> [UInt8] {
            // A 12-byte nonce and a 16-byte key always make a box.
            let box = try! AES.GCM.seal(plain, using: key, nonce: AES.GCM.Nonce(data: salt + es),
                                        authenticating: Self.aad(es, ct, plain.count))
            return es + Array(box.ciphertext) + Array(box.tag)
        }

        func open(_ es: [UInt8], _ ct: UInt8, _ body: [UInt8]) throws -> [UInt8] {
            guard body.count >= 8 + 16 else { throw Failure("a sealed record too short") }
            let explicit = Array(body[0..<8])
            let sealed = Array(body[8...])
            let n = sealed.count - 16
            do {
                let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: salt + explicit),
                                                ciphertext: sealed[0..<n], tag: sealed[n...])
                return Array(try AES.GCM.open(box, using: key, authenticating: Self.aad(es, ct, n)))
            } catch {
                throw Failure("a record that does not decrypt")
            }
        }
    }

    /// Each record of a datagram, whole: a key exchange must be taken before the sealed record after it is read.
    static func split(_ d: [UInt8]) throws -> [[UInt8]] {
        var out: [[UInt8]] = []
        var at = 0
        while at < d.count {
            guard at + 13 <= d.count else { throw Failure("a record header cut short") }
            let end = at + 13 + (try u16(d, at + 11))
            guard end <= d.count else { throw Failure("a record past its datagram") }
            out.append(Array(d[at..<end]))
            at = end
        }
        return out
    }

    /// Both sides' common state: sequence numbers, the transcript, reassembly, and the keys once agreed.
    struct Layer {
        var writeEpoch = 0
        var writeSeq: [UInt64] = [0, 0]
        var readEpoch = 0
        var sendMsgSeq = 0
        var nextMsgSeq = 0
        /// message_seq -> (type, length, bytes, which bytes are in).
        var partial: [Int: (ht: UInt8, len: Int, body: [UInt8], have: [Bool])] = [:]
        /// The longest handshake message taken (a certificate chain is a few kilobytes), and how many messages past
        /// the next one are kept.
        static let maxMessage = 32 * 1024
        static let window = 8
        var transcript: [UInt8] = []
        var write: Cipher?
        var read: Cipher?
        var out: [UInt8] = []

        mutating func es() -> [UInt8] {
            let s = writeSeq[writeEpoch]
            writeSeq[writeEpoch] += 1
            return be16(writeEpoch) + (0..<6).map { UInt8(truncatingIfNeeded: s >> (8 * (5 - $0))) }
        }

        /// A record onto the datagram being built, sealed once the epoch is 1.
        mutating func record(_ ct: UInt8, _ plain: [UInt8]) {
            let es = es()
            let body = writeEpoch == 1 && write != nil ? write!.seal(es, ct, plain) : plain
            out += [ct] + version + es + be16(body.count) + body
        }

        static func header(_ ht: UInt8, _ len: Int, _ seq: Int) -> [UInt8] {
            [ht] + be24(len) + be16(seq) + [0, 0, 0] + be24(len)
        }

        /// A handshake message, whole in one record, and into the transcript (`keep`).
        mutating func handshake(_ ht: UInt8, _ body: [UInt8], keep: Bool = true) {
            let m = Self.header(ht, body.count, sendMsgSeq) + body
            sendMsgSeq += 1
            if keep { transcript += m }
            record(ctHandshake, m)
        }

        mutating func changeCipher() {
            record(ctCCS, [1])
            writeEpoch = 1
        }

        mutating func take() -> [UInt8] {
            defer { out = [] }
            return out
        }

        var hash: [UInt8] { Array(SHA256.hash(data: transcript)) }

        /// The datagram's records: handshake messages whole and in order (type, the message with its header);
        /// application data into `app`.
        mutating func takeIn(_ d: [UInt8], app: inout [[UInt8]]) throws -> [(UInt8, [UInt8])] {
            var done: [(UInt8, [UInt8])] = []
            for r in try split(d) {
                let ct = r[0]
                let es = Array(r[3..<11])
                let body = Array(r[13...])
                let epoch = Int(es[0]) << 8 | Int(es[1])
                let plain: [UInt8]
                if epoch == 0 {
                    plain = body
                } else if epoch == 1, readEpoch == 1 {
                    guard let read else { throw Failure("sealed before keys") }
                    plain = try read.open(es, ct, body)
                } else {
                    throw Failure("a record of epoch \(epoch) out of turn")
                }
                switch ct {
                case ctCCS: readEpoch = 1
                case ctAlert: throw Failure("the other side's alert \(plain)")
                case ctApp: app.append(plain)
                case ctHandshake:
                    var at = 0
                    while at + 12 <= plain.count {
                        let ht = plain[at]
                        let len = try u24(plain, at + 1)
                        let seq = try u16(plain, at + 4)
                        let off = try u24(plain, at + 6)
                        let flen = try u24(plain, at + 9)
                        guard at + 12 + flen <= plain.count else { throw Failure("a fragment past its record") }
                        guard off + flen <= len else { throw Failure("a fragment past its message") }
                        guard len <= Self.maxMessage else { throw Failure("a handshake message of \(len) bytes") }
                        // Only the next few messages are kept: a sink's flight is five, and nothing ahead of it
                        // may hold memory.
                        if seq >= nextMsgSeq, seq < nextMsgSeq + Self.window {
                            var e = partial[seq] ?? (ht, len, [UInt8](repeating: 0, count: len),
                                                     [Bool](repeating: false, count: len))
                            guard e.len == len else { throw Failure("a message's fragments disagree on its length") }
                            guard e.ht == ht else { throw Failure("a message's fragments disagree on its type") }
                            e.body.replaceSubrange(off..<off + flen, with: plain[at + 12..<at + 12 + flen])
                            for i in off..<off + flen { e.have[i] = true }
                            partial[seq] = e
                        }
                        at += 12 + flen
                    }
                    while let e = partial[nextMsgSeq], !e.have.contains(false) {
                        partial[nextMsgSeq] = nil
                        done.append((e.ht, Self.header(e.ht, e.len, nextMsgSeq) + e.body))
                        nextMsgSeq += 1
                    }
                default: throw Failure("record type \(ct)")
                }
            }
            return done
        }
    }

    /// The keys of both directions from the master secret (RFC 5246 6.3; 16-byte keys, 4-byte salts): the client's
    /// writing key first.
    static func keys(_ master: [UInt8], client: [UInt8], server: [UInt8]) -> (Cipher, Cipher) {
        let kb = prf(master, "key expansion", server + client, 40)
        return (Cipher(key: Array(kb[0..<16]), salt: Array(kb[32..<36])),
                Cipher(key: Array(kb[16..<32]), salt: Array(kb[36..<40])))
    }

    static func masterSecret(_ pms: [UInt8], client: [UInt8], server: [UInt8]) -> [UInt8] {
        prf(pms, "master secret", client + server, 48)
    }

    // MARK: - certificates

    static let oidEC: [UInt8] = [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]
    static let oidRSA: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]
    static let oidP256: [UInt8] = [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]
    static let oidECDSASHA256: [UInt8] = [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]
    static let oidCommonName: [UInt8] = [0x55, 0x04, 0x03]

    /// The SubjectPublicKeyInfo's algorithm OID and key bits of a DER certificate, read just far enough.
    static func certKey(_ der: [UInt8]) throws -> (oid: [UInt8], key: [UInt8]) {
        /// The element at `at`, which with its contents ends by `end` (its parent's end).
        func tlv(_ at: Int, _ end: Int) throws -> (tag: UInt8, start: Int, len: Int) {
            guard at >= 0, end <= der.count, at + 2 <= end else { throw Failure("certificate cut short") }
            let l0 = Int(der[at + 1])
            var len = l0, hdr = 2
            if l0 >= 0x80 {
                // The long form: 1 to 3 bytes of length (no certificate is 16 MB); 0x80 (no length) is not DER.
                let n = l0 & 0x7f
                guard (1...3).contains(n) else { throw Failure("a certificate length of \(n) bytes") }
                guard at + 2 + n <= end else { throw Failure("certificate cut short") }
                len = der[at + 2..<at + 2 + n].reduce(0) { $0 << 8 | Int($1) }
                hdr = 2 + n
            }
            guard len <= end - at - hdr else { throw Failure("certificate cut short") }
            return (der[at], at + hdr, len)
        }
        func end(_ t: (tag: UInt8, start: Int, len: Int)) -> Int { t.start + t.len }
        let cert = try tlv(0, der.count)
        let tbs = try tlv(cert.start, end(cert))
        var at = tbs.start
        let first = try tlv(at, end(tbs))
        if first.tag == 0xa0 { at = end(first) }
        // serial, signature, issuer, validity, subject
        for _ in 0..<5 {
            at = end(try tlv(at, end(tbs)))
        }
        let spki = try tlv(at, end(tbs))
        let alg = try tlv(spki.start, end(spki))
        let oid = try tlv(alg.start, end(alg))
        let bits = try tlv(end(alg), end(spki))
        guard bits.len >= 1 else { throw Failure("certificate key empty") }
        return (Array(der[oid.start..<oid.start + oid.len]), Array(der[bits.start + 1..<bits.start + bits.len]))
    }

    /// Checks a signature made with the certificate's key: ECDSA P-256 through CryptoKit, RSA through Security.
    static func verify(cert: [UInt8], alg: UInt16, msg: [UInt8], sig: [UInt8]) throws {
        let (oid, key) = try certKey(cert)
        let ok: Bool
        switch (alg, oid) {
        case (ecdsaSHA256, oidEC):
            guard let pub = try? P256.Signing.PublicKey(x963Representation: key),
                  let s = try? P256.Signing.ECDSASignature(derRepresentation: sig) else {
                throw Failure("the key exchange's signature is wrong")
            }
            ok = pub.isValidSignature(s, for: msg)
        case (rsaPKCS1SHA256, oidRSA), (rsaPSSSHA256, oidRSA):
            let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
            guard let pub = SecKeyCreateWithData(Data(key) as CFData, attrs as CFDictionary, nil) else {
                throw Failure("the sink's RSA key does not read")
            }
            let scheme: SecKeyAlgorithm = alg == rsaPSSSHA256 ? .rsaSignatureMessagePSSSHA256
                : .rsaSignatureMessagePKCS1v15SHA256
            ok = SecKeyVerifySignature(pub, scheme, Data(msg) as CFData, Data(sig) as CFData, nil)
        default:
            throw Failure(String(format: "signature scheme 0x%04x with that key", alg))
        }
        guard ok else { throw Failure("the key exchange's signature is wrong") }
    }

    /// DER, as much as a self-signed certificate needs.
    static func der(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        let n = body.count
        let len: [UInt8] = n < 0x80 ? [UInt8(n)] : n < 0x100 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 0xff)]
        return [tag] + len + body
    }

    static func seq(_ parts: [UInt8]...) -> [UInt8] { der(0x30, parts.flatMap { $0 }) }

    /// A self-signed P-256 certificate and its key, made for one session.
    struct Identity {
        let key: P256.Signing.PrivateKey
        let cert: [UInt8]

        init(name: String) {
            key = P256.Signing.PrivateKey()
            let alg = seq(der(0x06, oidECDSASHA256))
            let cn = seq(der(0x31, seq(der(0x06, oidCommonName), der(0x0c, Array(name.utf8)))))
            let f = DateFormatter()
            f.dateFormat = "yyMMddHHmmss'Z'"
            f.timeZone = TimeZone(identifier: "UTC")
            f.locale = Locale(identifier: "en_US_POSIX")
            let now = Date()
            let validity = seq(der(0x17, Array(f.string(from: now.addingTimeInterval(-86_400)).utf8)),
                               der(0x17, Array(f.string(from: now.addingTimeInterval(86_400 * 365)).utf8)))
            let spki = seq(seq(der(0x06, oidEC), der(0x06, oidP256)), der(0x03, [0] + Array(key.publicKey.x963Representation)))
            let serial = der(0x02, [0x01] + random(8))
            let tbs = seq(der(0xa0, der(0x02, [2])), serial, alg, cn, validity, cn, spki)
            let sig = try! key.signature(for: tbs).derRepresentation
            cert = seq(tbs, alg, der(0x03, [0] + Array(sig)))
        }

        func sign(_ msg: [UInt8]) -> [UInt8] { Array(try! key.signature(for: msg).derRepresentation) }

        var certificateMsg: [UInt8] {
            var one: [UInt8] = []
            putVec(&one, 3, cert)
            var m: [UInt8] = []
            putVec(&m, 3, one)
            return m
        }
    }

    // MARK: - after the handshake

    /// What a finished handshake leaves: the protection of later messages, and keying material for the stream.
    final class Session {
        var layer: Layer
        let master: [UInt8]
        let clientRandom: [UInt8]
        let serverRandom: [UInt8]

        init(layer: Layer, master: [UInt8], clientRandom: [UInt8], serverRandom: [UInt8]) {
            self.layer = layer
            self.master = master
            self.clientRandom = clientRandom
            self.serverRandom = serverRandom
        }

        /// `plain` as one application-data record.
        func seal(_ plain: [UInt8]) -> [UInt8] {
            layer.record(ctApp, plain)
            return layer.take()
        }

        /// The application data in a datagram of the other side's.
        func open(_ d: [UInt8]) throws -> [UInt8] {
            var app: [[UInt8]] = []
            _ = try layer.takeIn(d, app: &app)
            guard !app.isEmpty else { throw Failure("no application data where it was expected") }
            return app.flatMap { $0 }
        }

        /// Keying material from the master secret (RFC 5705), for whatever protects the stream.
        func export(_ label: String, _ len: Int) -> [UInt8] {
            prf(master, label, clientRandom + serverRandom, len)
        }
    }

    // MARK: - our side

    /// The source is the DTLS client (MS-MICE 3.2.5.4: it sends the first handshake message).
    final class Client {
        enum Step { case hello, flight, finished }

        var layer = Layer()
        private var step = Step.hello
        let random = DTLS.random(32)
        private var serverRandom: [UInt8] = []
        private(set) var suite: UInt16 = 0
        private var serverCert: [UInt8] = []
        private var serverPoint: [UInt8] = []
        private var certRequested = false
        private var master: [UInt8] = []
        private let name: String

        /// The client and its first datagram (the ClientHello).
        init(name: String) {
            self.name = name
        }

        func start() -> [UInt8] {
            layer.handshake(htClientHello, hello(cookie: []))
            return layer.take()
        }

        private func hello(cookie: [UInt8]) -> [UInt8] {
            var h = version + random
            h.append(0) // no session to resume
            putVec(&h, 1, cookie)
            putVec(&h, 2, be16(Int(ecdheECDSA)) + be16(Int(ecdheRSA)))
            putVec(&h, 1, [0])
            var ext: [UInt8] = []
            func add(_ t: UInt16, _ v: [UInt8]) {
                ext += be16(Int(t))
                putVec(&ext, 2, v)
            }
            var groups: [UInt8] = []
            putVec(&groups, 2, be16(Int(secp256r1)))
            add(10, groups)
            add(11, [1, 0]) // uncompressed points
            var algs: [UInt8] = []
            putVec(&algs, 2, [ecdsaSHA256, rsaPSSSHA256, rsaPKCS1SHA256].flatMap { be16(Int($0)) })
            add(13, algs)
            add(0xff01, [0]) // renegotiation_info: a first handshake
            putVec(&h, 2, ext)
            return h
        }

        /// Takes the server's datagram; the datagrams to answer with, and the session once it is done.
        func handle(_ d: [UInt8]) throws -> (send: [[UInt8]], done: Session?) {
            var send: [[UInt8]] = []
            for rec in try split(d) {
                var none: [[UInt8]] = []
                for (ht, m) in try layer.takeIn(rec, app: &none) {
                    let body = Array(m[12...])
                    switch (step, ht) {
                    case (.hello, htHelloVerify):
                        // The cookie round: neither hello nor this goes into the transcript (RFC 6347 4.2.1).
                        let (cookie, _) = try vec(body, 2, 1)
                        layer.transcript = []
                        layer.handshake(htClientHello, hello(cookie: cookie))
                        send.append(layer.take())
                    case (.hello, htServerHello):
                        layer.transcript += m
                        guard body.count >= 34 else { throw Failure("hello cut short") }
                        serverRandom = Array(body[2..<34])
                        let (_, at) = try vec(body, 34, 1)
                        suite = UInt16(try u16(body, at))
                        guard [ecdheECDSA, ecdheRSA].contains(suite) else {
                            throw Failure(String(format: "the sink chose suite 0x%04x", suite))
                        }
                        step = .flight
                    case (.flight, htCertificate):
                        layer.transcript += m
                        let (list, _) = try vec(body, 0, 3)
                        serverCert = try vec(list, 0, 3).0
                    case (.flight, htServerKeyExchange):
                        layer.transcript += m
                        guard body.first == 3, try u16(body, 1) == Int(secp256r1) else {
                            throw Failure("the sink's key exchange is not on P-256")
                        }
                        let (point, at) = try vec(body, 3, 1)
                        let alg = UInt16(try u16(body, at))
                        let (sig, _) = try vec(body, at + 2, 2)
                        try verify(cert: serverCert, alg: alg, msg: random + serverRandom + Array(body[0..<at]), sig: sig)
                        serverPoint = point
                    case (.flight, htCertificateRequest):
                        layer.transcript += m
                        certRequested = true
                    case (.flight, htServerHelloDone):
                        layer.transcript += m
                        send.append(try flight())
                        step = .finished
                    case (.finished, htFinished):
                        guard body == prf(master, "server finished", layer.hash, 12) else {
                            throw Failure("the sink's Finished does not match")
                        }
                        let s = Session(layer: layer, master: master, clientRandom: random, serverRandom: serverRandom)
                        layer = Layer()
                        return (send, s)
                    default:
                        throw Failure("handshake message \(ht) out of turn")
                    }
                }
            }
            return (send, nil)
        }

        /// Certificate (when asked), ClientKeyExchange, CertificateVerify, ChangeCipherSpec, Finished.
        private func flight() throws -> [UInt8] {
            guard !serverPoint.isEmpty else { throw Failure("the sink sent no key exchange") }
            let me = Identity(name: name)
            if certRequested { layer.handshake(htCertificate, me.certificateMsg) }
            let mine = P256.KeyAgreement.PrivateKey()
            guard let peer = try? P256.KeyAgreement.PublicKey(x963Representation: serverPoint),
                  let shared = try? mine.sharedSecretFromKeyAgreement(with: peer) else {
                throw Failure("the sink's key is not on the curve")
            }
            let pms = shared.withUnsafeBytes { Array($0) }
            var cke: [UInt8] = []
            putVec(&cke, 1, Array(mine.publicKey.x963Representation))
            layer.handshake(htClientKeyExchange, cke)
            if certRequested {
                var cv = be16(Int(ecdsaSHA256))
                putVec(&cv, 2, me.sign(layer.transcript))
                layer.handshake(htCertificateVerify, cv)
            }
            master = masterSecret(pms, client: random, server: serverRandom)
            let (cw, sw) = keys(master, client: random, server: serverRandom)
            layer.write = cw
            layer.read = sw
            layer.changeCipher()
            layer.handshake(htFinished, prf(master, "client finished", layer.hash, 12))
            return layer.take()
        }
    }
}
