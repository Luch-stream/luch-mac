// The extension's end of the line to the app (BroadcastLink): a loopback socket to the app's ConfigServer. The app
// answers with the TV it chose (after what the extension should forget, if anything); the line stays open, so the
// extension can say what it is doing and ask for the pairing code, and the app can hand the code in. Whatever is on
// the other end is not checked (BroadcastLink says what that means): the target is the caller's to vet.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

public final class AppLine: @unchecked Sendable {
    public let target: BroadcastLink.Target
    /// What the app asked to forget before the target: receiver ids, nil for all of them.
    public let forget: [String?]
    /// What the app says after the target (the code, or giving up pairing), on the line's own thread.
    public var onMessage: (@Sendable (BroadcastLink.Message) -> Void)?

    private let fd: Int32
    private let lock = NSLock()
    private var reader: BroadcastLink.Lines
    private var early: [Data]
    private var closed = false

    private init(fd: Int32, target: BroadcastLink.Target, forget: [String?], reader: BroadcastLink.Lines,
                 early: [Data]) {
        self.fd = fd
        self.target = target
        self.forget = forget
        self.reader = reader
        self.early = early
    }

    deinit { Darwin.close(fd) }

    public enum Outcome {
        case connected(AppLine)
        /// Nobody listening, or the app has no TV chosen (it closes at once), within the time given.
        case noApp
        /// The app's answer was not a target.
        case garbled
    }

    /// The app's answer. It may still be starting its listener: tries for `within` seconds in all, every connect and
    /// read bounded by what is left of it, so a listener that takes the connection and says nothing costs no more.
    public static func connect(port: UInt16 = BroadcastLink.port, within: TimeInterval = 3) -> Outcome {
        let until = Date().addingTimeInterval(within)
        var last = Outcome.noApp
        repeat {
            last = attempt(port: port, until: until)
            // Only nobody there is worth another try: an answer that is no target will not become one.
            guard case .noApp = last else { return last }
            let left = until.timeIntervalSinceNow
            if left > 0 { Thread.sleep(forTimeInterval: min(0.3, left)) }
        } while Date() < until
        return last
    }

    private static func attempt(port: UInt16, until: Date) -> Outcome {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .noApp }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        func give(_ o: Outcome) -> Outcome {
            Darwin.close(fd)
            return o
        }
        // Non-blocking while connecting and reading the target: nothing here waits past `until`.
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            guard errno == EINPROGRESS, wait(fd, for: Int16(POLLOUT), until: until) else { return give(.noApp) }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
            guard error == 0 else { return give(.noApp) }
        }
        // Before the target: what to forget. The app closes at once when it has no target.
        var reader = BroadcastLink.Lines()
        var forget: [String?] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            guard wait(fd, for: Int16(POLLIN), until: until) else { return give(.noApp) }
            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            guard n > 0 else { return give(.noApp) }
            guard var lines = reader.feed(chunk[0..<n]) else { return give(.garbled) }
            while !lines.isEmpty {
                switch BroadcastLink.decode(lines.removeFirst()) {
                case let .forget(id)?:
                    forget.append(id)
                case let .target(target)?:
                    _ = fcntl(fd, F_SETFL, flags)
                    return .connected(AppLine(fd: fd, target: target, forget: forget, reader: reader, early: lines))
                default:
                    return give(.garbled)
                }
            }
        }
    }

    /// Waits until `fd` is ready for `events` or `until` passes.
    private static func wait(_ fd: Int32, for events: Int16, until: Date) -> Bool {
        while true {
            let ms = Int32(max(0, min(Double(Int32.max), until.timeIntervalSinceNow * 1000)))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let r = poll(&pfd, 1, ms)
            if r > 0 { return pfd.revents & (events | Int16(POLLHUP) | Int16(POLLERR)) != 0 }
            if r == 0 || errno != EINTR { return false }
        }
    }

    /// Reads the app's lines on a thread of its own until the line closes (or the app sends a line past the cap).
    public func listen() {
        Thread.detachNewThread { [self] in
            for line in early {
                if let m = BroadcastLink.decode(line) { onMessage?(m) }
            }
            early = []
            var chunk = [UInt8](repeating: 0, count: 2048)
            while true {
                let n = recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { return }
                guard let lines = reader.feed(chunk[0..<n]) else {
                    close()
                    return
                }
                for line in lines {
                    if let m = BroadcastLink.decode(line) { onMessage?(m) }
                }
            }
        }
    }

    /// False when the line is gone (the app closed it, or it was closed here).
    @discardableResult
    public func send(_ m: BroadcastLink.Message) -> Bool {
        let line = BroadcastLink.encode(m)
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        let n = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        return n == line.count
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
    }
}
