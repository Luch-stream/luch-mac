// The receiver driving the sender (PROTOCOL.md 4i): asking for control the first time the person uses a device, the
// sender's grant (its token, what it accepts, whether input goes sealed), "no" and "off", and the datagrams: at once
// on every change, again every 50 ms while anything is held or moving and three more times after, on the video flow.
// The window (Mac) or the screen (iOS) feeds it what the person does; it decides what goes out.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public final class ReceiverInput: @unchecked Sendable {
    /// A kind of device, as `input_request` names it.
    public enum Device: String, Sendable {
        case touch, stylus, keyboard, mouse, gamepad
    }

    public enum Status: Equatable, Sendable {
        /// No session, or its sender cannot be driven (no "input" in its hello's `want`).
        case unavailable
        /// The sender may be asked: the first use of a device asks.
        case idle
        case asking
        /// Granted, and what the person does goes to the sender.
        case controlling
        /// Granted, but the person took the keyboard and the mouse back to this device (a hotkey, the window left);
        /// `resume` goes on without asking again.
        case paused
        /// The sender said no: nothing more is asked in this session.
        case refused
        /// The sender took control back during the session.
        case takenBack
    }

    /// Repeats while something is held or moving, and after everything is let go.
    static let resendEvery: TimeInterval = 0.05
    static let trailing = 3

    private let lock = NSLock()
    private var state: InputState?
    private var current: Status = .unavailable
    private var shown = ""
    private var asked: Set<Device> = []
    private var trailing = 0
    private var generation = 0
    private var sendControl: (@Sendable ([String: Any]) -> Void)?
    private var sendDatagram: (@Sendable ([UInt8]) -> Void)?
    private var sessionSeal: MediaSeal?
    private var senderID = ""
    private var swap = false
    private let clock: @Sendable () -> TimeInterval
    private let defaults: UserDefaults

    /// Called on any thread when the status changes.
    public var onStatus: (@Sendable (Status) -> Void)?

    public init(
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        defaults: UserDefaults = .standard
    ) {
        self.clock = clock
        self.defaults = defaults
    }

    // MARK: - ⌘ as Ctrl

    /// Whether ⌘ goes as Ctrl and Ctrl as the Super/Windows key: what a Mac person's ⌘C, ⌘V and ⌘Z mean on Linux and
    /// Windows. On by default for a sender that is not a Mac; the person's choice is kept per sender (its id).
    public var commandAsControl: Bool {
        get { lock.withLock { swap } }
        set {
            let id: String? = lock.withLock {
                guard swap != newValue else { return nil }
                swap = newValue
                return senderID
            }
            guard let id else { return }
            if !id.isEmpty { defaults.set(newValue, forKey: Self.swapKey(id)) }
            // Keys held under the old meaning are let go, so none stays down on the sender.
            if status == .controlling { letGo() }
        }
    }

    /// Whether a sender is a Mac, from the `app` of its hello ("luch/0.1 (macos)"; luchd and luch-win say
    /// "luchd/…", the iOS app "luch-ios/…").
    public static func isMac(app: String?) -> Bool {
        app?.lowercased().contains("macos") == true
    }

    /// The key a Mac person means on another system: the Command keys and the Control keys change places.
    public static func swapped(_ code: UInt16) -> UInt16 {
        switch code {
        case 125: return 29  // left ⌘ (Meta) → left Ctrl
        case 126: return 97  // right ⌘ → right Ctrl
        case 29: return 125  // left Ctrl → left Meta (Super, Windows)
        case 97: return 126
        default: return code
        }
    }

    static func swapKey(_ senderID: String) -> String { "input.commandAsControl.\(senderID)" }

    public var status: Status { lock.withLock { current } }
    /// The sender being shown, for the words around the status.
    public var sender: String { lock.withLock { shown } }
    /// Whether what the person does goes to the sender now.
    public var controlling: Bool { status == .controlling }

    // MARK: - the session (the control server)

    /// A session started: `wants` is the sender's "input" in `want`; `seal` the session's media key, used when the
    /// grant says `"sealed":true`. `control` sends a control message, `datagram` one back on the video flow.
    func begin(
        sender: String, wants: Bool, seal: MediaSeal?, senderID: String? = nil, app: String? = nil,
        control: @escaping @Sendable ([String: Any]) -> Void,
        datagram: @escaping @Sendable ([UInt8]) -> Void
    ) {
        let id = senderID ?? ""
        let remembered = id.isEmpty ? nil : defaults.object(forKey: Self.swapKey(id)) as? Bool
        let gen: Int = lock.withLock {
            self.senderID = id
            swap = remembered ?? !Self.isMac(app: app)
            state = nil
            shown = sender
            asked = []
            trailing = 0
            sessionSeal = seal
            sendControl = control
            sendDatagram = datagram
            generation += 1
            return generation
        }
        set(wants ? .idle : .unavailable)
        if wants { startTimer(gen) }
    }

    /// The session ended: whatever is held is let go with it (the sender's own watchdog does the same).
    func end() {
        lock.withLock {
            state = nil
            sendControl = nil
            sendDatagram = nil
            sessionSeal = nil
            generation += 1
        }
        set(.unavailable)
    }

    /// The sender's `{"t":"input",...}`.
    func handle(_ m: [String: Any]) {
        switch m["grant"] as? String {
        case "once", "always":
            guard let token = InputState.token(m["token"] as? String) else {
                log("viewer: input grant without a token: \(m)")
                return
            }
            let accept = Set((m["accept"] as? [String]) ?? [])
            let wasAsking = lock.withLock { () -> Bool in
                state = InputState(
                    token: token, accept: accept,
                    seal: m["sealed"] as? Bool == true ? sessionSeal : nil)
                return current == .asking
            }
            log(
                "viewer: input granted (\(m["grant"] ?? "")), accepts \(accept.sorted())"
                    + (m["sealed"] as? Bool == true ? ", sealed" : ""))
            // Asked for by the person: control goes on at once. Granted unasked (an "always" from before): it waits
            // for the person to take it, so that the keyboard is not taken from under them.
            set(wasAsking ? .controlling : .paused)
        case "no":
            letGo()
            set(.refused)
        case "off":
            letGo()
            lock.withLock {
                state = nil
                asked = []
            }
            set(.takenBack)
        default:
            break
        }
    }

    // MARK: - the person

    /// The person used `device`: true when what they do goes to the sender. The first use of a kind asks the sender
    /// (nothing goes out before its grant, what is done meanwhile is dropped).
    @discardableResult
    public func use(_ device: Device) -> Bool {
        let (st, ask) = lock.withLock { () -> (Status, (@Sendable ([String: Any]) -> Void)?) in
            guard [.idle, .takenBack].contains(current) || (current == .asking && !asked.contains(device))
            else {
                return (current, nil)
            }
            guard !asked.contains(device) else { return (current, nil) }
            asked.insert(device)
            return (current, sendControl)
        }
        if let ask {
            ask(["t": "input_request", "devices": [device.rawValue]])
            if st != .asking { set(.asking) }
            return false
        }
        return st == .controlling
    }

    /// The person takes the keyboard and the mouse back to this device: everything held is let go on the sender.
    public func pause() {
        guard status == .controlling else { return }
        letGo()
        set(.paused)
    }

    /// Back to controlling after a pause, without asking again.
    public func resume() {
        guard status == .paused else { return }
        set(.controlling)
    }

    public func touches(_ contacts: [InputWire.Contact], pens: [InputWire.Pen] = []) {
        change { s, _, us in s.setContacts(contacts, pens: pens, us: us) }
    }

    public func buttons(_ b: UInt8) { change { s, _, us in s.setButtons(b, us: us) } }

    public func move(to p: (x: UInt16, y: UInt16)) { change { s, _, us in s.moveTo(p.x, p.y, us: us) } }

    public func moveBy(_ dx: Double, _ dy: Double) { change { s, _, us in s.moveBy(dx, dy, us: us) } }

    public func wheel(dy: Double, dx: Double, smooth: Bool) {
        change { s, _, us in s.wheel(dy: dy, dx: dx, smooth: smooth, us: us) }
    }

    public func key(_ code: UInt16, down: Bool) {
        let code = commandAsControl ? Self.swapped(code) : code
        change { s, now, us in s.key(code, down: down, now: now, us: us) }
    }

    public func pad(_ index: Int, _ p: InputWire.Pad) {
        change { s, now, us in s.pad(index, p, now: now, us: us) }
    }

    /// The keys held now (for the window to let them go itself on a pause).
    public var held: [UInt16] { lock.withLock { state?.held ?? [] } }

    // MARK: - sending

    private func change(_ f: (inout InputState, TimeInterval, UInt32) -> Void) {
        let now = clock()
        let out: ([UInt8], (@Sendable ([UInt8]) -> Void))? = lock.withLock {
            guard current == .controlling, var s = state, let send = sendDatagram else { return nil }
            f(&s, now, Self.us(now))
            trailing = Self.trailing
            let b = s.encode(now: now)
            state = s
            return (b, send)
        }
        if let (b, send) = out { send(b) }
    }

    /// Everything up, sent at once and repeated by the timer.
    private func letGo() {
        let now = clock()
        let out: ([UInt8], (@Sendable ([UInt8]) -> Void))? = lock.withLock {
            guard var s = state, let send = sendDatagram else { return nil }
            s.releaseAll(now: now, us: Self.us(now))
            trailing = Self.trailing
            let b = s.encode(now: now)
            state = s
            return (b, send)
        }
        if let (b, send) = out { send(b) }
    }

    /// One tick of the timer: the state again while anything is held, then three more times.
    func tick() {
        let now = clock()
        let out: ([UInt8], (@Sendable ([UInt8]) -> Void))? = lock.withLock {
            guard var s = state, let send = sendDatagram else { return nil }
            if current == .controlling, s.active(now: now) {
                trailing = Self.trailing
            } else if trailing > 0 {
                trailing -= 1
            } else {
                return nil
            }
            let b = s.encode(now: now)
            state = s
            return (b, send)
        }
        if let (b, send) = out { send(b) }
    }

    private func startTimer(_ gen: Int) {
        let t = Thread { [weak self] in
            while let self, self.lock.withLock({ self.generation == gen }) {
                Thread.sleep(forTimeInterval: Self.resendEvery)
                self.tick()
            }
        }
        t.name = "luch.receiver.input"
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func set(_ s: Status) {
        let changed = lock.withLock { () -> Bool in
            guard current != s else { return false }
            current = s
            return true
        }
        if changed {
            log("viewer: input \(s)")
            onStatus?(s)
        }
    }

    /// The receiver's clock in µs, low 32 bits (the datagram's time field).
    static func us(_ t: TimeInterval) -> UInt32 { UInt32(truncatingIfNeeded: Int64(t * 1_000_000)) }
}
