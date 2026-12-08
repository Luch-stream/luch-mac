// Previous and next episode between the browser extension and Luch.app (PROTOCOL.md 4b, "Episodes"), for luchctl's
// NativeHost; the same messages as luch-linux's luchctl/src/native.rs and luch-win's browser.rs.
//
// The extension:  {"id":n,"op":"nav","receiver":R,"nav":{…}|null}      → {"id":n,"ok":true}
//                 {"id":n,"op":"nav","receiver":R,"failed":"why"}       → {"id":n,"ok":true}
//                 a cast's options may carry "nav": it goes on in the media message to a Luch receiver
// The host tells it, unasked: {"event":"go","receiver":R,"to":"next"|"prev"}  (the TV sent media_go)
//
// Luch.app's local socket (Caster.swift):
//   {"cmd":"media_nav","id":R,"nav":{…}|null}   → {"ok":true}  media_nav to the receiver, when a Luch session is open
//   {"cmd":"nav_failed","id":R,"detail":"why"}  → {"ok":true}  error nav_failed for media_go to it
//   {"cmd":"media_go_take","id":R}              → {"ok":true,"to":"next"|"prev"} once for each media_go, else
//                                                 {"ok":true}; the host asks every second with media_state
// Other TVs (Cast, AirPlay, DLNA) have no episodes: ok, nothing is sent.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum BrowserNav {
    /// The local command for the extension's `nav` op; nil for any other op.
    public static func local(_ req: [String: Any]) -> [String: Any]? {
        guard req["op"] as? String == "nav" else { return nil }
        let receiver = req["receiver"] as? String ?? ""
        if req.keys.contains("failed") {
            return ["cmd": "nav_failed", "id": receiver, "detail": req["failed"] as? String ?? ""]
        }
        return ["cmd": "media_nav", "id": receiver, "nav": req["nav"] as? [String: Any] ?? NSNull()]
    }

    /// What the host asks Luch.app each second for a receiver it follows.
    public static func take(_ receiver: String) -> [String: Any] {
        ["cmd": "media_go_take", "id": receiver]
    }

    /// The event for the extension from `take`'s answer; nil when the TV asked for nothing.
    public static func event(_ receiver: String, _ answer: [String: Any]) -> [String: Any]? {
        guard let to = answer["to"] as? String, to == "next" || to == "prev" else { return nil }
        return ["event": "go", "receiver": receiver, "to": to]
    }
}
