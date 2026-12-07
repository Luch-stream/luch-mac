// The app's end of the line to the broadcast extension (LuchScreenSend's BroadcastLink): a loopback socket instead of
// an App Group, which needs no entitlement and works for a local build. The extension connects when a broadcast
// starts and is told the TV to show the screen on; the line stays open both ways: the extension says what it is doing
// and when the TV asks for its pairing code, the app hands in the code the person typed.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchScreenSend

final class ConfigServer: @unchecked Sendable {
    static let port: UInt16 = 47_899

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var _target: BroadcastLink.Target?
    /// The extension now connected, if any.
    private var client: Int32 = -1

    /// The TV a broadcast goes to; nil: none chosen, the extension is told nothing and says so.
    var target: BroadcastLink.Target? {
        get { lock.withLock { _target } }
        set { lock.withLock { _target = newValue } }
    }

    /// The last line the extension sent back, shown on the send card.
    private(set) var status: String = ""
    /// On the main queue.
    var onStatus: ((String) -> Void)?
    /// The TV asks about the broadcast: step "allow", "code", "paired" or "failed" (with the reason in words), and
    /// the TV's id and name. On the main queue.
    var onPairing: ((_ id: String, _ name: String, _ step: String, _ reason: String?) -> Void)?
    /// The broadcast ended, with why (nil: stopped on the phone). On the main queue.
    var onEnded: ((String?) -> Void)?

    private func announce(_ text: String) {
        DispatchQueue.main.async {
            self.status = text
            self.onStatus?(text)
        }
    }

    func start() {
        guard lock.withLock({ fd < 0 }) else { return }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = ConfigServer.port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            announce("конфиг: порт 47899 занят")
            return
        }
        announce("конфиг: слушаю 127.0.0.1:47899")
        lock.withLock { self.fd = fd }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak self] in self?.accept() }
        source.resume()
        self.source = source
    }

    /// A line to the extension now connected (the code, or giving up pairing); nothing when none is.
    func send(_ m: BroadcastLink.Message) {
        let line = BroadcastLink.encode(m)
        lock.withLock {
            guard client >= 0 else { return }
            _ = line.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
        }
    }

    private func accept() {
        var peer = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = lock.withLock { fd }
        let socket = withUnsafeMutablePointer(to: &peer) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(listening, $0, &length)
            }
        }
        guard socket >= 0 else { return }
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let target = self.target
        NSLog("Luch config: extension asked, target=\(target?.host ?? "nil")")
        guard let target else {
            close(socket)
            return
        }
        let line = BroadcastLink.encode(.target(target))
        _ = line.withUnsafeBytes { write(socket, $0.baseAddress, $0.count) }
        // One broadcast at a time: a new one replaces the line of the last.
        let old = lock.withLock { () -> Int32 in
            defer { client = socket }
            return client
        }
        if old >= 0 { shutdown(old, SHUT_RDWR) }
        Thread.detachNewThread { [weak self] in self?.read(socket, tv: target) }
    }

    /// The extension's lines until it closes the line.
    private func read(_ socket: Int32, tv: BroadcastLink.Target) {
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        while true {
            let n = recv(socket, &chunk, chunk.count, 0)
            if n <= 0 { break }
            pending.append(contentsOf: chunk[0..<n])
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<newline])
                pending.removeSubrange(pending.startIndex...newline)
                guard let m = BroadcastLink.decode(line) else { continue }
                DispatchQueue.main.async { self.deliver(m, tv: tv) }
            }
        }
        lock.withLock { if client == socket { client = -1 } }
        close(socket)
    }

    private func deliver(_ m: BroadcastLink.Message, tv: BroadcastLink.Target) {
        switch m {
        case let .status(text):
            status = text
            onStatus?(text)
        case let .pairing(step, name, reason):
            onPairing?(tv.id, name.isEmpty ? tv.name : name, step, reason)
        case let .ended(words):
            onEnded?(words)
        default:
            break
        }
    }
}
