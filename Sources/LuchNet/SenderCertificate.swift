// The certificate this Mac shows every receiver over TLS (PROTOCOL.md 3a): made once, kept next to the sender's id,
// the key readable only by its user. Its fingerprint is what a receiver pins. The files are the same as luchd's
// (sender-cert.pem, sender-key.pem); LuchProto's OwnCertificate makes and reads them, as it does the receiver's.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import Security

/// ~/Library/Application Support/Luch: the sender's id, certificate, pins and reports.
public func supportDirectory() -> URL {
    Home.support
}

public typealias Fingerprint = [UInt8]

/// SHA-256 of a certificate's DER: all either side checks of the other.
public func fingerprint(_ der: [UInt8]) -> Fingerprint {
    OwnCertificate.fingerprint(der)
}

public func hex(_ b: [UInt8]) -> String {
    PairCheck.hex(b)
}

public func unhex(_ s: String) -> [UInt8]? {
    PairCheck.unhex(s)
}

/// `@unchecked Sendable`: its certificate, fingerprint and identity are made once by `load` and never change, and the
/// identity is used from whichever thread opens a connection (as `SecIdentity` allows).
public final class SenderCertificate: @unchecked Sendable {
    public let der: [UInt8]
    public let fp: Fingerprint
    /// For Network.framework's TLS: the certificate with its key, in this process only.
    public let identity: SecIdentity

    private static let lock = NSLock()
    /// Guarded by `lock` in `shared()`.
    nonisolated(unsafe) private static var loaded: SenderCertificate?

    /// The one in ~/Library/Application Support/Luch, made there the first time.
    public static func shared() throws -> SenderCertificate {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        let c = try load(dir: supportDirectory())
        loaded = c
        return c
    }

    /// sender-cert.pem and sender-key.pem in `dir`, CN "Luch sender", as luchd's.
    public static func load(dir: URL) throws -> SenderCertificate {
        let c = try OwnCertificate.load(dir: dir, cert: "sender-cert.pem", key: "sender-key.pem",
                                        commonName: "Luch sender")
        return SenderCertificate(der: c.der, identity: c.identity)
    }

    private init(der: [UInt8], identity: SecIdentity) {
        self.der = der
        self.fp = fingerprint(der)
        self.identity = identity
    }
}
