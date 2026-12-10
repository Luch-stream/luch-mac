// The Mac's ask port (PROTOCOL.md 4n): a TLS port, said as `ask=<port>` in its `_luchsrc._tcp`, where a paired TV
// says something to this Mac. Both sides show the certificate they paired with; the TV's must be the one pinned under
// the id its line names. Taken: `report_started` (6d: the TV's person is making a problem report there; answered
// with nothing, the app offers to add to it) and `screen_request` (4n: the TV asks for this Mac's screen; answered by
// ScreenAsk's rule, the person asked through the `ScreenHost` when the rule says so, a yes started by it). Without a
// screen host a request is `no`, `unavailable`, and the TXT says `asks=report`. Any other first line is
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

/// When a failed ask port is opened again: 30 s after its first failure, then twice as long each time, then every
/// half hour once it failed five times in a row. A port that was up for 10 minutes before it failed starts the count
/// again (the network changed under it); one that opens and fails at once keeps counting, so it is not reopened every
/// 30 s forever, nor given up for good.
public struct AskPortRetry: Sendable, Equatable {
    public static let maxTries = 5
    public static let firstDelay: TimeInterval = 30
    public static let laterDelay: TimeInterval = 1800
    public static let stableSeconds: TimeInterval = 600

    /// Failures in a row.
    public private(set) var failures = 0

    public init() {}

    /// The port failed to open (`upFor` nil) or failed after `upFor` seconds up: the wait before the next try.
    public mutating func failed(upFor: TimeInterval?) -> TimeInterval {
        if let upFor, upFor >= Self.stableSeconds { failures = 0 }
        failures += 1
        guard failures <= Self.maxTries else { return Self.laterDelay }
        return Self.firstDelay * Double(1 << (failures - 1))
    }
}

/// What the ask port needs from the app for a TV's request for the screen (PROTOCOL.md 4n). Called on the port's queue.
public protocol ScreenHost: AnyObject, Sendable {
    /// This Mac already shows its screen on the TV `tv` (its receiver id).
    func showing(_ tv: String) -> Bool
    /// Asks the person whether `name` may show this screen (`always`: with Allow always). `answer` is called once, from
    /// any thread; the closure returned takes the question away (the TV went, or nobody answered in time) and is
    /// called at most once, never after `answer`.
    func ask(tv: String, name: String, always: Bool,
             answer: @escaping @Sendable (ScreenAsk.Person) -> Void) -> @Sendable () -> Void
    /// Starts showing this screen on the TV, as Mirror does, and says so while it shows.
    func start(tv: String, name: String)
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

    public let port: UInt16

    private let listener: NWListener
    private let pins: URL
    private let gate: ReportStartedGate
    /// On the port's queue.
    private let onReportStarted: @Sendable (ReportStarted) -> Void
    /// A TV's request for the screen (4n); nil: answered `unavailable`.
    private let screen: ScreenHost?
    /// This Mac's name, in the words a TV shows with a refusal.
    private let me: String
    /// How long the person is asked.
    private let askFor: TimeInterval
    /// Every TV's questions and Denies, and whether a question is up (one at a time for all TVs; under `lock`).
    private let history = ScreenAskHistory()
    private var asking = false
    private let onFailed: @Sendable () -> Void
    /// The log (a test reads it).
    private let say: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "luch.ask")
    private let lock = NSLock()
    private var open: [String: Int] = [:]
    private let failedBox = Box(false)
    /// The listener failed (then onFailed was or will be called): a port that failed is not announced.
    public var failed: Bool { failedBox.value }
    /// When the last "not paired" line was logged: one a minute at most.
    private var strangerLogged: Date?

    /// Listens on every IPv4 interface at `preferred` (0: any free port), else at any free one. Blocks up to a few
    /// seconds: not for the main thread. `onFailed`: the listener failed after it was up (the port is gone).
    public init(identity: SecIdentity, pins: URL = supportDirectory(), preferred: UInt16 = AskPort.defaultPort,
                gate: ReportStartedGate = ReportStartedGate(),
                screen: ScreenHost? = nil, me: String = "this Mac", askFor: TimeInterval = ScreenAsk.askSeconds,
                onReportStarted: @escaping @Sendable (ReportStarted) -> Void,
                onFailed: @escaping @Sendable () -> Void = {},
                say: @escaping @Sendable (String) -> Void = { log($0) }) throws {
        self.pins = pins
        self.gate = gate
        self.screen = screen
        self.me = me
        self.askFor = askFor
        self.onReportStarted = onReportStarted
        self.onFailed = onFailed
        self.say = say
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        guard let me = sec_identity_create(identity) else { throw TLSError.failed("no TLS identity") }
        sec_protocol_options_set_local_identity(sec, me)
        sec_protocol_options_set_peer_authentication_required(sec, true)
        // Any one certificate gets through the handshake; whether it is a TV pinned here is its fingerprint's matter.
        sec_protocol_options_set_verify_block(sec, { _, _, complete in complete(true) }, queue)
        let params = NWParameters(tls: tls)
        // Section 4n: the sender listens on all of its interfaces, IPv4 and IPv6, and on Apple's peer-to-peer Wi-Fi
        // (a TV that found this Mac there asks there).
        params.includePeerToPeer = true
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
        // After it was up: a failure (the interface gone, the port taken away) is told once.
        let failed = self.failedBox
        // `say` and `onFailed` are held here, not reached through the port: a port let go meanwhile (its opener saw it
        // failed and stopped it) still tells its failure, so it is opened again.
        let onState: @Sendable (NWListener.State) -> Void = { [say, onFailed] state in
            guard case let .failed(e) = state, !failed.value else { return }
            failed.value = true
            say("ask: the port failed: \(e)")
            owner.port?.listener.cancel()
            onFailed()
        }
        listener.stateUpdateHandler = onState
        // A failure between ready and this handler went to start's handler: look at the state once more.
        let l = listener
        queue.async { onState(l.state) }
        say("ask: listening on \(port)")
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
        // Counted by peer: an IPv6 one by its /64, which it changes addresses in.
        if case let .hostPort(host, _) = conn.endpoint {
            let text = "\(host)"
            return HostAddress(text)?.peerKey ?? text
        }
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
        // The handshake and the request within the deadline; a question then waits for the person on its own clock.
        let inTime = Box(false)
        queue.asyncAfter(deadline: .now() + Self.deadline) { if !inTime.value { end() } }
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard let self, let peer = Self.peerFingerprint(conn) else { return end() }
                readLine(conn, Data()) { line in
                    guard let line, !ended.value else { return end() }
                    inTime.value = true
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

    /// Nothing the peer said goes into the log until its certificate is the one pinned under its id; then its id as
    /// one short line. A stranger gets one fixed line with its address, a minute apart at most.
    private func stranger(_ from: String) {
        lock.lock()
        let now = Date()
        let quiet = strangerLogged.map { now.timeIntervalSince($0) < 60 } ?? false
        if !quiet { strangerLogged = now }
        lock.unlock()
        if !quiet { say("ask: a line from \(from) not taken: not paired here") }
    }

    /// One line of at most 64 characters, no control or format characters: a pinned TV's id in the log.
    static func logged(_ s: String) -> String { String(cleanName(s).prefix(64)) }

    /// A name to show: no control or format characters (Cc, Cf: bidi overrides, zero-width), whitespace runs as one
    /// space, at most 200 characters.
    public static func cleanName(_ s: String) -> String {
        let kept = String(String.UnicodeScalarView(s.unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
                || $0 == "\n" || $0 == "\t"
        }))
        return String(kept.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(200))
    }

    /// report_started as the schema has it (ReportStartedPayload, protocol/schema/report_started.json): its fields
    /// and no other, an id of 1 to 64 characters, a name of 1 to 200, a report id.
    static func reportStarted(_ line: Data) -> ReportStartedPayload? {
        // app, when there, is a string: the decoder reads any other kind as absent.
        if let m = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let app = m["app"],
           !(app is String) { return nil }
        // The schema's lengths count code points.
        guard case let .reportStarted(p)? = try? JSONDecoder().decode(Message.self, from: line), p.extra.isEmpty,
              let id = p.id, (1...64).contains(id.unicodeScalars.count), let name = p.name,
              (1...200).contains(name.unicodeScalars.count),
              let report = p.report, isReportID(report) else { return nil }
        return p
    }

    private func handle(_ line: Data, peer: Fingerprint, conn: NWConnection, end: @escaping @Sendable () -> Void) {
        guard let m = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let t = m["t"] as? String else {
            return end()
        }
        let id = m["id"] as? String ?? ""
        let pinned = !id.isEmpty && id.count <= 64 && Pins.fingerprint(id, dir: pins) == peer
        if !pinned { stranger(address(conn)) }
        switch t {
        case "report_started":
            // Nothing is answered either way; what is not taken is not kept.
            defer { end() }
            guard pinned else { return }
            guard let p = Self.reportStarted(line), let report = p.report else {
                return say("ask: \(Self.logged(id)) sent a report_started that is not the schema's")
            }
            guard gate.take(tv: id, report: report, paired: true) else {
                return say("ask: \(Self.logged(id)): report \(report.prefix(8)) seen, or too many in 10 minutes")
            }
            say("ask: \(Self.logged(id)) started report \(report.prefix(8))")
            // The name it was paired under, else the one it says, cleaned.
            let pinnedName = (Pins.all(dir: pins)[id]?["name"] as? String).map(Self.cleanName) ?? ""
            let said = Self.cleanName(p.name ?? "")
            let shown = !pinnedName.isEmpty ? pinnedName : !said.isEmpty ? said : "TV"
            onReportStarted(ReportStarted(id: id, name: shown,
                                          report: report, app: p.app ?? ""))
        case "screen_request":
            screenRequest(line, id: id, pinned: pinned, peer: peer, conn: conn, end: end)
        default:
            send(["t": "error", "code": "unknown", "for": t], conn, then: end)
        }
    }

    /// Wall-clock seconds: the limits' windows go on while the Mac sleeps.
    private func now() -> Int { Int(Date().timeIntervalSince1970) }

    /// A TV's screen_request (4n): answered by ScreenAsk's rule; a question goes to the person through the host and
    /// waits for them, the TV going or the minute, whichever comes first.
    private func screenRequest(_ line: Data, id: String, pinned: Bool, peer: Fingerprint, conn: NWConnection,
                               end: @escaping @Sendable () -> Void) {
        guard let screen else {
            // This Mac takes no requests for its screen; a stranger still learns only that it is not paired.
            let answer: [String: Any] = pinned
                ? ["t": "screen_answer", "answer": "no", "reason": "unavailable",
                   "detail": "Luch for Mac does not show its screen on a TV's request here"]
                : ["t": "screen_answer", "answer": "no", "reason": "not_paired"]
            return send(answer, conn, then: end)
        }
        // A certificate not pinned under the request's id: not_paired, nobody asked, nothing kept.
        guard pinned else {
            return send(ScreenAsk.answerLine(.no(reason: "not_paired", retryS: nil), detail: nil), conn, then: end)
        }
        let said = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
        let pinnedName = (Pins.all(dir: pins)[id]?["name"] as? String).map(Self.cleanName) ?? ""
        let saidName = Self.cleanName(said?["name"] as? String ?? "")
        let name = !pinnedName.isEmpty ? pinnedName : !saidName.isEmpty ? saidName : "TV"
        let (setting, always) = ScreenAskSettings.get(id, dir: pins)
        let showing = screen.showing(id)
        let key = hex(peer)
        lock.lock()
        let (asked, denied) = history.ages(key, now: now())
        let decision = ScreenAsk.decide(ScreenAsk.Facts(paired: true, setting: setting, always: always,
                                                        showing: showing, askingOther: asking, asked: asked,
                                                        denied: denied))
        if case .ask = decision {
            asking = true
            history.asked(key, now: now())
        }
        lock.unlock()
        say("ask: \(Self.logged(id)) asks for this screen: \(Self.said(decision))")
        guard case let .ask(offer) = decision else {
            return send(ScreenAsk.answerLine(decision, detail: detail(decision, tv: name)), conn) { [weak self] in
                end()
                if decision == .yes(remembered: true) { self?.screen?.start(tv: id, name: name) }
            }
        }
        // One end for the question, whichever comes first: the person, the TV going, the minute.
        let settled = Box(false)
        let takeAway = Box<(@Sendable () -> Void)?>(nil)
        let release: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            lock.lock()
            asking = false
            lock.unlock()
        }
        let finish: @Sendable (ScreenAsk.Person?) -> Void = { [weak self] person in
            guard let self, !settled.value else { return }
            settled.value = true
            release()
            guard let person else {
                // Withdrawn: the question goes away, nothing is answered.
                takeAway.value?()
                say("ask: \(Self.logged(id)) withdrew its request")
                return end()
            }
            if person == .timeout { takeAway.value?() }
            // Paired again with another key, or forgotten, while the question was up: what was answered was asked
            // for a pairing that is gone; nothing is kept or shown.
            guard Pins.fingerprint(id, dir: pins) == peer else {
                say("ask: \(Self.logged(id)) is no longer paired as it asked")
                return send(ScreenAsk.answerLine(.no(reason: "not_paired", retryS: nil), detail: nil), conn,
                            then: end)
            }
            let after = ScreenAsk.answered(setting: setting, always: always, person: person)
            if after.always != always || after.setting != setting {
                try? ScreenAskSettings.set(id, after.setting, always: after.always, dir: pins)
            }
            if after.strike { history.denied(key, now: now()) }
            say("ask: \(Self.logged(id)): \(person.rawValue)")
            send(ScreenAsk.answerLine(after.decision, detail: detail(after.decision, tv: name)), conn) { [weak self] in
                end()
                if case .yes = after.decision { self?.screen?.start(tv: id, name: name) }
            }
        }
        // The minute runs from the request, whatever becomes of the line.
        queue.asyncAfter(deadline: .now() + askFor) { finish(.timeout) }
        send(ScreenAsk.answerLine(decision, detail: nil), conn, final: false) { [weak self] in
            guard let self else { return }
            queue.async {
                guard !settled.value else { return }
                takeAway.value = screen.ask(tv: id, name: name, always: offer) { [weak self] person in
                    self?.queue.async { finish(person) }
                }
            }
            // The TV saying anything more, or going, withdraws the request.
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, _, _ in
                self?.queue.async { finish(nil) }
            }
        }
    }

    static func said(_ d: ScreenAsk.Decision) -> String {
        switch d {
        case .yes: return "yes"
        case let .no(reason, _): return "no (\(reason))"
        case .ask: return "asking"
        }
    }

    /// Words for the TV's person with a refusal.
    private func detail(_ d: ScreenAsk.Decision, tv: String) -> String? {
        guard case let .no(reason, _) = d else { return nil }
        switch reason {
        case "not_paired": return "\(tv) is not paired with \(me): show something on it from \(me) once, then ask again"
        case "never": return "\(me) is set to never show its screen on \(tv)"
        case "denied": return "Denied on \(me)"
        case "busy": return "\(me) is answering another request"
        case "timeout": return "Nobody answered on \(me)"
        case "dismissed": return "The question was closed on \(me)"
        default: return nil
        }
    }

    private func send(_ m: [String: Any], _ conn: NWConnection, final: Bool = true,
                      then: @escaping @Sendable () -> Void) {
        var d = (try? JSONSerialization.data(withJSONObject: m, options: [.sortedKeys])) ?? Data()
        d.append(0x0A)
        conn.send(content: d, contentContext: final ? .finalMessage : .defaultMessage, isComplete: true,
                  completion: .contentProcessed { _ in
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
