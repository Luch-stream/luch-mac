// "Move to ▸" (PROTOCOL.md 4p) in the app: the move's order on fake steps, and a cast moved between two fake Luch
// receivers through the Caster: the new TV asked where the old one was, its tracks by language, the old one stopped
// only once the new one plays, a refusal or the time running out leaving the old one as it was.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto
import XCTest
@testable import LuchApp
@testable import LuchCast
@testable import LuchNet
import LuchTV

/// A Luch receiver on a plain port: answers a hello with its welcome and a media with media_ready (or `refuse`, or
/// nothing when `silent`), keeps what it was sent, and says what the test tells it.
private final class FakeLuchTV: @unchecked Sendable {
    let id: String
    let name: String
    let port: UInt16
    private let listener: Int32
    private var client: Int32 = -1
    private let lock = NSLock()
    private var got: [[String: Any]] = []

    init(id: String, name: String, modes: [String] = ["media", "mirror"], refuse: [String: Any]? = nil,
         silent: Bool = false, afterReady: [[String: Any]] = []) {
        self.id = id
        self.name = name
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(listener, $0, &len) } }
        port = UInt16(bigEndian: a.sin_port)
        listen(listener, 1)
        Thread.detachNewThread { [self] in
            let c = accept(listener, nil, nil)
            guard c >= 0 else { return }
            lock.withLock { client = c }
            let input = FileHandle(fileDescriptor: c, closeOnDealloc: false)
            var buffer = Data()
            while true {
                let more = input.availableData
                if more.isEmpty { return }
                buffer.append(more)
                while let nl = buffer.firstIndex(of: 10) {
                    let one = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    guard let m = (try? JSONSerialization.jsonObject(with: one)) as? [String: Any] else { continue }
                    lock.withLock { got.append(m) }
                    switch m["t"] as? String {
                    case "hello": say(["t": "welcome", "v": 1, "name": name, "modes": modes])
                    case "media" where silent: break
                    case "media":
                        say(refuse ?? ["t": "media_ready"])
                        if refuse == nil { afterReady.forEach(say) }
                    default: break
                    }
                }
            }
        }
    }

    deinit {
        close(listener)
        if client >= 0 { close(client) }
    }

    func say(_ o: [String: Any]) {
        var d = try! JSONSerialization.data(withJSONObject: o)
        d.append(10)
        let c = lock.withLock { client }
        _ = d.withUnsafeBytes { write(c, $0.baseAddress, d.count) }
    }

    func heard(_ t: String) -> [[String: Any]] {
        lock.withLock { got.filter { $0["t"] as? String == t } }
    }

    var receiver: Receiver {
        Receiver(id: id, name: name, model: "", address: "127.0.0.1", interfaceName: "", interfaceIndex: 0, port: port,
                 service: "")
    }
}

/// A move's steps written down in order; the new TV answers its start as `start` says.
private final class FakeSteps: MoveSteps, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    let start: MoveStart
    /// Whether the old show is gone once the new one was asked (a mirror's one session).
    var gone = false

    init(_ start: MoveStart, gone: Bool = false) {
        self.start = start
        self.gone = gone
    }

    func oldIsGone() -> Bool { gone }

    private func put(_ s: String) { lock.withLock { log.append(s) } }
    var written: [String] { lock.withLock { log } }

    func startNew() -> MoveStart {
        put("start_new")
        return start
    }
    func stopNew() { put("stop_new") }
    func stopOld() { put("stop_old") }
    func track(_ cmd: MediaCmdPayload) {
        put("track \(cmd.do ?? "") \(cmd.id ?? (cmd.extra["id"] != nil ? "null" : "-"))")
    }
    func say(_ words: String, moved: Bool) { put("say \(words)") }
}

final class MoveTests: XCTestCase {
    private func wait(_ what: String, within: TimeInterval = 5, _ ok: () -> Bool) {
        let end = Date().addingTimeInterval(within)
        while !ok() && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(ok(), what)
    }

    private func video() -> String {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("luch-film-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: f.path, contents: Data(repeating: 0, count: 64))
        return f.path
    }

    /// The move as it ends: whether it moved and its words.
    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var said: (Bool, String)?
        func set(_ moved: Bool, _ words: String) { lock.withLock { said = (moved, words) } }
        var value: (Bool, String)? { lock.withLock { said } }
    }

    private func run(_ move: Move) -> Outcome {
        let out = Outcome()
        move.done = { out.set($0, $1) }
        move.begin()
        return out
    }

    // MARK: - the order, on fake steps

    private let oldState: [String: Any] = ["state": "playing", "pos": 60.0, "dur": 600.0, "rate": 1.0,
                                           "tracks": ["audio": [["id": "a1", "lang": "de"], ["id": "a2", "lang": "en"]]],
                                           "sel": ["audio": "a2", "sub": NSNull()]]
    private let listed: [String: Any] = ["state": "loading",
                                         "tracks": ["audio": [["id": "1", "lang": "en"], ["id": "2", "lang": "de"]],
                                                    "sub": [["id": "3", "lang": "en"]]],
                                         "sel": ["audio": "2", "sub": "3"]]

    func testTheNewTVPlaysThenTheOldOneStopsAndItsTracksAreAskedOnce() {
        let plan = Handover.plan(oldState, way: "cast", elapsed: 2)
        XCTAssertEqual(plan.start, 62)
        let steps = FakeSteps(.waits)
        let move = Move(from: "Living room TV", to: "Bedroom TV", plan: plan, steps: steps, within: 5)
        let out = run(move)
        move.heardNew(listed)
        // Listed again: the person's own choice there stays.
        move.heardNew(listed)
        move.heardNew(["state": "playing"])
        wait("it moved") { out.value != nil }
        XCTAssertEqual(out.value?.0, true)
        XCTAssertEqual(steps.written, ["start_new", "track audio 1", "track sub null", "stop_old",
                                       "say Moved to Bedroom TV"])
    }

    /// Review: the Android receiver says `{"audio":[],"sub":[]}` while it loads: that lists no tracks and does not use
    /// up the one ask; tracks that come only after it plays are still asked for, up to 5 s after the move.
    func testEmptyTrackListsDoNotUseUpTheAskAndLateTracksAreStillAsked() {
        let steps = FakeSteps(.waits)
        let move = Move(from: "A", to: "B", plan: Handover.plan(oldState, way: "luch", elapsed: 0), steps: steps,
                        within: 5, tracksWindow: 0.4)
        let out = run(move)
        move.heardNew(["state": "loading", "tracks": ["audio": [], "sub": []], "sel": [:]])
        move.heardNew(["state": "playing", "tracks": ["audio": [], "sub": []]])
        wait("it moved") { out.value != nil }
        var after = listed
        after["state"] = "playing"
        move.heardNew(after)
        wait("the late tracks were asked") { steps.written.count == 5 }
        XCTAssertEqual(steps.written, ["start_new", "stop_old", "say Moved to B", "track audio 1", "track sub null"])
        // After the window, the person's own choice on the new TV stays.
        let later = FakeSteps(.waits)
        let quick = Move(from: "A", to: "B", plan: Handover.plan(oldState, way: "luch", elapsed: 0), steps: later,
                         within: 5, tracksWindow: 0.1)
        let done = run(quick)
        quick.heardNew(["state": "playing"])
        wait("it moved") { done.value != nil }
        Thread.sleep(forTimeInterval: 0.3)
        quick.heardNew(after)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(later.written, ["start_new", "stop_old", "say Moved to B"])
    }

    /// Review: a state of the new TV heard before the request was sent (an older show there) is not its answer.
    func testAStateHeardBeforeTheRequestIsNotTheAnswer() {
        let steps = FakeSteps(.waits)
        let move = Move(from: "A", to: "B", plan: Handover.Plan(), steps: steps, within: 0.3)
        let out = Outcome()
        move.done = { out.set($0, $1) }
        move.heardNew(["state": "playing"])
        move.begin()
        wait("it gave up") { out.value != nil }
        XCTAssertEqual(steps.written.last, "say Could not move to B: it did not start within 30 s. Still on A.")
    }

    /// Review: one move of a TV at a time; the TVs of a move are given back when it ends.
    func testOneMovePerTVAtATime() {
        let rows = MoveRows()
        XCTAssertTrue(rows.claim(["a", "b"]))
        XCTAssertFalse(rows.claim(["b", "c"]), "b moves already")
        XCTAssertTrue(rows.isMoving("a"))
        XCTAssertFalse(rows.isMoving("c"))
        rows.release(["a", "b"])
        XCTAssertTrue(rows.claim(["b", "c"]))
    }

    func testARefusalLeavesTheOldTVAsItWas() {
        let steps = FakeSteps(.refused("Bedroom TV: LOAD_FAILED."))
        let out = run(Move(from: "Living room TV", to: "Bedroom TV", plan: Handover.Plan(), steps: steps, within: 5))
        wait("it gave up") { out.value != nil }
        let words = "Could not move to Bedroom TV: Bedroom TV: LOAD_FAILED. Still on Living room TV."
        XCTAssertEqual(out.value?.1, words)
        // Never taken: nothing of the move plays there, and a stop would end what the TV shows for someone else.
        XCTAssertEqual(steps.written, ["start_new", "say " + words])
    }

    /// spec/move.json: a start the new TV took and then failed there is stopped, as a refusal heard later is.
    func testAStartTakenThenFailedStopsTheNewTV() {
        let steps = FakeSteps(.failed("the session failed"))
        let out = run(Move(from: "A", to: "B", plan: Handover.Plan(), steps: steps, within: 5))
        wait("it gave up") { out.value != nil }
        XCTAssertEqual(steps.written, ["start_new", "stop_new", "say Could not move to B: the session failed. Still on A."])
    }

    func testAStopOrAnErrorOnTheNewTVBeforeItPlayedIsARefusal() {
        for (state, why) in [(["state": "error", "detail": "no such file"], "no such file"),
                             (["state": "stopped", "reason": "receiver"], "it did not start")] {
            let steps = FakeSteps(.waits)
            let move = Move(from: "A", to: "B", plan: Handover.Plan(), steps: steps, within: 5)
            let out = run(move)
            move.heardNew(state)
            wait("it gave up") { out.value != nil }
            XCTAssertEqual(steps.written, ["start_new", "stop_new", "say Could not move to B: \(why). Still on A."])
        }
    }

    func testTheTimeRunsOut() {
        let steps = FakeSteps(.waits)
        let move = Move(from: "A", to: "B", plan: Handover.Plan(), steps: steps, within: 0.2)
        let out = run(move)
        move.heardNew(["state": "loading"])
        wait("it gave up") { out.value != nil }
        XCTAssertEqual(steps.written, ["start_new", "stop_new",
                                       "say Could not move to B: it did not start within 30 s. Still on A."])
        // A state after it is too late: nothing more is done.
        move.heardNew(["state": "playing"])
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(steps.written.count, 3)
    }

    func testTheOldShowEndedMeanwhileNothingIsStopped() {
        let steps = FakeSteps(.waits)
        let move = Move(from: "A", to: "B", plan: Handover.Plan(), steps: steps, within: 5)
        let out = run(move)
        move.oldEnded()
        move.heardNew(["state": "paused"])
        wait("it moved") { out.value != nil }
        XCTAssertEqual(steps.written, ["start_new", "say Moved to B"])
    }

    /// The mirror's steps with what the app would do written down.
    private final class MirrorApp: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        var probe: String?
        /// What the new mirror says once started: nil started, words when not; `never` says nothing.
        var result: String?
        var never = false
        /// Whether starting the new mirror ends the old one (it does once the TV was probed).
        var endsOld = true
        private var oldOn = true

        func put(_ s: String) { lock.withLock { log.append(s) } }
        var written: [String] { lock.withLock { log } }

        var hooks: MirrorMove.Hooks {
            MirrorMove.Hooks(
                probe: { self.put("probe"); return self.probe },
                start: { told in
                    self.put("start")
                    if self.endsOld { self.lock.withLock { self.oldOn = false } }
                    if !self.never { told(self.result) }
                },
                oldGone: { self.lock.withLock { !self.oldOn } },
                stopNew: { self.put("stop new") })
        }
    }

    /// Review: the new TV is probed (reachable, paired, shows a screen) before the old mirror is touched; a refusal
    /// there leaves the old mirror as it was and says so.
    func testAMirrorTVThatCannotTakeItLeavesTheOldMirrorOn() {
        let app = MirrorApp()
        app.probe = "cannot show this screen"
        let words = runMirror(app)
        // Nothing was started, so neither mirror is touched: B is not stopped, as what it shows is not ours.
        XCTAssertEqual(app.written, ["probe"])
        XCTAssertEqual(words, "Could not move to B: cannot show this screen. Still on A.")
    }

    func testAMirrorMovesOnceTheNewOneStarted() {
        let app = MirrorApp()
        XCTAssertEqual(runMirror(app), "Moved to B")
        XCTAssertEqual(app.written, ["probe", "start"])
    }

    /// The old mirror ended as the new one started (this Mac holds one): a failure then says no "Still on" and
    /// stops only the new TV's.
    func testAMirrorThatFailsAfterTheOldOneEndedSaysNoStillOn() {
        let app = MirrorApp()
        app.result = "the TV refused the screen"
        XCTAssertEqual(runMirror(app), "Could not move to B: the TV refused the screen.")
        XCTAssertEqual(app.written, ["probe", "start", "stop new"])
    }

    /// Review: the old mirror is counted as gone only once it really ended: a start that failed before ending it
    /// leaves it on.
    func testAMirrorThatFailedBeforeEndingTheOldOneSaysStillOn() {
        let app = MirrorApp()
        app.endsOld = false
        app.result = "it went away"
        XCTAssertEqual(runMirror(app), "Could not move to B: it went away. Still on A.")
    }

    /// Review: 30 s from the new TV's acceptance (its probe), and the words say so.
    func testAMirrorThatNeverStartsRunsOutTheTime() {
        let app = MirrorApp()
        app.never = true
        XCTAssertEqual(runMirror(app, within: 0.2), "Could not move to B: it did not start within 30 s.")
        XCTAssertEqual(app.written, ["probe", "start", "stop new"])
    }

    private func runMirror(_ app: MirrorApp, within: TimeInterval = 5) -> String? {
        let out = Outcome()
        let steps = MirrorMove(hooks: app.hooks, within: within) { _, _ in }
        let move = Move(from: "A", to: "B", plan: nil, steps: steps, within: within)
        move.done = { out.set($0, $1) }
        move.begin()
        wait("it ended") { out.value != nil }
        return out.value?.1
    }

    /// Review: the waiter for a mirror's start is the one attempt's on the one TV: another TV's start says nothing to
    /// it, and a new mirror or move started meanwhile ends the wait.
    func testAMirrorStartIsToldOnlyToItsOwnAttempt() {
        let waiters = MirrorWaiters()
        var heard: [String?] = []
        let token = waiters.wait(row: "b") { heard.append($0) }
        waiters.result(row: "c", nil)
        XCTAssertEqual(heard.count, 0, "another TV's start")
        waiters.startingOther(except: token)
        XCTAssertEqual(heard.count, 0, "its own start")
        XCTAssertEqual(waiters.token(for: "b"), token)
        waiters.result(row: "b", nil)
        XCTAssertEqual(heard, [nil])
        waiters.result(row: "b", "late")
        XCTAssertEqual(heard.count, 1, "told once")

        var cancelled: [String?] = []
        _ = waiters.wait(row: "b") { cancelled.append($0) }
        waiters.startingOther(except: nil)
        XCTAssertEqual(cancelled, ["another show was started"])
    }

    // MARK: - what is offered and asked

    private func row(_ id: String, _ name: String) -> Receiver {
        Receiver(id: id, name: name, model: "", address: "10.0.0.2", interfaceName: "", interfaceIndex: 0, port: 7000,
                 service: "")
    }

    func testTheTVsOfferedFollowTheirWays() {
        let caster = Caster()
        let rows = [row("luch-a", "Living room TV"), row("dlna:uuid-1", "Kitchen TV"), row("miracast:aa", "Projector")]
        let media = Mover.targets(kind: "media", on: "luch-a", rows: rows, caster: caster).map(\.label)
        XCTAssertEqual(media, ["Kitchen TV", "Projector — does not play videos"])
        let mirror = Mover.targets(kind: "mirror", on: "luch-a", rows: rows, caster: caster).map(\.label)
        XCTAssertEqual(mirror, ["Kitchen TV — cannot show this screen", "Projector"])
        XCTAssertEqual(Mover.targets(kind: "photo", on: "luch-a", rows: rows, caster: caster), [])
    }

    /// Review: a way that cannot take the show is no way for it: a Cast speaker (nothing to look at) takes neither
    /// the mirror nor a video; a TV whose ways all cannot is greyed out.
    func testASpeakerIsOfferedNeitherTheMirrorNorAVideo() {
        let rows = [row("luch-a", "Living room TV"), row("cast:spk", "Kitchen speaker"), row("cast:tv", "Bedroom TV")]
        let groups = [[Entry(kind: .luch, id: "luch-a", name: "Living room TV", model: "", address: "10.0.0.2", port: 7000)],
                      [Entry(kind: .cast, id: "cast:spk", name: "Kitchen speaker", model: "", address: "10.0.0.3",
                             port: 8009, screen: false)],
                      [Entry(kind: .cast, id: "cast:tv", name: "Bedroom TV", model: "", address: "10.0.0.4", port: 8009)]]
        let tvs = { (kind: String) in Mover.tvs(rows, groups: groups, kind: kind) { _ in nil } }
        let mirror = Handover.targets(kind: "mirror", on: "luch-a", tvs: tvs("mirror"), mirrors: Mover.mirrors)
        XCTAssertEqual(mirror.map(\.label), ["Kitchen speaker — cannot show this screen", "Bedroom TV"])
        let media = Handover.targets(kind: "media", on: "luch-a", tvs: tvs("media"), mirrors: Mover.mirrors)
        XCTAssertEqual(media.map(\.label), ["Kitchen speaker — does not play videos", "Bedroom TV"])
    }

    /// Review: a way picked by hand in "Other ways…" is the move's too, when it plays the video.
    func testAWayPickedByHandIsTaken() {
        let tv = Handover.TV(id: "luch-b", name: "B", ways: ["luch", "cast", "miracast"])
        XCTAssertEqual(Mover.way("media", to: tv, picked: nil), "luch")
        XCTAssertEqual(Mover.way("media", to: tv, picked: "cast"), "cast")
        XCTAssertEqual(Mover.way("media", to: tv, picked: "miracast"), "luch", "Miracast plays no video")
        XCTAssertEqual(Mover.way("media", to: tv, picked: "dlna"), "luch", "not one of its ways")
    }

    /// Review: a Luch TV that asks for pairing is waited for while the code is typed, then asked again; the move
    /// fails only when nobody pairs it.
    func testAPairingQuestionDoesNotFailTheMove() {
        var asked = 0
        let paired = CastMove(send: { _ in
            asked += 1
            return asked == 1 ? ["error": "Bedroom TV asks for pairing: enter the code it shows"] : ["ok": true]
        }, from: "a", to: "b", request: [:], pairing: { _, then in then() }, pairWait: 1) { _, _ in }
        XCTAssertEqual(paired.startNew(), .waits)
        XCTAssertEqual(asked, 2)

        let nobody = CastMove(send: { _ in ["error": "Bedroom TV asks for pairing: enter the code it shows"] },
                              from: "a", to: "b", request: [:], pairing: { _, _ in }, pairWait: 0.1) { _, _ in }
        XCTAssertEqual(nobody.startNew(), .refused("it was not paired"))
    }

    func testBeforeAnyStateTheMoveStartsFromWhatWasSent() {
        let (state, elapsed) = Mover.startingState(nil, options: ["start": 42.5, "rate": 1.25, "paused": true])
        XCTAssertEqual(elapsed, 0)
        let plan = Handover.plan(state, way: "luch", elapsed: elapsed)
        XCTAssertEqual(plan, Handover.Plan(start: 42.5, rate: 1.25, paused: true))
        let o = Mover.options(["title": "Film", "transport": "dlna", "start": 1, "subs": ["/s.srt"]], plan: plan,
                              way: "luch", best: "luch")
        XCTAssertEqual(o["title"] as? String, "Film")
        XCTAssertEqual(o["subs"] as? [String], ["/s.srt"])
        XCTAssertEqual(o["start"] as? Double, 42.5)
        XCTAssertEqual(o["rate"] as? Double, 1.25)
        XCTAssertEqual(o["paused"] as? Bool, true)
        XCTAssertNil(o["transport"], "the TV's best way is taken by itself")
        XCTAssertEqual(o["moved"] as? Bool, true, "its start moves on by the time a conversion takes to open")
        XCTAssertEqual(Mover.options([:], plan: Handover.Plan(start: 0), way: "cast", best: "luch")["transport"] as? String,
                       "cast")
        // This side's own waiting or loading state has no position: the start sent is where it is.
        let (own, ago) = Mover.startingState((["state": "waiting", "reason": "screen_not_shown"], 7),
                                             options: ["start": 30, "rate": 2])
        XCTAssertEqual(Handover.plan(own, way: "luch", elapsed: ago), Handover.Plan(start: 30, rate: 2))
    }

    // MARK: - through the Caster, between two fake receivers

    private func casting(_ old: FakeLuchTV, _ caster: Caster) throws -> FileServer {
        let files = FileServer()
        try files.start(port: 0, address: "127.0.0.1")
        caster.useFiles(files)
        let answer = caster.handle(["cmd": "cast", "items": [video()], "options": ["title": "Film"], "id": old.id,
                                    "host": "browser-host"], receivers: [old.receiver])
        XCTAssertEqual(answer["ok"] as? Bool, true, "\(answer)")
        XCTAssertTrue(caster.ownMedia(old.id), "this Mac's own cast may move")
        return files
    }

    func testACastMovesBetweenTwoReceivers() throws {
        let old = FakeLuchTV(id: "living", name: "Living room TV")
        let new = FakeLuchTV(id: "bedroom", name: "Bedroom TV")
        let caster = Caster()
        let files = try casting(old, caster)
        defer { files.stop() }
        old.say(["t": "media_state", "state": "playing", "pos": 60, "dur": 600, "rate": 1.5,
                 "tracks": ["audio": [["id": "a1", "lang": "de"], ["id": "a2", "lang": "en-US"]],
                            "sub": [["id": "s1", "lang": "en"]]],
                 "sel": ["audio": "a2", "sub": NSNull()]])
        wait("the old TV's state was heard") { caster.lastState(old.id)?.state["state"] as? String == "playing" }

        let out = Outcome()
        let move = Mover.media(from: old.receiver, to: new.receiver, rows: [old.receiver, new.receiver], caster: caster,
                               within: 5, pairing: { _, _ in }) { out.set($1, $0) }
        guard case .success = move else { return XCTFail("\(move)") }
        wait("the new TV was asked") { !new.heard("media").isEmpty }
        let media = new.heard("media")[0]
        let start = (media["start"] as? NSNumber)?.doubleValue ?? 0
        XCTAssertGreaterThanOrEqual(start, 60)
        XCTAssertLessThan(start, 63, "moved on by the speed while it played")
        XCTAssertEqual((media["rate"] as? NSNumber)?.doubleValue, 1.5, "Luch keeps the speed")
        XCTAssertEqual(media["title"] as? String, "Film")
        XCTAssertTrue(old.heard("stop").isEmpty, "the old TV plays on until the new one does")

        new.say(["t": "media_state", "state": "playing", "pos": start,
                 "tracks": ["audio": [["id": "1", "lang": "en"], ["id": "2", "lang": "de"]],
                            "sub": [["id": "3", "lang": "en"]]],
                 "sel": ["audio": "2", "sub": "3"]])
        wait("it moved") { out.value != nil }
        XCTAssertEqual(out.value?.0, true)
        XCTAssertEqual(out.value?.1, "Moved to Bedroom TV")
        wait("the old TV was stopped") { !old.heard("stop").isEmpty }
        let cmds = new.heard("media_cmd")
        XCTAssertEqual(cmds.count, 2, "\(cmds)")
        XCTAssertEqual(cmds.first?["do"] as? String, "audio")
        XCTAssertEqual(cmds.first?["id"] as? String, "1")
        XCTAssertEqual(cmds.last?["do"] as? String, "sub")
        XCTAssertTrue(cmds.last?["id"] is NSNull, "subtitles off is id null: \(cmds)")
        XCTAssertEqual(caster.lastCast(new.id)?.kind, "media", "the moved show moves on again from there")
        // Review: the browser's host that cast it follows it: its polls of the old TV answer from the new one.
        let answer = caster.handle(["cmd": "media_state", "id": old.id, "host": "browser-host"],
                                   receivers: [old.receiver, new.receiver])
        XCTAssertEqual(answer["moved_to"] as? String, new.id, "\(answer)")
        XCTAssertEqual((answer["state"] as? [String: Any])?["state"] as? String, "playing")
        let other = caster.handle(["cmd": "media_state", "id": old.id, "host": "another"],
                                  receivers: [old.receiver, new.receiver])
        XCTAssertNil(other["moved_to"], "only the host that cast it")
        XCTAssertTrue(Mover.rows.isMoving(old.id) == false && Mover.rows.isMoving(new.id) == false,
                      "the TVs are free again once it moved")
    }

    /// Review: a stop from the new TV before its first media_state is a refusal at once, not after the time.
    func testAStopFromTheNewReceiverBeforeAnyStateIsARefusalAtOnce() throws {
        let old = FakeLuchTV(id: "living", name: "Living room TV")
        let new = FakeLuchTV(id: "bedroom", name: "Bedroom TV", afterReady: [["t": "stop", "reason": "receiver"]])
        let caster = Caster()
        let files = try casting(old, caster)
        defer { files.stop() }
        let out = Outcome()
        let began = ProcessInfo.processInfo.systemUptime
        _ = Mover.media(from: old.receiver, to: new.receiver, rows: [old.receiver, new.receiver], caster: caster,
                        within: 20, pairing: { _, _ in }) { out.set($1, $0) }
        wait("it gave up") { out.value != nil }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 5)
        XCTAssertEqual(out.value?.1, "Could not move to Bedroom TV: it did not start. Still on Living room TV.")
        XCTAssertTrue(old.heard("stop").isEmpty, "the old TV plays on")
    }

    /// Review: a cast that fails keeps what was heard of the show before it.
    func testAFailedCastKeepsTheLastState() throws {
        let old = FakeLuchTV(id: "living", name: "Living room TV")
        let caster = Caster()
        let files = try casting(old, caster)
        defer { files.stop() }
        old.say(["t": "media_state", "state": "playing", "pos": 12])
        wait("heard") { caster.lastState(old.id) != nil }
        let answer = caster.handle(["cmd": "cast", "items": [String](), "id": old.id], receivers: [old.receiver])
        XCTAssertNotNil(answer["error"], "\(answer)")
        XCTAssertEqual(caster.lastState(old.id)?.state["pos"] as? Double, 12)
    }

    func testARefusingReceiverLeavesTheOldOnePlaying() throws {
        let old = FakeLuchTV(id: "living", name: "Living room TV")
        let new = FakeLuchTV(id: "bedroom", name: "Bedroom TV",
                             refuse: ["t": "error", "code": "media_failed", "detail": "no such codec.", "for": "media"])
        let caster = Caster()
        let files = try casting(old, caster)
        defer { files.stop() }
        let out = Outcome()
        _ = Mover.media(from: old.receiver, to: new.receiver, rows: [old.receiver, new.receiver], caster: caster,
                        within: 5, pairing: { _, _ in }) { out.set($1, $0) }
        wait("it gave up", within: 15) { out.value != nil }
        XCTAssertEqual(out.value?.0, false)
        let words = out.value?.1 ?? ""
        XCTAssertTrue(words.hasPrefix("Could not move to Bedroom TV: "), words)
        XCTAssertTrue(words.hasSuffix(". Still on Living room TV."), words)
        XCTAssertFalse(words.contains(".. "), "the TV's own full stop is not doubled: \(words)")
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(old.heard("stop").isEmpty, "the old TV plays on")
        XCTAssertTrue(new.heard("stop").isEmpty, "the new TV never took it: what it shows is not stopped")
    }

    /// Review: a receiver that does not answer the media in time was sent it, and may still start it late: it is the
    /// move's, so it is stopped (a refusal before it was sent is not).
    func testAReceiverThatDoesNotAnswerTheMediaIsStopped() throws {
        let ready = CastSession.mediaReadyWait
        CastSession.mediaReadyWait = 0.5
        defer { CastSession.mediaReadyWait = ready }
        let old = FakeLuchTV(id: "living", name: "Living room TV")
        let new = FakeLuchTV(id: "bedroom", name: "Bedroom TV", silent: true)
        let caster = Caster()
        let files = try casting(old, caster)
        defer { files.stop() }
        let out = Outcome()
        _ = Mover.media(from: old.receiver, to: new.receiver, rows: [old.receiver, new.receiver], caster: caster,
                        within: 20, pairing: { _, _ in }) { out.set($1, $0) }
        wait("it gave up", within: 10) { out.value != nil }
        XCTAssertEqual(out.value?.0, false)
        let words = out.value?.1 ?? ""
        XCTAssertTrue(words.hasPrefix("Could not move to Bedroom TV: "), words)
        XCTAssertTrue(words.hasSuffix(" Still on Living room TV."), words)
        wait("the new TV is stopped") { !new.heard("stop").isEmpty }
        XCTAssertTrue(old.heard("stop").isEmpty, "the old TV plays on")
    }

    /// The Caster's answer says whether the request reached the TV: only a sent one is a start taken.
    func testACastMoveTellsASentRequestFromARefusedOne() {
        let move = { (answer: [String: Any]) in
            CastMove(send: { _ in answer }, from: "a", to: "b", request: [:], pairing: { _, _ in }) { _, _ in }
                .startNew()
        }
        XCTAssertEqual(move(["ok": true]), .waits)
        guard case .failed = move(["error": "Bedroom TV did not answer", "sent": true]) else {
            return XCTFail("a sent request is taken")
        }
        guard case .refused = move(["error": "Bedroom TV did not answer"]) else {
            return XCTFail("one the TV said no to is not")
        }
    }

    func testANewReceiverThatNeverPlaysRunsOutTheTime() throws {
        let old = FakeLuchTV(id: "living", name: "Living room TV")
        let new = FakeLuchTV(id: "bedroom", name: "Bedroom TV")
        let caster = Caster()
        let files = try casting(old, caster)
        defer { files.stop() }
        let out = Outcome()
        _ = Mover.media(from: old.receiver, to: new.receiver, rows: [old.receiver, new.receiver], caster: caster,
                        within: 0.5, pairing: { _, _ in }) { out.set($1, $0) }
        wait("the new TV was asked") { !new.heard("media").isEmpty }
        new.say(["t": "media_state", "state": "loading"])
        wait("it gave up") { out.value != nil }
        XCTAssertEqual(out.value?.1,
                       "Could not move to Bedroom TV: it did not start within 30 s. Still on Living room TV.")
        wait("the new TV was stopped") { !new.heard("stop").isEmpty }
        XCTAssertTrue(old.heard("stop").isEmpty, "the old TV plays on")
    }

    func testOnlyThisMacsOwnPlayingMediaMoves() throws {
        let old = FakeLuchTV(id: "living", name: "Living room TV")
        let caster = Caster()
        XCTAssertFalse(caster.ownMedia(old.id), "nothing cast")
        let files = try casting(old, caster)
        defer { files.stop() }
        old.say(["t": "media_state", "state": "ended"])
        wait("an ended video offers no move") { !caster.ownMedia(old.id) }
    }
}
