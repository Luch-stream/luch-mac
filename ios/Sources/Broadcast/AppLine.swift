// The extension's end of the line to the app (LuchScreenSend's BroadcastLink): a loopback socket to the app's
// ConfigServer. The app answers with the TV it chose; the line stays open, so the extension can say what it is doing
// and ask for the pairing code, and the app can hand the code in.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchScreenSend

final class AppLine: @unchecked Sendable {
    static let port: UInt16 = 47_899

    let target: BroadcastLink.Target
    /// What the app says after the target (the code, or giving up pairing), on the line's own thread.
    var onMessage: ((BroadcastLink.Message) -> Void)?

    private let fd: Int32
    private let lock = NSLock()
    private var pending: Data
    private var closed = false

    private init(fd: Int32, target: BroadcastLink.Target, pending: Data) {
        self.fd = fd
        self.target = target
        self.pending = pending
    }

    deinit { Darwin.close(fd) }

    /// The app's answer; nil when the app is not running or chose no TV. It may still be starting its listener: a
    /// couple of seconds of tries.
    static func connect() -> AppLine? {
        for _ in 0..<10 {
            switch attempt() {
            case let .some(line): return line
            case .none: Thread.sleep(forTimeInterval: 0.3)
            }
        }
        return nil
    }

    private static func attempt() -> AppLine? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(fd)
            return nil
        }
        // The first line is the target; the app closes at once when it has none.
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.firstIndex(of: 0x0A) == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            guard n > 0 else {
                Darwin.close(fd)
                return nil
            }
            buffer.append(contentsOf: chunk[0..<n])
        }
        let newline = buffer.firstIndex(of: 0x0A)!
        guard case let .target(target)? = BroadcastLink.decode(buffer[buffer.startIndex..<newline]) else {
            Darwin.close(fd)
            return nil
        }
        var none = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        return AppLine(fd: fd, target: target, pending: Data(buffer[buffer.index(after: newline)...]))
    }

    /// Reads the app's lines on a thread of its own until the line closes.
    func listen() {
        Thread.detachNewThread { [self] in
            var chunk = [UInt8](repeating: 0, count: 2048)
            while true {
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = pending[pending.startIndex..<newline]
                    pending.removeSubrange(pending.startIndex...newline)
                    if let m = BroadcastLink.decode(Data(line)) { onMessage?(m) }
                }
                let n = recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { return }
                pending.append(contentsOf: chunk[0..<n])
            }
        }
    }

    func send(_ m: BroadcastLink.Message) {
        let line = BroadcastLink.encode(m)
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
    }
}
