// The class a media socket's packets go in. Two marks, because Apple's Wi-Fi reads only one of them: the DSCP in
// IP_TOS is for routers and the receiver's own Wi-Fi (the same values as luchd), and SO_NET_SERVICE_TYPE is what picks
// the WMM access category on this Mac's or iPhone's own radio (sys/socket.h). IP_TOS alone leaves Apple's uplink in
// best effort, behind every download.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin

public enum NetClass: Sendable {
    /// Sound, and the receiver's input: DSCP CS6 (48) for sound, EF (46) for input; Wi-Fi's voice queue (AC_VO).
    case voice
    /// The picture: DSCP CS5 (40); Wi-Fi's video queue (AC_VI).
    case video

    /// The service type for a DSCP Luch uses; nil for 0, which stays best effort.
    public static func of(dscp: Int32) -> NetClass? {
        switch dscp {
        case 46, 48, 56: return .voice
        case 32...45: return .video
        default: return nil
        }
    }

    var serviceType: Int32 {
        switch self {
        case .voice: return NET_SERVICE_TYPE_VO
        case .video: return NET_SERVICE_TYPE_VI
        }
    }

    /// Marks `fd` with `dscp` in IP_TOS and the service type it stands for. A DSCP of 0 leaves the socket alone.
    /// Returns what failed, for the log; nil when both marks took.
    @discardableResult
    public static func mark(_ fd: Int32, dscp: Int32) -> String? {
        guard dscp != 0 else { return nil }
        var failed = [String]()
        var tos = dscp << 2
        // An IPv6 socket is marked in its traffic class (and, dual-stack, in IP_TOS too for what goes out as IPv4,
        // where the system takes it).
        var ss = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let six = withUnsafeMutablePointer(to: &ss) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        } == 0 && Int32(ss.ss_family) == AF_INET6
        if six {
            if setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, socklen_t(MemoryLayout<Int32>.size)) != 0 {
                failed.append("IPV6_TCLASS(\(tos)): \(String(cString: strerror(errno)))")
            }
            _ = setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        } else if setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size)) != 0 {
            failed.append("IP_TOS(\(tos)): \(String(cString: strerror(errno)))")
        }
        if let c = of(dscp: dscp) {
            var type = c.serviceType
            if setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &type, socklen_t(MemoryLayout<Int32>.size)) != 0 {
                failed.append("SO_NET_SERVICE_TYPE(\(type)): \(String(cString: strerror(errno)))")
            }
        }
        return failed.isEmpty ? nil : failed.joined(separator: ", ")
    }

    /// The socket's service type as the system holds it (NET_SERVICE_TYPE_*), nil when it cannot be read.
    public static func serviceType(_ fd: Int32) -> Int32? {
        var v: Int32 = -1
        var n = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &v, &n) == 0 ? v : nil
    }
}
