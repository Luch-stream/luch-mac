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

/// A Luch receiver on a plain port: answers a hello with its welcome and a media with media_ready (or `refuse`), keeps
/// what it was sent, and says what the test tells it.
private final class FakeLuchTV: @unchecked Sendable {
    let id: String
    let name: String
    let port: UInt16
    private let listener: Int32
    private var client: Int32 = -1
    private let lock = NSLock()
    private var got: [[String: Any]] = []

    init(id: String, name: String, modes: [String] = ["media", "mirror"], refuse: [String: Any]? = nil) {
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
                    case "media": say(refuse ?? ["t": "media_ready"])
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

    init(_ start: MoveStart) { self.start = start }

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

    func testTheNewTVPlaysThenTheOldOneStopsAndItsTracksAreAskedOnce() {
        let old: [String: Any] = ["state": "playing", "pos": 60.0, "dur": 600.0, "rate": 1.0,
                                  "tracks": ["audio": [["id": "a1", "lang": "de"], ["id": "a2", "lang": "en"]]],
                                  "sel": ["audio": "a2", "sub": NSNull()]]
        let plan = Handover.plan(old, way: "cast", elapsed: 2)
        XCTAssertEqual(plan.start, 62)
        let steps = FakeSteps(.waits)
        let move = Move(from: "Living room TV", to: "Bedroom TV", plan: plan, steps: steps, within: 5)
        let out = run(move)
        let listed: [String: Any] = ["state": "loading",
                                     "tracks": ["audio": [["id": "1", "lang": "en"], ["id": "2", "lang": "de"]],
                                                "sub": [["id": "3", "lang": "en"]]],
                                     "sel": ["audio": "2", "sub": "3"]]
        move.heardNew(listed)
        // Listed again: the person's own choice there stays.
        move.heardNew(listed)
        move.heardNew(["state": "playing"])
        wait("it moved") { out.value != nil }
        XCTAssertEqual(out.value?.0, true)
        XCTAssertEqual(steps.written, ["start_new", "track audio 1", "track sub null", "stop_old",
                                       "say Moved to Bedroom TV"])
    }

    func testARefusalLeavesTheOldTVAsItWas() {
        let steps = FakeSteps(.refused("Bedroom TV: LOAD_FAILED."))
        let out = run(Move(from: "Living room TV", to: "Bedroom TV", plan: Handover.Plan(), steps: steps, within: 5))
        wait("it gave up") { out.value != nil }
        let words = "Could not move to Bedroom TV: Bedroom TV: LOAD_FAILED. Still on Living room TV."
        XCTAssertEqual(out.value?.1, words)
        XCTAssertEqual(steps.written, ["start_new", "stop_new", "say " + words])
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

    /// The mirror: this Mac holds one at a time, so the old one ends as the new one starts and a failure says no
    /// "Still on".
    func testAMirrorMovesInOneSession() {
        let shown = FakeSteps(.shows)
        let ok = run(Move(from: "A", to: "B", plan: nil, steps: shown, oneSession: true))
        wait("it moved") { ok.value != nil }
        XCTAssertEqual(shown.written, ["start_new", "say Moved to B"])

        let refused = FakeSteps(.refused("the TV refused the screen"))
        let no = run(Move(from: "A", to: "B", plan: nil, steps: refused, oneSession: true))
        wait("it gave up") { no.value != nil }
        XCTAssertEqual(refused.written, ["start_new", "stop_new", "say Could not move to B: the TV refused the screen."])
    }

    // MARK: - what is offered and asked

    func testTheTVsOfferedFollowTheirWays() {
        let caster = Caster()
        let rows = [Receiver(id: "luch-a", name: "Living room TV", model: "", address: "10.0.0.2", interfaceName: "",
                             interfaceIndex: 0, port: 7000, service: ""),
                    Receiver(id: "dlna:uuid-1", name: "Kitchen TV", model: "", address: "10.0.0.3", interfaceName: "",
                             interfaceIndex: 0, port: 1400, service: "dlna"),
                    Receiver(id: "miracast:aa", name: "Projector", model: "", address: "10.0.0.4", interfaceName: "",
                             interfaceIndex: 0, port: 7236, service: "miracast")]
        let media = Mover.targets(kind: "media", on: "luch-a", rows: rows, caster: caster).map(\.label)
        XCTAssertEqual(media, ["Kitchen TV", "Projector — does not play videos"])
        let mirror = Mover.targets(kind: "mirror", on: "luch-a", rows: rows, caster: caster).map(\.label)
        XCTAssertEqual(mirror, ["Kitchen TV — cannot show this screen", "Projector"])
        XCTAssertEqual(Mover.targets(kind: "photo", on: "luch-a", rows: rows, caster: caster), [])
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
        XCTAssertEqual(Mover.options([:], plan: Handover.Plan(start: 0), way: "cast", best: "luch")["transport"] as? String,
                       "cast")
    }

    // MARK: - through the Caster, between two fake receivers

    private func casting(_ old: FakeLuchTV, _ caster: Caster) throws -> FileServer {
        let files = FileServer()
        try files.start(port: 0, address: "127.0.0.1")
        caster.useFiles(files)
        let answer = caster.handle(["cmd": "cast", "items": [video()], "options": ["title": "Film"], "id": old.id],
                                   receivers: [old.receiver])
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
                               within: 5) { out.set($1, $0) }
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
                        within: 5) { out.set($1, $0) }
        wait("it gave up", within: 15) { out.value != nil }
        XCTAssertEqual(out.value?.0, false)
        let words = out.value?.1 ?? ""
        XCTAssertTrue(words.hasPrefix("Could not move to Bedroom TV: "), words)
        XCTAssertTrue(words.hasSuffix(". Still on Living room TV."), words)
        XCTAssertFalse(words.contains(".. "), "the TV's own full stop is not doubled: \(words)")
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(old.heard("stop").isEmpty, "the old TV plays on")
    }

    func testANewReceiverThatNeverPlaysRunsOutTheTime() throws {
        let old = FakeLuchTV(id: "living", name: "Living room TV")
        let new = FakeLuchTV(id: "bedroom", name: "Bedroom TV")
        let caster = Caster()
        let files = try casting(old, caster)
        defer { files.stop() }
        let out = Outcome()
        _ = Mover.media(from: old.receiver, to: new.receiver, rows: [old.receiver, new.receiver], caster: caster,
                        within: 0.5) { out.set($1, $0) }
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
