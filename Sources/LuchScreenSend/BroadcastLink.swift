// The line between the iOS app and its broadcast extension: a loopback socket the app listens on (ConfigServer),
// one JSON object a line both ways. No App Group: that needs an entitlement in both profiles, and the extension's
// certificate and pins stay in its own container (its own pairing with each TV, not the app's).
//
//   app       → {"target":{"id","name","host","port","tls","ifindex"}}   where to send, at once on connect
//   extension → {"status":"..."}                                          what it is doing, for the app's card
//   extension → {"pairing":{"step":"allow"|"code"|"paired"|"failed","name","reason"}}   the TV asks about it
//   app       → {"code":"123456"}                                         the code the person typed in the app
//   app       → {"cancel_pairing":true}                                   they closed the code card
//   extension → {"ended":"..."|null}                                      over, and why
//
// The code is safe on this line: it is checked against both sides' certificates (PROTOCOL.md 3a), so a code read
// here pairs nobody else. No key ever crosses it.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchNet

public enum BroadcastLink {
    /// The receiver the app chose, as its discovery found it.
    public struct Target: Equatable, Sendable {
        public var id: String
        public var name: String
        public var host: String
        public var port: UInt16
        /// The TXT "tls" port; 0 for an older receiver (plain, Allow on the TV each time).
        public var tlsPort: UInt16
        /// The interface the TV was found on (section 2): the same index in the extension, one device.
        public var interfaceIndex: UInt32

        public init(id: String, name: String, host: String, port: UInt16, tlsPort: UInt16, interfaceIndex: UInt32) {
            self.id = id
            self.name = name
            self.host = host
            self.port = port
            self.tlsPort = tlsPort
            self.interfaceIndex = interfaceIndex
        }

        public init(_ r: Receiver) {
            self.init(id: r.id, name: r.name, host: r.address, port: r.port, tlsPort: r.tlsPort,
                      interfaceIndex: r.interfaceIndex)
        }

        public var receiver: Receiver {
            Receiver(id: id, name: name, model: "", address: host, interfaceName: "", interfaceIndex: interfaceIndex,
                     port: port, service: name, tlsPort: tlsPort)
        }
    }

    public enum Message: Equatable, Sendable {
        case target(Target)
        case status(String)
        case pairing(step: String, name: String, reason: String?)
        case code(String)
        case cancelPairing
        case ended(String?)
    }

    /// One line, `\n` included.
    public static func encode(_ m: Message) -> Data {
        let object: [String: Any]
        switch m {
        case let .target(t):
            object = ["target": ["id": t.id, "name": t.name, "host": t.host, "port": Int(t.port), "tls": Int(t.tlsPort),
                                 "ifindex": Int(t.interfaceIndex)]]
        case let .status(s):
            object = ["status": s]
        case let .pairing(step, name, reason):
            var p: [String: Any] = ["step": step, "name": name]
            if let reason { p["reason"] = reason }
            object = ["pairing": p]
        case let .code(c):
            object = ["code": c]
        case .cancelPairing:
            object = ["cancel_pairing": true]
        case let .ended(words):
            object = ["ended": words.map { $0 as Any } ?? NSNull()]
        }
        var line = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        line.append(0x0a)
        return line
    }

    /// One line (its `\n` or not); nil for anything else.
    public static func decode(_ line: Data) -> Message? {
        guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        if let t = o["target"] as? [String: Any] {
            guard let host = t["host"] as? String, let port = t["port"] as? Int, (1...65535).contains(port) else {
                return nil
            }
            let tls = t["tls"] as? Int ?? 0
            let ifindex = t["ifindex"] as? Int ?? 0
            return .target(Target(id: t["id"] as? String ?? host, name: t["name"] as? String ?? host, host: host,
                                  port: UInt16(port), tlsPort: UInt16(clamping: max(0, tls)),
                                  interfaceIndex: UInt32(clamping: max(0, ifindex))))
        }
        if let s = o["status"] as? String { return .status(s) }
        if let p = o["pairing"] as? [String: Any], let step = p["step"] as? String {
            return .pairing(step: step, name: p["name"] as? String ?? "", reason: p["reason"] as? String)
        }
        if let c = o["code"] as? String { return .code(c) }
        if o["cancel_pairing"] as? Bool == true { return .cancelPairing }
        if o.keys.contains("ended") { return .ended(o["ended"] as? String) }
        return nil
    }
}
