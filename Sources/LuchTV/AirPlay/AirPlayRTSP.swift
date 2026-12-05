// The RTSP of AirPlay, as luchd's airplay/rtsp.rs: HTTP-like requests on one TCP connection (port 7000 on most
// devices), `RTSP/1.0` for the session's methods, HTTP/1.1 for AirPlay 1's video paths, `/info`, `/pair-*` and
// `/feedback` on the same connection. After a pairing every byte both ways goes through the sealed channel (HAP.swift).
// Bodies are binary property lists (Foundation's PropertyListSerialization writes and reads them).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum AirPlayRTSP {
    /// A request or a response, as read off the wire.
    struct Message {
        /// "RTSP/1.0 200 OK", or "SETUP rtsp://... RTSP/1.0".
        var start: String
        var headers: [(String, String)]
        var body: [UInt8]

        func header(_ name: String) -> String? {
            headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1
        }

        /// A response's status code (0 for a request).
        var code: Int {
            let w = start.split(separator: " ")
            return w.count > 1 ? Int(w[1]) ?? 0 : 0
        }

        /// A request's method and target.
        var method: (String, String) {
            let w = start.split(separator: " ").map(String.init)
            return (w.first ?? "", w.count > 1 ? w[1] : "")
        }

        /// The body as a property list's dictionary.
        var plist: [String: Any]? { AirPlayRTSP.unplist(body) }
    }

    /// One whole message at the start of `buf` and how many bytes it took; nil while it is not all there.
    static func parse(_ buf: [UInt8]) throws -> (Message, Int)? {
        guard let end = find(buf, [13, 10, 13, 10]) else {
            if buf.count > 64 * 1024 { throw TVError("a message head longer than 64 KB") }
            return nil
        }
        let head = String(decoding: buf[0..<end], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst()
        let headers = lines.compactMap { l -> (String, String)? in
            guard let c = l.firstIndex(of: ":") else { return nil }
            return (l[..<c].trimmingCharacters(in: .whitespaces),
                    l[l.index(after: c)...].trimmingCharacters(in: .whitespaces))
        }
        var m = Message(start: start, headers: headers, body: [])
        let v = m.header("Content-Length") ?? "0"
        guard let len = Int(v), len >= 0 else { throw TVError("bad Content-Length \(v)") }
        guard len <= 16 << 20 else { throw TVError("a message body over 16 MB") }
        let total = end + 4 + len
        guard buf.count >= total else { return nil }
        m.body = Array(buf[(end + 4)..<total])
        return (m, total)
    }

    static func find(_ b: [UInt8], _ pattern: [UInt8]) -> Int? {
        guard b.count >= pattern.count else { return nil }
        for i in 0...(b.count - pattern.count) where b[i] == pattern[0] && Array(b[i..<(i + pattern.count)]) == pattern {
            return i
        }
        return nil
    }

    static func write(_ start: String, _ headers: [(String, String)], _ body: [UInt8]) -> [UInt8] {
        var s = start + "\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "Content-Length: \(body.count)\r\n\r\n"
        return Array(s.utf8) + body
    }

    static let bplist = "application/x-apple-binary-plist"

    static func plist(_ v: [String: Any]) -> [UInt8] {
        (try? PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0)).map(Array.init) ?? []
    }

    static func unplist(_ b: [UInt8]) -> [String: Any]? {
        guard !b.isEmpty else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(b), options: [], format: nil)) as? [String: Any]
    }

    /// AirPlay 1's HTTP endpoints, asked as HTTP/1.1 on the same connection.
    static func httpPath(_ target: String) -> Bool {
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return ["/play", "/rate", "/scrub", "/stop", "/playback-info", "/photo"].contains(path)
    }

    /// The sender's end of the connection.
    final class Client: @unchecked Sendable {
        static let answerIn = 8.0
        let conn: TCPConn
        private var chan: HAP.Channel?
        private var plain: [UInt8] = []
        private var cseq = 0
        private let lock = NSLock()
        let sessionID: UInt32
        /// DACP-ID and Active-Remote: who we are to the device, the same on every request.
        private let dacpID: String
        private let activeRemote: UInt32
        let local: SockAddr
        let peer: SockAddr
        /// `rtsp://<our address>/<session id>`: the target of the session's methods.
        var uri: String { "rtsp://\(local.host)/\(sessionID)" }

        init(_ conn: TCPConn) throws {
            guard let l = conn.local, let p = conn.peer else { throw TVError("the connection broke at once") }
            self.conn = conn
            local = l
            peer = p
            sessionID = HAP.random(4).reduce(0) { $0 << 8 | UInt32($1) }
            dacpID = HAP.random(8).map { String(format: "%02X", $0) }.joined()
            activeRemote = HAP.random(4).reduce(0) { $0 << 8 | UInt32($1) }
        }

        /// From now on, everything both ways is sealed with keys from `secret`.
        func seal(_ secret: [UInt8]) {
            lock.withLock { chan = HAP.Channel(secret: secret, device: false) }
        }

        /// Sends one request and reads its answer. `uri` nil: the session's. Status codes are the caller's to judge.
        /// One request at a time: the session's threads take turns.
        func request(_ method: String, _ uri: String? = nil, headers extra: [(String, String)] = [],
                     type: String? = nil, body: [UInt8] = []) throws -> Message {
            lock.lock()
            defer { lock.unlock() }
            cseq += 1
            let target = uri ?? self.uri
            let proto = AirPlayRTSP.httpPath(target) ? "HTTP/1.1" : "RTSP/1.0"
            var h: [(String, String)] = [("CSeq", String(cseq)), ("User-Agent", "AirPlay/550.10"), ("DACP-ID", dacpID),
                                         ("Active-Remote", String(activeRemote)), ("Client-Instance", dacpID)]
            h += extra
            if let type { h.append(("Content-Type", type)) }
            let out = AirPlayRTSP.write("\(method) \(target) \(proto)", h, body)
            guard conn.write(Data(chan?.seal(out) ?? out)) else { throw TVError("the connection broke at \(method)") }
            let until = now() + Self.answerIn
            while true {
                if let (m, used) = try AirPlayRTSP.parse(plain) {
                    plain.removeFirst(used)
                    return m
                }
                let left = until - now()
                guard left > 0 else { throw TVError("the device did not answer \(method)") }
                switch conn.read(timeout: left) {
                case .timeout: throw TVError("the device did not answer \(method)")
                case .closed: throw TVError("the device closed the connection at \(method)")
                case .data(let d):
                    plain += try chan.map { try $0.open(Array(d)) } ?? Array(d)
                }
            }
        }

        func close() { conn.close() }
    }
}

/// Values out of a property list, whatever number type it chose.
enum PL {
    static func u64(_ v: Any?) -> UInt64? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.uint64Value
    }

    static func int(_ v: Any?) -> Int? { u64(v).map { Int(truncatingIfNeeded: $0) } }

    /// A port the device names: 1 to 65535, nil for anything else (none, 0, negative, too big).
    static func port(_ v: Any?) -> UInt16? { int(v).flatMap { $0 > 0 ? UInt16(exactly: $0) : nil } }

    static func double(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    static func bool(_ v: Any?) -> Bool? { (v as? NSNumber)?.boolValue }
    static func dict(_ v: Any?) -> [String: Any]? { v as? [String: Any] }
    static func array(_ v: Any?) -> [Any]? { v as? [Any] }
    static func data(_ v: Any?) -> [UInt8]? { (v as? Data).map(Array.init) }
    static func string(_ v: Any?) -> String? { v as? String }
}
