// Previous and next episode (PROTOCOL.md 4b, "Episodes"): the `nav` a page gave, made fit for the TV before it goes
// on in `media` or `media_nav`. The page is not trusted: its text is shown on the TV's buttons, so each text field
// becomes one line without control or direction-changing characters, of a bounded length, and only the fields
// protocol/schema/media_nav.json knows go on.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum EpisodeNav {
    /// The longest text passed on: a title, an episode's title, the series' name (the shared rule, PROTOCOL.md 4b).
    public static let maxText = 200
    /// The longest reason for nav_failed passed on, as luch-linux's luchctl and luch-win's browser.rs cut it.
    public static let maxReason = 300
    /// The largest number passed on (2^53−1): a receiver reading numbers as doubles holds no larger one exactly.
    public static let maxNumber = 9_007_199_254_740_991

    /// `text` as one line: C0 and C1 controls, line and paragraph separators, zero-width and invisible characters
    /// (U+200B-200D, U+2060-2065, U+FEFF, U+FFF9-FFFB) and the bidirectional marks, embeddings, overrides and isolates
    /// (U+200E/F, U+202A-202E, U+2066-2069, U+061C) become a space; runs of whitespace become one space; trimmed; at
    /// most `limit` code points (Unicode scalars, as Rust's `chars` counts them), trimmed again after the cut.
    public static func text(_ text: String, limit: Int) -> String {
        var out = String.UnicodeScalarView()
        var space = true // at the start: what would be a leading space is left out
        for u in text.unicodeScalars {
            if invisible(u) || u.properties.isWhitespace {
                if !space { out.append(" ") }
                space = true
            } else {
                out.append(u)
                space = false
            }
        }
        let cut = String(String.UnicodeScalarView(out.prefix(limit)))
        return cut.hasSuffix(" ") ? String(cut.dropLast()) : cut
    }

    private static func invisible(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029, 0x200B...0x200F, 0x2060...0x2065, 0xFEFF, 0xFFF9...0xFFFB,
             0x202A...0x202E, 0x2066...0x2069, 0x061C:
            return true
        default:
            return false
        }
    }

    /// The page's nav as the TV is sent it (the shared rule, PROTOCOL.md 4b): `.null` stays (no other episodes); an
    /// object keeps only show, title, season, episode, outro_at, by, prev and next, each of its type; anything else is
    /// no nav (`.null`).
    public static func clean(_ nav: JSONValue) -> JSONValue {
        guard case let .object(o) = nav else { return .null }
        var out = episode(o)
        if let show = line(o["show"]) { out["show"] = .string(show) }
        if let at = number(o["outro_at"]) { out["outro_at"] = at }
        if let by = o["by"]?.string?.lowercased(), by.range(of: "^[a-z0-9_.-]{1,40}$", options: .regularExpression) != nil {
            out["by"] = .string(by)
        }
        for side in ["prev", "next"] where o[side] != nil {
            // An episode, or null: anything else there is none.
            if case let .object(e)? = o[side] { out[side] = .object(episode(e)) } else { out[side] = .null }
        }
        return .object(out)
    }

    /// An episode's own fields: season, episode, title.
    private static func episode(_ o: [String: JSONValue]) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for key in ["season", "episode"] {
            if let n = number(o[key]) { out[key] = n }
        }
        if let title = line(o["title"]) { out["title"] = .string(title) }
        return out
    }

    /// A text field cleaned (`text`); nil, the field left out, when it is not text or nothing is left of it.
    private static func line(_ v: JSONValue?) -> String? {
        guard let s = v?.string else { return nil }
        let t = text(s, limit: maxText)
        return t.isEmpty ? nil : t
    }

    /// A JSON number, finite, from 0 to 2^53−1, or null as given; nil (left out) for anything else, a number as text
    /// or a boolean too.
    private static func number(_ v: JSONValue?) -> JSONValue? {
        switch v {
        case let .int(i)? where i >= 0 && i <= maxNumber: return .int(i)
        case let .double(d)? where d.isFinite && d >= 0 && d <= Double(maxNumber): return .double(d)
        case .null?: return .null
        default: return nil
        }
    }
}
