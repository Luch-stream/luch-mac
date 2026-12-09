// The Mac's ask port (PROTOCOL.md 4n): a TLS port, said as `ask=<port>` with `asks=report` (1a: it takes only
// report_started, so a TV lists this Mac for no screen request) in its `_luchsrc._tcp`, where a paired TV
// says something to this Mac. Both sides show the certificate they paired with; the TV's must be the one pinned under
// the id its line names. Taken: `report_started` (6d: the TV's person is making a problem report there; answered
// with nothing, the app offers to add to it). A `screen_request` (4n) is answered `no`: this Mac does not show its
// screen on a TV's request yet (an older TV that does not read `asks` may still ask). Any other first line is
// `error unknown`.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import Network
import Security

/// When a TV's report_started is taken (6d, luch-parity spec/report_started.json): only from the TV whose
/// certificate is pinned under its id, once per report id, at most 5 per TV in 10 minutes. What is not taken leaves
/// nothing behind. `@unchecked Sendable`: its state is touched under `lock`.
public final class ReportStartedGate: @unchecked Sendable {
    public static let perTV = 5
    public static let window: TimeInterval = 600

    /// `earlier`: how many seconds ago this TV's earlier ones were taken.
    public static func decide(paired: Bool, seen: Bool, earlier: [TimeInterval]) -> Bool {
        paired && !seen && earlier.filter { $0 < window }.count < perTV
    }

    private let lock = NSLock()
    private var seen: Set<String> = []
    private var taken: [String: [Date]] = [:]

    public init() {}

    /// Whether to tell the person; a yes is kept.
    public func take(tv: String, report: String, paired: Bool, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let earlier = (taken[tv] ?? []).map { now.timeIntervalSince($0) }.filter { $0 < Self.window }
        guard Self.decide(paired: paired, seen: seen.contains(report), earlier: earlier) else { return false }
        seen.insert(report)
        taken[tv] = (taken[tv] ?? []).filter { now.timeIntervalSince($0) < Self.window } + [now]
        return true
    }
}

/// `@unchecked Sendable`: the listener's callbacks run on `queue`; the counts are touched under `lock`.
public final class AskPort: @unchecked Sendable {
    /// luchd's port, else any free one.
    public static let defaultPort: UInt16 = 47804
    /// At most at once, and from one address (4n, 4).
    static let maxConnections = 16
    static let maxPerAddress = 4
    /// For the handshake and the line together.
    static let deadline: TimeInterval = 5
    static let maxLine = 64 * 1024

    /// A TV's report started (6d), as it said it; its certificate was the one pinned under `id`.
    public struct ReportStarted: Sendable, Equatable {
        public let id: String
        public let name: String
        public let report: String
        public let app: String
    }

    /// On a queue of its own.
    public var onReportStarted: (@Sendable (ReportStarted) -> Void)?
    public private(set) var port: UInt16 = 0

    private let listener: NWListener
    private let pins: URL
    private let gate: ReportStartedGate
    private let queue = DispatchQueue(label: "luch.ask")
    private let lock = NSLock()
    private var open: [String: Int] = [:]

    /// Listens on every interface at `preferred` (0: any free port), else at any free one.
    public init(identity: SecIdentity, pins: URL = supportDirectory(), preferred: UInt16 = AskPort.defaultPort,
                gate: ReportStartedGate = ReportStartedGate()) throws {
        self.pins = pins
        self.gate = gate
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        guard let me = sec_identity_create(identity) else { throw TLSError.failed("no TLS identity") }
        sec_protocol_options_set_local_identity(sec, me)
        sec_protocol_options_set_peer_authentication_required(sec, true)
        // Any one certificate gets through the handshake; whether it is a TV pinned here is its fingerprint's matter.
        sec_protocol_options_set_verify_block(sec, { _, _, complete in complete(true) }, queue)
        let params = NWParameters(tls: tls)
        // The handler is set before the listener starts; it reaches this port once it is made.
        let owner = Weak()
        let handler: @Sendable (NWConnection) -> Void = { conn in
            guard let me = owner.port else { return conn.cancel() }
            me.accept(conn)
        }
        if preferred != 0, let p = NWEndpoint.Port(rawValue: preferred), let l = try? NWListener(using: params, on: p),
           Self.start(l, queue, handler) {
            listener = l
        } else {
            listener = try NWListener(using: params, on: .any)
            guard Self.start(listener, queue, handler) else { throw TLSError.failed("the ask port did not open") }
        }
        port = listener.port?.rawValue ?? 0
        owner.port = self
        log("ask: listening on \(port)")
    }

    deinit { listener.cancel() }

    public func stop() { listener.cancel() }

    private final class Weak: @unchecked Sendable {
        private let lock = NSLock()
        private weak var p: AskPort?
        var port: AskPort? {
            get { lock.lock(); defer { lock.unlock() }; return p }
            set { lock.lock(); p = newValue; lock.unlock() }
        }
    }

    private static func start(_ l: NWListener, _ queue: DispatchQueue,
                              _ handler: @escaping @Sendable (NWConnection) -> Void) -> Bool {
        let ready = DispatchSemaphore(value: 0)
        let ok = Box(false)
        l.stateUpdateHandler = { state in
            switch state {
            case .ready: ok.value = true; ready.signal()
            case .failed, .cancelled: ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = handler
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        if !ok.value { l.cancel() }
        return ok.value
    }

    private func address(_ conn: NWConnection) -> String {
        if case let .hostPort(host, _) = conn.endpoint { return "\(host)" }
        return "?"
    }

    private func accept(_ conn: NWConnection) {
        let from = address(conn)
        lock.lock()
        let total = open.values.reduce(0, +)
        let room = total < Self.maxConnections && open[from, default: 0] < Self.maxPerAddress
        if room { open[from, default: 0] += 1 }
        lock.unlock()
        guard room else { return conn.cancel() }
        let ended = Box(false)
        let end: @Sendable () -> Void = { [weak self] in
            guard !ended.value else { return }
            ended.value = true
            conn.cancel()
            guard let self else { return }
            lock.lock()
            open[from, default: 1] -= 1
            if open[from] == 0 { open[from] = nil }
            lock.unlock()
        }
        queue.asyncAfter(deadline: .now() + Self.deadline) { end() }
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard let self, let peer = Self.peerFingerprint(conn) else { return end() }
                readLine(conn, Data()) { line in
                    guard let line else { return end() }
                    self.handle(line, peer: peer, conn: conn, end: end)
                }
            case .failed, .cancelled:
                end()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func readLine(_ conn: NWConnection, _ got: Data, then: @escaping @Sendable (Data?) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            var all = got
            if let data { all.append(data) }
            if let nl = all.firstIndex(of: 0x0A) { return then(all[all.startIndex..<nl]) }
            guard let self, error == nil, !complete, all.count < Self.maxLine else { return then(nil) }
            readLine(conn, all, then: then)
        }
    }

    private func handle(_ line: Data, peer: Fingerprint, conn: NWConnection, end: @escaping @Sendable () -> Void) {
        guard let m = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let t = m["t"] as? String else {
            return end()
        }
        let id = m["id"] as? String ?? ""
        let pinned = !id.isEmpty && Pins.fingerprint(id, dir: pins) == peer
        switch t {
        case "report_started":
            // Nothing is answered either way; what is not taken is not kept.
            defer { end() }
            guard let report = m["report"] as? String, Self.isReportID(report), let name = m["name"] as? String,
                  !name.isEmpty else { return }
            guard gate.take(tv: id, report: report, paired: pinned) else {
                return log("ask: report_started from \(id) not taken (\(pinned ? "seen or too many" : "not paired"))")
            }
            log("ask: \(id) started report \(report.prefix(8))")
            onReportStarted?(ReportStarted(id: id, name: name, report: report, app: m["app"] as? String ?? ""))
        case "screen_request":
            // 4n: a certificate not pinned under the request's id is not_paired, shown nothing and kept nothing.
            let answer: [String: Any] = pinned
                ? ["t": "screen_answer", "answer": "no", "reason": "unavailable",
                   "detail": "Luch for Mac does not show its screen on a TV's request yet"]
                : ["t": "screen_answer", "answer": "no", "reason": "not_paired"]
            send(answer, conn, then: end)
        default:
            send(["t": "error", "code": "unknown", "for": t], conn, then: end)
        }
    }

    private func send(_ m: [String: Any], _ conn: NWConnection, then: @escaping @Sendable () -> Void) {
        var d = (try? JSONSerialization.data(withJSONObject: m, options: [.sortedKeys])) ?? Data()
        d.append(0x0A)
        conn.send(content: d, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            then()
        })
    }

    static func isReportID(_ s: String) -> Bool {
        s.utf8.count == 32 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func peerFingerprint(_ conn: NWConnection) -> Fingerprint? {
        guard let meta = conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        let der = Box<[UInt8]?>(nil)
        sec_protocol_metadata_access_peer_certificate_chain(meta.securityProtocolMetadata) { c in
            if der.value == nil {
                der.value = [UInt8](SecCertificateCopyData(sec_certificate_copy_ref(c).takeRetainedValue()) as Data)
            }
        }
        return der.value.map(fingerprint)
    }
}
