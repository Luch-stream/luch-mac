// Moving what plays to another TV in one step (PROTOCOL.md 4p), a port of luch-proto's handover.rs: which TVs the
// menu offers under "Move to" for this Mac's own show and why one is greyed out (`targets`), what the new TV is asked
// to start from the old one's last media_state (`plan`), the tracks it is then asked for (`tracks`), and the order of
// the move itself: the new TV first, the old one stopped only once the new one plays (`Handover`). luch-parity's
// spec/move.json holds every sender to the same answers.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// One move, from the TV named `from` to the one named `to`: the new TV is started first; once it plays (or holds it
/// paused) the old one is stopped; a refusal, an error, an end before it played or `timeout` without playing stops
/// the new one and leaves the old one as it was. After its words nothing more is done.
public struct Handover: Sendable {
    /// How long the new TV has to start playing before the move is given up and the old one plays on.
    public static let timeout: TimeInterval = 30

    public static let noVideo = "does not play videos"
    public static let noScreen = "cannot show this screen"
    public static let noSound = "cannot play this sound"

    /// What the sender does at a step of the move.
    public enum Did: Equatable, Sendable {
        case startNew, stopOld, stopNew
        /// The words for the person.
        case say(String)

        /// As spec/move.json writes it: `start_new`, `stop_old`, `stop_new`, `say:<words>`.
        public var word: String {
            switch self {
            case .startNew: return "start_new"
            case .stopOld: return "stop_old"
            case .stopNew: return "stop_new"
            case let .say(s): return "say:" + s
            }
        }
    }

    private let to: String
    private let from: String
    private var oldIsGone = false
    /// Whether the move is over (taken or given up).
    public private(set) var over = false

    public init(from: String, to: String) {
        self.from = TVShowing.cut(from)
        self.to = TVShowing.cut(to)
    }

    /// The move begins.
    public mutating func start() -> [Did] {
        over ? [] : [.startNew]
    }

    /// The new TV's state: `playing` and `paused` are taken; `error` and `ended` before then are refusals.
    public mutating func newState(_ state: String, detail: String? = nil) -> [Did] {
        guard !over else { return [] }
        switch state {
        case "playing", "paused":
            over = true
            return (oldIsGone ? [] : [.stopOld]) + [.say("Moved to \(to)")]
        case "error", "ended":
            return failed(detail)
        default:
            return []
        }
    }

    /// The new TV refused, or could not be reached.
    public mutating func failed(_ detail: String? = nil) -> [Did] {
        // The TV's own full stop is not doubled by the sentence's.
        var why = Substring(detail.map { OneLine.text($0, limit: 200) } ?? "")
        while let last = why.last, ".!… ".contains(last) { why = why.dropLast() }
        return giveUp(why.isEmpty ? "it did not start" : String(why))
    }

    /// `timeout` went by without the new TV playing.
    public mutating func timedOut() -> [Did] {
        giveUp("it did not start within 30 s")
    }

    /// The old show ended or was stopped meanwhile: nothing to stop once the new one plays.
    public mutating func oldGone() -> [Did] {
        oldIsGone = true
        return []
    }

    private mutating func giveUp(_ why: String) -> [Did] {
        guard !over else { return [] }
        over = true
        // "Still on" only while the old show is there.
        return [.stopNew, .say("Could not move to \(to): \(why)." + (oldIsGone ? "" : " Still on \(from)."))]
    }
}

// MARK: - the TVs offered

extension Handover {
    /// A TV as the menu knows it: its ways, best first (`luch`, `cast`, `dlna`, `airplay`, `miracast`), and for a Luch
    /// receiver its welcome's `modes` (nil or empty: not known, taken as able).
    public struct TV: Equatable, Sendable {
        public var id: String
        public var name: String
        public var ways: [String]
        public var modes: [String]?

        public init(id: String, name: String, ways: [String], modes: [String]? = nil) {
            self.id = id
            self.name = name
            self.ways = ways
            self.modes = modes
        }
    }

    /// One entry under "Move to": the TV, its label and, when greyed out, why.
    public struct Item: Equatable, Sendable {
        public var id: String
        public var label: String
        public var reason: String?
        public var enabled: Bool { reason == nil }

        /// As spec/move.json writes it.
        public var json: [String: Any] {
            var d: [String: Any] = ["id": id, "label": label, "enabled": enabled]
            if let reason { d["reason"] = reason }
            return d
        }
    }

    /// Whether `kind` is a show that moves (photos and documents do not).
    public static func moves(_ kind: String?) -> Bool {
        ["media", "mirror", "audio"].contains(kind ?? "")
    }

    /// Why `way` cannot take a show of `kind`, or nil when it can. `mirrors`: the ways this sender mirrors to.
    public static func refusal(_ kind: String, way: String, modes: [String]?, mirrors: [String]) -> String? {
        let has = { (m: String) in modes.map { $0.isEmpty || $0.contains(m) } ?? true }
        switch kind {
        // Only the ways that play a link: Miracast and anything not known show no video.
        case "media": return ["cast", "dlna", "airplay"].contains(way) || (way == "luch" && has("media")) ? nil : noVideo
        case "mirror": return !mirrors.contains(way) || (way == "luch" && !has("mirror")) ? noScreen : nil
        default: return way == "luch" && has("audio") ? nil : noSound
        }
    }

    /// The TVs a show of `kind` on the TV `on` may move to, in the order given (the TV it is on left out); none for a
    /// kind that does not move. A TV is offered when any of its ways takes the show; when none does, it is greyed out
    /// with its best way's reason.
    public static func targets(kind: String, on: String, tvs: [TV], mirrors: [String]) -> [Item] {
        guard moves(kind) else { return [] }
        return tvs.filter { $0.id != on }.map { tv in
            let why = tv.ways.map { refusal(kind, way: $0, modes: tv.modes, mirrors: mirrors) }
            let reason: String? = why.contains(where: { $0 == nil }) ? nil
                : why.first.flatMap { $0 } ?? (kind == "media" ? noVideo : kind == "mirror" ? noScreen : noSound)
            let cut = TVShowing.cut(tv.name)
            let name = cut.isEmpty ? "TV" : cut
            return Item(id: tv.id, label: reason.map { "\(name) — \($0)" } ?? name, reason: reason)
        }
    }
}

// MARK: - what the new TV starts

extension Handover {
    /// A track asked for by what it is, not by its id (ids differ from TV to TV).
    public struct Track: Equatable, Sendable {
        public var lang: String?
        public var label: String?

        public init(lang: String? = nil, label: String? = nil) {
            self.lang = lang
            self.label = label
        }

        var json: [String: Any] {
            var d: [String: Any] = [:]
            if let lang { d["lang"] = lang }
            if let label { d["label"] = label }
            return d
        }
    }

    /// The subtitles asked for.
    public enum Sub: Equatable, Sendable {
        /// Not known: the new TV's own choice stays.
        case unknown
        case off
        case track(Track)
    }

    /// What the new TV is asked to start.
    public struct Plan: Equatable, Sendable {
        /// Seconds from the start; nil for a live stream.
        public var start: Double?
        public var rate: Double = 1
        public var paused = false
        public var audio: Track?
        public var sub: Sub = .unknown

        public init(start: Double? = nil, rate: Double = 1, paused: Bool = false, audio: Track? = nil,
                    sub: Sub = .unknown) {
            self.start = start
            self.rate = rate
            self.paused = paused
            self.audio = audio
            self.sub = sub
        }

        /// As spec/move.json writes it.
        public var json: [String: Any] {
            let sub: Any
            switch self.sub {
            case .unknown: sub = NSNull()
            case .off: sub = "off"
            case let .track(t): sub = t.json
            }
            return ["start": start.map { $0 as Any } ?? NSNull(), "rate": rate, "paused": paused,
                    "audio": audio.map { $0.json as Any } ?? NSNull(), "sub": sub]
        }
    }

    /// A JSON number (not a boolean), finite.
    private static func num(_ any: Any?) -> Double? {
        guard let n = any as? NSNumber, !isBool(n) else { return nil }
        return n.doubleValue.isFinite ? n.doubleValue : nil
    }

    private static func isBool(_ any: Any?) -> Bool {
        guard let n = any as? NSNumber else { return false }
        return CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID()
    }

    /// The track of `kind` ("audio", "sub") whose id is selected in a media_state.
    private static func selected(_ state: [String: Any], _ kind: String, _ id: String) -> Track? {
        let list = (state["tracks"] as? [String: Any])?[kind] as? [[String: Any]] ?? []
        return list.first { $0["id"] as? String == id }.map {
            Track(lang: $0["lang"] as? String, label: $0["label"] as? String)
        }
    }

    /// What the new TV is asked to start, from the old one's last media_state (as JSON), heard `elapsed` seconds ago,
    /// for a TV reached by `way`: the position moved on while it played, the speed where the way keeps it (Luch and
    /// Cast), paused as it was, and the selected tracks by language and label.
    public static func plan(_ state: [String: Any], way: String, elapsed: TimeInterval) -> Plan {
        let rate = num(state["rate"]).flatMap { $0 > 0 ? $0 : nil } ?? 1
        var start: Double?
        if !(isBool(state["live"]) && state["live"] as? Bool == true) {
            var at = num(state["pos"]) ?? 0
            if state["state"] as? String == "playing" { at += rate * elapsed }
            if let dur = num(state["dur"]), dur > 0 { at = min(at, dur) }
            start = (max(at, 0) * 1000).rounded() / 1000
        }
        let sel = state["sel"] as? [String: Any] ?? [:]
        var sub = Sub.unknown
        if sel.keys.contains("sub") {
            if sel["sub"] is NSNull {
                sub = .off
            } else if let id = sel["sub"] as? String, let t = selected(state, "sub", id) {
                sub = .track(t)
            }
        }
        return Plan(start: start, rate: way == "luch" || way == "cast" ? rate : 1,
                    paused: state["state"] as? String == "paused",
                    audio: (sel["audio"] as? String).flatMap { selected(state, "audio", $0) }, sub: sub)
    }

    /// The same from a typed media_state.
    public static func plan(_ state: MediaStatePayload, way: String, elapsed: TimeInterval) -> Plan {
        plan(json(state), way: way, elapsed: elapsed)
    }

    /// A typed media_state as JSON. The typed `sel` drops a `"sub": null`; a receiver writes `sel` with both keys
    /// (PROTOCOL.md 4b), so a `sel` without a subtitle is subtitles off.
    public static func json(_ state: MediaStatePayload) -> [String: Any] {
        var d = Message.mediaState(state).dictionary.jsonObject as? [String: Any] ?? [:]
        if var sel = d["sel"] as? [String: Any], sel["sub"] == nil {
            sel["sub"] = NSNull()
            d["sel"] = sel
        }
        return d
    }
}

// MARK: - the tracks on the new TV

extension Handover {
    /// A language's own part (before `-` or `_`), lowercased: `en-US` and `EN` are the same language. `und` and an
    /// empty tag are no language.
    private static func language(_ tag: String) -> String? {
        let l = String(tag.split(separator: "-", omittingEmptySubsequences: false)[0]
            .split(separator: "_", omittingEmptySubsequences: false)[0]).lowercased()
        return l.isEmpty || l == "und" ? nil : l
    }

    /// The id of the track among `list` that is `want`: the same language and label, else the first of the
    /// language; by label alone when `want` has no language.
    private static func matching(_ want: Track, _ list: [[String: Any]]) -> String? {
        let sameLabel = { (t: [String: Any]) in want.label != nil && t["label"] as? String == want.label }
        let found: [String: Any]?
        if let lang = want.lang.flatMap(language) {
            let same = list.filter { ($0["lang"] as? String).flatMap(language) == lang }
            found = same.first(where: sameLabel) ?? same.first
        } else {
            found = list.first(where: sameLabel)
        }
        return found?["id"] as? String
    }

    /// The media_cmds that give the new TV the tracks of `plan`, from a media_state of it (as JSON) that lists its
    /// tracks: nothing for a track it does not have or has selected already. Subtitles off is `"id": null`.
    public static func tracks(_ plan: Plan, state: [String: Any]) -> [MediaCmdPayload] {
        let tracks = state["tracks"] as? [String: Any] ?? [:]
        let sel = state["sel"] as? [String: Any] ?? [:]
        let list = { (kind: String) in tracks[kind] as? [[String: Any]] ?? [] }
        var out: [MediaCmdPayload] = []
        if let want = plan.audio, let id = matching(want, list("audio")), sel["audio"] as? String != id {
            out.append(MediaCmdPayload(do: "audio", id: id))
        }
        switch plan.sub {
        case .off where sel["sub"] is String:
            var off = MediaCmdPayload(do: "sub")
            off.extra["id"] = .null
            out.append(off)
        case let .track(want):
            if let id = matching(want, list("sub")), sel["sub"] as? String != id {
                out.append(MediaCmdPayload(do: "sub", id: id))
            }
        default:
            break
        }
        return out
    }

    /// The same from a typed media_state.
    public static func tracks(_ plan: Plan, state: MediaStatePayload) -> [MediaCmdPayload] {
        tracks(plan, state: json(state))
    }
}
