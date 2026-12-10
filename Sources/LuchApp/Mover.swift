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

/// What a move does to the TVs and the person: the Caster's commands for media, the app's mirror for a mirror, a fake
/// in the tests. Called on the move's own queue, one at a time; `startNew` may wait.
protocol MoveSteps: AnyObject {
    /// Starts the show on the new TV and waits for it to take the request.
    func startNew() -> MoveStart
    func stopNew()
    func stopOld()
    /// A track asked of the new TV.
    func track(_ cmd: MediaCmdPayload)
    func say(_ words: String, moved: Bool)
}

enum MoveStart: Equatable {
    /// Taken: its media_states will tell when it plays.
    case waits
    /// It shows already (a mirror whose session is up).
    case shows
    /// Refused, in words.
    case refused(String)
}

/// One move from the TV named `from` to the one named `to`. Feed it the new TV's media_states (`heardNew`) and the end
/// of the old show (`oldEnded`); `done` is told once, with whether it moved and the words said.
/// `@unchecked Sendable`: its state is only touched on `queue`.
final class Move: @unchecked Sendable {
    private let queue = DispatchQueue(label: "luch.move")
    private var h: Handover
    private let steps: MoveSteps
    /// What the new TV was asked, for its tracks; nil for a mirror.
    private let plan: Handover.Plan?
    private var tracksAsked: Bool
    private let within: TimeInterval
    private let oneSession: Bool
    private var finished = false
    var done: ((Bool, String) -> Void)?

    /// `oneSession`: the old show ends as the new one starts (this Mac holds one mirror at a time), so nothing is
    /// stopped after and a failure leaves out "Still on".
    init(from: String, to: String, plan: Handover.Plan?, steps: MoveSteps, within: TimeInterval = Handover.timeout,
         oneSession: Bool = false) {
        h = Handover(from: from, to: to)
        self.steps = steps
        self.plan = plan
        tracksAsked = plan == nil
        self.within = within
        self.oneSession = oneSession
    }

    func begin() {
        queue.async { [self] in
            if oneSession { _ = h.oldGone() }
            run(h.start())
        }
    }

    /// A media_state of the new TV (as JSON).
    func heardNew(_ state: [String: Any]) {
        queue.async { [self] in
            guard !h.over else { return }
            // Its tracks once, on the first state that lists them: later the person's own choice there stays.
            if !tracksAsked, state["tracks"] is [String: Any], let plan {
                tracksAsked = true
                Handover.tracks(plan, state: state).forEach(steps.track)
            }
            let detail = state["detail"] as? String
            switch state["state"] as? String ?? "" {
            // Stopped there (its remote, another sender) before it played: a refusal.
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
                switch steps.startNew() {
                case .shows: todo += h.newState("playing")
                case let .refused(why): todo += h.failed(why)
                case .waits:
                    // The time counts from when the new TV took the request, not from the ask.
                    queue.asyncAfter(deadline: .now() + within) { [self] in run(h.timedOut()) }
                }
            case .stopOld: steps.stopOld()
            case .stopNew: steps.stopNew()
            case let .say(words):
                let moved = words.hasPrefix("Moved to ")
                steps.say(words, moved: moved)
                if !finished {
                    finished = true
                    done?(moved, words)
                }
            }
        }
    }
}

/// The app's side of moves: the TVs offered, and a cast moved through the Caster.
enum Mover {
    /// The ways this Mac shows its screen on (TVMirroring.way, a Luch receiver's own): DLNA shows no screen.
    static let mirrors = ["luch", "cast", "miracast", "airplay"]

    /// The menu's rows as Handover's TVs: their ways best first, a Luch receiver's welcome modes once a session heard it.
    static func tvs(_ rows: [Receiver], caster: Caster) -> [Handover.TV] {
        let groups = caster.tvs.groups(luch: Caster.entries(rows))
        return rows.filter { $0.service != "web" }.map { r in
            var ways: [String] = []
            for w in groups.first(where: { $0.contains { $0.id == r.id } }) ?? [] where !ways.contains(w.kind.rawValue) {
                ways.append(w.kind.rawValue)
            }
            if ways.isEmpty { ways = [TVKind.of(r.id).rawValue] }
            return Handover.TV(id: r.id, name: r.name, ways: ways, modes: caster.existing(r.id)?.welcome.modes)
        }
    }

    /// The entries under row `on`'s "Move to" for a show of `kind`.
    static func targets(kind: String, on: String, rows: [Receiver], caster: Caster) -> [Handover.Item] {
        Handover.targets(kind: kind, on: on, tvs: tvs(rows, caster: caster), mirrors: mirrors)
    }

    /// The way a show of `kind` takes to `tv`: its best that takes it.
    static func way(_ kind: String, to tv: Handover.TV) -> String? {
        tv.ways.first { Handover.refusal(kind, way: $0, modes: tv.modes, mirrors: mirrors) == nil }
    }

    /// The state a move starts from: the old TV's last media_state and how long ago it was heard; before any, what was
    /// sent (its options' start, rate and paused), as just heard.
    static func startingState(_ last: (state: [String: Any], elapsed: TimeInterval)?, options: [String: Any])
        -> ([String: Any], TimeInterval) {
        if let last, last.state["state"] is String { return (last.state, last.elapsed) }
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
        return o
    }

    /// Moves the media this Mac cast to `from` on to `to`: the move under way, or the words why it cannot begin.
    static func media(from: Receiver, to: Receiver, rows: [Receiver], caster: Caster,
                      within: TimeInterval = Handover.timeout,
                      say: @escaping (String, Bool) -> Void) -> Result<Move, MoveRefused> {
        guard let cast = caster.lastCast(from.id), cast.kind == "media" else {
            return .failure(MoveRefused("nothing of this Mac's plays on \(from.name)"))
        }
        guard let tv = tvs(rows, caster: caster).first(where: { $0.id == to.id }), let way = way("media", to: tv) else {
            return .failure(MoveRefused("\(to.name) \(Handover.noVideo)"))
        }
        let (state, elapsed) = startingState(caster.lastState(from.id), options: cast.options)
        let plan = Handover.plan(state, way: way, elapsed: elapsed)
        var request: [String: Any] = ["cmd": "cast", "id": to.id, "items": cast.items,
                                      "options": options(cast.options, plan: plan, way: way, best: tv.ways.first)]
        if let host = cast.host { request["host"] = host }
        let steps = CastMove(caster: caster, from: from, to: to, rows: rows, request: request, say: say)
        let move = Move(from: from.name, to: to.name, plan: plan, steps: steps, within: within)
        let ear = caster.listen { [weak move] row, state in
            if row == to.id { move?.heardNew(state) } else if row == from.id, Caster.over(state) { move?.oldEnded() }
        }
        move.done = { [weak caster] _, _ in caster?.unlisten(ear) }
        move.begin()
        return .success(move)
    }
}

struct MoveRefused: Error {
    let words: String
    init(_ words: String) { self.words = words }
}

/// A cast moved through the Caster: the same local API commands the menu sends.
final class CastMove: MoveSteps {
    private let caster: Caster
    private let from: Receiver
    private let to: Receiver
    private let rows: [Receiver]
    private let request: [String: Any]
    private let words: (String, Bool) -> Void

    init(caster: Caster, from: Receiver, to: Receiver, rows: [Receiver], request: [String: Any],
         say: @escaping (String, Bool) -> Void) {
        self.caster = caster
        self.from = from
        self.to = to
        self.rows = rows
        self.request = request
        words = say
    }

    func startNew() -> MoveStart {
        let answer = caster.handle(request, receivers: rows)
        guard let error = answer["error"] as? String else { return .waits }
        return .refused(Plain.problem(error) ?? error)
    }

    func stopNew() { _ = caster.handle(["cmd": "stop_cast", "id": to.id], receivers: rows) }

    func stopOld() { _ = caster.handle(["cmd": "stop_cast", "id": from.id], receivers: rows) }

    func track(_ cmd: MediaCmdPayload) {
        // Subtitles off is `"id": null` on the wire.
        var media: [String: Any] = ["do": cmd.do ?? ""]
        if let id = cmd.id { media["id"] = id } else if cmd.extra["id"] != nil { media["id"] = NSNull() }
        _ = caster.handle(["cmd": "media_cmd", "id": to.id, "media": media], receivers: rows)
    }

    func say(_ words: String, moved: Bool) { self.words(words, moved) }
}
