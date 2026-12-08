// The `start` this Mac sends (PROTOCOL.md 4, 4d, 4k), built in one place so SchemaTests checks the very message the
// engine and a group send against protocol/schema/start.json.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchProto

public enum StartMessage {
    /// A session's `start`: mirroring when it has `video`, sound only otherwise; `group` for a member of a group,
    /// `watch_device` only when asked for (the receiver keeps a badge fresh for it, PROTOCOL.md 5).
    public static func make(video: StartVideoPayload?, audio: StartAudioPayload?, group: StartGroup? = nil,
                            watchDevice: Bool) -> StartPayload {
        StartPayload(audio: audio, group: group, mode: video == nil ? "audio" : "mirror", video: video,
                     watch_device: watchDevice ? true : nil)
    }
}
