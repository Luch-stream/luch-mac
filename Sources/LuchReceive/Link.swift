// A sender's control connection as the receiver holds it: the plain port's socket (v0) or the TLS port's
// Network.framework connection (v1), with the sender's certificate. Lines from either come through an Inbox, read on a
// thread of its own, so that the connection's thread can wait for the next one with a deadline, or for the person's
// answer to a question on this device, whichever comes first.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import Network
import Security

protocol ReceiverLink: AnyObject, Sendable {
    /// False when it did not go out.
    func write(_ data: Data) -> Bool
    /// The next bytes; nil at the end or on an error.
    func read() -> Data?
    func close()
}

/// The plain port's socket.
final class SocketLink: ReceiverLink, @unchecked Sendable {
    let fd: Int32
    private let lock = NSLock()
    private var closed = false

    init(fd: Int32) { self.fd = fd }

    func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + sent, raw.count - sent, MSG_NOSIGNAL)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    func read() -> Data? {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let n = recv(fd, &buffer, buffer.count, 0)
        return n > 0 ? Data(buffer[0..<n]) : nil
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        // Wakes a reader blocked in recv; the descriptor goes once nobody can be using it.
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}

/// The TLS port's connection, once its handshake is done.
final class TLSServerLink: ReceiverLink, @unchecked Sendable {
    private let conn: NWConnection

    init(_ conn: NWConnection) { self.conn = conn }

    func write(_ data: Data) -> Bool {
        let sent = DispatchSemaphore(value: 0)
        let ok = Flag()
        conn.send(
            content: data,
            completion: .contentProcessed { e in
                if e == nil { ok.set() }
                sent.signal()
            })
        return sent.wait(timeout: .now() + 10) == .success && ok.isSet
    }

    func read() -> Data? {
        let got = DispatchSemaphore(value: 0)
        let result = Holder<Data?>(nil)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
            if let data, !data.isEmpty, error == nil { result.value = data }
            got.signal()
        }
        got.wait()
        return result.value
    }

    func close() {
        conn.cancel()
    }

    /// SHA-256 of the certificate the sender showed in the handshake.
    static func peerFingerprint(_ conn: NWConnection) -> [UInt8]? {
        guard let meta = conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        let der = Holder<[UInt8]?>(nil)
        sec_protocol_metadata_access_peer_certificate_chain(meta.securityProtocolMetadata) { c in
            if der.value == nil {
                der.value = [UInt8](
                    SecCertificateCopyData(sec_certificate_copy_ref(c).takeRetainedValue()) as Data)
            }
        }
        return der.value.map(OwnCertificate.fingerprint)
    }
}

/// What the connection's thread waits for.
enum Arrival: @unchecked Sendable {
    case message([String: Any])
    /// The person answered the question this connection put up.
    case answer(PromptAnswer)
    /// Nothing in time.
    case timeout
    /// The sender left, or sent a line too long.
    case gone
    /// The same sender asked again on another connection: the question up for this one is over.
    case replaced
}

final class Inbox: @unchecked Sendable {
    private let lock = NSCondition()
    private var queue: [Arrival] = []
    private var ended = false

    /// Starts reading `link` at once.
    init(_ link: ReceiverLink) {
        Thread.detachNewThread { [self] in read(link) }
    }

    private func read(_ link: ReceiverLink) {
        var pending = Data()
        while let chunk = link.read() {
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                if let m = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] {
                    post(.message(m))
                }
            }
            if pending.count > Proto.maxLine { break }
        }
        lock.lock()
        ended = true
        lock.broadcast()
        lock.unlock()
    }

    /// From another thread: the person's answer.
    func post(_ a: Arrival) {
        lock.lock()
        queue.append(a)
        lock.broadcast()
        lock.unlock()
    }

    /// The next arrival, waiting at most `timeout` seconds for it.
    func next(timeout: TimeInterval) -> Arrival {
        let until = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while queue.isEmpty && !ended {
            if !lock.wait(until: until) { break }
        }
        if !queue.isEmpty { return queue.removeFirst() }
        return ended ? .gone : .timeout
    }
}

/// A value a callback on another thread fills in.
final class Holder<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set() { lock.withLock { on = true } }
    var isSet: Bool { lock.withLock { on } }
}
