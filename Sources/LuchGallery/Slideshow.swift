// The slideshow is the phone's: the protocol has none, so the phone turns the TV's list with `photo_index` (or sends
// the next video) every few seconds. A video plays to its end before the next thing; the last item ends the show
// unless it loops.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct Slideshow: Equatable, Sendable {
    public var interval: TimeInterval
    public var loops: Bool
    /// When the thing up now came up.
    public private(set) var since: Date

    public init(interval: TimeInterval = 5, loops: Bool = true, since: Date = Date()) {
        self.interval = interval
        self.loops = loops
        self.since = since
    }

    /// Something else came up (the phone, the TV or the slideshow turned): its time starts now.
    public mutating func restart(at now: Date = Date()) { since = now }

    /// Where to go at `now` from `position` of `count`, or nil to stay. A photo stays `interval`; a video until the
    /// receiver says it ended (`videoEnded`).
    public func next(at now: Date, position: Int, count: Int, isVideo: Bool, videoEnded: Bool) -> Int? {
        guard count > 1 else { return nil }
        if isVideo ? !videoEnded : now.timeIntervalSince(since) < interval { return nil }
        if position + 1 < count { return position + 1 }
        return loops ? 0 : nil
    }
}
