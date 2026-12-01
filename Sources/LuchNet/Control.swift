// The bytes under a control channel: a TCP socket, or TLS over one (TLSLink.swift). The messages themselves go through
// AsyncControlChannel (AsyncControlChannel.swift), an actor.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

/// The bytes under a control channel: a TCP socket, or TLS over one.
/// `Sendable`: the reader task and the actor share one link; each implementation keeps its own
/// descriptor/handle and its two directions (`read`, `write`) are used from one side each.
protocol ControlLink: AnyObject, Sendable {
    /// All of it, or false.
    func write(_ data: Data) -> Bool
    /// The next bytes; empty when the other side closed.
    func read() throws -> Data
    func shutdownWrite()
    /// Ends it both ways; a read in progress returns.
    func close()
    var localAddress: String { get }
}

struct LinkError: Error, LocalizedError {
    let errorDescription: String?
    init(_ why: String) { errorDescription = why }
}

/// Plain TCP (v0): a connected socket.
final class SocketLink: ControlLink, @unchecked Sendable {
    private let fd: Int32

    init(fd: Int32) { self.fd = fd }

    /// Only here: a descriptor closed earlier could be reused by another socket while a read still names it.
    deinit { Darwin.close(fd) }

    func write(_ data: Data) -> Bool {
        var written = 0
        return data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
            while written < buf.count {
                let n = Darwin.send(fd, buf.baseAddress!.advanced(by: written), buf.count - written, 0)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                written += n
            }
            return true
        }
    }

    func read() throws -> Data {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n >= 0 { return Data(buf[0..<n]) }
            if errno == EINTR { continue }
            throw LinkError(errnoString())
        }
    }

    func shutdownWrite() { shutdown(fd, SHUT_WR) }

    func close() { shutdown(fd, SHUT_RDWR) }

    var localAddress: String {
        var a = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &len) } }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buf)
    }
}
