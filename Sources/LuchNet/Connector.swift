// Opening a control channel to a receiver the way luchd's Connect does (PROTOCOL.md 3, 3a): TLS with this Mac's
// certificate to a receiver that offers it, its certificate pinned once paired; the plain port only for a receiver
// that offers no TLS and was never paired. A receiver not paired yet shows a code: the connection then waits here for
// the code typed on this Mac (pair), and whatever connected fails with "... asks for pairing ...".
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum ConnectError: Error, LocalizedError {
    case failed(String)
    /// The receiver or this Mac said no (luchd's AccessDenied).
    case refused(String)
    /// A code is on the TV (or will be, once allowed there): `pair` it, then connect again.
    case pairingNeeded(id: String, name: String, allowFirst: Bool)

    public var errorDescription: String? {
        switch self {
        case let .failed(why), let .refused(why):
            return why
        case let .pairingNeeded(id, name, allowFirst):
            return allowFirst
                ? "\(name) asks for pairing: allow it on the TV, then enter the code it shows (`luchctl pair \(id)`)"
                : "\(name) asks for pairing: enter the code it shows (`luchctl pair \(id)`)"
        }
    }
}

/// A control channel with the receiver's welcome.
public struct Connection: Sendable {
    public let channel: AsyncControlChannel
    public let welcome: Message
    /// The receiver at the address the connection was made to (of all it has, the first that answered): the media
    /// goes there.
    public let receiver: Receiver
    public var secure: Bool { channel.secure }
}

/// `@unchecked Sendable`: the instance outlives the tasks of one connection — the pairing one runs beside the
/// caller's. Its mutable state (`states`, `waiting`) is read and written under `lock`, and `onPairChanged`/`takeToken`
/// are set once before any connection is opened.
public final class Connector: @unchecked Sendable {
    /// The app's and the command line's; tests put in one with a directory of their own.
    /// `nonisolated(unsafe)`: set once at launch (or once by a test) before work starts; the
    /// instance's own state is under `lock`.
    nonisolated(unsafe) public static var shared = Connector()

    /// Where the pins live (tests use their own).
    let dir: URL
    let certificate: () throws -> SenderCertificate
    private let lock = NSLock()

    /// The state under `lock`, taken from an async function: `NSLock` itself must not be locked across a suspension.
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
    /// id -> where pairing stands: {"step": "allow"|"code"|"paired"|"failed", "name", "digits", "reason"}.
    /// `nonisolated(unsafe)`: every read and write is under `lock`.
    nonisolated(unsafe) private var states: [String: [String: Any]] = [:]
    /// Receivers waiting for their code, by id.
    nonisolated(unsafe) private var waiting: [String: CodeSlot] = [:]
    /// The connection each of those pairings holds, by id, so that the person here can end it.
    nonisolated(unsafe) private var pairingChannels: [String: AsyncControlChannel] = [:]

    /// Pairing with a receiver moved on (id, state as in `pairing`): "allow", "code", "paired" or "failed". Called on
    /// any thread; the app shows the code window from it, as GNOME does from luchd's PairChanged.
    public var onPairChanged: ((String, [String: Any]) -> Void)?
    /// The one-time pairing token a QR code or the TV's sound gave for a receiver id, used up by the hello that takes
    /// it (PROTOCOL.md 1e; the app's Finder keeps them).
    public var takeToken: ((String) -> String?)?

    init(dir: URL = supportDirectory(), certificate: @escaping () throws -> SenderCertificate = SenderCertificate.shared) {
        self.dir = dir
        self.certificate = certificate
    }

    /// Connects and says `hello` (built by the caller: v0, id, name, app, want); over TLS it becomes the v1 hello.
    /// `token`: the one-time pairing token from the receiver's QR code or sound (PROTOCOL.md 1e).
    /// `mayPair` false: a receiver that asks for pairing is left at once, nothing waits for its code (a problem
    /// report must not leave a code on a TV).
    public func open(_ r: Receiver, hello: HelloPayload, token: String? = nil, timeout: TimeInterval = 5,
                     mayPair: Bool = true) async throws -> Connection {
        let (pending, step) = withLock { (waiting[r.id] != nil, states[r.id]?["step"] as? String) }
        if pending { throw ConnectError.pairingNeeded(id: r.id, name: r.name, allowFirst: step == "allow") }

        let pinned = Pins.fingerprint(r.id, dir: dir)
        var me: SenderCertificate?
        if r.tlsPort > 0 {
            do {
                me = try certificate()
            } catch {
                log("tls: no certificate of this Mac (\(error.localizedDescription)): older receivers only")
            }
        }
        if me == nil && pinned != nil {
            // Paired once, so it spoke TLS: a receiver at its name that does not is not let pass.
            throw ConnectError.refused("\(r.name) was paired but now offers no encryption: refused (another device under "
                + "its name, or an older Luch on it). `luchctl forget \(r.id)` to use it unencrypted")
        }

        let ctl: AsyncControlChannel
        var theirs: Fingerprint?
        // Every address it has, raced (PROTOCOL.md 2): one that refuses (an IPv6 address the receiver does not
        // listen on) gives the next its turn at once.
        let tries = r.tries
        var reached = r
        if let me {
            do {
                let won: Int
                (ctl, theirs, won) = try await AsyncControlChannel.openTLS(tries, port: r.tlsPort, me: me,
                                                                          pinned: pinned, timeout: timeout)
                reached = r.at(tries[won])
            } catch TLSError.pinMismatch {
                throw ConnectError.refused("\(r.name): \(pinMismatch). If it was reset or Luch was reinstalled on it, "
                    + "`luchctl forget \(r.id)` and pair again")
            } catch {
                throw ConnectError.failed("\(r.name) (\(r.address)%\(r.interfaceName)): \(error.localizedDescription)")
            }
            let at = reached
            await ctl.onReports { [weak ctl, dir] msg in
                guard let ctl else { return }
                await Reports.take(msg, from: at, on: ctl, base: dir)
            }
        } else {
            guard let (plain, won) = await AsyncControlChannel.open(tries, port: r.port, timeout: timeout) else {
                throw ConnectError.failed("\(r.name) (\(tries.map { hostPort($0.address, r.port) }.joined(separator: ", "))): "
                    + "cannot connect")
            }
            ctl = plain
            reached = r.at(tries[won])
        }

        var h = hello
        if ctl.secure {
            h.v = 1
            // No pin yet: pair even if the receiver knows this Mac (it may have forgotten its key here).
            if pinned == nil { h.pair = true }
        }
        // A token is good for one hello only: on the plain port it stands for the Allow on the TV; over TLS the
        // receiver uses it up and still asks for its code.
        if let token = token ?? (mayPair ? takeToken?(r.id) : nil) { h.token = token }
        await ctl.send(.hello(h))
        guard let first = await ctl.waitFor(["welcome", "pair", "pair_refused"], timeout: timeout) else {
            await ctl.closeChannel("no welcome")
            let closed = await ctl.isClosed
            throw ConnectError.failed("\(r.name): \(closed ? "closed before welcome" : "no welcome")")
        }
        switch first {
        case .welcome where ctl.secure && pinned == nil:
            await ctl.bye()
            throw ConnectError.refused("\(r.name) let this computer in without pairing: not trusted, nothing sent")
        case .welcome:
            log("connected to \(r.name) (\(reached.address) via \(reached.interfaceName)\(ctl.secure ? ", TLS" : ", not encrypted"))")
            return Connection(channel: ctl, welcome: first, receiver: reached)
        case let .pair(pair) where !mayPair:
            await ctl.closeChannel("pairing not asked for")
            throw ConnectError.pairingNeeded(id: r.id, name: r.name, allowFirst: pair.step == "allow")
        case .pair:
            guard let me, let theirs else { throw ConnectError.failed("pairing asked for without TLS") }
            let slot = CodeSlot()
            let state = Self.state(first, name: r.name)
            withLock {
                waiting[r.id] = slot
                pairingChannels[r.id] = ctl
            }
            changed(r.id, state)
            Task { [self] in
                await pairing(r, ctl, first: first, me: me.fp, theirs: theirs, slot: slot)
            }
            throw ConnectError.pairingNeeded(id: r.id, name: r.name, allowFirst: state["step"] as? String == "allow")
        default:
            await ctl.closeChannel("refused")
            throw ConnectError.refused(Pairing.explain(Pairing.refused(first), tv: r.name))
        }
    }

    // MARK: - pairing

    /// Where pairing with a receiver stands: `step` "none", "allow" (waiting for the TV's allow), "code" (a code is on
    /// the TV: pair), "paired" or "failed" (with `reason` in words), and `name`, `digits`.
    public func pairing(_ id: String) -> [String: Any] {
        withLock { states[id] ?? ["step": "none"] }
    }

    /// The code shown on a receiver that asked for pairing, as typed: six digits, spaces allowed. Both sides then pin
    /// each other's certificate; returns the receiver's name. A wrong code ends this pairing: connect again for a new
    /// code.
    @discardableResult
    public func pair(_ id: String, code typed: String) async throws -> String {
        let code: [UInt8]
        do {
            code = try Pairing.cleanCode(typed)
        } catch Pairing.Failed.io(let why) {
            throw ConnectError.failed(why)
        }
        let (slot, step) = withLock { (waiting[id], states[id]?["step"] as? String) }
        guard let slot else { throw ConnectError.failed("no pairing with \(id) going on: connect to it first") }
        guard step == "code" else { throw ConnectError.failed("no code on the TV yet: allow the connection there first") }
        guard let result = await slot.enter(code, wait: 20) else {
            throw ConnectError.failed("the receiver did not finish pairing")
        }
        switch result {
        case let .success(name): return name
        case let .failure(why): throw ConnectError.refused(why.description)
        }
    }

    /// The person here gave up pairing with `id` (closed the code window): the receiver is told at once, so its code
    /// does not stay up on its screen until it times out. Nothing when no pairing with it is going on.
    public func cancelPairing(_ id: String) async {
        let (slot, ctl) = withLock { (waiting[id], pairingChannels[id]) }
        guard let slot else { return }
        await slot.cancel()
        await ctl?.bye()
    }

    /// The receivers this Mac is paired with: {id, name, fp, paired (unix time)}, by name.
    public func paired() -> [[String: Any]] {
        Pins.all(dir: dir).map { id, v in v.merging(["id": id]) { $1 } }
            .sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
    }

    public func isPaired(_ id: String) -> Bool { Pins.fingerprint(id, dir: dir) != nil }

    /// Forgets a receiver's pinned certificate: the next connection pairs again with a new code.
    public func forget(_ id: String) throws {
        let was: Bool
        do {
            was = try Pins.forget(id, dir: dir)
        } catch {
            throw ConnectError.failed(error.localizedDescription)
        }
        if !was { throw ConnectError.failed("not paired with \(id)") }
    }

    /// A receiver asking for pairing: waits for its allow (when it asks that first) and for the code typed here,
    /// runs the code check and pins its certificate. Gives up after two minutes. The channel is closed after: the
    /// command that found the receiver asking connects again, now paired.
    private func pairing(_ r: Receiver, _ ctl: AsyncControlChannel, first: Message, me: Fingerprint,
                         theirs: Fingerprint, slot: CodeSlot) async {
        let name = r.name
        let result = await pairingSteps(r, ctl, msg: first, me: me, theirs: theirs, slot: slot, name: name,
                                        deadline: Date().addingTimeInterval(130))
        withLock {
            waiting[r.id] = nil
            pairingChannels[r.id] = nil
        }
        switch result {
        case let .success(name):
            do {
                try Pins.pin(r.id, fp: theirs, name: name, dir: dir)
            } catch {
                log("pairing: cannot keep the pairing with \(name): \(error.localizedDescription)")
            }
            log("paired with \(name)")
            await ctl.bye()
            changed(r.id, ["step": "paired", "name": name])
        case let .failure(why):
            log("pairing with \(name): \(why)")
            await ctl.closeChannel("pairing ended")
            changed(r.id, ["step": "failed", "name": name, "reason": why.description])
        }
        await slot.finish(result)
    }

    /// The rounds of one pairing; ends with the receiver's name or why it did not.
    private func pairingSteps(_ r: Receiver, _ ctl: AsyncControlChannel, msg first: Message, me: Fingerprint,
                              theirs: Fingerprint, slot: CodeSlot, name: String,
                              deadline: Date) async -> Result<String, PairFailure> {
        var msg = first
        while true {
            guard case let .pair(pair) = msg else {
                return .failure(PairFailure(msg.type == "pair_refused"
                    ? Pairing.explain(Pairing.refused(msg), tv: name)
                    : "\(name): unexpected \(msg.type)"))
            }
            changed(r.id, Self.state(msg, name: name))
            if pair.step == "allow" {
                // The TV asks its person first; its next word is the code step or a refusal.
                guard let next = await ctl.waitFor(["pair", "pair_refused"],
                                                   timeout: deadline.timeIntervalSinceNow) else {
                    let closed = await ctl.isClosed
                    return .failure(PairFailure(closed ? "\(name) closed the connection"
                                                       : "nobody answered on \(name) in time"))
                }
                msg = next
                continue
            }
            // The code is on the TV: wait for it from here, or for the TV to give up.
            var code: [UInt8]?
            while code == nil {
                if case let .pairRefused(refusal)? = await ctl.waitFor("pair_refused", timeout: 0.2) {
                    return .failure(PairFailure(Pairing.explain(.refused(refusal.reason ?? "refused",
                                                                     refusal.retry_s ?? 0), tv: name)))
                }
                if await slot.isCancelled {
                    await ctl.closeChannel("pairing cancelled")
                    return .failure(PairFailure("pairing with \(name) cancelled"))
                }
                if await ctl.isClosed {
                    return .failure(PairFailure(Pairing.explain(.refused("refused", 0), tv: name)))
                }
                if Date() > deadline {
                    await ctl.bye()
                    return .failure(PairFailure("no code was entered for \(name) in time"))
                }
                code = await slot.code
            }
            do {
                try await Pairing.codeCheck(ctl, code: code!, me: me, receiver: theirs)
            } catch let f as Pairing.Failed {
                return .failure(PairFailure(Pairing.explain(f, tv: name)))
            } catch {
                return .failure(PairFailure(error.localizedDescription))
            }
            guard await ctl.waitFor("welcome", timeout: 5) != nil else {
                return .failure(PairFailure("\(name) paired but sent no welcome"))
            }
            return .success(name)
        }
    }

    private func changed(_ id: String, _ state: [String: Any]) {
        withLock { states[id] = state }
        onPairChanged?(id, state)
    }

    /// What `pairing` says about a receiver's `pair` message.
    static func state(_ msg: Message, name: String) -> [String: Any] {
        let pair = { if case let .pair(p) = msg { return p } else { return PairPayload() } }()
        return ["step": pair.step ?? "", "digits": pair.digits ?? Pairing.digits, "name": name]
    }
}

struct PairFailure: Error, CustomStringConvertible, Sendable {
    let description: String
    init(_ why: String) { description = why }
}

/// Where the code typed here meets the connection waiting for it, and the outcome goes back. An actor: the pairing
/// task waits on it with `await`, the code comes in from wherever the person typed it.
actor CodeSlot {
    private var typed: [UInt8]?
    private var result: Result<String, PairFailure>?
    private(set) var isCancelled = false

    var code: [UInt8]? { typed }

    /// The person here gave up: no code is coming.
    func cancel() {
        isCancelled = true
    }

    /// Hands the code over and waits for the outcome; nil when none came in time.
    func enter(_ code: [UInt8], wait: TimeInterval) async -> Result<String, PairFailure>? {
        if typed == nil { typed = code }
        let until = Date().addingTimeInterval(wait)
        while result == nil, Date() < until {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return result
    }

    func finish(_ r: Result<String, PairFailure>) {
        result = r
    }
}
