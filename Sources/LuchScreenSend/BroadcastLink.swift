// The line between the iOS app and its broadcast extension: a loopback socket the app listens on (ConfigServer),
// one JSON object a line both ways (AppLine is the extension's end). No App Group: that needs an entitlement in both
// profiles, and the extension's certificate and pins stay in its own container (its own pairing with each TV, not the
// app's).
//
//   app       → {"forget":"<id>"|"*"}                                       before the target, when asked to: the
//                                                                          extension drops its pin (all of them: "*")
//   app       → {"target":{"id","name","host","port","tls","ifindex","more"}}   where to send, at once on connect
//                 ("more": the other addresses to try after host, [{"host","ifindex"}], PROTOCOL.md 2)
//   extension → {"status":"..."}                                          what it is doing, for the app's card
//   extension → {"pairing":{"step":"allow"|"code"|"paired"|"failed","name","reason"}}   the TV asks about it
//   app       → {"code":"123456"}                                         the code the person typed in the app
//   app       → {"cancel_pairing":true}                                   they closed the code card
//   extension → {"ended":"..."|null}                                      over, and why
//
// What the line does not do: tell who is at the other end. Any app on the phone may connect to 127.0.0.1, and one
// that took the port before Luch hears the extension instead of the app; iOS gives no peer check on a TCP socket and
// a Unix socket would need the App Group. So the line is trusted only for what it cannot make worse:
//   - The target is a TV on the local network: the extension refuses loopback and any public address (`isLocal`), so
//     the screen never goes to the internet or to a server on the phone itself. Another app can still point it at
//     another device on the same network, as it could connect there itself.
//   - A receiver once paired is never spoken to without TLS and its pinned certificate (Connector), whatever the line
//     says about its TLS port. A target that pairs a wrong certificate under a real TV's id makes that TV refused
//     later: Settings → Forget TVs in the app clears the extension's pins ("forget").
//   - The code card asks for the code the TV itself shows. Typed in, it pairs whoever asked the TV for it: an app
//     posing as the extension that asked a TV for a code could get the code typed for it. The card always names the
//     TV chosen in the app (not a name off the line); which device asked, only the TV's screen tells, in the name
//     that device gave. This is the one way in left, and it needs the person to type the code.
//   - Nothing secret is sent: no key, no certificate. Lines are capped (`maxLine`), so a peer cannot grow either end's
//     memory.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchNet
import LuchProto

public enum BroadcastLink {
    /// Where the app listens, on loopback.
    public static let port: UInt16 = 47_899
    /// The longest line either end takes (a target is about 200 bytes): a longer one closes the line.
    public static let maxLine = 64 * 1024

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
        /// Its other addresses, to try after `host` in this order (PROTOCOL.md 2), each with its interface.
        public var more: [ReceiverAddress]
        /// Which video frames the extension keeps: 1 (all), 2 (1/2), 4 (1/4). Internal app → extension.
        public var divisor: Int

        public init(id: String, name: String, host: String, port: UInt16, tlsPort: UInt16, interfaceIndex: UInt32,
                    more: [ReceiverAddress] = [], divisor: Int = 1) {
            self.id = id
            self.name = name
            self.host = host
            self.port = port
            self.tlsPort = tlsPort
            self.interfaceIndex = interfaceIndex
            self.more = more
            self.divisor = divisor
        }

        public init(_ r: Receiver, divisor: Int = 1) {
            self.init(id: r.id, name: r.name, host: r.address, port: r.port, tlsPort: r.tlsPort,
                      interfaceIndex: r.interfaceIndex, more: Array(r.tries.dropFirst()), divisor: divisor)
        }

        /// The receiver to connect to: `host` first, then those of `more` that are on this device's network (as
        /// `host` must be: the extension checks it with isLocal).
        public var receiver: Receiver {
            let first = ReceiverAddress(address: host, interfaceIndex: interfaceIndex)
            let rest = more.filter { $0 != first && BroadcastLink.isLocal($0.address) }
            return Receiver(id: id, name: name, model: "", address: host, interfaceName: "", interfaceIndex: interfaceIndex,
                            port: port, service: name, tlsPort: tlsPort, addresses: rest.isEmpty ? [] : [first] + rest)
        }
    }

    public enum Message: Equatable, Sendable {
        case target(Target)
        case status(String)
        case pairing(step: String, name: String, reason: String?)
        case code(String)
        case cancelPairing
        case ended(String?)
        /// The extension forgets its pin of this receiver; nil: of every receiver.
        case forget(String?)
    }

    /// One line, `\n` included.
    public static func encode(_ m: Message) -> Data {
        let object: [String: Any]
        switch m {
        case let .target(t):
            var target: [String: Any] = ["id": t.id, "name": t.name, "host": t.host, "port": Int(t.port),
                                         "tls": Int(t.tlsPort), "ifindex": Int(t.interfaceIndex)]
            if !t.more.isEmpty {
                target["more"] = t.more.map { ["host": $0.address, "ifindex": Int($0.interfaceIndex)] as [String: Any] }
            }
            target["divisor"] = t.divisor
            object = ["target": target]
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
        case let .forget(id):
            object = ["forget": id ?? "*"]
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
            let more = (t["more"] as? [[String: Any]] ?? []).compactMap { m -> ReceiverAddress? in
                guard let h = m["host"] as? String else { return nil }
                return ReceiverAddress(address: h, interfaceIndex: UInt32(clamping: max(0, m["ifindex"] as? Int ?? 0)))
            }
            let divisor = t["divisor"] as? Int ?? 1
            return .target(Target(id: t["id"] as? String ?? host, name: t["name"] as? String ?? host, host: host,
                                  port: UInt16(port), tlsPort: UInt16(clamping: max(0, tls)),
                                  interfaceIndex: UInt32(clamping: max(0, ifindex)), more: more, divisor: divisor))
        }
        if let s = o["status"] as? String { return .status(s) }
        if let p = o["pairing"] as? [String: Any], let step = p["step"] as? String {
            return .pairing(step: step, name: p["name"] as? String ?? "", reason: p["reason"] as? String)
        }
        if let c = o["code"] as? String { return .code(c) }
        if o["cancel_pairing"] as? Bool == true { return .cancelPairing }
        if o.keys.contains("ended") { return .ended(o["ended"] as? String) }
        if let f = o["forget"] as? String, !f.isEmpty { return .forget(f == "*" ? nil : f) }
        return nil
    }

    /// Bytes off the socket into lines (without their `\n`). A line longer than `maxLine` is the peer's fault: `feed`
    /// returns nil and the line is to be closed.
    public struct Lines: Sendable {
        private var pending = Data()
        public let cap: Int

        public init(cap: Int = BroadcastLink.maxLine) { self.cap = cap }

        /// The whole lines now in; nil once a line went past the cap.
        public mutating func feed<S: Sequence>(_ bytes: S) -> [Data]? where S.Element == UInt8 {
            pending.append(contentsOf: bytes)
            var lines: [Data] = []
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<newline])
                pending.removeSubrange(pending.startIndex...newline)
                if line.count > cap { return nil }
                lines.append(line)
            }
            return pending.count > cap ? nil : lines
        }
    }

    /// A TV's address the extension may send the screen to: private IPv4 (10/8, 172.16/12, 192.168/16), link-local
    /// (169.254/16), and the IPv6 local ones (fc00::/7, fe80::/10). Loopback only when `loopback` (the simulator's
    /// test receiver, GalleryDebug.fakeTV); never a public, multicast, broadcast or unspecified address.
    public static func isLocal(_ host: String, loopback: Bool = false) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let a = UInt32(bigEndian: v4.s_addr)
            let b0 = a >> 24, b1 = (a >> 16) & 0xff
            if b0 == 127 { return loopback }
            if b0 == 10 { return true }
            if b0 == 172 && (16...31).contains(b1) { return true }
            if b0 == 192 && b1 == 168 { return true }
            // Link-local: a TV and a phone on a network with no DHCP.
            if b0 == 169 && b1 == 254 { return true }
            return false
        }
        var v6 = in6_addr()
        let bare = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        if inet_pton(AF_INET6, bare, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes == Array(repeating: 0, count: 15) + [1] { return loopback }
            if bytes[0] & 0xfe == 0xfc { return true }
            if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return true }
            // A global address on a network this device is on (an IPv6-only home network: its prefix is on-link
            // here), the one the sender prefers there (PROTOCOL.md 2); a public address anywhere else is not.
            return onLink(bytes)
        }
        return false
    }

    /// Whether an IPv6 address is in the prefix of one of this device's own global addresses.
    static func onLink(_ bytes: [UInt8], interfaces: [NetInterface6] = netInterfaces6()) -> Bool {
        interfaces.contains { i in
            // Never a VPN's prefix: a tunnel's global address would make the internet "on-link".
            !notALan.contains(where: { i.name.hasPrefix($0) }) && !(i.addr[0] == 0xfe && i.addr[1] & 0xc0 == 0x80) && i.prefix >= 48 && i.prefix <= 128 && i.holds(bytes)
                && i.addr != bytes
        }
    }
}
