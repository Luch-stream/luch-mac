// A certificate of this device's own for the TLS of PROTOCOL.md 3a, the sender's and the receiver's alike: a P-256
// key and a self-signed X.509 v3 certificate, made once and kept in two PEM files, the key readable only by its user.
// No keychain: nothing for macOS to ask about, and the files are luchd's and luch-recv's (rcgen's) in kind. Its
// fingerprint, SHA-256 of the DER, is what the other side pins. Here, in LuchProto, so that the receiver (LuchReceive,
// built into the iOS app too) and the sender (LuchNet) make theirs the same way.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation
import Security

public struct CertificateError: Error, LocalizedError {
    public let errorDescription: String?
    public init(_ why: String) { errorDescription = why }
}

public struct OwnCertificate {
    public let der: [UInt8]
    /// SHA-256 of `der`.
    public let fp: [UInt8]
    /// For Network.framework's TLS: the certificate with its key, in this process only.
    public let identity: SecIdentity

    /// The one in `dir` (`cert`, `key`), made there the first time with `commonName`.
    public static func load(dir: URL, cert: String, key: String, commonName: String) throws -> OwnCertificate {
        let certURL = dir.appendingPathComponent(cert)
        let keyURL = dir.appendingPathComponent(key)
        let fm = FileManager.default
        if !fm.fileExists(atPath: certURL.path) || !fm.fileExists(atPath: keyURL.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let key = P256.Signing.PrivateKey()
            let der = try selfSigned(key, commonName: commonName)
            try? fm.removeItem(at: keyURL)
            try writePrivate(keyURL, Data(key.pemRepresentation.utf8))
            try Data(pem("CERTIFICATE", der).utf8).write(to: certURL, options: .atomic)
        }
        guard let certText = try? String(contentsOf: certURL, encoding: .utf8), let der = unpem(certText) else {
            throw CertificateError("\(certURL.path) is not a certificate")
        }
        let key: P256.Signing.PrivateKey
        do {
            key = try P256.Signing.PrivateKey(pemRepresentation: String(contentsOf: keyURL, encoding: .utf8))
        } catch {
            throw CertificateError("\(keyURL.path): \(error.localizedDescription)")
        }
        return OwnCertificate(der: der, fp: fingerprint(der), identity: try secIdentity(der: der, key: key))
    }

    /// SHA-256 of a certificate's DER: all either side checks of the other.
    public static func fingerprint(_ der: [UInt8]) -> [UInt8] {
        Array(SHA256.hash(data: der))
    }

    /// The key file, created readable by its owner only (never world-readable, not even for a moment).
    private static func writePrivate(_ url: URL, _ data: Data) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CertificateError("\(url.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        let ok = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) == $0.count }
        if !ok { throw CertificateError("\(url.path): \(String(cString: strerror(errno)))") }
    }

    /// A self-signed X.509 v3 certificate, ECDSA P-256 with SHA-256, as rcgen makes luchd's and luch-recv's: pinned,
    /// never checked for dates, so valid until 2055 so that no TLS library minds.
    public static func selfSigned(_ key: P256.Signing.PrivateKey, commonName: String) throws -> [UInt8] {
        let ecdsaSHA256 = DER.seq(DER.oid("1.2.840.10045.4.3.2"))
        let name = DER.seq(DER.tlv(0x31, DER.seq(DER.oid("2.5.4.3"), DER.utf8(commonName))))
        var serial = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, serial.count, &serial) == errSecSuccess else {
            throw CertificateError("no randomness")
        }
        serial[0] &= 0x7f
        let spki = DER.seq(DER.seq(DER.oid("1.2.840.10045.2.1"), DER.oid("1.2.840.10045.3.1.7")),
                           DER.bits(Array(key.publicKey.x963Representation)))
        let tbs = DER.seq(DER.tlv(0xa0, DER.int([2])), DER.int(serial), ecdsaSHA256, name,
                          DER.seq(DER.time("750101000000Z"), DER.time("20550101000000Z")), name, spki)
        let signature = try key.signature(for: Data(tbs)).derRepresentation
        return DER.seq(tbs, ecdsaSHA256, DER.bits(Array(signature)))
    }

    /// The certificate and its key as one SecIdentity, without the keychain. macOS 14 has no public way to that
    /// (PKCS#12 import to memory only came with macOS 15), but Security has had SecIdentityCreate all along.
    private static func secIdentity(der: [UInt8], key: P256.Signing.PrivateKey) throws -> SecIdentity {
        guard let cert = SecCertificateCreateWithData(nil, Data(der) as CFData) else {
            throw CertificateError("the certificate does not parse")
        }
        var err: Unmanaged<CFError>?
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                                      kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits: 256]
        guard let secKey = SecKeyCreateWithData(key.x963Representation as CFData, attrs as CFDictionary, &err) else {
            throw CertificateError("the key: \(err?.takeRetainedValue().localizedDescription ?? "?")")
        }
        guard let identity = makeIdentity(cert, secKey) else {
            throw CertificateError("this system makes no TLS identity of the certificate")
        }
        return identity
    }

    public static func pem(_ label: String, _ der: [UInt8]) -> String {
        let b64 = Data(der).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(b64)\n-----END \(label)-----\n"
    }

    public static func unpem(_ text: String) -> [UInt8]? {
        let body = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        return Data(base64Encoded: body).map { [UInt8]($0) }
    }
}

/// A certificate and its key as one SecIdentity, without the keychain: Security's SecIdentityCreate, looked up at run
/// time, as the SDKs before macOS 26's do not declare it (the function has been there all along).
public func makeIdentity(_ cert: SecCertificate, _ key: SecKey) -> SecIdentity? {
    typealias Create = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecIdentityCreate") else { return nil }
    return unsafeBitCast(sym, to: Create.self)(nil, cert, key)?.takeRetainedValue()
}

/// Just enough DER for a certificate (the sender's and the receiver's, and the web receiver's HTTPS one in LuchTV).
public enum DER {
    public static func tlv(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        var len: [UInt8] = []
        if body.count < 0x80 {
            len = [UInt8(body.count)]
        } else {
            var n = body.count
            while n > 0 { len.insert(UInt8(n & 0xff), at: 0); n >>= 8 }
            len.insert(0x80 | UInt8(len.count), at: 0)
        }
        return [tag] + len + body
    }

    public static func seq(_ parts: [UInt8]...) -> [UInt8] { tlv(0x30, parts.flatMap { $0 }) }

    public static func oid(_ dotted: String) -> [UInt8] {
        let arcs = dotted.split(separator: ".").compactMap { UInt64($0) }
        var out: [UInt8] = [UInt8(arcs[0] * 40 + arcs[1])]
        for arc in arcs.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(arc & 0x7f)]
            var rest = arc >> 7
            while rest > 0 { chunk.insert(UInt8(rest & 0x7f) | 0x80, at: 0); rest >>= 7 }
            out += chunk
        }
        return tlv(0x06, out)
    }

    /// A non-negative INTEGER: no extra leading zeros, one when the top bit is set.
    public static func int(_ bytes: [UInt8]) -> [UInt8] {
        var b = bytes
        while b.count > 1 && b[0] == 0 && b[1] & 0x80 == 0 { b.removeFirst() }
        if b[0] & 0x80 != 0 { b.insert(0, at: 0) }
        return tlv(0x02, b)
    }

    public static func bits(_ b: [UInt8]) -> [UInt8] { tlv(0x03, [0] + b) }
    public static func octets(_ b: [UInt8]) -> [UInt8] { tlv(0x04, b) }
    public static func utf8(_ s: String) -> [UInt8] { tlv(0x0c, Array(s.utf8)) }
    /// UTCTime (YYMMDDhhmmssZ) or, from 2050, GeneralizedTime (YYYYMMDDhhmmssZ).
    public static func time(_ s: String) -> [UInt8] { tlv(s.count == 13 ? 0x17 : 0x18, Array(s.utf8)) }
}

/// The code check of pairing (PROTOCOL.md 3a), the same bytes on both sides: luchd's pair.rs, the TV's Pairing.java.
public enum PairCheck {
    public static let digits = 6
    public static let nonceSize = 16
    public static let label = Array("luch-pair-1".utf8)
    public static let sender = UInt8(ascii: "S")
    public static let receiver = UInt8(ascii: "R")

    /// SHA-256 of "luch-pair-1" | role | round | digit (ASCII) | nonce (16) | sender fp (32) | receiver fp (32).
    public static func commitment(role: UInt8, round: Int, digit: UInt8, nonce: [UInt8], sender: [UInt8],
                                  receiver: [UInt8]) -> [UInt8] {
        var h = SHA256()
        h.update(data: label)
        h.update(data: [role, UInt8(round), digit])
        h.update(data: nonce)
        h.update(data: sender)
        h.update(data: receiver)
        return Array(h.finalize())
    }

    /// `n` random bytes; nil when the system has none to give.
    public static func random(_ n: Int) -> [UInt8]? {
        var b = [UInt8](repeating: 0, count: n)
        return SecRandomCopyBytes(kSecRandomDefault, n, &b) == errSecSuccess ? b : nil
    }

    /// A new code to show: six ASCII digits, each as likely as any other.
    public static func newCode() -> [UInt8]? {
        var code: [UInt8] = []
        while code.count < digits {
            guard let b = random(1) else { return nil }
            // 250 = 25 * 10: the bytes past it would make the low digits likelier.
            if b[0] < 250 { code.append(UInt8(ascii: "0") + b[0] % 10) }
        }
        return code
    }

    public static func hex(_ b: [UInt8]) -> String {
        b.map { String(format: "%02x", $0) }.joined()
    }

    public static func unhex(_ s: String) -> [UInt8]? {
        let c = Array(s.utf8)
        guard c.count % 2 == 0 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(c.count / 2)
        for i in stride(from: 0, to: c.count, by: 2) {
            guard let b = UInt8(String(decoding: c[i..<i + 2], as: UTF8.self), radix: 16) else { return nil }
            out.append(b)
        }
        return out
    }
}
