// A connected UDP socket to a TV for its media (Cast Streaming's RTP and RTCP): sent from the interface the TV was
// found on, past a full-tunnel VPN, as luchd's are; marked CS5, Wi-Fi's video queue, as the Luch streams are; with
// room for a key frame's burst. Plain BSD sockets: one thread sends as frames come, another reads with a timeout.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

public final class UDPLink: @unchecked Sendable {
    private let fd: Int32
    public let localPort: UInt16

    /// Connects to `host:port` (IPv4); `interface` 0 lets the routing table choose.
    public init(host: String, port: UInt16, interface: UInt32 = 0) throws {
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &to.sin_addr) == 1 else { throw TVError("not an IPv4 address: \(host)") }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw TVError("no UDP socket: \(String(cString: strerror(errno)))") }
        var tos: Int32 = 40 << 2
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        var buffer: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        if interface != 0 {
            var index = interface
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
        }
        var timeout = timeval(tv_sec: 0, tv_usec: 10_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let ok = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else {
            let why = String(cString: strerror(errno))
            Darwin.close(fd)
            throw TVError("no way to \(host):\(port): \(why)")
        }
        var me = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &me) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &len) } }
        self.fd = fd
        localPort = UInt16(bigEndian: me.sin_port)
    }

    deinit { Darwin.close(fd) }

    /// Sends one datagram; a lost one comes back through the receiver's NACK, so errors are not reported.
    public func send(_ b: [UInt8]) {
        _ = b.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    /// The next datagram, or nil after the read timeout (10 ms) or an error (the TV's ICMP "unreachable").
    public func receive() -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: 2048)
        let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        return n > 0 ? Array(buf[0..<n]) : nil
    }
}
