// The receiver's input on this Mac (PROTOCOL.md 4i, luch-linux docs/input.md): the person's permission, the datagrams
// on the video flow, and the injection. Nothing is injected before a grant.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import LuchNet
import LuchProto

public enum InputAnswer: String {
    case once, always, no
}

/// One session's permission, as luchd's `Input`: asked once, the answer holds for the session.
public struct InputGate {
    public enum Step: Equatable {
        /// Answer the receiver at once with this.
        case reply(InputAnswer)
        /// Ask the person, then call `answer`.
        case ask
        /// A question is already on the screen.
        case wait
    }

    public let canInject: Bool
    public private(set) var answered: InputAnswer?
    public private(set) var granted = false
    private var asking = false

    public init(canInject: Bool) { self.canInject = canInject }

    /// At the start of a session: a receiver the person said "always" to is granted without a request.
    public mutating func remembered(always: Bool) -> InputAnswer? {
        always && canInject ? answer(.always) : nil
    }

    /// The receiver asks for control: the answer given before, a no if nothing can be injected, or a question.
    public mutating func request() -> Step {
        if !canInject { answered = .no }
        if let a = answered { return .reply(a) }
        if asking { return .wait }
        asking = true
        return .ask
    }

    /// The person answered: the gate opens (or stays shut).
    @discardableResult
    public mutating func answer(_ a: InputAnswer) -> InputAnswer {
        asking = false
        answered = a
        granted = a != .no && canInject
        return a
    }

    /// The `input` message for an answer. `sealed`: the receiver sends sealed input (input-v1 A); asked only when its
    /// welcome says `input_sealed` and the session has a media key.
    public static func message(_ a: InputAnswer, token: UInt64, area: (Int, Int), sealed: Bool = false) -> Message {
        guard a != .no else { return .input(InputPayload(grant: "no")) }
        return .input(InputPayload(accept: InputInjector.accepts, area: [Double(area.0), Double(area.1)],
                                   grant: a.rawValue, sealed: sealed ? true : nil,
                                   token: String(format: "%016llx", token)))
    }
}

/// The datagrams of one picture's flow: read off the video socket on a thread of their own, tracked, injected.
public final class InputLink {
    public let token: UInt64
    /// The session's media key when sealed input was asked for: version-0 datagrams are then dropped (no downgrade).
    public let seal: MediaSeal?
    private let socket: UdpSender
    private let injector: InputInjector
    private let lock = NSLock()
    private var isGranted = false
    private var stopped = false

    public init(socket: UdpSender, injector: InputInjector,
                token: UInt64 = UInt64.random(in: 1...UInt64.max), seal: MediaSeal? = nil) {
        self.seal = seal
        self.socket = socket
        self.injector = injector
        self.token = token
    }

    public var granted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isGranted }
        set { lock.lock(); isGranted = newValue; lock.unlock() }
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    public func start() {
        let t = Thread { [self] in run() }
        t.name = "luch.input"
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// The thread ends within 100 ms and lets everything go.
    public func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    /// One datagram off the picture's flow, as the input thread takes it: another kind on this flow, another token or
    /// one before the grant is dropped (no events); the rest is parsed (only sealed and opening when `seal`: one in the
    /// clear then throws) and tracked into the events to inject. luch-parity's driver runs spec/input.json through it.
    public static func take(_ pkt: [UInt8], token: UInt64, granted: Bool, seal: MediaSeal?,
                            tracker: inout InputTracker, now: TimeInterval) throws -> [InputEvent] {
        guard pkt.first == InputWire.kind, InputWire.token(of: pkt) == token, granted else { return [] }
        return tracker.apply(try InputWire.parse(pkt, seal: seal), now: now)
    }

    private func run() {
        var tracker = InputTracker(token: token)
        var buf = [UInt8](repeating: 0, count: 2048)
        var lastTick = 0.0
        let now = { ProcessInfo.processInfo.systemUptime }
        while !isStopped {
            let n = socket.receive(into: &buf, timeoutMs: 100)
            if n < 0 { break }
            if n > 0 {
                do {
                    try Self.take(Array(buf[0..<n]), token: token, granted: granted, seal: seal, tracker: &tracker,
                                  now: now()).forEach(injector.inject)
                } catch {
                    log("input: dropped a datagram (\(error))")
                }
            }
            if now() - lastTick >= 0.1 {
                lastTick = now()
                // Taken back with something held: let it go.
                (granted ? tracker.watchdog(now: lastTick) : tracker.releaseAll()).forEach(injector.inject)
            }
        }
        tracker.releaseAll().forEach(injector.inject)
    }
}

/// Why the receiver cannot control this Mac though the person allowed it: the receiver's request is answered no and
/// the person is told why and what to do, instead of the TV's keys and mouse silently doing nothing (as luchd's
/// `Cannot`).
public enum InputCannot: Equatable, Sendable {
    /// macOS does not let Luch post events: Luch is off (or missing) in Privacy & Security › Accessibility.
    case accessibility

    /// The notification: its summary and body.
    public func words(receiver: String) -> (summary: String, body: String) {
        switch self {
        case .accessibility:
            return ("\(receiver) cannot control this Mac",
                    "macOS does not let Luch control this Mac. Turn Luch on in System Settings › Privacy & Security "
                        + "› Accessibility, then show again.")
        }
    }
}

/// Whether macOS lets this app post events, and its request for that; a fake in the tests.
public struct InputPermission: Sendable {
    public let allowed: @Sendable () -> Bool
    public let request: @Sendable () -> Void

    public init(allowed: @escaping @Sendable () -> Bool, request: @escaping @Sendable () -> Void) {
        self.allowed = allowed
        self.request = request
    }

    public static let system = InputPermission(allowed: { InputPoster.allowed },
                                               request: { InputPoster.requestAccess() })
}

/// The input part of an Engine's session: the gate across the screen's switches, a link per picture.
public final class InputControl {
    /// Asks the person "May <receiver> control this Mac?" and calls back once, on any thread.
    public typealias Ask = (_ receiver: String, _ devices: [String], _ reply: @escaping @Sendable (InputAnswer) -> Void) -> Void

    private let always: Bool
    private let ask: Ask
    private let remember: @Sendable (InputAnswer) -> Void
    /// Tells the person why a yes came out a no (`receiver` names the TV).
    private let cannot: @Sendable (_ why: InputCannot, _ receiver: String) -> Void
    private let permission: InputPermission
    /// How long to wait for the switch in Settings once macOS has asked for it.
    private let permissionWait: TimeInterval
    private let post: (MacInput) -> Void
    private let location: () -> CGPoint
    private let q = DispatchQueue(label: "luch.input.control")
    private var gate = InputGate(canInject: true)
    private var link: InputLink?
    private var area: (Int, Int) = (0, 0)
    private var send: (Message) -> Void = { _ in }
    private var receiverName = "The TV"
    /// The receiver said "input" in its welcome.
    private var receiverCan = false
    /// It said `"input_sealed":true` too: with a media key, its input comes sealed.
    private var receiverSeals = false
    private var sealed: Bool { link?.seal != nil }

    /// `always`: the person said so for this receiver before. `remember` keeps an "always". `cannot` tells the
    /// person why the receiver may not control this Mac after all.
    public init(always: Bool, ask: @escaping Ask, remember: @escaping @Sendable (InputAnswer) -> Void,
                cannot: @escaping @Sendable (_ why: InputCannot, _ receiver: String) -> Void = { _, _ in },
                permission: InputPermission = .system, permissionWait: TimeInterval = 60,
                post: @escaping (MacInput) -> Void = InputPoster.post,
                location: @escaping () -> CGPoint = InputPoster.location) {
        self.always = always
        self.ask = ask
        self.remember = remember
        self.cannot = cannot
        self.permission = permission
        self.permissionWait = permissionWait
        self.post = post
        self.location = location
    }

    /// Goes into the hello's `want`: a sender that can inject says so, or the receiver never asks.
    public static let want = "input"

    public var granted: Bool { q.sync { gate.granted } }
    /// The token of the picture's input flow; nil with none (the tests' look at a handover).
    var token: UInt64? { q.sync { link?.token } }

    /// The receiver's welcome: whether it captures any input at all.
    public func welcome(_ msg: WelcomePayload, name: String) {
        q.sync {
            receiverCan = !(msg.input ?? []).isEmpty
            receiverSeals = msg.input_sealed == true
            receiverName = name
        }
    }

    /// A picture started (`ready`): input comes back on its video flow. The grant of this session (a new token
    /// for the new flow), or an "always" from before, goes out at once.
    /// `key`: the session's media key (`ready`), which a receiver that seals its input seals it with.
    public func started(video: UdpSender, geometry: @escaping () -> InputGeometry, key: [UInt8]? = nil,
                        send: @escaping (Message) -> Void) {
        q.sync {
            link?.stop()
            self.send = send
            guard receiverCan else { return }
            let injector = InputInjector(geometry: geometry, location: location, post: post,
                                         clock: { ProcessInfo.processInfo.systemUptime })
            let l = InputLink(socket: video, injector: injector,
                              seal: receiverSeals ? key.flatMap { MediaSeal(key: $0) } : nil)
            l.start()
            link = l
            area = geometry().areaSize
            if gate.answered == nil, permission.allowed() { _ = gate.remembered(always: always) }
            l.granted = gate.granted
            if let a = gate.answered, a != .no { send(InputGate.message(a, token: l.token, area: area, sealed: sealed)) }
        }
    }

    /// The picture ended (a switch of the screen, or the session).
    public func ended() {
        q.sync {
            link?.stop()
            link = nil
        }
    }

    /// The receiver's control messages; true for the ones that are input's.
    public func handle(_ msg: Message) -> Bool {
        guard case let .inputRequest(request) = msg else { return false }
        q.async { [self] in
            guard let l = link else {
                send(.input(InputPayload(grant: "no")))
                return
            }
            switch gate.request() {
            case let .reply(a): send(InputGate.message(a, token: l.token, area: area, sealed: sealed))
            case .wait: break
            case .ask:
                ask(receiverName, request.devices ?? []) { [weak self] a in self?.answered(a) }
            }
        }
        return true
    }

    /// Control taken back during the session: the receiver stops sending, a new request is answered no.
    public func takeBack() {
        q.async { [self] in
            guard gate.granted else { return }
            gate.answer(.no)
            link?.granted = false
            send(.input(InputPayload(grant: "off")))
        }
    }

    private func answered(_ a: InputAnswer) {
        if a == .always { remember(.always) }
        // Off the asker's (main) thread: the wait below may be long.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            // Allowed by the person: macOS must allow it too. Its own request shows once; the switch in Settings is
            // waited for, the receiver meanwhile keeps its input to itself.
            if a != .no, !permission.allowed() {
                permission.request()
                let until = Date().addingTimeInterval(permissionWait)
                while !permission.allowed(), Date() < until { Thread.sleep(forTimeInterval: 0.25) }
                if !permission.allowed() {
                    log("input: Accessibility not allowed for Luch, answering no")
                    cannot(.accessibility, q.sync { receiverName })
                }
            }
            let final = a != .no && permission.allowed() ? a : .no
            q.async { [self] in
                gate.answer(final)
                link?.granted = gate.granted
                send(InputGate.message(final, token: link?.token ?? 0, area: area, sealed: sealed))
            }
        }
    }
}
