// Previous and next episode between the browser extension and Luch.app (PROTOCOL.md 4b, "Episodes"), for luchctl's
// NativeHost; the same messages as luch-linux's luchctl/src/native.rs and luch-win's browser.rs.
//
// The extension:  {"id":n,"op":"nav","receiver":R,"nav":{…}|null}      → {"id":n,"ok":true}
//                 {"id":n,"op":"nav","receiver":R,"failed":"why"}       → {"id":n,"ok":true}
//                 a cast's options may carry "nav": it goes on in the media message to a Luch receiver
// The host tells it, unasked: {"event":"go","receiver":R,"to":"next"|"prev"}  (the TV sent media_go)
//
// Luch.app's local socket (Caster.swift):
//   {"cmd":"media_nav","id":R,"nav":{…}|null,"host":H}   → {"ok":true}  media_nav to the receiver, when a Luch
//                                                          session is open; {"error":…} when H did not cast to it
//   {"cmd":"nav_failed","id":R,"detail":"why","host":H}  → {"ok":true}  error nav_failed for media_go to it; the same
//                                                          refusal
//   {"cmd":"media_state","id":R,"host":H}       → {"ok":true,"state":{…},"go":"next"|"prev"}: the host asks every
//                                                 second; `go`, once for each media_go, only to the host whose
//                                                 cast ({"cmd":"cast",…,"host":H}) the TV shows
// H is the host's own id for its life (`hostID`): with two browsers, each with its own host, the TV's ask goes to the
// one that cast, and another's polling neither sees nor takes it.
// Other TVs (Cast, AirPlay, DLNA) have no episodes: ok, nothing is sent.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum BrowserNav {
    /// The local command for the extension's `nav` op; nil for any other op.
    public static func local(_ req: [String: Any]) -> [String: Any]? {
        guard req["op"] as? String == "nav" else { return nil }
        let receiver = req["receiver"] as? String ?? ""
        if req.keys.contains("failed") {
            // Any `failed` is a failure; a reason that is not text gets luch-linux's words, and is cut at 300
            // characters (Unicode scalars, as Rust's `chars` counts them) as luch-linux and luch-win cut it.
            let why = req["failed"] as? String ?? "the page could not switch the episode"
            return ["cmd": "nav_failed", "id": receiver, "detail": String(String.UnicodeScalarView(why.unicodeScalars.prefix(300))),
                    "host": hostID]
        }
        return ["cmd": "media_nav", "id": receiver, "nav": req["nav"] as? [String: Any] ?? NSNull(), "host": hostID]
    }

    /// This host's id, for as long as it runs: its casts and its media_state polls carry it.
    public static let hostID = UUID().uuidString

    /// What the host asks Luch.app each second for a receiver it follows: its state, and the TV's media_go when this
    /// host cast what it shows.
    public static func state(_ receiver: String, host: String = hostID) -> [String: Any] {
        ["cmd": "media_state", "id": receiver, "host": host]
    }

    /// The event for the extension from `state`'s answer; nil when the TV asked for nothing.
    public static func event(_ receiver: String, _ answer: [String: Any]) -> [String: Any]? {
        guard let to = answer["go"] as? String, to == "next" || to == "prev" else { return nil }
        return ["event": "go", "receiver": receiver, "to": to]
    }
}
