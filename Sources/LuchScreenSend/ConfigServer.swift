// The app's end of the line to the broadcast extension (BroadcastLink): a loopback socket instead of an App Group,
// which needs no entitlement and works for a local build. The extension connects when a broadcast starts and is told
// the TV to show the screen on; the line stays open both ways: the extension says what it is doing and when the TV
// asks for its pairing code, the app hands in the code the person typed. Who connected is not known (BroadcastLink
// says what that means): what comes back is only shown for the TV the app itself chose.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

public final class ConfigServer: @unchecked Sendable {
    public let port: UInt16

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var _target: BroadcastLink.Target?
    private var _forgetAll = false
    /// The extension now connected, if any.
    private var client: Int32 = -1

    /// `port` 0: any free one (tests), `boundPort` says which.
    public init(port: UInt16 = BroadcastLink.port) {
        self.port = port
    }

    /// The TV a broadcast goes to; nil: none chosen, the extension is told nothing and says so.
    public var target: BroadcastLink.Target? {
        get { lock.withLock { _target } }
        set { lock.withLock { _target = newValue } }
    }

    /// The next extension that connects forgets every receiver it paired with, before it is told the target; cleared
    /// once that is said (`onForgetSent`).
    public var forgetAll: Bool {
        get { lock.withLock { _forgetAll } }
        set { lock.withLock { _forgetAll = newValue } }
    }


    /// The extension was told to forget its pins.
    @MainActor public var onForgetSent: (() -> Void)?
    /// What the extension says it is doing, for the send card.
    @MainActor public var onStatus: ((String) -> Void)?
    /// The TV asks about the broadcast: step "allow", "code", "paired" or "failed" (with the reason in words), and
    /// the chosen TV's id and name (its own, not a name off the line).
    @MainActor public var onPairing: ((_ id: String, _ name: String, _ step: String, _ reason: String?) -> Void)?
    /// The broadcast ended, with why (nil: stopped on the phone).
    @MainActor public var onEnded: ((String?) -> Void)?

    /// The port really listened on, 0 before `start`.
    public var boundPort: UInt16 {
        let fd = lock.withLock { self.fd }
        guard fd >= 0 else { return 0 }
        var addr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return UInt16(bigEndian: addr.sin_port)
    }

    /// Listens on loopback. False when the port is taken: another app holds it, and the broadcast cannot find this
    /// one (the extension then hears that app, not Luch).
    @discardableResult
    public func start() -> Bool {
        guard lock.withLock({ self.fd < 0 }) else { return true }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            NSLog("Luch config: port \(port) is taken")
            return false
        }
        lock.withLock { self.fd = fd }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak self] in self?.accept() }
        source.resume()
        lock.withLock { self.source = source }
        return true
    }

    /// A line to the extension now connected (the code, or giving up pairing). False when none is connected or the
    /// line broke: whatever it carried reached nobody.
    @discardableResult
    public func send(_ m: BroadcastLink.Message) -> Bool {
        let line = BroadcastLink.encode(m)
        return lock.withLock {
            guard client >= 0 else { return false }
            let n = line.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            return n == line.count
        }
    }

    private func accept() {
        let listening = lock.withLock { fd }
        let socket = Darwin.accept(listening, nil, nil)
        guard socket >= 0 else { return }
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let (target, forgetAll) = lock.withLock { (_target, _forgetAll) }
        NSLog("Luch config: extension asked, target=\(target?.host ?? "nil")")
        guard let target else {
            close(socket)
            return
        }
        var lines = Data()
        if forgetAll { lines.append(BroadcastLink.encode(.forget(nil))) }
        lines.append(BroadcastLink.encode(.target(target)))
        let written = lines.withUnsafeBytes { write(socket, $0.baseAddress, $0.count) }
        guard written == lines.count else {
            close(socket)
            return
        }
        if forgetAll {
            lock.withLock { _forgetAll = false }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.onForgetSent?() } }
        }
        // One broadcast at a time: a new one replaces the line of the last.
        let old = lock.withLock { () -> Int32 in
            defer { client = socket }
            return client
        }
        if old >= 0 { shutdown(old, SHUT_RDWR) }
        Thread.detachNewThread { [weak self] in self?.read(socket, tv: target) }
    }

    /// The extension's lines until it closes the line, or sends one past the cap.
    private func read(_ socket: Int32, tv: BroadcastLink.Target) {
        var reader = BroadcastLink.Lines()
        var chunk = [UInt8](repeating: 0, count: 2048)
        reading: while true {
            let n = recv(socket, &chunk, chunk.count, 0)
            if n <= 0 { break }
            guard let lines = reader.feed(chunk[0..<n]) else {
                NSLog("Luch config: a line past \(BroadcastLink.maxLine) bytes, closed")
                break reading
            }
            for line in lines {
                guard let m = BroadcastLink.decode(line) else { continue }
                DispatchQueue.main.async { MainActor.assumeIsolated { self.deliver(m, tv: tv) } }
            }
        }
        // Closed under the lock, and only if still ours: `send` never writes to a descriptor reused since.
        lock.withLock {
            if client == socket { client = -1 }
            close(socket)
        }
    }

    @MainActor
    private func deliver(_ m: BroadcastLink.Message, tv: BroadcastLink.Target) {
        switch m {
        case let .status(text):
            onStatus?(text)
        case let .pairing(step, _, reason):
            onPairing?(tv.id, tv.name, step, reason)
        case let .ended(words):
            onEnded?(words)
        default:
            break
        }
    }
}
