// Previous and next episode (PROTOCOL.md 4b, "Episodes"): the `nav` a page gave, made fit for the TV before it goes
// on in `media` or `media_nav`. The page is not trusted: its text is shown on the TV's buttons, so each text field
// becomes one line without control or direction-changing characters, of a bounded length, and only the fields
// protocol/schema/media_nav.json knows go on.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum EpisodeNav {
    /// The longest title or series name passed on (the schema allows 300).
    public static let maxTitle = 200
    /// The longest reason for nav_failed passed on, as luch-linux's luchctl and luch-win's browser.rs cut it.
    public static let maxReason = 300

    /// `text` as one line: line breaks, C0 and C1 controls, and the bidirectional marks, embeddings, overrides and
    /// isolates (U+200E/F, U+202A-202E, U+2066-2069, U+061C) become a space; trimmed, at most `limit` characters
    /// (Unicode scalars, as Rust's `chars` counts them).
    public static func text(_ text: String, limit: Int) -> String {
        var out = String.UnicodeScalarView()
        for u in text.unicodeScalars {
            out.append(unsafe(u) ? " " : u)
        }
        let line = String(out).trimmingCharacters(in: .whitespaces)
        return String(String.UnicodeScalarView(line.unicodeScalars.prefix(limit)))
            .trimmingCharacters(in: .whitespaces)
    }

    private static func unsafe(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0x061C: return true
        default: return false
        }
    }

    /// The page's nav as the TV is sent it: `.null` stays (no other episodes); an object keeps the schema's fields
    /// with values of their types, its text cleaned (`text`); anything else is no nav (`.null`).
    public static func clean(_ nav: JSONValue) -> JSONValue {
        guard case let .object(o) = nav else { return .null }
        var out = episode(o)
        if let show = o["show"]?.string { out["show"] = .string(text(show, limit: maxTitle)) }
        if let at = number(o["outro_at"]) { out["outro_at"] = at }
        if let by = o["by"]?.string, by.range(of: "^[a-z0-9_.-]{1,40}$", options: .regularExpression) != nil {
            out["by"] = .string(by)
        }
        for side in ["prev", "next"] {
            switch o[side] {
            case let .object(e)?: out[side] = .object(episode(e))
            case .null?: out[side] = .null
            default: break
            }
        }
        return .object(out)
    }

    /// An episode's own fields: season, episode, title.
    private static func episode(_ o: [String: JSONValue]) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for key in ["season", "episode"] {
            if let n = number(o[key]) { out[key] = n }
        }
        if let title = o["title"]?.string { out["title"] = .string(text(title, limit: maxTitle)) }
        return out
    }

    /// A number of at least 0, or null as given; nil (left out) for anything else.
    private static func number(_ v: JSONValue?) -> JSONValue? {
        switch v {
        case let .int(i)? where i >= 0: return .int(i)
        case let .double(d)? where d >= 0 && d.isFinite: return .double(d)
        case .null?: return .null
        default: return nil
        }
    }
}
