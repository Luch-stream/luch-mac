//
//  LocalAddress.swift
//  LuchiOS
//
//  Created by iQQator on 23.11.2026.
//

import Foundation
import LuchProto

enum LocalAddress {

    /// The IPv4 address to show: a LAN address wins; cellular is only the fallback when there is no LAN one.
    static func preferred() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var interfaces: [(name: String, address: String)] = []
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cur {
            let flags = Int32(pointer.pointee.ifa_flags)
            if let addr = pointer.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               flags & Int32(IFF_UP) != 0, flags & Int32(IFF_LOOPBACK) == 0
            {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0,
                    NI_NUMERICHOST) == 0
                {
                    interfaces.append((
                        name: String(cString: pointer.pointee.ifa_name),
                        address: String(cString: host)))
                }
            }
            cur = pointer.pointee.ifa_next
        }
        return LocalInterface.preferredIPv4(interfaces)
    }
}
