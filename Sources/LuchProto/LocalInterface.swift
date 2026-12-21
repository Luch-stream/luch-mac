// SPDX-License-Identifier: GPL-3.0-or-later

/// Choosing the address this device shows for its local network.
public enum LocalInterface {
    /// The IPv4 address to show for the local network, from interfaces in `getifaddrs` order.
    ///
    /// A LAN interface (Wi-Fi/Ethernet, or a hotspot bridge) wins over cellular (`pdp_ip*`); cellular is used
    /// only when there is no LAN address. Tunnels/VPN (`utun*`) and peer-to-peer Wi-Fi (`awdl*`, `llw*`) are
    /// not LAN interfaces and are skipped. Within a group, a private address wins over a public one.
    public static func preferredIPv4(_ interfaces: [(name: String, address: String)]) -> String? {
        var lanPrivate: String?
        var lanFallback: String?
        var cellularPrivate: String?
        var cellularFallback: String?
        for interface in interfaces {
            let name = interface.name
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") { continue }
            let address = interface.address
            if address.hasPrefix("127.") || address.hasPrefix("169.254.") { continue }
            let isPrivate = isPrivateIPv4(address)
            if name.hasPrefix("pdp_ip") {
                if isPrivate {
                    if cellularPrivate == nil { cellularPrivate = address }
                } else if cellularFallback == nil {
                    cellularFallback = address
                }
            } else if isPrivate {
                if lanPrivate == nil { lanPrivate = address }
            } else if lanFallback == nil {
                lanFallback = address
            }
        }
        return lanPrivate ?? lanFallback ?? cellularPrivate ?? cellularFallback
    }

    /// RFC 1918: 10/8, 172.16/12, 192.168/16.
    static func isPrivateIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168)
    }
}
