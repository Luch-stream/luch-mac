// A TV asking this Mac for its screen (PROTOCOL.md 4n): what a `screen_request` is answered, from the TV's pairing,
// the person's setting for that TV and the limits, and what the person's answer to the question leaves behind. Plain
// logic with no clock of its own, as luchd's luch_proto::screen_ask; luch-parity's spec/screen_request.json drives
// both. The setting per TV is kept as luchd keeps it (screen-asks.json next to paired.json).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum ScreenAsk {
    /// The question waits this long for the person (then `timeout`).
    public static let askSeconds: TimeInterval = 60
    /// Another TV's question is up: this one may ask again after so many seconds.
    public static let busyRetry = 30
    /// At most this many questions per TV within `paceWindow` seconds.
    public static let pace = 5
    public static let paceWindow = 600
    /// This many Denies per TV within `strikeWindow` seconds and the TV is not asked until the window has passed.
    public static let strikes = 3
    public static let strikeWindow = 3600

    /// The person's setting for one TV: yes after the first yes (the default), ask every time, never.
    public enum Setting: String, CaseIterable, Sendable {
        case first, ask, never
    }

    /// What the sender knows when a request comes. Ages are seconds ago.
    public struct Facts: Sendable {
        /// The TV's certificate is the one pinned under the request's id.
        public var paired: Bool
        public var setting: Setting
        /// The person chose Allow always for this TV.
        public var always: Bool
        /// This Mac already shows its screen on that TV.
        public var showing: Bool
        /// Another TV's question is up.
        public var askingOther: Bool
        public var asked: [Int]
        public var denied: [Int]

        public init(paired: Bool, setting: Setting, always: Bool, showing: Bool, askingOther: Bool, asked: [Int],
                    denied: [Int]) {
            self.paired = paired
            self.setting = setting
            self.always = always
            self.showing = showing
            self.askingOther = askingOther
            self.asked = asked
            self.denied = denied
        }
    }

    /// The answer to a request.
    public enum Decision: Equatable, Sendable {
        /// Show it; `remembered`: from Allow always, nobody asked now.
        case yes(remembered: Bool)
        /// Refused, as screen_answer's reason; `retryS` when the TV may ask again after a while.
        case no(reason: String, retryS: Int?)
        /// Ask the person; `always`: the question offers Allow always too.
        case ask(always: Bool)

        /// The question's buttons, as the parity table names them.
        public var buttons: [String] {
            guard case let .ask(always) = self else { return [] }
            return always ? ["allow", "allow_always", "deny"] : ["allow", "deny"]
        }
    }

    /// Seconds until fewer than `limit` of `ages` fall within `window`; nil when fewer already do.
    static func over(_ ages: [Int], _ limit: Int, _ window: Int) -> Int? {
        let within = ages.filter { $0 < window }.sorted()
        guard within.count >= limit else { return nil }
        return window - within[limit - 1]
    }

    /// An unpaired TV first, then the person's setting, then the limits; only what is left is asked about.
    public static func decide(_ f: Facts) -> Decision {
        if !f.paired { return .no(reason: "not_paired", retryS: nil) }
        if f.setting == .never { return .no(reason: "never", retryS: nil) }
        if f.showing { return .yes(remembered: false) }
        if f.setting == .first && f.always { return .yes(remembered: true) }
        if let s = over(f.denied, strikes, strikeWindow) { return .no(reason: "denied", retryS: s) }
        if f.askingOther { return .no(reason: "busy", retryS: busyRetry) }
        if let s = over(f.asked, pace, paceWindow) { return .no(reason: "busy", retryS: s) }
        return .ask(always: f.setting == .first)
    }

    /// The person's answer to the question.
    public enum Person: String, Sendable {
        case allow, allowAlways = "allow_always", deny
        /// Nobody answered within `askSeconds`.
        case timeout
        /// Closed without a button.
        case dismissed
    }

    /// What follows the person's answer: the answer to send, the setting and Allow always kept for that TV, and
    /// whether it counts as a Deny.
    public struct After: Equatable, Sendable {
        public let decision: Decision
        public let setting: Setting
        public let always: Bool
        public let strike: Bool

        public init(decision: Decision, setting: Setting, always: Bool, strike: Bool) {
            self.decision = decision
            self.setting = setting
            self.always = always
            self.strike = strike
        }
    }

    public static func answered(setting: Setting, always: Bool, person: Person) -> After {
        switch person {
        case .allow:
            return After(decision: .yes(remembered: false), setting: setting, always: always, strike: false)
        case .allowAlways:
            // Only the default setting offers it: under "ask every time" it is an Allow, nothing remembered.
            return After(decision: .yes(remembered: false), setting: setting, always: always || setting == .first,
                         strike: false)
        case .deny:
            return After(decision: .no(reason: "denied", retryS: nil), setting: setting, always: always, strike: true)
        case .timeout:
            return After(decision: .no(reason: "timeout", retryS: nil), setting: setting, always: always, strike: false)
        case .dismissed:
            return After(decision: .no(reason: "dismissed", retryS: nil), setting: setting, always: always,
                         strike: false)
        }
    }

    /// The `screen_answer` line of a decision (an `ask` is `asking`); `detail` only with a refusal.
    public static func answerLine(_ d: Decision, detail: String?) -> [String: Any] {
        var m: [String: Any] = ["t": "screen_answer"]
        switch d {
        case let .yes(remembered):
            m["answer"] = "yes"
            if remembered { m["remembered"] = true }
        case let .no(reason, retryS):
            m["answer"] = "no"
            m["reason"] = reason
            if let retryS { m["retry_s"] = retryS }
            if let detail { m["detail"] = detail }
        case .ask:
            m["answer"] = "asking"
        }
        return m
    }
}

/// The questions and Denies of each TV (by its certificate's fingerprint), in wall-clock seconds: the windows go on
/// while the Mac sleeps. Kept in memory only, as the TV keeps its refusals. `@unchecked Sendable`: under `lock`.
public final class ScreenAskHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String: [Int]] = [:]
    private var denied: [String: [Int]] = [:]

    public init() {}

    /// The ages (seconds ago) of `tv`'s questions and Denies at `now`; what left its window is forgotten.
    public func ages(_ tv: String, now: Int) -> (asked: [Int], denied: [Int]) {
        lock.lock()
        defer { lock.unlock() }
        func age(_ m: inout [String: [Int]], _ window: Int) -> [Int] {
            // Nothing is made for a TV without history.
            guard let list = m[tv] else { return [] }
            let kept = list.filter { now - $0 < window }
            m[tv] = kept.isEmpty ? nil : kept
            return kept.map { max(0, now - $0) }
        }
        return (age(&asked, ScreenAsk.paceWindow), age(&denied, ScreenAsk.strikeWindow))
    }

    public func asked(_ tv: String, now: Int) {
        lock.lock()
        asked[tv, default: []].append(now)
        lock.unlock()
    }

    public func denied(_ tv: String, now: Int) {
        lock.lock()
        denied[tv, default: []].append(now)
        lock.unlock()
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return asked.isEmpty && denied.isEmpty
    }
}

/// screen-asks.json next to paired.json: receiver id -> {"setting": "first"|"ask"|"never", "always": bool, "fp": the
/// pin Allow always was given under}, as luchd's. Written whole (atomically): a crash leaves the old settings.
public enum ScreenAskSettings {
    private static let lock = NSLock()
    static let file = "screen-asks.json"

    static func all(_ dir: URL) -> [String: [String: Any]] {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(file)),
              let v = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        // An entry that is not an object is dropped alone, the others kept.
        return v.compactMapValues { $0 as? [String: Any] }
    }

    private static func write(_ a: [String: [String: Any]], _ dir: URL) throws {
        let d = try JSONSerialization.data(withJSONObject: a, options: [.prettyPrinted, .sortedKeys])
        try d.write(to: dir.appendingPathComponent(file), options: .atomic)
    }

    /// The setting for a TV and whether Allow always holds for it: chosen under the certificate it is paired with now.
    public static func get(_ id: String, dir: URL = supportDirectory()) -> (setting: ScreenAsk.Setting, always: Bool) {
        guard let v = all(dir)[id] else { return (.first, false) }
        let setting = (v["setting"] as? String).flatMap(ScreenAsk.Setting.init(rawValue:)) ?? .first
        let pin = Pins.fingerprint(id, dir: dir).map(hex) ?? ""
        let always = v["always"] as? Bool == true && !pin.isEmpty && v["fp"] as? String == pin
        return (setting, always)
    }

    public static func set(_ id: String, _ setting: ScreenAsk.Setting, always: Bool,
                           dir: URL = supportDirectory()) throws {
        lock.lock()
        defer { lock.unlock() }
        var a = all(dir)
        a[id] = ["setting": setting.rawValue, "always": always,
                 "fp": Pins.fingerprint(id, dir: dir).map(hex) ?? ""]
        try write(a, dir)
    }

    /// The person chose a setting in the menu: another one than before also forgets Allow always.
    public static func choose(_ id: String, _ setting: ScreenAsk.Setting, dir: URL = supportDirectory()) throws {
        let (old, always) = get(id, dir: dir)
        try set(id, setting, always: always && old == setting, dir: dir)
    }

    /// Forgetting a TV's pairing forgets its setting.
    public static func forget(_ id: String, dir: URL = supportDirectory()) throws {
        lock.lock()
        defer { lock.unlock() }
        var a = all(dir)
        guard a.removeValue(forKey: id) != nil else { return }
        try write(a, dir)
    }
}
