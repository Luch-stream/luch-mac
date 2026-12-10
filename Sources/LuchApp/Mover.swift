// Moving this Mac's own show to another TV (PROTOCOL.md 4p, "Move to ▸"): which TVs a row's menu offers (LuchProto's
// Handover.targets over the rows the menu lists), what the new TV is asked to start, and the move itself: the new TV
// first, the old one stopped only once the new one plays, a refusal or 30 s leaving the old one as it was. The rule is
// Handover's (luch-parity spec/move.json); this file only feeds it what the app knows and does what it says.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchEngine
import LuchNet
import LuchProto
import LuchTV

/// What a move does to the TVs and the person: the Caster's commands for media (CastMove), the app's mirror for a
/// mirror (MirrorMove), a fake in the tests. Called on the move's own queue, one at a time; `startNew` may wait.
protocol MoveSteps: AnyObject {
    /// Starts the show on the new TV and waits for it to take the request.
    func startNew() -> MoveStart
    /// Whether the old show has really ended (a mirror's one session ends as the new one starts); asked after
    /// `startNew`.
    func oldIsGone() -> Bool
    func stopNew()
    func stopOld()
    /// A track asked of the new TV.
    func track(_ cmd: MediaCmdPayload)
    func say(_ words: String, moved: Bool)
}

extension MoveSteps {
    func oldIsGone() -> Bool { false }
}

enum MoveStart: Equatable {
    /// Taken: its media_states will tell when it plays.
    case waits
    /// It shows already (a mirror whose session is up).
    case shows
    /// Refused before the new TV took the request (the request itself refused, or the TV not reached), in words:
    /// nothing of the move plays there, so it is not stopped (spec/move.json).
    case refused(String)
    /// Taken, then failed there (a session that failed on it), in words: it is stopped.
    case failed(String)
    /// Taken, then not started within the time.
    case late
}

/// A clock that does not jump with the wall clock.
func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

/// One move from the TV named `from` to the one named `to`. Feed it the new TV's media_states (`heardNew`) and the end
/// of the old show (`oldEnded`); `done` is told once, with whether it moved and the words said, and `released` once it
/// listens no more (`tracksWindow` after a move, for tracks the new TV lists late).
/// `@unchecked Sendable`: its state is only touched on `queue`, `begun` under `lock`.
final class Move: @unchecked Sendable {
    /// How long after the move tracks the new TV lists late are still asked for.
    static let tracksWindow: TimeInterval = 5

    private let queue = DispatchQueue(label: "luch.move")
    private let lock = NSLock()
    private var begun = false
    private var h: Handover
    private let steps: MoveSteps
    /// What the new TV was asked, for its tracks; nil for a mirror.
    private let plan: Handover.Plan?
    private var tracksAsked: Bool
    private let within: TimeInterval
    private let tracksWindow: TimeInterval
    private var finished = false
    /// Until when tracks are still asked for after the move (uptime); nil before it moved or when it did not.
    private var tracksUntil: TimeInterval?
    var done: ((Bool, String) -> Void)?
    var released: (() -> Void)?

    init(from: String, to: String, plan: Handover.Plan?, steps: MoveSteps, within: TimeInterval = Handover.timeout,
         tracksWindow: TimeInterval = Move.tracksWindow) {
        h = Handover(from: from, to: to)
        self.steps = steps
        self.plan = plan
        tracksAsked = plan == nil
        self.within = within
        self.tracksWindow = tracksWindow
    }

    func begin() {
        lock.withLock { begun = true }
        queue.async { [self] in run(h.start()) }
    }

    /// Whether a state lists tracks: an empty list (a receiver still loading) does not.
    static func listsTracks(_ state: [String: Any]) -> Bool {
        guard let t = state["tracks"] as? [String: Any] else { return false }
        return ["audio", "sub"].contains { !((t[$0] as? [Any]) ?? []).isEmpty }
    }

    /// A media_state of the new TV (as JSON). One heard before the move began is an older show's, not its answer.
    func heardNew(_ state: [String: Any]) {
        guard lock.withLock({ begun }) else { return }
        queue.async { [self] in
            // Its tracks once, on the first state that lists some: later the person's own choice there stays.
            let open = !h.over || tracksUntil.map { uptime() < $0 } == true
            if !tracksAsked, open, Self.listsTracks(state), let plan {
                tracksAsked = true
                Handover.tracks(plan, state: state).forEach(steps.track)
            }
            guard !h.over else { return }
            let detail = state["detail"] as? String
            switch state["state"] as? String ?? "" {
            // Stopped there (its remote, another sender, its channel closed) before it played: a refusal.
            case "stopped": run(h.failed(detail))
            case let s: run(h.newState(s, detail: detail))
            }
        }
    }

    /// The old show ended or was stopped meanwhile.
    func oldEnded() {
        queue.async { [self] in run(h.oldGone()) }
    }

    private func run(_ first: [Handover.Did]) {
        var todo = first
        while !todo.isEmpty {
            switch todo.removeFirst() {
            case .startNew:
                let started = steps.startNew()
                if steps.oldIsGone() { todo += h.oldGone() }
                switch started {
                case .shows: todo += h.newState("playing")
                // The same words, but no stop for a start never taken: it would end what the TV shows for
                // someone else (or our own other show there).
                case let .refused(why): todo += h.failed(why).filter { $0 != .stopNew }
                case let .failed(why): todo += h.failed(why)
                case .late: todo += h.timedOut()
                case .waits:
                    // The time counts from when the new TV took the request, not from the ask.
                    queue.asyncAfter(deadline: .now() + within) { [self] in run(h.timedOut()) }
                }
            case .stopOld: steps.stopOld()
            case .stopNew: steps.stopNew()
            case let .say(words):
                let moved = words.hasPrefix("Moved to ")
                steps.say(words, moved: moved)
                guard !finished else { break }
                finished = true
                done?(moved, words)
                if moved && !tracksAsked {
                    tracksUntil = uptime() + tracksWindow
                    queue.asyncAfter(deadline: .now() + tracksWindow) { [self] in released?() }
                } else {
                    released?()
                }
            }
        }
    }
}

/// The TVs a move is under way on: one move of a TV at a time.
final class MoveRows: @unchecked Sendable {
    private let lock = NSLock()
    private var moving: Set<String> = []

    /// Takes `ids` for a move; false when one is in another move already.
    func claim(_ ids: [String]) -> Bool {
        lock.withLock {
            guard moving.isDisjoint(with: ids) else { return false }
            moving.formUnion(ids)
            return true
        }
    }

    func release(_ ids: [String]) {
        lock.withLock { moving.subtract(ids) }
    }

    func isMoving(_ id: String) -> Bool {
        lock.withLock { moving.contains(id) }
    }
}

/// The app's side of moves: the TVs offered, and a cast moved through the Caster.
enum Mover {
    /// The ways this Mac shows its screen on (TVMirroring.way, a Luch receiver's own): DLNA shows no screen.
    static let mirrors = ["luch", "cast", "miracast", "airplay"]
    /// The TVs moves are under way on.
    static let rows = MoveRows()

    /// Whether a way (a device's `Entry`) can take a show of `kind` at all: a video and the screen need something to
    /// look at, and what its device does (`can`), not only its kind.
    static func takes(_ e: Entry, _ kind: String) -> Bool {
        switch kind {
        case "media": return e.screen && e.can.contains("media")
        case "mirror": return e.screen && e.can.contains("mirror")
        default: return e.can.contains("audio")
        }
    }

    /// The menu's rows as Handover's TVs for a show of `kind`: their ways that can take it, best first, and a Luch
    /// receiver's welcome modes (`modes`) once a session heard it. A row whose ways none can take is greyed out.
    static func tvs(_ rows: [Receiver], groups: [[Entry]], kind: String, modes: (String) -> [String]?)
        -> [Handover.TV] {
        rows.filter { $0.service != "web" }.map { r in
            var ways: [String] = []
            if let group = groups.first(where: { $0.contains { $0.id == r.id } }) {
                for w in group where takes(w, kind) && !ways.contains(w.kind.rawValue) { ways.append(w.kind.rawValue) }
            } else {
                ways = [TVKind.of(r.id).rawValue]
            }
            return Handover.TV(id: r.id, name: r.name, ways: ways, modes: modes(r.id))
        }
    }

    static func tvs(_ rows: [Receiver], caster: Caster, kind: String) -> [Handover.TV] {
        tvs(rows, groups: caster.tvs.groups(luch: Caster.entries(rows)), kind: kind) {
            caster.existing($0)?.welcome.modes
        }
    }

    /// The entries under row `on`'s "Move to" for a show of `kind`.
    static func targets(kind: String, on: String, rows: [Receiver], caster: Caster) -> [Handover.Item] {
        Handover.targets(kind: kind, on: on, tvs: tvs(rows, caster: caster, kind: kind), mirrors: mirrors)
    }

    /// The way a show of `kind` takes to `tv`: the one picked by hand in "Other ways…" (WayPicks) when it takes it,
    /// else its best that does.
    static func way(_ kind: String, to tv: Handover.TV, picked: String?) -> String? {
        let ok = { (w: String) in Handover.refusal(kind, way: w, modes: tv.modes, mirrors: mirrors) == nil }
        if let picked, tv.ways.contains(picked), ok(picked) { return picked }
        return tv.ways.first(where: ok)
    }

    /// The state a move starts from: the old TV's last media_state and how long ago it was heard. Before any, or when
    /// it is this side's own (waiting for the screen, loading after it: no position), the media sent: its start, rate
    /// and paused, as `loading` just heard.
    static func startingState(_ last: (state: [String: Any], elapsed: TimeInterval)?, options: [String: Any])
        -> ([String: Any], TimeInterval) {
        if let last, last.state["state"] is String, last.state["pos"] != nil { return (last.state, last.elapsed) }
        let paused = options["paused"] as? Bool == true
        return (["state": paused ? "paused" : "loading", "pos": (options["start"] as? NSNumber)?.doubleValue ?? 0,
                 "rate": (options["rate"] as? NSNumber)?.doubleValue ?? 1], 0)
    }

    /// The cast's options for the new TV: the old ones (title, subtitles, headers, poster, episodes) started where the
    /// plan says, at its speed and paused as it was; `transport` the way taken when it is not the TV's best.
    static func options(_ old: [String: Any], plan: Handover.Plan, way: String, best: String?) -> [String: Any] {
        var o = old
        for k in ["transport", "start", "rate", "paused"] { o[k] = nil }
        if let s = plan.start, s > 0 { o["start"] = s }
        if plan.rate != 1 { o["rate"] = plan.rate }
        if plan.paused { o["paused"] = true }
        if way != best { o["transport"] = way }
        // Its start moves on by the time a conversion for the new TV takes to open (Convert.startedLater).
        o["moved"] = true
        return o
    }

    /// Moves the media this Mac cast to `from` on to `to`: the move under way, or the words why it cannot begin.
    /// `pairing(id, then)`: a Luch TV asks for its code; `then` once it is paired (the menu's pairPrompt.after).
    static func media(from: Receiver, to: Receiver, rows all: [Receiver], caster: Caster,
                      within: TimeInterval = Handover.timeout,
                      pairing: @escaping (String, @escaping () -> Void) -> Void,
                      say: @escaping (String, Bool) -> Void) -> Result<Move, MoveRefused> {
        guard let cast = caster.lastCast(from.id), cast.kind == "media" else {
            return .failure(MoveRefused("Nothing of this Mac's plays on \(from.name) to move"))
        }
        let cut = { (n: String) in TVShowing.cut(n).isEmpty ? "TV" : TVShowing.cut(n) }
        guard let tv = tvs(all, caster: caster, kind: "media").first(where: { $0.id == to.id }),
              let way = way("media", to: tv, picked: WayPicks.shared[to.id]) else {
            return .failure(MoveRefused("Could not move to \(cut(to.name)): \(Handover.noVideo). Still on \(cut(from.name))."))
        }
        guard rows.claim([from.id, to.id]) else {
            return .failure(MoveRefused("A move of \(cut(from.name)) or \(cut(to.name)) is under way"))
        }
        let (state, elapsed) = startingState(caster.lastState(from.id), options: cast.options)
        let plan = Handover.plan(state, way: way, elapsed: elapsed)
        var request: [String: Any] = ["cmd": "cast", "id": to.id, "items": cast.items,
                                      "options": options(cast.options, plan: plan, way: way, best: tv.ways.first)]
        // The browser's host that cast it keeps it: its episodes follow the show (Caster's moved_to).
        if let host = cast.host { request["host"] = host }
        let steps = CastMove(send: { [weak caster] in caster?.handle($0, receivers: all) ?? ["error": "Luch is quitting"] },
                             from: from.id, to: to.id, request: request, pairing: pairing, say: say)
        let move = Move(from: from.name, to: to.name, plan: plan, steps: steps, within: within)
        let ear = caster.listen { [weak move] row, state in
            if row == to.id { move?.heardNew(state) } else if row == from.id, Caster.over(state) { move?.oldEnded() }
        }
        move.done = { [weak caster] moved, _ in
            rows.release([from.id, to.id])
            if moved { caster?.moved(from: from.id, to: to.id) }
        }
        move.released = { [weak caster] in caster?.unlisten(ear) }
        move.begin()
        return .success(move)
    }
}

struct MoveRefused: Error {
    let words: String
    init(_ words: String) { self.words = words }
}

/// A cast moved through the Caster: the same local API commands the menu sends.
final class CastMove: MoveSteps, @unchecked Sendable {
    private let send: ([String: Any]) -> [String: Any]
    private let from: String
    private let to: String
    private let request: [String: Any]
    private let pairing: (String, @escaping () -> Void) -> Void
    private let pairWait: TimeInterval
    private let words: (String, Bool) -> Void

    /// `pairWait`: how long the person has to type a pairing code the new TV asks for; it is not the move's 30 s,
    /// which count from when the TV took the request.
    init(send: @escaping ([String: Any]) -> [String: Any], from: String, to: String, request: [String: Any],
         pairing: @escaping (String, @escaping () -> Void) -> Void, pairWait: TimeInterval = 120,
         say: @escaping (String, Bool) -> Void) {
        self.send = send
        self.from = from
        self.to = to
        self.request = request
        self.pairing = pairing
        self.pairWait = pairWait
        words = say
    }

    func startNew() -> MoveStart {
        var answer = send(request)
        if let error = answer["error"] as? String, error.contains("asks for pairing") {
            // A pairing question is no failure (PROTOCOL.md 4p): asked again once the code is typed.
            let paired = DispatchSemaphore(value: 0)
            pairing(to) { paired.signal() }
            guard paired.wait(timeout: .now() + pairWait) == .success else { return .refused("it was not paired") }
            answer = send(request)
        }
        guard let error = answer["error"] as? String else { return .waits }
        let why = Plain.problem(error) ?? error
        // Sent but not answered in time: it may start there late, so it is the move's to stop.
        return answer["sent"] as? Bool == true ? .failed(why) : .refused(why)
    }

    func stopNew() { _ = send(["cmd": "stop_cast", "id": to]) }

    func stopOld() { _ = send(["cmd": "stop_cast", "id": from]) }

    func track(_ cmd: MediaCmdPayload) {
        // Subtitles off is `"id": null` on the wire.
        var media: [String: Any] = ["do": cmd.do ?? ""]
        if let id = cmd.id { media["id"] = id } else if cmd.extra["id"] != nil { media["id"] = NSNull() }
        _ = send(["cmd": "media_cmd", "id": to, "media": media])
    }

    func say(_ words: String, moved: Bool) { self.words(words, moved) }
}

/// The mirror (or the sound alone) moved. This Mac holds one mirror at a time, so the new TV is probed first
/// (reachable, paired, shows a screen) and only then is the same way of showing started on it, which ends the old one.
/// `@unchecked Sendable`: its hooks are set once.
final class MirrorMove: MoveSteps, @unchecked Sendable {
    struct Hooks {
        /// Whether the new TV can take it: nil when it can, else why. May wait for a pairing code.
        var probe: () -> String?
        /// Starts the mirror on the new TV; told once whether it started (nil) or why not.
        var start: (@escaping (String?) -> Void) -> Void
        /// Whether the old mirror has really ended.
        var oldGone: () -> Bool
        /// Stops the new TV's mirror, if one runs there (never the old one's).
        var stopNew: () -> Void
    }

    private let hooks: Hooks
    private let within: TimeInterval
    private let words: (String, Bool) -> Void

    init(hooks: Hooks, within: TimeInterval = Handover.timeout, say: @escaping (String, Bool) -> Void) {
        self.hooks = hooks
        self.within = within
        words = say
    }

    func startNew() -> MoveStart {
        if let why = hooks.probe() { return .refused(why) }
        // The time counts from the probe's yes: the new TV took it, so a failure from here on stops it.
        let started = DispatchSemaphore(value: 0)
        let why = Handoff<String>()
        hooks.start { w in
            if let w { why.set(w) }
            started.signal()
        }
        guard started.wait(timeout: .now() + within) == .success else { return .late }
        return why.value.map { .failed($0) } ?? .shows
    }

    func oldIsGone() -> Bool { hooks.oldGone() }
    func stopNew() { hooks.stopNew() }
    /// Already ended by the new start.
    func stopOld() {}
    func track(_ cmd: MediaCmdPayload) {}
    func say(_ words: String, moved: Bool) { self.words(words, moved) }
}

/// Who waits for the next mirror's start: one attempt on one TV. Its start or failure is told to it only, once; a
/// mirror or move started meanwhile ends the wait. On the main thread.
final class MirrorWaiters {
    private var waiting: (row: String, token: UUID, told: (String?) -> Void)?

    /// Waits for the mirror on `row` to start: the attempt's token, which its own start carries.
    func wait(row: String, _ told: @escaping (String?) -> Void) -> UUID {
        startingOther(except: nil)
        let token = UUID()
        waiting = (row, token, told)
        return token
    }

    /// The attempt waiting on `row`, if one does (a pairing's retry carries it on).
    func token(for row: String) -> UUID? {
        waiting.flatMap { $0.row == row ? $0.token : nil }
    }

    /// A mirror starts that is not the attempt `token`: whoever waited is told it will not be theirs.
    func startingOther(except token: UUID?) {
        guard let w = waiting, w.token != token else { return }
        waiting = nil
        w.told("another show was started")
    }

    /// The mirror on `row` started (nil) or could not (why).
    func result(row: String, _ why: String?) {
        guard let w = waiting, w.row == row else { return }
        waiting = nil
        w.told(why)
    }
}
