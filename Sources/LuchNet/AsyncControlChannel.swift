// The control channel as an actor: one JSON object per line over plain TCP or TLS (PROTOCOL.md 3).
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

/// What a session sees from the channel: messages, the receiver's reports, and the close reason.
public enum ControlEvent: Sendable {
    case message(Message)
    case reports(Message)
    case closed(String)
}

/// The control channel, actor-isolated: `await send`, `for await` on `events`, `await waitFor`.
///
/// The socket read stays blocking on its own detached task (that is how TCP is read), but it does
/// not hold any lock: it decodes lines and hands them to the actor with `await`.
public actor AsyncControlChannel {
    public private(set) var rttMs: Double = 0
    /// TLS (v1), not the plain port.
    public nonisolated let secure: Bool
    /// This Mac's address on the connection: what the receiver reaches us at.
    public nonisolated let localAddress: String

    private let link: ControlLink
    private var inbox: [Message] = []
    private var closed = false
    private var closeReason: String?
    private var lastHeard = Date()
    private var pingN: UInt32 = 0
    private var pingAt = Date()
    private var waiters: [Waiter] = []
    private var nextWaiterID: UInt64 = 0
    private var continuation: AsyncStream<ControlEvent>.Continuation?
    private var reader: Task<Void, Never>?
    /// The receiver's crash and error reports: taken here, out of the session's stream (set before the hello).
    private var reportsHandler: (@Sendable (Message) async -> Void)?

    private struct Waiter {
        let id: UInt64
        let types: Set<String>
        let continuation: CheckedContinuation<Message?, Never>
    }

    private init(link: ControlLink, secure: Bool) {
        self.link = link
        self.secure = secure
        self.localAddress = link.localAddress
    }

    // MARK: - opening

    /// Connects to the receiver, pinning the socket to the interface it was discovered on.
    /// Blocking connect, on a thread of its own: see `offloaded`.
    public static func open(ip: String, port: UInt16, interfaceIndex: UInt32,
                            timeout: TimeInterval = 5) async -> AsyncControlChannel? {
        guard let link = try? await offloaded({ connectPlain(ip: ip, port: port, interfaceIndex: interfaceIndex,
                                                             timeout: timeout) }) else {
            return nil
        }
        return await start(link: link, secure: false)
    }

    /// The plain port over the first of `targets` that answers (the race of `raceConnect`), and which one it is.
    public static func open(_ targets: [ReceiverAddress], port: UInt16,
                            timeout: TimeInterval = 5) async -> (AsyncControlChannel, Int)? {
        guard let won = try? await offloaded({ () -> (ControlLink, Int)? in
            let r = raceConnect(targets, port: port, each: timeout)
            guard let fd = r.fd, let at = r.winner else { return nil }
            log("control: connected to \(hostPort(targets[at].address, port)) via ifindex \(targets[at].interfaceIndex)")
            return (SocketLink(fd: fd), at)
        }) else { return nil }
        return (await start(link: won.0, secure: false), won.1)
    }

    /// TLS over the first of `targets` that answers (TLSLink.race), and which one it is.
    public static func openTLS(_ targets: [ReceiverAddress], port: UInt16, me: SenderCertificate,
                               pinned: Fingerprint?, timeout: TimeInterval = 5) async throws
        -> (AsyncControlChannel, Fingerprint, Int) {
        let won = try await offloaded {
            try TLSLink.race(targets, port: port, identity: me.identity, pinned: pinned, timeout: timeout)
        }
        let t = targets[won.winner]
        log("control: TLS to \(hostPort(t.address, port)) via ifindex \(t.interfaceIndex)")
        return (await start(link: won.link, secure: true), won.fp, won.winner)
    }

    /// TLS to the receiver's TLS port (PROTOCOL.md 3a); the receiver's certificate is taken only when pinned.
    public static func openTLS(ip: String, port: UInt16, interfaceIndex: UInt32, me: SenderCertificate,
                               pinned: Fingerprint?, timeout: TimeInterval = 5) async throws
        -> (AsyncControlChannel, Fingerprint) {
        let (link, fp) = try await offloaded {
            try TLSLink.connect(ip: ip, port: port, interfaceIndex: interfaceIndex,
                                identity: me.identity, pinned: pinned, timeout: timeout)
        }
        log("control: TLS to \(ip):\(port) via ifindex \(interfaceIndex)")
        return (await start(link: link, secure: true), fp)
    }

    private static func start(link: ControlLink, secure: Bool) async -> AsyncControlChannel {
        let channel = AsyncControlChannel(link: link, secure: secure)
        await channel.beginReading()
        return channel
    }

    // MARK: - the events a session consumes

    /// The stream of events; made once, before the first read.
    public func eventStream() -> AsyncStream<ControlEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: ControlEvent.self)
        self.continuation = continuation
        continuation.onTermination = { _ in
            Task { await self.finish() }
        }
        return stream
    }

    /// The receiver's reports go here instead of to the stream (PROTOCOL.md 6); set before the hello.
    public func onReports(_ handler: @escaping @Sendable (Message) async -> Void) {
        reportsHandler = handler
    }

    private func beginReading() {
        lastHeard = Date()
        reader = Task.detached(priority: .high) { [link] in
            var pending = Data()
            while true {
                let chunk: Data
                do {
                    chunk = try await Self.offloaded { try link.read() }
                } catch {
                    await self.closeChannel("read: \(error.localizedDescription)")
                    return
                }
                if chunk.isEmpty {
                    // The peer closed: a half-written line is a truncated one, as luch-proto treats it.
                    let truncated = !pending.isEmpty
                    await self.closeChannel(truncated ? "truncated line" : "closed by receiver")
                    return
                }
                pending.append(chunk)
                while let nl = pending.firstIndex(of: 0x0a) {
                    let body = pending[pending.startIndex..<nl]
                    pending.removeSubrange(pending.startIndex...nl)
                    guard !body.isEmpty else { continue }
                    // One line must fit in MAX_LINE, newline included (luch-proto `parse_line`).
                    guard body.count + 1 <= Proto.maxLine else {
                        await self.closeChannel("line too long")
                        return
                    }
                    guard let msg = try? ControlLine.parse(Data(body) + Data([0x0a])).get() else {
                        log("control: bad line")
                        continue
                    }
                    await self.receive(msg)
                }
                // A line still growing past the limit is refused now, not after it fills memory.
                if pending.count >= Proto.maxLine {
                    await self.closeChannel("line too long")
                    return
                }
            }
        }
        startPing()
    }

    private func startPing() {
        Task {
            while !closed {
                try? await Task.sleep(for: .seconds(1))
                if closed { return }
                await tick()
            }
        }
    }

    private func tick() {
        guard !closed else { return }
        pingN &+= 1
        pingAt = Date()
        if Date().timeIntervalSince(lastHeard) >= 30 {
            closeNow("silent for 30 s")
            return
        }
        _ = send(.ping(PingPayload(n: Int(pingN))))
    }

    // MARK: - sending

    @discardableResult
    public func send(_ message: Message) -> Bool {
        guard !closed else { return false }
        guard let data = ControlLine.encode(message) else {
            log("control: cannot encode \(message.type)")
            return false
        }
        return link.write(data)
    }

    // MARK: - receiving

    private func receive(_ msg: Message) async {
        guard !closed else { return }
        lastHeard = Date()
        switch msg {
        case let .ping(seen):
            _ = send(.pong(PongPayload(n: seen.n ?? 0)))
            return
        case let .pong(seen):
            if let n = seen.n.map(UInt32.init), pingN > 0, n == pingN &- 1 {
                rttMs = Date().timeIntervalSince(pingAt) * 1000
            }
            return
        case .reports:
            if let reportsHandler {
                await reportsHandler(msg)
            } else {
                continuation?.yield(.reports(msg))
            }
            return
        default:
            break
        }
        inbox.append(msg)
        if inbox.count > 64 { inbox.removeFirst(inbox.count - 64) }
        continuation?.yield(.message(msg))
        resumeWaiters()
    }

    /// Answers the oldest waiter whose types contain this message, if any.
    private func resumeWaiters() {
        for (index, waiter) in waiters.enumerated() {
            if let hit = inbox.firstIndex(where: { waiter.types.contains($0.type) }) {
                let msg = inbox.remove(at: hit)
                waiters.remove(at: index)
                waiter.continuation.resume(returning: msg)
                return
            }
        }
    }

    /// The next message whose `t` is one of `types`, or nil at the timeout or when the channel closes.
    public func waitFor(_ types: Set<String>, timeout: TimeInterval) async -> Message? {
        if let hit = inbox.firstIndex(where: { types.contains($0.type) }) {
            return inbox.remove(at: hit)
        }
        if closed { return nil }
        let id = nextWaiterID
        nextWaiterID &+= 1
        return await withCheckedContinuation { continuation in
            waiters.append(Waiter(id: id, types: types, continuation: continuation))
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                await self.expire(id)
            }
        }
    }

    public func waitFor(_ type: String, timeout: TimeInterval) async -> Message? {
        await waitFor([type], timeout: timeout)
    }

    /// Drops what is queued (older answers that must not be taken for the next one).
    public func drain() {
        inbox.removeAll()
    }

    public var isClosed: Bool { closed }

    // MARK: - closing

    public func bye() {
        _ = send(.bye(ByePayload()))
        link.shutdownWrite()
    }

    public func closeChannel(_ why: String) async {
        closeNow(why)
    }

    private func closeNow(_ why: String) {
        guard !closed else { return }
        closed = true
        closeReason = why
        log("control: closed (\(why))")
        link.close()
        reader?.cancel()
        continuation?.yield(.closed(why))
        continuation?.finish()
        continuation = nil
        for waiter in waiters {
            waiter.continuation.resume(returning: nil)
        }
        waiters.removeAll()
    }

    private func expire(_ id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: nil)
    }

    private func finish() {
        closeNow(closeReason ?? "stream ended")
    }

    // MARK: - blocking work off the concurrency pool

    /// A place for the socket work that blocks: a connect, a TLS handshake, a read that lasts as long as the session.
    /// A thread of the concurrency pool cannot be spared for those — the pool is what every task of this program waits
    /// for, and a session's reader holding one would starve them all.
    private static let socketWork = DispatchQueue(label: "luch.control.socket", attributes: .concurrent)

    private static func offloaded<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            socketWork.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - plain TCP

    private nonisolated static func connectPlain(ip: String, port: UInt16, interfaceIndex: UInt32,
                                                 timeout: TimeInterval) -> ControlLink? {
        // Either family (PROTOCOL.md 2): a link-local IPv6 address carries its zone, `fe80::1%awdl0`.
        guard let a = HostAddress(ip) else {
            log("control: \(ip) is not an IP address")
            return nil
        }
        // A receiver may close the channel between our `stop` and `bye`: a write then fails with EPIPE instead of
        // raising SIGPIPE, which ends a process that did not ignore it (Engine.run and the app do; a test, a host
        // embedding the engine may not). socketFor sets SO_NOSIGPIPE and binds to the interface.
        let s = socketFor(a, type: SOCK_STREAM, interfaceIndex: interfaceIndex)
        guard s >= 0 else {
            log("control: socket() failed: \(errnoString())")
            return nil
        }
        func fail(_ why: String) -> ControlLink? {
            log("control: \(why)")
            close(s)
            return nil
        }
        _ = fcntl(s, F_SETFL, O_NONBLOCK)
        let rc = a.withSockaddr(port: port) { connect(s, $0, $1) }
        if rc != 0 && errno != EINPROGRESS {
            return fail("connect \(hostPort(ip, port)): \(errnoString())")
        }
        if rc != 0 {
            var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Int32(timeout * 1000))
            if ready <= 0 {
                return fail("connect \(hostPort(ip, port)) timed out")
            }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(s, SOL_SOCKET, SO_ERROR, &soErr, &len)
            if soErr != 0 {
                errno = soErr
                return fail("connect \(hostPort(ip, port)): \(errnoString())")
            }
        }
        _ = fcntl(s, F_SETFL, 0)
        log("control: connected to \(hostPort(ip, port)) via ifindex \(interfaceIndex)")
        return SocketLink(fd: s)
    }
}
