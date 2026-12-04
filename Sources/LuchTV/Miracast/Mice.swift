// Miracast over Infrastructure (MS-MICE): a Miracast sink on the normal network, found as `_display._tcp` over mDNS,
// told on TCP 7250 that a source is ready (SOURCE_READY: our name, our RTSP port, our id); it then connects to our
// RTSP port and the session goes on as over Wi-Fi Direct. STOP_PROJECTION ends it, from either side. The same as
// luchd/src/tv/wfd/mice.rs.
//
// A sink set to ask for a PIN closes the connection after a plain SOURCE_READY: it wants the secure way (MS-MICE
// 3.2.5.4): SESSION_REQUEST with both security options, a DTLS handshake carried in SECURITY_HANDSHAKE messages
// (DTLS.swift), the PIN the sink shows typed by the person and proved with PIN_CHALLENGE and PIN_RESPONSE, then
// SOURCE_READY; every message after the handshake has its TLVs sealed as DTLS application data. The spec does not
// say how its key protects RTP, so the stream itself goes as without a PIN (as luchd).
// SPDX-License-Identifier: GPL-3.0-or-later
import CommonCrypto
import Foundation

public enum Mice {
    public static let port: UInt16 = 7250
    static let version: UInt8 = 1

    public static let sourceReady: UInt8 = 1
    public static let stopProjection: UInt8 = 2
    public static let securityHandshake: UInt8 = 3
    public static let sessionRequest: UInt8 = 4
    public static let pinChallenge: UInt8 = 5
    public static let pinResponse: UInt8 = 6

    public static let tlvFriendlyName: UInt8 = 0
    public static let tlvRTSPPort: UInt8 = 2
    public static let tlvSourceID: UInt8 = 3
    public static let tlvSecurityToken: UInt8 = 4
    public static let tlvSecurityOptions: UInt8 = 5
    public static let tlvPinChallenge: UInt8 = 6
    public static let tlvPinResponseReason: UInt8 = 7

    /// Security options: DTLS stream encryption, and the sink showing a PIN (which needs the first).
    public static let optDTLS: UInt8 = 1
    public static let optPIN: UInt8 = 2

    /// PIN_RESPONSE's reasons.
    public static let pinAccepted: UInt8 = 0
    public static let pinWrong: UInt8 = 1
    /// The sink shows a PIN of this many digits (MS-MICE 3.1.5.4).
    public static let pinDigits = 8

    /// A friendly name is at most this many UTF-16 units (520 bytes).
    static let nameUnits = 260

    /// One MICE message: a command and its TLVs.
    public struct Msg: Equatable {
        public var command: UInt8
        public var tlvs: [(UInt8, [UInt8])]

        public init(command: UInt8, tlvs: [(UInt8, [UInt8])]) {
            self.command = command
            self.tlvs = tlvs
        }

        public static func == (a: Msg, b: Msg) -> Bool {
            a.command == b.command && a.tlvs.map(\.0) == b.tlvs.map(\.0) && a.tlvs.map(\.1) == b.tlvs.map(\.1)
        }

        /// Size (2 bytes, the whole message), version, command, then each TLV: type, length (2 bytes), value; all
        /// big-endian (MS-MICE 2.2).
        public var bytes: [UInt8] { frame(command, tlvBytes) }

        /// The TLVs alone: what is sealed once the connection is secure.
        public var tlvBytes: [UInt8] {
            tlvs.flatMap { t, v in [t] + be16(UInt16(v.count)) + v }
        }

        public func tlv(_ t: UInt8) -> [UInt8]? { tlvs.first { $0.0 == t }?.1 }

        /// The first whole message of `b` and its length; nil until one is in, an error for a broken one.
        public static func parse(_ b: [UInt8]) throws -> (Msg, Int)? {
            guard let (command, payload, used) = try split(b) else { return nil }
            return (Msg(command: command, tlvs: try parseTLVs(payload)), used)
        }

        static func parseTLVs(_ p: [UInt8]) throws -> [(UInt8, [UInt8])] {
            var tlvs: [(UInt8, [UInt8])] = []
            var at = 0
            while at < p.count {
                guard at + 3 <= p.count else { throw TVError("a MICE TLV cut short") }
                let len = Int(p[at + 1]) << 8 | Int(p[at + 2])
                guard at + 3 + len <= p.count else { throw TVError("a MICE TLV longer than its message") }
                tlvs.append((p[at], Array(p[at + 3..<at + 3 + len])))
                at += 3 + len
            }
            return tlvs
        }
    }

    /// A message from its command and payload (TLVs, or a sealed datagram of them).
    static func frame(_ command: UInt8, _ payload: [UInt8]) -> [UInt8] {
        be16(UInt16(payload.count + 4)) + [version, command] + payload
    }

    /// The first whole message of `b`: command, payload, length; nil until one is in, an error for a broken one.
    static func split(_ b: [UInt8]) throws -> (UInt8, [UInt8], Int)? {
        guard b.count >= 4 else { return nil }
        let size = Int(b[0]) << 8 | Int(b[1])
        guard size >= 4 else { throw TVError("a MICE message of \(size) bytes") }
        guard b.count >= size else { return nil }
        guard b[2] == version else { throw TVError("MICE version \(b[2])") }
        return (b[3], Array(b[4..<size]), size)
    }

    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }

    /// A name in UTF-16, little-endian as in the spec's example, cut to what the TLV holds.
    public static func utf16(_ name: String) -> [UInt8] {
        name.utf16.prefix(nameUnits).flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }
    }

    public static func fromUTF16(_ b: [UInt8]) -> String {
        let units = stride(from: 0, to: b.count - 1, by: 2).map { UInt16(b[$0]) | UInt16(b[$0 + 1]) << 8 }
        return String(decoding: units.filter { $0 != 0xfeff }, as: UTF16.self)
    }

    public static func sourceReady(name: String, rtspPort: UInt16, id: [UInt8]) -> Msg {
        Msg(command: sourceReady, tlvs: [(tlvFriendlyName, utf16(name)), (tlvRTSPPort, be16(rtspPort)), (tlvSourceID, id)])
    }

    public static func stopProjection(name: String, id: [UInt8]) -> Msg {
        Msg(command: stopProjection, tlvs: [(tlvFriendlyName, utf16(name)), (tlvSourceID, id)])
    }

    public static func sessionRequest(name: String, id: [UInt8], options: UInt8) -> Msg {
        Msg(command: sessionRequest,
            tlvs: [(tlvSecurityOptions, [options]), (tlvFriendlyName, utf16(name)), (tlvSourceID, id)])
    }

    public static func securityHandshake(token: [UInt8], id: [UInt8]) -> Msg {
        Msg(command: securityHandshake, tlvs: [(tlvSecurityToken, token), (tlvSourceID, id)])
    }

    public static func pinChallenge(hash: [UInt8], id: [UInt8]) -> Msg {
        Msg(command: pinChallenge, tlvs: [(tlvPinChallenge, hash), (tlvSourceID, id)])
    }

    /// The PIN as ASCII, then the sender's address in binary, through SHA-256 (MS-MICE 3.1.5.6.1). Each side proves
    /// the PIN with its own address, so neither hash can be sent back as the other.
    public static func pinHash(_ pin: String, sender: String) -> [UInt8] {
        var b = Array(pin.utf8)
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, sender, &v4) == 1 {
            withUnsafeBytes(of: &v4) { b += $0 }
        } else if inet_pton(AF_INET6, sender, &v6) == 1 {
            withUnsafeBytes(of: &v6) { b += $0 }
        }
        var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256(b, CC_LONG(b.count), &out)
        return out
    }

    /// A PIN as typed: 8 digits, spaces and dashes between them allowed; nil for anything else.
    public static func cleanPin(_ s: String) -> String? {
        let d = s.filter { $0 != " " && $0 != "-" }
        return d.count == 8 && d.allSatisfy { $0.isASCII && $0.isNumber } ? d : nil
    }

    /// A 16-byte source id, new for each session.
    static func newID() -> [UInt8] {
        withUnsafeBytes(of: UUID().uuid) { Array($0) }
    }
}

/// Miracast sinks on the network announce `_display._tcp` (MS-MICE 3.1.3): the instance name is their friendly name,
/// the TXT `container_id` their stable id.
public enum MiceDNS {
    public static let type = "_display._tcp"

    /// A sink from its resolved address, port and TXT. One without a container id is known by its name and address.
    public static func device(address: String, port: UInt16, txt: [String: String], instance: String) -> Device? {
        let key: String
        if let c = txt["container_id"], !c.isEmpty {
            key = c.trimmingCharacters(in: CharacterSet(charactersIn: "{}")).lowercased()
        } else {
            key = "\(instance)@\(address)"
        }
        return Device(id: "miracast:\(key)", kind: .miracast, name: instance, model: "Miracast", address: address,
                      port: port == 0 ? Mice.port : port, control: .mice)
    }

    /// The browser the app adds to its TVs (`tvs.browse(MiceDNS.browser())`).
    public static func browser() -> ServiceBrowser {
        ServiceBrowser(type: type, make: device)
    }
}

/// The 7250 connection: whole messages each way, their TLVs sealed once a DTLS session is agreed.
final class MiceLink: @unchecked Sendable {
    let conn: TCPConn
    private var buf: [UInt8] = []
    /// The secure way's session; SECURITY_HANDSHAKE itself always goes plain. Sealing and opening share its state
    /// and run on different threads (the session's watcher reads, stop writes), hence the lock.
    var dtls: DTLS.Session? {
        get { lock.withLock { session } }
        set { lock.withLock { session = newValue } }
    }
    private var session: DTLS.Session?
    private let lock = NSLock()

    init(_ conn: TCPConn) {
        self.conn = conn
    }

    func send(_ m: Mice.Msg) -> Bool {
        if let dtls, m.command != Mice.securityHandshake {
            return conn.write(Data(Mice.frame(m.command, lock.withLock { dtls.seal(m.tlvBytes) })))
        }
        return conn.write(Data(m.bytes))
    }

    enum Got: Equatable {
        case msg(Mice.Msg)
        case timeout
        case closed
    }

    /// The next message within `timeout`; a broken message counts as the end.
    func recv(timeout: Double) -> Got {
        let until = Date().addingTimeInterval(timeout)
        while true {
            do {
                if let (command, payload, used) = try Mice.split(buf) {
                    buf.removeFirst(used)
                    let d = dtls
                    let plain = try d.map { s in
                        try command == Mice.securityHandshake ? payload : lock.withLock { try s.open(payload) }
                    }
                    return .msg(Mice.Msg(command: command, tlvs: try Mice.Msg.parseTLVs(plain ?? payload)))
                }
            } catch {
                // A message that does not open (tampered, or keys that do not agree) ends the connection too.
                return .closed
            }
            switch conn.read(timeout: max(0, until.timeIntervalSinceNow)) {
            case .data(let d): buf += d
            case .timeout: return .timeout
            case .closed: return .closed
            }
        }
    }
}
