// What the TV is given while a phone pages through its gallery (PROTOCOL.md 4a, 4b), as the Android sender does it
// (luch-android GalleryShow): a photo goes as a list of photos around it, with it up, so the next ones are turned with
// a `photo_index` and the TV's remote can page on; a video goes alone as media. Videos are left out of a photo list:
// the receiver shows pictures only.
// SPDX-License-Identifier: GPL-3.0-or-later

/// One thing sent: a photo list (`positions` in the gallery, `index` the one up) or one video.
public struct ShowStep: Equatable, Sendable {
    public let video: Bool
    public let positions: [Int]
    public let index: Int

    public init(video: Bool, positions: [Int], index: Int) {
        self.video = video
        self.positions = positions
        self.index = index
    }

    /// The gallery position that is up on the TV.
    public var up: Int { positions[index] }

    /// Where gallery position `p` is in this list; nil when it is not in it.
    public func index(of p: Int) -> Int? { positions.firstIndex(of: p) }

    /// The same list with another photo up (the TV or the phone turned).
    public func turned(to i: Int) -> ShowStep { ShowStep(video: video, positions: positions, index: i) }
}

/// What turning to a position does: nothing, a turn within the list on the TV, or a new thing sent.
public enum ShowTurn: Equatable, Sendable {
    case nothing
    /// `photo_index` to this.
    case index(Int)
    case send(ShowStep)
}

public enum ShowPlan {
    /// PROTOCOL.md 4a: at most 200 items in a photo list.
    public static let max = 200

    /// What shows `video[position]` on the TV: up to `max` photos around it, or the video alone. `video` says for each
    /// gallery position whether it is a video.
    public static func at(_ video: [Bool], _ position: Int, max: Int = ShowPlan.max) -> ShowStep {
        if video[position] { return ShowStep(video: true, positions: [position], index: 0) }
        // About as many before as after, more on one side where the other ends; videos skipped.
        var before: [Int] = [], after: [Int] = []
        let half = (max - 1) / 2
        var back = position - 1, fwd = position + 1
        while before.count < half && back >= 0 {
            if !video[back] { before.append(back) }
            back -= 1
        }
        while before.count + after.count + 1 < max && fwd < video.count {
            if !video[fwd] { after.append(fwd) }
            fwd += 1
        }
        while before.count + after.count + 1 < max && back >= 0 {
            if !video[back] { before.append(back) }
            back -= 1
        }
        return ShowStep(video: false, positions: before.reversed() + [position] + after, index: before.count)
    }

    /// The phone turned to `position` while `shown` is on the TV (nil: nothing yet). A photo in the list on the TV is
    /// turned to there; anything else is sent anew.
    public static func turn(_ shown: ShowStep?, _ video: [Bool], to position: Int, max: Int = ShowPlan.max) -> ShowTurn {
        if let shown {
            if shown.up == position { return .nothing }
            if !shown.video, let i = shown.index(of: position) { return .index(i) }
        }
        return .send(at(video, position, max: max))
    }
}
