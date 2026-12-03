// Following what the TV does on its own: a turn with its remote (`photo_index`), a video paused or sought there
// (`media_state`), the show left with Back (`stop`). The phone's pager follows the TV once for each turn the TV made,
// never for one the phone made, and not under a finger that is moving the pages (luch-android GalleryFollow).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

/// The pager's side: where to go after the TV turned.
public struct PageFollow: Sendable {
    private var seen = -1

    public init() {}

    /// A new show (or the pager opened): what the TV did before is not followed.
    public mutating func reset(_ tvTurns: Int) { seen = tvTurns }

    /// Where the pages go now, or nil to stay. `tvTurns`: the TV's turns so far; `upAt`: where the photo up on the TV
    /// is in the phone's list (nil: not in it); `at`: the page shown; `dragging`: a finger moves the pages (its own turn
    /// is sent when it lets go, and wins).
    public mutating func follow(tvTurns: Int, upAt: Int?, at: Int, dragging: Bool) -> Int? {
        if tvTurns == seen { return nil }
        if seen < 0 || tvTurns < seen {
            seen = tvTurns // the first look at this show
            return nil
        }
        seen = tvTurns
        guard !dragging, let upAt, upAt != at else { return nil }
        return upAt
    }
}

/// The video's clock on the phone: the receiver says where it is on every change and every 5 s while playing; in
/// between the position moves on by `rate` × the time since (PROTOCOL.md 4b, State).
public struct MediaClock: Equatable, Sendable {
    public var state: String
    public var pos: Double
    public var dur: Double?
    public var rate: Double
    public var live: Bool
    /// When `pos` was true.
    public var at: Date
    /// Who made the last change: "receiver" (its remote) or "sender".
    public var by: String?

    public init(state: String = "loading", pos: Double = 0, dur: Double? = nil, rate: Double = 1, live: Bool = false,
                at: Date = Date(), by: String? = nil) {
        self.state = state
        self.pos = pos
        self.dur = dur
        self.rate = rate
        self.live = live
        self.at = at
        self.by = by
    }

    public init(_ m: MediaStatePayload, at: Date = Date()) {
        self.init(state: m.state ?? "loading", pos: m.pos ?? 0, dur: m.dur, rate: m.rate ?? 1, live: m.live ?? false,
                  at: at, by: m.by)
    }

    public var playing: Bool { state == "playing" }

    /// Where the video is at `now`: moving only while it plays, never past its end.
    public func position(at now: Date = Date()) -> Double {
        guard playing else { return pos }
        let p = pos + max(0, now.timeIntervalSince(at)) * rate
        if let dur, dur > 0 { return min(p, dur) }
        return p
    }
}

/// What this phone has on the TV, kept from what it sent and what the receiver said since.
public struct TVShow: Sendable {
    /// What is up on the TV; nil when nothing of ours is shown.
    public private(set) var step: ShowStep?
    /// The TV's own turns in this show, which the pager follows (`PageFollow`).
    public private(set) var tvTurns = 0
    /// The video's state, when a video is shown and the receiver said something about it.
    public private(set) var clock: MediaClock?
    public private(set) var tracks: MediaTracks?
    public private(set) var selected: MediaSel?
    /// Why the show ended ("back", "ended", "replaced", "closed"...): set with `step` cleared.
    public private(set) var endedBy: String?
    /// How far into the photo up the TV looks; fitted after every turn.
    public private(set) var view: PhotoView?
    /// The TV's own zooms in this show (its remote), which the phone's view follows.
    public private(set) var tvZooms = 0
    /// False once the receiver answered `photo_view` with `unknown`: the phone stops sending it.
    public private(set) var zoomWorks = true

    public init() {}

    /// The phone sent `step` (and the receiver took it).
    public mutating func sent(_ step: ShowStep) {
        self.step = step
        endedBy = nil
        view = step.video ? nil : .fitted(step.index)
        if step.video {
            clock = MediaClock()
            tracks = nil
            selected = nil
        } else {
            clock = nil
        }
    }

    /// The phone turned the list on the TV with a `photo_index`.
    public mutating func turned(_ index: Int) {
        guard let s = step, !s.video, s.positions.indices.contains(index) else { return }
        step = s.turned(to: index)
        view = .fitted(index)
    }

    /// The phone pinched or dragged to `v`: the message to send, or nil when there is nothing to say (the same view,
    /// not the photo up, a video, a receiver without zoom).
    public mutating func zoomed(_ v: PhotoView) -> Message? {
        guard zoomWorks, let s = step, !s.video, v.index == s.index else { return nil }
        let c = v.clamped
        if let view, view.same(c) { return nil }
        view = c
        return c.message
    }

    /// A message from the receiver. Returns true when what the phone shows should change.
    @discardableResult
    public mutating func receive(_ m: Message, at now: Date = Date()) -> Bool {
        switch m {
        case let .photoIndex(p):
            guard let s = step, !s.video, let i = p.index, s.positions.indices.contains(i) else { return false }
            if i == s.index { return false }
            step = s.turned(to: i)
            view = .fitted(i)
            tvTurns += 1
            return true
        case .photoView:
            // The TV's remote zoomed: followed for the photo up only, never said back.
            guard let v = PhotoView(m), let s = step, !s.video, v.index == s.index else { return false }
            view = v.clamped
            tvZooms += 1
            return true
        case let .error(e) where e.code == "unknown" && e.for == "photo_view":
            zoomWorks = false
            return false
        case let .mediaState(st):
            guard step?.video == true else { return false }
            if st.state == "stopped" { return false }
            clock = MediaClock(st, at: now)
            if let t = st.tracks { tracks = t }
            if let sel = st.sel { selected = sel }
            return true
        case let .stop(stop):
            // A `stop` for a list that a newer one replaced is part of sending the new one, not the end.
            if stop.reason == "replaced" { return false }
            end(stop.reason ?? "receiver")
            return true
        default:
            return false
        }
    }

    public mutating func end(_ reason: String) {
        step = nil
        clock = nil
        tracks = nil
        selected = nil
        view = nil
        endedBy = reason
    }
}
