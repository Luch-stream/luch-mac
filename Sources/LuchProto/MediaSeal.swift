// Sealed media (PROTOCOL.md 4, v1): AES-128-GCM over each whole frame, the key from `ready` over TLS. One seal per
// frame, not per datagram: tens of microseconds for a 1080p frame, and nothing waits on it. The sender seals, the
// receiver (this Mac's own too) makes the key and opens.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Security

public struct MediaSeal: @unchecked Sendable {
    /// The GCM tag after each sealed frame; a sealed frame's `frame length` counts it.
    public static let tag = 16
    private let key: SymmetricKey

    public init?(key: [UInt8]) {
        guard key.count == 16 else { return nil }
        self.key = SymmetricKey(data: key)
    }

    /// A new session's key, as a receiver hands it out in `ready`; nil when the system has no randomness to give.
    public static func newKey() -> [UInt8]? {
        var k = [UInt8](repeating: 0, count: 16)
        return SecRandomCopyBytes(kSecRandomDefault, k.count, &k) == errSecSuccess ? k : nil
    }

    /// What `ready` carries for this key (PROTOCOL.md 4).
    public static func ready(key: [UInt8]) -> [String: Any] {
        ["crypt": "aes-128-gcm", "key": Data(key).base64EncodedString()]
    }

    /// The frame as it goes on the wire, ciphertext then tag. `header` is the frame's 24-byte header (any shard index),
    /// with `frame length` already counting the tag: all of it but the index and the parity bit is authenticated.
    public func seal(header: [UInt8], frame: [UInt8]) -> [UInt8] {
        // kind | 0 0 0 | seq | 0 0 0 0: never the same twice under one session's key.
        let (aad, nonce) = Self.bound(header)
        // A 12-byte nonce and a frame far below GCM's limit: this cannot fail.
        let box = try! AES.GCM.seal(frame, using: key, nonce: try! AES.GCM.Nonce(data: nonce), authenticating: aad)
        var out = [UInt8]()
        out.reserveCapacity(frame.count + Self.tag)
        out.append(contentsOf: box.ciphertext)
        out.append(contentsOf: box.tag)
        return out
    }

    /// A sealed frame (`frame length` bytes: ciphertext, then the tag) opened with the `header` of any of its shards;
    /// nil when it does not open: damaged, forged, or sealed under another key. Such a frame is a lost one.
    public func open(header: [UInt8], sealed: [UInt8]) -> [UInt8]? {
        guard header.count >= Proto.headerSize, sealed.count >= Self.tag else { return nil }
        let (aad, nonce) = Self.bound(header)
        guard let n = try? AES.GCM.Nonce(data: nonce),
              let box = try? AES.GCM.SealedBox(nonce: n, ciphertext: sealed.dropLast(Self.tag),
                                               tag: sealed.suffix(Self.tag)),
              let plain = try? AES.GCM.open(box, using: key, authenticating: aad) else { return nil }
        return Array(plain)
    }

    /// The associated data (the header, its shard index and parity bit cleared) and the nonce (kind | 0 0 0 | seq |
    /// 0 0 0 0) of the frame `header` belongs to.
    private static func bound(_ header: [UInt8]) -> ([UInt8], [UInt8]) {
        var aad = Array(header.prefix(Proto.headerSize))
        aad[1] &= ~PacketFlags.parity.rawValue
        aad[2] = 0
        aad[3] = 0
        var nonce = [UInt8](repeating: 0, count: 12)
        nonce[0] = header[0]
        nonce[4..<8] = header[8..<12]
        return (aad, nonce)
    }

    /// Input records sealed (input-v1 A): nonce `0x83 | 0 0 0 | input sequence | 0 0 0 0` (0x83 can never be a media
    /// kind's under the same key), the 20-byte header as sent the associated data; the ciphertext, then the tag.
    public func sealInput(header: [UInt8], records: [UInt8]) -> [UInt8] {
        let box = try! AES.GCM.seal(records, using: key, nonce: try! AES.GCM.Nonce(data: Self.inputNonce(header)),
                                    authenticating: header)
        return Array(box.ciphertext) + Array(box.tag)
    }

    /// The records of a sealed input datagram, or nil when they do not open.
    public func openInput(header: [UInt8], sealed: [UInt8]) -> [UInt8]? {
        guard header.count == 20, sealed.count >= Self.tag,
              let n = try? AES.GCM.Nonce(data: Self.inputNonce(header)),
              let box = try? AES.GCM.SealedBox(nonce: n, ciphertext: sealed.dropLast(Self.tag),
                                               tag: sealed.suffix(Self.tag)),
              let plain = try? AES.GCM.open(box, using: key, authenticating: header) else { return nil }
        return Array(plain)
    }

    static func inputNonce(_ header: [UInt8]) -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 12)
        nonce[0] = 0x83
        nonce[4..<8] = header[4..<8]
        return nonce
    }

    /// The media key a receiver gives in `ready` over TLS; nil from an older receiver (plain media).
    public static func key(ready: [String: Any]) throws -> [UInt8]? {
        guard let crypt = ready["crypt"] as? String else { return nil }
        guard crypt == "aes-128-gcm" else {
            throw MediaSealError("the receiver wants media sealed with \(crypt), unknown here")
        }
        guard let b64 = ready["key"] as? String, let k = Data(base64Encoded: b64), k.count == 16 else {
            throw MediaSealError("bad media key in ready")
        }
        return [UInt8](k)
    }
}

public struct MediaSealError: Error, LocalizedError {
    public let errorDescription: String?
    init(_ why: String) { errorDescription = why }
}
