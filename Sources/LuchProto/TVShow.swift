// What the TV shows, next to its name in the menu, and the controls for it (PROTOCOL.md 4o): "▶ showing Big Buck Bunny
// from Linux Laptop", then Pause, Back 10 s, Forward 10 s, Stop the show. From the welcome of the short query (whole
// to a paired sender, only busy or none on the plain port) and the show_state a paired connection is pushed. The text
// and the buttons are the same on every sender (luch-parity spec/show.json).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// The show next to a TV's name (the gallery's TVShow is a slideshow sent to the TV: another thing).
public struct TVShowing: Equatable, Sendable {
    /// none, busy, mirror, audio, media, photo, doc or app (one of the TV's own apps a sender opened); nil when nothing is known (or an older receiver said nothing).
    public var kind: String?
    public var fromID: String?
    public var fromName: String?
    public var title: String?
    /// loading, playing or paused.
    public var state: String?
    /// The photo or page shown, from 0, and how many.
    public var at: Int?
    public var of: Int?
    /// The media_cmd do's that work on it now; empty when `can` was missing or not a list.
    public var can: [String] = []

    public init() {}

    static let kinds: Set<String> = ["none", "busy", "mirror", "audio", "media", "photo", "doc", "app"]
    /// What a show without a title is called, by kind.
    static let unnamed = ["mirror": "screen", "audio": "sound", "media": "video", "photo": "photos", "doc": "document",
                          "app": "an app"]
    /// Why a session of this sender ended when another device stopped its show (a stop with reason
    /// stopped_elsewhere), the stopper's name after it.
    public static let stoppedElsewhere = "stopped_elsewhere: "
    /// A title or a name is cut to this many code points.
    public static let maxText = 60

    // MARK: - reading

    /// A whole welcome: its `show` replaces what was known; a welcome without one (an older receiver) clears it.
    public mutating func apply(welcome w: [String: Any]) {
        self = Self.read(w["show"])
    }

    /// A pushed line: a `show_state` with a show replaces what was known; anything else changes nothing.
    public mutating func apply(message m: [String: Any]) {
        guard m["t"] as? String == "show_state", m["show"] is [String: Any] else { return }
        self = Self.read(m["show"])
    }

    /// The same for a typed message, as a session reads it.
    public mutating func apply(message m: Message) {
        apply(message: m.dictionary.jsonObject as? [String: Any] ?? [:])
    }

    /// A query of the TV failed `heardAgo` seconds after the show was last heard: kept while younger than 2 minutes,
    /// cleared after, as the levels (TVLevels.keepFor).
    public mutating func queryFailed(heardAgo: TimeInterval) {
        if heardAgo >= TVLevels.keepFor { self = TVShowing() }
    }

    /// A show object as the table reads it: a field of the wrong type is absent; an unknown kind is no show.
    static func read(_ any: Any?) -> TVShowing {
        var s = TVShowing()
        guard let o = any as? [String: Any], let kind = o["kind"] as? String, kinds.contains(kind) else { return s }
        s.kind = kind
        if let from = o["from"] as? [String: Any] {
            s.fromID = from["id"] as? String
            s.fromName = from["name"] as? String
        }
        s.title = o["title"] as? String
        s.state = o["state"] as? String
        s.at = whole(o["at"])
        s.of = whole(o["of"])
        s.can = (o["can"] as? [Any])?.compactMap { $0 as? String } ?? []
        return s
    }

    /// A JSON whole number, not a boolean.
    private static func whole(_ any: Any?) -> Int? {
        guard let n = any as? NSNumber, CFGetTypeID(n as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite && d == d.rounded() && abs(d) < 1e15 ? Int(d) : nil
    }

    // MARK: - what it says

    /// Whether something is shown that a line tells of (busy included).
    public var isShown: Bool { kind != nil && kind != "none" }

    /// `▶ showing <what> from <who>`, `⏸ paused ...` when paused, `▶ busy`, or "" when nothing is shown. `ownID`:
    /// this sender's own id, so that its own show says "this device".
    public func text(ownID: String) -> String {
        guard let kind, kind != "none" else { return "" }
        if kind == "busy" { return "▶ busy" }
        var what = Self.cut(title ?? "")
        if what.isEmpty { what = Self.unnamed[kind] ?? kind }
        if kind == "photo" || kind == "doc", let at, let of { what += " \(at + 1)/\(of)" }
        let who: String
        if let fromID, fromID == ownID {
            who = "this device"
        } else {
            let name = Self.cut(fromName ?? "")
            who = name.isEmpty ? "another device" : name
        }
        return (state == "paused" ? "⏸ paused " : "▶ showing ") + what + " from " + who
    }

    /// Cleaned by the shared text rule, then cut to 60 code points with … when cut.
    public static func cut(_ s: String) -> String {
        let line = OneLine.text(s, limit: Int.max)
        guard line.unicodeScalars.count > maxText else { return line }
        return OneLine.text(line, limit: maxText) + "…"
    }

    /// One control of the TV's menu: the media_cmd it sends and its words.
    public struct Button: Equatable, Sendable {
        public var `do`: String
        /// Seconds, for skip.
        public var by: Int?
        public var label: String

        public init(_ action: String, by: Int? = nil, _ label: String) {
            self.do = action
            self.by = by
            self.label = label
        }

        /// The message it sends.
        public var command: MediaCmdPayload {
            MediaCmdPayload(by: by.map(Double.init), do: self.do)
        }
    }

    /// The controls, in order and only what `can` has: Previous, Play or Pause (as play or pause when `can` has it,
    /// else as toggle), Back 10 s, Forward 10 s, Next, Stop the show. None for busy or nothing shown.
    public var buttons: [Button] {
        guard isShown, kind != "busy" else { return [] }
        var out: [Button] = []
        if can.contains("prev") { out.append(Button("prev", "Previous")) }
        let paused = state == "paused"
        let want = paused ? "play" : "pause"
        if let send = [want, "toggle"].first(where: can.contains) {
            out.append(Button(send, paused ? "Play" : "Pause"))
        }
        if can.contains("skip") {
            out.append(Button("skip", by: -10, "Back 10 s"))
            out.append(Button("skip", by: 10, "Forward 10 s"))
        }
        if can.contains("next") { out.append(Button("next", "Next")) }
        if can.contains("stop") { out.append(Button("stop", "Stop the show")) }
        return out
    }
}
