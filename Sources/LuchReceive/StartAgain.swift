// A `start` after the first on the same connection (PROTOCOL.md 4, "A start again"): the sender changed its codec
// or size, because an encoder refused or broke, or for a new size. The decoder is made anew for it; the log says
// what changed, so a second start reads as that and not as a new show.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum StartAgain {
    /// A picture's codec and size, as a start gives them.
    public typealias Picture = (codec: String, width: Int, height: Int)

    /// `start again in this session: video/hevc 1920x1080 -> video/avc 1920x1080; decoder reopened`, or nil for the
    /// first start of a session (`from` nil).
    public static func line(from old: Picture?, to new: Picture) -> String? {
        guard let old else { return nil }
        return "start again in this session: \(old.codec) \(old.width)x\(old.height) -> "
            + "\(new.codec) \(new.width)x\(new.height); decoder reopened"
    }
}
