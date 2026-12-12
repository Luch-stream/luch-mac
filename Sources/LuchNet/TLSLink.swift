// TLS to a receiver (PROTOCOL.md 3, 3a) through Network.framework: this Mac's certificate as the client's, and the
// receiver's trusted for being the pinned one, not for a CA's signature (there is none on a LAN). The handshake still
// proves the receiver holds that certificate's key: the verify block replaces only the trust evaluation.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import Network
import Security

/// What a refused certificate says.
public let pinMismatch = "not the certificate this receiver was paired with"

public enum TLSError: Error, LocalizedError {
    /// The receiver showed another certificate than the pinned one.
    case pinMismatch
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .pinMismatch: return LuchNet.pinMismatch
        case let .failed(why): return why
        }
    }
}

/// `@unchecked Sendable`: `ended` is read and written under `lock`; the `NWConnection` is documented
/// as safe to use from several threads, and this link writes from one and reads from another.
final class TLSLink: ControlLink, @unchecked Sendable {
    private let conn: NWConnection
    private let lock = NSLock()
    private var ended = false

    /// Over a connection already started (tests accept one as a receiver would).
    init(_ conn: NWConnection) { self.conn = conn }

    static func connect(ip: String, port: UInt16, interfaceIndex: UInt32, identity: SecIdentity,
                        pinned: Fingerprint?, timeout: TimeInterval) throws -> (TLSLink, Fingerprint) {
        let won = try race([ReceiverAddress(address: ip, interfaceIndex: interfaceIndex)], port: port,
                           identity: identity, pinned: pinned, timeout: timeout)
        return (won.link, won.fp)
    }

    /// TLS to the first of `targets` that answers (PROTOCOL.md 2, the race of `raceConnect`): the first at once, each
    /// next when one failed or `stagger` after the last started; the first connection made is kept, the others
    /// cancelled, every failure logged. `timeout`: how long one address may take. Network.framework says a connection
    /// is ready once its TLS handshake is done and has no event for the TCP connection before it: here the quarter
    /// second runs to the handshake, so a receiver slower than that to shake hands gets the next address tried beside
    /// it, and whichever is ready first is kept.
    static func race(_ targets: [ReceiverAddress], port: UInt16, identity: SecIdentity, pinned: Fingerprint?,
                     timeout: TimeInterval, stagger: TimeInterval = AddressRace.stagger) throws
        -> (link: TLSLink, fp: Fingerprint, winner: Int) {
        guard !targets.isEmpty else { throw TLSError.failed("no address to connect to") }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw TLSError.failed("bad port \(port)") }
        guard let me = sec_identity_create(identity) else { throw TLSError.failed("no TLS identity") }
        let race = TLSRace(targets: targets, port: nwPort, me: me, pinned: pinned, timeout: timeout, stagger: stagger)
        let inTime = race.run()
        return try race.queue.sync {
            race.ended = true
            let won = race.winner.map { race.attempts[$0] }
            for a in race.attempts where a !== won {
                a.conn?.stateUpdateHandler = nil
                a.conn?.cancel()
                a.conn = nil
            }
            guard let w = race.winner, let a = won, let conn = a.conn, let fp = a.seen else {
                won?.conn?.cancel()
                if race.mismatch { throw TLSError.pinMismatch }
                let detail = targets.count == 1
                    ? race.failures.first?.why ?? (inTime ? "no certificate" : "timed out")
                    : race.failures.isEmpty ? "timed out"
                    : race.failures.map { "\(hostPort(targets[$0.at].address, port)): \($0.why)" }.joined(separator: "; ")
                let to = targets.count == 1 ? hostPort(targets[0].address, port) : "\(targets.count) addresses"
                throw TLSError.failed("TLS to \(to): \(detail)")
            }
            conn.stateUpdateHandler = nil
            a.conn = nil
            return (TLSLink(conn), fp, w)
        }
    }

    func write(_ data: Data) -> Bool {
        let sent = DispatchSemaphore(value: 0)
        let ok = Box(false)
        conn.send(content: data, completion: .contentProcessed { e in
            ok.value = e == nil
            sent.signal()
        })
        return sent.wait(timeout: .now() + 10) == .success && ok.value
    }

    func read() throws -> Data {
        lock.lock()
        let atEnd = ended
        lock.unlock()
        if atEnd { return Data() }
        let got = DispatchSemaphore(value: 0)
        let result = Box<Result<Data, Error>>(.success(Data()))
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            if let data, !data.isEmpty {
                result.value = .success(data)
            } else if let error {
                result.value = .failure(LinkError(error.localizedDescription))
            }
            if complete {
                self?.lock.lock()
                self?.ended = true
                self?.lock.unlock()
            }
            got.signal()
        }
        got.wait()
        return try result.value.get()
    }

    func shutdownWrite() {
        conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
    }

    func close() {
        lock.lock()
        ended = true
        lock.unlock()
        conn.cancel()
    }

    var localAddress: String {
        guard case let .hostPort(host, _)? = conn.currentPath?.localEndpoint else { return "" }
        switch host {
        case let .ipv4(a): return a.rawValue.map(String.init).joined(separator: ".")
        case let .ipv6(a): return HostAddress(Data(a.rawValue))?.bare ?? ""
        default: return ""
        }
    }
}

/// Network.framework's host for an address of either family, the zone of a link-local IPv6 one kept (its interface).
func nwHost(_ text: String) -> NWEndpoint.Host? {
    guard let a = HostAddress(text) else { return nil }
    if let v4 = a.ipv4, let x = IPv4Address(Data([UInt8(v4 >> 24), UInt8(v4 >> 16 & 255), UInt8(v4 >> 8 & 255), UInt8(v4 & 255)])) {
        return .ipv4(x)
    }
    // IPv6Address reads the zone from its text ("fe80::1%en0").
    return IPv6Address(a.description).map { .ipv6($0) }
}

/// Network.framework's handle of the interface with this index, if it has one.
func nwInterface(index: UInt32) -> NWInterface? {
    let monitor = NWPathMonitor()
    let first = DispatchSemaphore(value: 0)
    let found = Box<NWInterface?>(nil)
    monitor.pathUpdateHandler = { path in
        found.value = path.availableInterfaces.first { $0.index == Int(index) }
        first.signal()
    }
    monitor.start(queue: DispatchQueue(label: "luch.interfaces"))
    _ = first.wait(timeout: .now() + 1)
    monitor.cancel()
    return found.value
}

/// A value a callback on another queue fills in; read after its semaphore.
/// A handoff cell between a Network.framework callback and the thread waiting on it: every read
/// and write goes through `lock`, so sharing it across threads is safe.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

/// One TLS race's state. `@unchecked Sendable`: every field is read and written on `queue` alone (the connections'
/// handlers, the verify blocks and the timers run there; `TLSLink.race` reads it there once `run` is over).
private final class TLSRace: @unchecked Sendable {
    final class Attempt: @unchecked Sendable { // on `queue` alone, as the race
        var conn: NWConnection?
        var seen: Fingerprint?
        var over = false
    }

    let queue = DispatchQueue(label: "luch.tls")
    let targets: [ReceiverAddress]
    let port: NWEndpoint.Port
    let me: sec_identity_t
    let pinned: Fingerprint?
    let timeout: TimeInterval
    let stagger: TimeInterval
    var attempts: [Attempt] = []
    var failures: [(at: Int, why: String)] = []
    var winner: Int?
    var mismatch = false
    /// Given up (`run` timed out) or over: no timer starts or logs anything after it.
    var ended = false
    private let done = DispatchSemaphore(value: 0)

    init(targets: [ReceiverAddress], port: NWEndpoint.Port, me: sec_identity_t, pinned: Fingerprint?,
         timeout: TimeInterval, stagger: TimeInterval) {
        self.targets = targets
        self.port = port
        self.me = me
        self.pinned = pinned
        self.timeout = timeout
        self.stagger = stagger
    }

    /// Whether it ended in time (one won, or every address failed).
    func run() -> Bool {
        queue.async { self.startNext(after: -1) }
        return done.wait(timeout: .now() + Double(targets.count - 1) * stagger + timeout + 2) == .success
    }

    private func params(_ interfaceIndex: UInt32, _ attempt: Attempt) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_local_identity(sec, me)
        // Weak: the connection holds its parameters, which hold this block (no cycle through the attempt).
        sec_protocol_options_set_verify_block(sec, { [weak self, weak attempt, pinned] _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            guard let leaf = chain?.first else { return complete(false) }
            let fp = fingerprint([UInt8](SecCertificateCopyData(leaf) as Data))
            attempt?.seen = fp
            if let pinned, pinned != fp { self?.mismatch = true }
            complete(pinned == nil || pinned == fp)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = max(1, Int(timeout.rounded(.up)))
        let params = NWParameters(tls: tls, tcp: tcp)
        // Section 2: the interface the receiver was found on, never the default route (a VPN's). Apple's peer-to-peer
        // Wi-Fi is let in: a receiver found there (an iPhone, a Mac, no router between) is reached over it, by its
        // link-local address whose zone is awdl0.
        params.includePeerToPeer = true
        if interfaceIndex != 0, let i = nwInterface(index: interfaceIndex) { params.requiredInterface = i }
        return params
    }

    /// Over when one won or every address failed.
    private func check() {
        if winner != nil || (attempts.count == targets.count && attempts.allSatisfy(\.over)) { done.signal() }
    }

    private func failed(_ at: Int, _ why: String) {
        let a = attempts[at]
        guard !a.over, winner == nil, !ended else { return }
        a.over = true
        a.conn?.cancel()
        failures.append((at, why))
        log("tls: \(hostPort(targets[at].address, port.rawValue)) failed: \(why)")
        startNext(after: attempts.count - 1) // a failure starts the next at once
        check()
    }

    /// The next address, unless it started already or one won.
    private func startNext(after at: Int) {
        guard winner == nil, !ended, attempts.count == at + 1, attempts.count < targets.count else { return }
        let n = attempts.count
        let t = targets[n]
        let attempt = Attempt()
        attempts.append(attempt)
        guard let host = nwHost(t.address) else {
            failed(n, "not an IP address")
            return
        }
        let conn = NWConnection(host: host, port: port, using: params(t.interfaceIndex, attempt))
        attempt.conn = conn
        conn.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                guard winner == nil, !attempt.over else { return }
                attempt.over = true
                winner = n
                for other in attempts where other !== attempt && !other.over {
                    other.over = true
                    other.conn?.cancel() // the first connection made is kept
                }
                check()
            case let .failed(e), let .waiting(e):
                // Waiting is a refused or unreachable port: the next address is tried instead.
                failed(n, e.localizedDescription)
            default:
                break
            }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + stagger) { [self] in startNext(after: n) }
        queue.asyncAfter(deadline: .now() + timeout + 1) { [self] in failed(n, "timed out") }
    }
}
