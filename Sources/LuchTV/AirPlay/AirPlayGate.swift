// What may go to an AirPlay TV that pairs with the code on its screen (LUCH-6K, LUCH-5J; luchd's airplay_gate, luch-win's
// tvs::show::airplay_held): one try at a time to a TV, from the connection until the code typed is checked; while its
// code waits (3 min, until the TV closes pair-setup's connection, or Cancel) no new try from any way in (mirroring,
// sound, a link, a photo, a file, a reconnect): each would put a new code on its screen, and a TV may count it as a
// wrong one. A TV locked out after wrong codes (HomeKit's backoff, read at pair-setup M2) gets nothing until its retry
// delay is over. A code typed once its code waits no more is never sent. A TV that showed a code is asked for its code
// straight away next time. Every step is in the log, the code by its length alone.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public final class AirPlayGate: @unchecked Sendable {
    /// The app's, for every way in to a TV.
    public static let shared = AirPlayGate()

    /// How long a TV's code waits for the person to find the remote and type it (luch-parity `ask_for_s`).
    public var askFor: Double {
        get { lock.withLock { askFor_ } }
        set { lock.withLock { askFor_ = newValue } }
    }

    /// A TV that locked out without saying for how long is left alone a minute; one saying more than an hour (a broken
    /// retry delay), an hour.
    static let lockedFor: Double = 60
    static let lockedAtMost: Double = 3600

    /// Told (any thread) when a show is asked for while the TV's code waits: the window open for it comes forward.
    public var onAskAgain: (@Sendable (_ id: String) -> Void)? {
        get { lock.withLock { onAskAgain_ } }
        set { lock.withLock { onAskAgain_ = newValue } }
    }

    private struct Waiting {
        let pending: AirPlayPendingCode
        let since: Double
        /// A TV's wait (its backoff) added to the time the code waits.
        var extra: Double = 0
    }

    private let lock = NSLock()
    private var askFor_: Double = 180
    private var onAskAgain_: (@Sendable (String) -> Void)?
    private var trying: Set<String> = []
    private var waiting: [String: Waiting] = [:]
    private var locked: [String: Double] = [:]
    private var pin: Set<String> = []

    public init() {}

    private static func clock() -> Double { Date().timeIntervalSince1970 }

    /// A wait as a person hears it: "45 s", "2 min".
    static func wait(_ secs: Double) -> String {
        let s = max(1, Int(secs.rounded(.up)))
        return s < 90 ? "\(s) s" : "\((s + 59) / 60) min"
    }

    /// How long a pair-setup answer says the device refuses new tries after wrong codes (its error 3 or 5, with its
    /// retry delay, else a minute; at most an hour), in seconds; nil when it did not lock out.
    public static func lockout(in body: [UInt8]) -> Double? {
        guard let items = try? TLV8.read(body), let e = TLV8.get(items, TLV8.error)?.first,
              e == TLV8.errBackoff || e == TLV8.errMaxTries else { return nil }
        let delay = TLV8.get(items, TLV8.retryDelay).flatMap { v -> Double? in
            guard !v.isEmpty, v.count <= 8 else { return nil }
            let n = v.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return n > 0 ? Double(n) : nil
        }
        return min(delay ?? lockedFor, lockedAtMost)
    }

    /// Before any connection to TV `id` (`name` for the words): none while it is locked out, while its code waits, or
    /// while another try to it goes on. Ok reserves the TV for this try: `leave` frees it.
    func enter(_ id: String, name: String) throws {
        let now = Self.clock()
        let (fail, again): (AirPlayFail?, (@Sendable (String) -> Void)?) = lock.withLock {
            if let until = locked[id] {
                if until > now { return (.locked(until - now, nil), nil) }
                locked[id] = nil
            }
            if let w = waiting[id], open(w, now) { return (.codeWaits, onAskAgain_) }
            if trying.contains(id) { return (.other("connecting or pairing with it now: wait a moment"), nil) }
            trying.insert(id)
            return (nil, nil)
        }
        guard let fail else { return }
        log("airplay: \(name): not tried: \(fail.localizedDescription)")
        again?(id)
        throw fail
    }

    /// The try `enter` let through is over; a code still waiting for it is let go.
    func leave(_ id: String) {
        let w = lock.withLock { () -> Waiting? in
            trying.remove(id)
            return waiting.removeValue(forKey: id)
        }
        if let w { letGo(id, w) }
    }

    private func open(_ w: Waiting, _ now: Double) -> Bool {
        now - w.since < askFor_ + w.extra && !w.pending.closed
    }

    /// The TV shows its code now, waiting for it to be typed (`extra` seconds longer: its wait before it takes one).
    func shows(_ id: String, _ p: AirPlayPendingCode, extra: Double = 0) {
        lock.withLock {
            pin.insert(id)
            waiting[id] = Waiting(pending: p, since: Self.clock(), extra: extra)
        }
    }

    /// A code let go while the TV still refused tries: its lockout stands, nothing goes to it until then.
    private func letGo(_ id: String, _ w: Waiting) {
        if let left = w.pending.waitLeft { lockOut(id, left) }
        w.pending.cancel()
    }

    /// The code typed: its pairing, taken from the wait, while it still waits; nil when its time is up or the TV took
    /// the code away (closed pair-setup's connection): then nothing is sent.
    func take(_ id: String) -> AirPlayPendingCode? {
        let now = Self.clock()
        let (w, ok) = lock.withLock { () -> (Waiting?, Bool) in
            let w = waiting.removeValue(forKey: id)
            return (w, w.map { open($0, now) } ?? false)
        }
        if !ok, let w { letGo(id, w) }
        return ok ? w?.pending : nil
    }

    /// Whether TV `id`'s code waits to be typed now (a window for it closes once it no longer does).
    public func codeWaits(_ id: String) -> Bool {
        let now = Self.clock()
        return lock.withLock { waiting[id].map { open($0, now) } ?? false }
    }

    /// The TV locked pair-setup out for `secs`: nothing goes to it until then.
    func lockOut(_ id: String, _ secs: Double) {
        lock.withLock { locked[id] = Self.clock() + secs }
    }

    /// How long TV `id` still refuses tries while its code waits (HomeKit's backoff at M2): the code window counts it
    /// down; nil when it takes the code now.
    public func waitLeft(_ id: String) -> Double? {
        lock.withLock { waiting[id] }?.pending.waitLeft
    }

    /// Whether TV `id` showed a code in this run: its next try goes straight to the code.
    func showedCode(_ id: String) -> Bool { lock.withLock { pin.contains(id) } }

    /// It asks for its password now (its settings changed): what is typed goes as one.
    func asksPassword(_ id: String) { _ = lock.withLock { pin.remove(id) } }

    /// Where TV `id` stands: "code" (its code waits), "locked", "trying", or "none".
    public func step(_ id: String) -> String {
        let now = Self.clock()
        return lock.withLock {
            if let w = waiting[id], open(w, now) { return "code" }
            if let until = locked[id], until > now { return "locked" }
            return trying.contains(id) ? "trying" : "none"
        }
    }
}
