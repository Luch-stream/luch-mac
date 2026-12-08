// The volume of a TV without Luch for the menu (PROTOCOL.md 4e, "Other TVs"): a Chromecast's from a GET_STATUS on a
// connection of its own, a DLNA renderer's from its RenderingControl. Neither has a battery. While something plays
// there for us, its session's last word is used instead (TVSession.volume).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchNet
import LuchProto

extension TVLevels {
    /// The levels `d` tells now, read onto `base` (what was known), or nil when it tells nothing in `timeout` (or is a
    /// kind that has no way to say).
    public static func of(_ d: Device, onto base: TVLevels = TVLevels(), timeout: Double = queryTimeout) -> TVLevels? {
        switch d.control {
        case .dlna(_, _, let rendering?):
            let rc = DLNA.Soap(url: rendering.url, type: rendering.type)
            let master = [("InstanceID", "0"), ("Channel", "Master")]
            let start = now()
            guard case .success(let body) = rc.call("GetVolume", master, timeout: timeout) else { return nil }
            var levels = base
            let left = max(0.1, timeout - (now() - start))
            let mute = (try? rc.call("GetMute", master, timeout: left).get()).flatMap { XML.text($0, "CurrentMute") }
            levels.apply(dlnaVolume: XML.text(body, "CurrentVolume"), mute: mute)
            return levels.isEmpty ? nil : levels
        default:
            guard d.kind == .cast, let status = castStatus(d, timeout: timeout) else { return nil }
            var levels = base
            levels.apply(castStatus: status)
            return levels.isEmpty ? nil : levels
        }
    }

    /// The `volume` a session tells (Luch's {"level","muted"}), as levels.
    public init(_ v: VolumePayload) {
        self.init()
        var m: [String: Any] = ["t": "volume"]
        if let level = v.level { m["level"] = level }
        if let muted = v.muted { m["muted"] = muted }
        apply(message: m)
    }

    /// A Chromecast's RECEIVER_STATUS `status`: CONNECT, GET_STATUS, the answer, CLOSE.
    static func castStatus(_ d: Device, timeout: Double) -> [String: Any]? {
        let start = now()
        guard let ch = try? CastV2.Channel(host: d.address, port: d.port, timeout: timeout) else { return nil }
        defer {
            ch.send(CastV2.platform, CastV2.nsConnection, ["type": "CLOSE"])
            ch.stream.close()
        }
        guard ch.send(CastV2.platform, CastV2.nsConnection, ["type": "CONNECT"]),
              let id = ch.request(CastV2.platform, CastV2.nsReceiver, ["type": "GET_STATUS"]),
              let answer = try? ch.answer(id, within: max(0.1, timeout - (now() - start))),
              answer["type"] as? String == "RECEIVER_STATUS" else { return nil }
        return answer["status"] as? [String: Any]
    }
}
