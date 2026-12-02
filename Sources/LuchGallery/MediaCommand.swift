// The phone's video controls as `media_cmd` (PROTOCOL.md 4b). The receiver owns the playback: these only ask.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchProto

public enum MediaCommand {
    public static let rates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    public static func play() -> MediaCmdPayload { MediaCmdPayload(do: "play") }
    public static func pause() -> MediaCmdPayload { MediaCmdPayload(do: "pause") }
    public static func toggle() -> MediaCmdPayload { MediaCmdPayload(do: "toggle") }
    public static func state() -> MediaCmdPayload { MediaCmdPayload(do: "state") }

    /// To `pos` seconds, kept within the video.
    public static func seek(_ pos: Double, dur: Double?) -> MediaCmdPayload {
        var p = Swift.max(0, pos)
        if let dur, dur > 0 { p = Swift.min(p, dur) }
        return MediaCmdPayload(do: "seek", pos: p)
    }

    /// Back or on by `by` seconds from wherever the receiver is.
    public static func skip(_ by: Double) -> MediaCmdPayload { MediaCmdPayload(by: by, do: "skip") }

    public static func rate(_ r: Double) -> MediaCmdPayload { MediaCmdPayload(do: "rate", rate: r) }

    public static func audio(_ id: String) -> MediaCmdPayload { MediaCmdPayload(do: "audio", id: id) }

    /// Subtitles by track id; nil turns them off, which the protocol says as `"id": null`.
    public static func subtitles(_ id: String?) -> MediaCmdPayload {
        var c = MediaCmdPayload(do: "sub", id: id)
        if id == nil { c.extra["id"] = .null }
        return c
    }
}
