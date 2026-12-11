// Plain BSD sockets for Miracast: the 7250 connection, the RTSP port the sink connects to (taken only from the sink's
// address), and the RTP socket. Blocking with timeouts, driven by the session's own threads, as the other TVs are.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

/// An IPv4 address and port as text and number, from a sockaddr.
struct SockAddr: Equatable {
    var host: String
    var port: UInt16

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    init(_ a: sockaddr_in) {
        var a = a
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
        host = String(cString: buf)
        port = UInt16(bigEndian: a.sin_port)
    }

    func raw() throws -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { throw TVError("not an IPv4 address: \(host)") }
        return a
    }
}

private func withSockaddr<T>(_ a: sockaddr_in, _ f: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    var a = a
    return withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { f($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
}

private func name(_ fd: Int32, peer: Bool) -> SockAddr? {
    var a = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let r = withUnsafeMutablePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { peer ? getpeername(fd, $0, &len) : getsockname(fd, $0, &len) }
    }
    return r == 0 ? SockAddr(a) : nil
}

/// Waits until `fd` is readable (or writable); false after `seconds`.
private func wait(_ fd: Int32, write: Bool = false, seconds: Double) -> Bool {
    var p = pollfd(fd: fd, events: Int16(write ? POLLOUT : POLLIN), revents: 0)
    let ms = seconds.isFinite ? Int32(max(0, min(seconds, 1e6)) * 1000) : -1
    return poll(&p, 1, ms) > 0
}

private func noSigpipe(_ fd: Int32) {
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

/// A TCP connection, read and written by whole buffers. `@unchecked Sendable`: one thread reads, writes are whole
/// sends under `writeLock`, and `close` only shuts the descriptor down.
final class TCPConn: @unchecked Sendable {
    let fd: Int32
    private let writeLock = NSLock()
    private let closeLock = NSLock()
    private var closed = false

    init(fd: Int32) {
        self.fd = fd
        noSigpipe(fd)
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { Darwin.close(fd) }

    /// Connects to `to` within `timeout` seconds.
    /// `interface` (0: any) is the one the TV was found on: the connection goes out there, past a VPN.
    static func connect(_ to: SockAddr, timeout: Double, interface: UInt32 = 0) throws -> TCPConn {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TVError("no socket: \(String(cString: strerror(errno)))") }
        let c = TCPConn(fd: fd)
        if interface != 0 {
            var index = interface
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
        }
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let r = withSockaddr(try to.raw()) { Darwin.connect(fd, $0, $1) }
        if r != 0 && errno != EINPROGRESS { throw TVError(String(cString: strerror(errno))) }
        if r != 0 {
            guard wait(fd, write: true, seconds: timeout) else { throw TVError("no answer in \(Int(timeout)) s") }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 { throw TVError(String(cString: strerror(err))) }
        }
        _ = fcntl(fd, F_SETFL, flags)
        return c
    }

    var local: SockAddr? { name(fd, peer: false) }
    var peer: SockAddr? { name(fd, peer: true) }

    enum Read: Equatable {
        case data(Data)
        case timeout
        case closed
    }

    /// What has come, waiting at most `timeout` seconds.
    func read(timeout: Double) -> Read {
        guard wait(fd, seconds: timeout) else { return .timeout }
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        let n = Darwin.read(fd, &buf, buf.count)
        return n > 0 ? .data(Data(buf[0..<n])) : .closed
    }

    /// Whether the other side closed it (or it broke), looked at without taking anything that came.
    var peerClosed: Bool {
        var b: UInt8 = 0
        let n = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT)
        if n == 0 { return true }
        return n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR
    }

    @discardableResult
    func write(_ d: Data) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        var sent = 0
        return d.withUnsafeBytes { raw -> Bool in
            while sent < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    /// Ends the connection both ways: a reader waiting on it sees it closed.
    func close() {
        closeLock.lock()
        defer { closeLock.unlock() }
        if !closed {
            closed = true
            shutdown(fd, SHUT_RDWR)
        }
    }
}

/// A TCP listener on one address.
final class TCPListener: @unchecked Sendable {
    let fd: Int32
    let port: UInt16

    init(host: String, port: UInt16 = 0) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TVError("no socket") }
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        let r = withSockaddr(try SockAddr(host: host, port: port).raw()) { bind(fd, $0, $1) }
        guard r == 0, listen(fd, 4) == 0, let me = name(fd, peer: false) else {
            let why = String(cString: strerror(errno))
            Darwin.close(fd)
            throw TVError("cannot listen on \(host):\(port): \(why)")
        }
        self.port = me.port
    }

    deinit { Darwin.close(fd) }

    /// The next connection, or nil after `timeout` seconds.
    func accept(timeout: Double) -> TCPConn? {
        guard wait(fd, seconds: timeout) else { return nil }
        let c = Darwin.accept(fd, nil, nil)
        return c >= 0 ? TCPConn(fd: c) : nil
    }
}

/// A UDP socket bound to a local address, then connected to its one peer.
final class UDPSocket: @unchecked Sendable {
    let fd: Int32

    /// `tos` 40 << 2 is CS5, Wi-Fi's video queue (WMM), as the Luch streams are marked; sound goes as CS6 (48), the voice queue.
    /// `interface` (0: any): the one the TV was found on.
    init(host: String, port: UInt16 = 0, tos: Int32 = 40 << 2, interface: UInt32 = 0) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw TVError("no socket") }
        self.fd = fd
        var size: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        if interface != 0 {
            var index = interface
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
        }
        // The DSCP in IP_TOS and the Wi-Fi service type it stands for, as the Luch streams are marked.
        NetClass.mark(fd, dscp: tos >> 2)
        let r = withSockaddr(try SockAddr(host: host, port: port).raw()) { bind(fd, $0, $1) }
        // Thrown with every property set, so deinit closes it.
        guard r == 0 else { throw TVError("cannot bind UDP on \(host)") }
    }

    deinit { Darwin.close(fd) }

    var local: SockAddr? { name(fd, peer: false) }

    func connect(_ to: SockAddr) throws {
        let r = withSockaddr(try to.raw()) { Darwin.connect(fd, $0, $1) }
        guard r == 0 else { throw TVError("UDP to \(to.host):\(to.port): \(String(cString: strerror(errno)))") }
    }

    func send(_ b: [UInt8]) {
        _ = b.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    /// Sends one datagram to `to` (an unconnected socket: the timing and control ports answer whoever asks).
    func send(_ b: [UInt8], to: SockAddr) {
        guard let a = try? to.raw() else { return }
        _ = b.withUnsafeBytes { p in withSockaddr(a) { sendto(fd, p.baseAddress, p.count, 0, $0, $1) } }
    }

    /// One datagram and who sent it, or nil after `timeout` seconds.
    func recvFrom(timeout: Double) -> ([UInt8], SockAddr)? {
        guard wait(fd, seconds: timeout) else { return nil }
        var buf = [UInt8](repeating: 0, count: 2048)
        var a = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.recvfrom(fd, &buf, buf.count, 0, $0, &len) }
        }
        return n > 0 ? (Array(buf[0..<n]), SockAddr(a)) : nil
    }

    /// One datagram, or nil after `timeout` seconds.
    func recv(timeout: Double) -> [UInt8]? {
        guard wait(fd, seconds: timeout) else { return nil }
        var buf = [UInt8](repeating: 0, count: 2048)
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        return n > 0 ? Array(buf[0..<n]) : nil
    }
}
