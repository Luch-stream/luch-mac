// The interface an address of either family is reached from (PROTOCOL.md 2): HostAddress itself is LuchProto's.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

/// The interface to reach `a` from (0: any): an IPv4 address as `interfaceFor` says; a link-local IPv6 one by its
/// zone; loopback by lo0; another IPv6 one by the LAN whose prefix holds it, else the main LAN with IPv6.
public func interfaceIndex(for a: HostAddress) -> UInt32 {
    if let v4 = a.ipv4 { return interfaceFor(v4)?.index ?? 0 }
    if a.scopeID != 0 { return a.scopeID }
    if a.isLoopback { return if_nametoindex("lo0") }
    let lans = netInterfaces6().filter { scannable(NetInterface(name: $0.name, index: $0.index, addr: 0, prefix: 64, flags: $0.flags)) }
    return (lans.first { $0.holds(a.bytes) } ?? lans.first { $0.name.hasPrefix("en") } ?? lans.first)?.index ?? 0
}

/// An IPv6 address of an interface of this Mac.
public struct NetInterface6: Equatable {
    public var name: String
    public var index: UInt32
    public var addr: [UInt8]
    public var prefix: Int
    public var flags: UInt32

    public func holds(_ ip: [UInt8]) -> Bool {
        guard ip.count == 16, addr.count == 16 else { return false }
        var left = prefix
        for i in 0..<16 where left > 0 {
            let bits = min(8, left)
            let mask = UInt8(truncatingIfNeeded: 0xff << (8 - bits))
            if addr[i] & mask != ip[i] & mask { return false }
            left -= bits
        }
        return true
    }
}

/// This Mac's IPv6 addresses, link-local ones too.
public func netInterfaces6() -> [NetInterface6] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return [] }
    defer { freeifaddrs(head) }
    var out: [NetInterface6] = []
    var cur: UnsafeMutablePointer<ifaddrs>? = first
    while let ifa = cur {
        defer { cur = ifa.pointee.ifa_next }
        guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET6) else { continue }
        let addr = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p -> [UInt8] in
            var a = p.pointee.sin6_addr
            return withUnsafeBytes(of: &a) { Array($0) }
        }
        var prefix = 0
        if let nm = ifa.pointee.ifa_netmask {
            prefix = nm.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p -> Int in
                var m = p.pointee.sin6_addr
                return withUnsafeBytes(of: &m) { $0.reduce(0) { $0 + $1.nonzeroBitCount } }
            }
        }
        out.append(NetInterface6(name: String(cString: ifa.pointee.ifa_name), index: if_nametoindex(ifa.pointee.ifa_name),
                                 addr: addr, prefix: prefix, flags: ifa.pointee.ifa_flags))
    }
    return out
}
