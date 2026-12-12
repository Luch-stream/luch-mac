// Addresses of both families (PROTOCOL.md 1e, 2): an IPv4 address, or an IPv6 one with its zone when it is link-local
// (`fe80::1%en0`, the interface it is reached on). What a receiver is found at, what the sockets connect to, what a
// QR link says, and which of a receiver's addresses is taken; luch-parity spec/addresses.json has the cases.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// An IP address of either family, parsed: never a name.
public struct HostAddress: Hashable, Sendable, CustomStringConvertible {
    public enum Family: Sendable { case v4, v6 }

    public let family: Family
    /// 4 or 16 bytes, network order.
    public let bytes: [UInt8]
    /// An IPv6 address's zone: the interface's name (or number); empty for none, always for IPv4.
    public let zone: String

    /// `192.168.1.20`, `2001:db8::20`, `fe80::1%en0`, the same in brackets (`[2001:db8::20]`); nil for a name, an
    /// IPv4 address with a zone, or anything else.
    public init?(_ text: String) {
        var t = text
        if t.hasPrefix("[") || t.hasSuffix("]") {
            guard t.hasPrefix("["), t.hasSuffix("]"), t.count > 2 else { return nil }
            t = String(t.dropFirst().dropLast())
        }
        var zone = ""
        if let pct = t.firstIndex(of: "%") {
            zone = String(t[t.index(after: pct)...])
            t = String(t[..<pct])
            guard !zone.isEmpty, !zone.contains("%") else { return nil }
        }
        var a4 = in_addr()
        // inet_pton takes the dotted quad alone (no short forms, no leading zeros' octal).
        if zone.isEmpty, !t.contains(":"), inet_pton(AF_INET, t, &a4) == 1 {
            self.init(ipv4: UInt32(bigEndian: a4.s_addr))
            return
        }
        var a6 = in6_addr()
        guard t.contains(":"), inet_pton(AF_INET6, t, &a6) == 1 else { return nil }
        let b = withUnsafeBytes(of: &a6) { Array($0) }
        // An IPv4-mapped address is the IPv4 one (a dual-stack socket says an IPv4 peer so).
        if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff, zone.isEmpty {
            self.init(v4bytes: Array(b[12..<16]))
            return
        }
        self.init(family: .v6, bytes: b, zone: zone)
    }

    /// 4 or 16 raw bytes (Network.framework's rawValue).
    public init?(_ raw: Data) {
        switch raw.count {
        case 4: self.init(v4bytes: Array(raw))
        case 16: self.init(family: .v6, bytes: Array(raw), zone: "")
        default: return nil
        }
    }

    /// A host-order IPv4 address.
    public init(ipv4: UInt32) {
        self.init(v4bytes: [UInt8(ipv4 >> 24), UInt8(ipv4 >> 16 & 255), UInt8(ipv4 >> 8 & 255), UInt8(ipv4 & 255)])
    }

    private init(v4bytes: [UInt8]) { self.init(family: .v4, bytes: v4bytes, zone: "") }

    private init(family: Family, bytes: [UInt8], zone: String) {
        self.family = family
        self.bytes = bytes
        self.zone = zone
    }

    /// What a socket call filled in (`recvfrom`, `accept`, `getsockname`); an IPv4-mapped IPv6 address is the IPv4
    /// one, and a link-local IPv6 one's scope id becomes its zone.
    public init?(sockaddr sa: UnsafePointer<sockaddr>) {
        switch Int32(sa.pointee.sa_family) {
        case AF_INET:
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            self.init(ipv4: a)
        case AF_INET6:
            let (b, scope) = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p -> ([UInt8], UInt32) in
                var a = p.pointee.sin6_addr
                return (withUnsafeBytes(of: &a) { Array($0) }, p.pointee.sin6_scope_id)
            }
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {
                self.init(v4bytes: Array(b[12..<16]))
                return
            }
            let linkLocal = b[0] == 0xfe && b[1] & 0xc0 == 0x80
            self.init(family: .v6, bytes: b, zone: linkLocal && scope != 0 ? zoneName(scope) : "")
        default:
            return nil
        }
    }

    /// What `sockaddr_storage` holds after a socket call.
    public init?(storage: sockaddr_storage) {
        var s = storage
        guard let a = withUnsafePointer(to: &s, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { HostAddress(sockaddr: $0) } })
        else { return nil }
        self = a
    }

    /// Host order, IPv4 only.
    public var ipv4: UInt32? {
        family == .v4 ? bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } : nil
    }

    public var isV6: Bool { family == .v6 }

    /// 169.254/16, fe80::/10.
    public var isLinkLocal: Bool {
        family == .v4 ? bytes[0] == 169 && bytes[1] == 254 : bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
    }

    public var isLoopback: Bool {
        family == .v4 ? bytes[0] == 127 : bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
    }

    public var isUnspecified: Bool { bytes.allSatisfy { $0 == 0 } }

    /// 224/4, ff00::/8.
    public var isMulticast: Bool { family == .v4 ? bytes[0] & 0xf0 == 0xe0 : bytes[0] == 0xff }

    /// The address alone, without a zone: dotted for IPv4, RFC 5952 for IPv6.
    public var bare: String {
        if family == .v4 { return bytes.map(String.init).joined(separator: ".") }
        var a = in6_addr()
        withUnsafeMutableBytes(of: &a) { $0.copyBytes(from: bytes) }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count))
        return String(cString: buf)
    }

    /// With the zone: what is kept as a receiver's address and connected to.
    public var description: String { zone.isEmpty ? bare : bare + "%" + zone }

    /// How a URL names it (RFC 3986): brackets around IPv6, without the zone (it means nothing to another device).
    public var urlHost: String { family == .v4 ? bare : "[\(bare)]" }

    /// The same address, its zone set to another interface (a link-local one reached from that interface).
    public func zoned(_ zone: String) -> HostAddress { HostAddress(family: family, bytes: bytes, zone: zone) }

    /// The zone's interface index, 0 when there is none.
    public var scopeID: UInt32 {
        guard !zone.isEmpty else { return 0 }
        if let n = UInt32(zone) { return n }
        return if_nametoindex(zone)
    }

    /// Whether `other` is this address, its zone left out (a peer is matched by its address).
    public func sameHost(_ other: HostAddress) -> Bool { bytes == other.bytes }

    /// What limits and bans count a peer by: IPv4 and link-local IPv6 by the address (zone left out), another IPv6
    /// address by its /64, which one device has whole and changes addresses in (RFC 4941).
    public var peerKey: String {
        guard isV6, !isLinkLocal else { return bare }
        return HostAddress(family: .v6, bytes: Array(bytes[0..<8]) + Array(repeating: 0, count: 8), zone: "").bare + "/64"
    }

    /// The same peer as `other` for a share or a limit (PROTOCOL.md 2): the same IPv4 or link-local address, or
    /// another IPv6 address of the same /64 (a receiver fetching from a temporary address of its own).
    public func samePeer(_ other: HostAddress) -> Bool { peerKey == other.peerKey }

    /// The socket address for `port`, given to `body` (connect, sendto, bind).
    public func withSockaddr<R>(port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        if family == .v4 {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            a.sin_addr.s_addr = (ipv4 ?? 0).bigEndian
            return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            } }
        }
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        a.sin6_family = sa_family_t(AF_INET6)
        a.sin6_port = port.bigEndian
        withUnsafeMutableBytes(of: &a.sin6_addr) { $0.copyBytes(from: bytes) }
        a.sin6_scope_id = scopeID
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
        } }
    }

    /// The socket address for `port` as storage (kept to send to later).
    public func storage(port: UInt16) -> sockaddr_storage {
        var out = sockaddr_storage()
        withSockaddr(port: port) { sa, len in
            withUnsafeMutableBytes(of: &out) { dst in dst.copyMemory(from: UnsafeRawBufferPointer(start: sa, count: Int(len))) }
        }
        return out
    }

    public var socketFamily: Int32 { family == .v4 ? AF_INET : AF_INET6 }
}

/// SO_RECV_ANYIF (sys/socket.h, private): not in the SDK's Swift overlay.
public let soRecvAnyIf: Int32 = 0x1104

/// An interface's name by its index, else the number.
private func zoneName(_ index: UInt32) -> String {
    var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
    return if_indextoname(index, &buf) != nil ? String(cString: buf) : String(index)
}

/// `host:port` for a log or a person: `[2001:db8::20]:47800`, the zone kept (`[fe80::1%en0]:47800`).
public func hostPort(_ host: String, _ port: UInt16) -> String {
    host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
}

/// What a receiver writes as its QR link's `host=` (PROTOCOL.md 1e): IPv4 as it is, IPv6 in brackets, never a zone.
public func linkHost(_ address: String) -> String? {
    HostAddress(address)?.urlHost
}

/// Names that are never a LAN with a TV on it: VPNs and other tunnels (utun is also point-to-point, a tap or a
/// Tailscale interface may not be), cellular links, and the networks of containers and virtual machines. One list on
/// every platform (PROTOCOL.md 1b; luch-parity spec/sweep.json `not_a_lan`). Internet Sharing's `bridge100` is not in
/// it: a Mac that shares its connection as a hotspot finds receivers among its clients.
public let notALan = ["tun", "tap", "wg", "ppp", "ipsec", "utun", "gif", "stf", "tailscale", "zt", "nordlynx", "proton",
                      "docker", "br-", "veth", "virbr", "lxc", "podman", "vmnet", "vboxnet", "awdl", "llw", "anpi",
                      "rmnet", "r_rmnet", "rev_rmnet", "v4-", "clat", "ccmni", "pdp", "seth_lte", "wwan", "epdg", "dummy", "sit",
                      "ip6tnl", "cni", "flannel", "cali", "cilium", "kube-", "vxlan", "weave", "lxdbr", "incusbr"]

/// Apple's peer-to-peer Wi-Fi (AWDL and its low-latency link): no LAN, never swept, but a service mDNS found on it
/// is reached there with its IPv6 link-local address (PROTOCOL.md 2).
public let peerToPeer = ["awdl", "llw"]

public func isPeerToPeer(_ interface: String) -> Bool { peerToPeer.contains { interface.hasPrefix($0) } }

/// Which of a receiver's addresses to connect to, of all that mDNS resolved, each with the interface it came on, in
/// the order they came (PROTOCOL.md 2, spec/addresses.json `pick`): the first that `orderAddresses` tries, knowing
/// none of this device's own addresses. nil: nothing usable.
public func pickAddress(_ found: [(address: String, interface: String)]) -> String? {
    orderAddresses(found, own: []).first
}

/// One of this device's own addresses with its prefix length, on the interface named (getifaddrs).
public struct OwnAddress: Sendable, Equatable {
    public var interface: String
    public var address: HostAddress
    public var prefix: Int

    public init(interface: String, address: HostAddress, prefix: Int) {
        self.interface = interface
        self.address = address
        self.prefix = prefix
    }

    /// `192.168.0.10/24` (a spec row's `addr`), nil for anything else.
    public init?(interface: String, cidr: String) {
        let parts = cidr.split(separator: "/", maxSplits: 1).map(String.init)
        guard let a = HostAddress(parts[0]) else { return nil }
        let max = a.isV6 ? 128 : 32
        let prefix = parts.count == 2 ? Int(parts[1]) : max
        guard let prefix, (0...max).contains(prefix) else { return nil }
        self.init(interface: interface, address: a, prefix: prefix)
    }

    /// Whether `other` is on this address's network (the same family, the same first `prefix` bits).
    public func holds(_ other: HostAddress) -> Bool {
        guard other.family == address.family else { return false }
        for bit in 0..<prefix where (address.bytes[bit / 8] ^ other.bytes[bit / 8]) & UInt8(0x80 >> (bit % 8)) != 0 {
            return false
        }
        return true
    }
}

/// Every address of a receiver worth trying, in the order they are tried (PROTOCOL.md 2, spec/addresses.json
/// `order`), of all that mDNS resolved (`found`, each with the interface it came on, in the order they came), knowing
/// this device's own addresses (`own`): IPv4 on a network of this device's first, then other IPv4 outside 169.254/16,
/// global or unique-local IPv6, IPv6 link-local (with its interface as the zone), IPv4 link-local last; within a rank
/// a LAN's before the peer-to-peer Wi-Fi's, then the order found. Left out: whatever came on an interface that is not
/// a LAN (but the peer-to-peer Wi-Fi's link-local IPv6), an address on a network this device has on a container's or
/// virtual machine's bridge (Docker's 172.17.0.1, which is this device's own bridge, never the receiver), and the
/// same address twice. `pickAddress` is its first, with no own addresses.
public func orderAddresses(_ found: [(address: String, interface: String)], own: [OwnAddress]) -> [String] {
    func notLan(_ name: String) -> Bool { notALan.contains { name.hasPrefix($0) } }
    var out: [(rank: Int, p2p: Int, at: Int, text: String)] = []
    for (at, f) in found.enumerated() {
        // Its own zone is kept only for an interface not named (the interface named is the zone it gets).
        guard let parsed = HostAddress(f.address) else { continue }
        let a = f.interface.isEmpty ? parsed : parsed.zoned("")
        let p2p = isPeerToPeer(f.interface)
        if p2p {
            guard a.isV6, a.isLinkLocal else { continue }
        } else if notLan(f.interface) {
            continue
        }
        var ownNet = false
        if !a.isLinkLocal {
            let holding = own.filter { $0.holds(a) }.max { $0.prefix < $1.prefix }
            if let h = holding, notLan(h.interface), !isPeerToPeer(h.interface) { continue }
            ownNet = a.family == .v4 && holding != nil
        }
        let rank = a.family == .v4 ? (a.isLinkLocal ? 4 : ownNet ? 0 : 1) : (a.isLinkLocal ? 3 : 2)
        let zone = f.interface.isEmpty ? parsed.zone : f.interface
        let text = (a.isV6 && a.isLinkLocal && !zone.isEmpty ? a.zoned(zone) : a.zoned("")).description
        if out.contains(where: { $0.text == text }) { continue }
        out.append((rank, p2p ? 1 : 0, at, text))
    }
    return out.sorted { ($0.rank, $0.p2p, $0.at) < ($1.rank, $1.p2p, $1.at) }.map(\.text)
}

/// An interface of this device as a receiver announces on it: its addresses, whether it is up, the loopback, and
/// the one the default route goes out of.
public struct AnnounceInterface: Sendable, Equatable {
    public var name: String
    public var index: UInt32
    public var addresses: [HostAddress]
    public var up: Bool
    public var loopback: Bool
    public var defaultRoute: Bool

    public init(name: String, index: UInt32 = 0, addresses: [HostAddress], up: Bool, loopback: Bool,
                defaultRoute: Bool) {
        self.name = name
        self.index = index
        self.addresses = addresses
        self.up = up
        self.loopback = loopback
        self.defaultRoute = defaultRoute
    }
}

/// Which families a receiver's control port takes.
public enum Listens: String, Sendable { case both, ipv4, ipv6 }

/// What a receiver announces (PROTOCOL.md 2, spec/addresses.json `announce`): of its own addresses, only those of a
/// family it listens on, never loopback, multicast or unspecified; on the interface chosen (`only`) when it has one;
/// else on every LAN interface, the default route's first (none: every interface that is up, but the peer-to-peer
/// Wi-Fi), and then the peer-to-peer Wi-Fi's link-local IPv6 addresses.
public func announceAddresses(_ ifaces: [AnnounceInterface], listens: Listens, only: String?)
    -> [(interface: String, address: String)] {
    func addrs(_ i: AnnounceInterface, p2p: Bool) -> [(interface: String, address: String)] {
        i.addresses.compactMap { a in
            switch listens {
            case .ipv4 where a.isV6, .ipv6 where !a.isV6: return nil
            default: break
            }
            if a.isLoopback || a.isMulticast || a.isUnspecified { return nil }
            if p2p && !(a.isV6 && a.isLinkLocal) { return nil }
            return (i.name, a.bare)
        }
    }
    let up = ifaces.filter { $0.up && !$0.loopback }
    if let only, let chosen = up.first(where: { $0.name == only }) {
        let got = addrs(chosen, p2p: false)
        if !got.isEmpty { return got }
    }
    // Stable: the default route's first, the rest in the order given.
    func routeFirst(_ list: [AnnounceInterface]) -> [AnnounceInterface] {
        list.filter(\.defaultRoute) + list.filter { !$0.defaultRoute }
    }
    let lans = up.filter { i in !notALan.contains { i.name.hasPrefix($0) } }
    var out = routeFirst(lans).flatMap { addrs($0, p2p: false) }
    if out.isEmpty {
        out = routeFirst(up).filter { !isPeerToPeer($0.name) }.flatMap { addrs($0, p2p: false) }
    }
    return out + up.filter { isPeerToPeer($0.name) }.flatMap { addrs($0, p2p: true) }
}

/// Every address of every interface of this device, both families, with its prefix length and the interface's
/// flags (getifaddrs); a link-local IPv6 address without the interface index the kernel keeps in it (KAME).
public func interfaceAddresses() -> [(interface: String, index: UInt32, own: OwnAddress, flags: UInt32)] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return [] }
    defer { freeifaddrs(head) }
    var out: [(interface: String, index: UInt32, own: OwnAddress, flags: UInt32)] = []
    var cur: UnsafeMutablePointer<ifaddrs>? = first
    while let ifa = cur {
        defer { cur = ifa.pointee.ifa_next }
        guard let sa = ifa.pointee.ifa_addr else { continue }
        let family = Int32(sa.pointee.sa_family)
        guard family == AF_INET || family == AF_INET6 else { continue }
        let raw: [UInt8]
        var prefix = family == AF_INET ? 32 : 128
        if family == AF_INET {
            raw = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                var a = p.pointee.sin_addr
                return withUnsafeBytes(of: &a) { Array($0) }
            }
            if let nm = ifa.pointee.ifa_netmask {
                prefix = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                    var m = p.pointee.sin_addr
                    return withUnsafeBytes(of: &m) { $0.reduce(0) { $0 + $1.nonzeroBitCount } }
                }
            }
        } else {
            var b = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                var a = p.pointee.sin6_addr
                return withUnsafeBytes(of: &a) { Array($0) }
            }
            if b[0] == 0xfe, b[1] & 0xc0 == 0x80 {
                b[2] = 0
                b[3] = 0
            }
            raw = b
            if let nm = ifa.pointee.ifa_netmask {
                prefix = nm.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                    var m = p.pointee.sin6_addr
                    return withUnsafeBytes(of: &m) { $0.reduce(0) { $0 + $1.nonzeroBitCount } }
                }
            }
        }
        guard let a = HostAddress(Data(raw)) else { continue }
        let name = String(cString: ifa.pointee.ifa_name)
        out.append((name, if_nametoindex(ifa.pointee.ifa_name), OwnAddress(interface: name, address: a, prefix: prefix),
                    ifa.pointee.ifa_flags))
    }
    return out
}

/// This device's own addresses of both families with their prefixes, every interface's (what `orderAddresses` is
/// told: a receiver's address on a network this device has on a container's or virtual machine's bridge is that
/// bridge, not the receiver).
public func ownAddresses() -> [OwnAddress] { interfaceAddresses().map(\.own) }

/// The interfaces of this device as a receiver announces on them (`announceAddresses`): both families' addresses, up,
/// loopback, and which ones the default routes go out of; in the order of their index.
public func announceInterfaces() -> [AnnounceInterface] {
    let all = interfaceAddresses()
    let route = defaultRouteInterfaces(all.map(\.own))
    var byName: [String: AnnounceInterface] = [:]
    for e in all {
        var i = byName[e.interface] ?? AnnounceInterface(
            name: e.interface, index: e.index, addresses: [],
            up: e.flags & UInt32(IFF_UP) != 0 && e.flags & UInt32(IFF_RUNNING) != 0,
            loopback: e.flags & UInt32(IFF_LOOPBACK) != 0, defaultRoute: route.contains(e.interface))
        if !i.addresses.contains(e.own.address) { i.addresses.append(e.own.address) }
        byName[e.interface] = i
    }
    return byName.values.sorted { ($0.index, $0.name) < ($1.index, $1.name) }
}

/// The interfaces the default routes go out of, each family's: the source address of a datagram socket "connected"
/// to an address off every LAN (nothing is sent) is on it. Empty: no default route.
func defaultRouteInterfaces(_ own: [OwnAddress]) -> Set<String> {
    var out = Set<String>()
    for target in ["192.0.2.1", "2001:db8::1"] {
        guard let t = HostAddress(target) else { continue }
        let s = socket(t.socketFamily, SOCK_DGRAM, 0)
        guard s >= 0 else { continue }
        defer { close(s) }
        guard t.withSockaddr(port: 9, { connect(s, $0, $1) }) == 0, let local = HostAddress(localAddress(of: s)) else {
            continue
        }
        if let o = own.first(where: { $0.address.sameHost(local) }) { out.insert(o.interface) }
    }
    return out
}

/// A socket of the address's family, bound to interface `index` when it is not 0 (section 2: never the default
/// route's), with SIGPIPE off for a stream. -1 on failure.
public func socketFor(_ a: HostAddress, type: Int32, interfaceIndex index: UInt32) -> Int32 {
    let s = socket(a.socketFamily, type, 0)
    guard s >= 0 else { return -1 }
    if type == SOCK_STREAM {
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }
    if index != 0, !bindToInterface(s, family: a.socketFamily, index: index) {
        log("socket: binding to interface \(index) failed: \(errnoString())")
    }
    return s
}

/// IP_BOUND_IF, or IPV6_BOUND_IF for an IPv6 socket.
@discardableResult
public func bindToInterface(_ fd: Int32, family: Int32, index: UInt32) -> Bool {
    var idx = index
    let size = socklen_t(MemoryLayout<UInt32>.size)
    return family == AF_INET6 ? setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &idx, size) == 0
        : setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, size) == 0
}

/// The port a socket is bound to, 0 when it cannot be read.
public func socketPort(_ fd: Int32) -> UInt16 {
    var ss = sockaddr_storage()
    var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
    let ok = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    guard ok == 0 else { return 0 }
    let family = Int32(ss.ss_family)
    return withUnsafePointer(to: ss) { q in
        family == AF_INET6
            ? q.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
            : family == AF_INET ? q.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) } : 0
    }
}

/// The local address of a connected socket, without its zone ("" when there is none).
public func localAddress(of fd: Int32) -> String {
    var ss = sockaddr_storage()
    var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
    let ok = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    guard ok == 0 else { return "" }
    return HostAddress(storage: ss)?.bare ?? ""
}

/// A listening socket on every address of both families (IPv6 with IPV6_V6ONLY off: IPv4 peers come as mapped
/// addresses, which HostAddress reads as IPv4), on `port` (0: any), else IPv4 alone where IPv6 is off. Returns the
/// descriptor and its port, or nil. `type`: SOCK_STREAM (listening, backlog 8) or SOCK_DGRAM.
public func dualStackSocket(type: Int32, port: UInt16, reuse: Bool = false) -> (fd: Int32, port: UInt16)? {
    for family in [AF_INET6, AF_INET] {
        let fd = socket(family, type, 0)
        guard fd >= 0 else { continue }
        var on: Int32 = 1, off: Int32 = 0
        if reuse { setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size)) }
        if family == AF_INET6 { setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size)) }
        // Takes what comes on a restricted interface too (Apple's peer-to-peer Wi-Fi: the kernel gives awdl0's packets
        // only to a socket bound to it or with SO_RECV_ANYIF, sys/socket.h 0x1104).
        _ = setsockopt(fd, SOL_SOCKET, soRecvAnyIf, &on, socklen_t(MemoryLayout<Int32>.size))
        let any = family == AF_INET6 ? HostAddress("::")! : HostAddress(ipv4: 0)
        let bound = any.withSockaddr(port: port) { bind(fd, $0, $1) }
        guard bound == 0, type != SOCK_STREAM || listen(fd, 8) == 0 else {
            close(fd)
            // The port is taken: the same in the other family would be taken too, but for an IPv6 that is off.
            if family == AF_INET6 && errno == EADDRINUSE { return nil }
            continue
        }
        let p = socketPort(fd)
        return (fd, p)
    }
    return nil
}

