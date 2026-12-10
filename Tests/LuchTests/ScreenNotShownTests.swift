// A TV whose screen does not come up (PROTOCOL.md 4, "When the screen does not come up"): `screen_not_shown` at
// about 6.5 s is no failure. The show waits on the TV for a minute: the cast goes on, its commands still reach the TV,
// the person is told what to do, and a late ready or the TV's stop ends the wait.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto
import XCTest
@testable import LuchApp
@testable import LuchCast
@testable import LuchEngine
@testable import LuchNet

/// A receiver whose screen does not come up: answers a show with `screen_not_shown`, then says what it is told to.
private final class HiddenScreenReceiver: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private var client: Int32 = -1
    private let lock = NSLock()
    private var got: [[String: Any]] = []
    /// What it answers a show with: `screen_not_shown` unless told otherwise.
    private let replies: (String) -> [[String: Any]]

    init(replies: @escaping (String) -> [[String: Any]] = { [["t": "error", "code": "screen_not_shown", "for": $0]] }) {
        self.replies = replies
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
            lock.lock()
            client = c
            lock.unlock()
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
                    lock.lock()
                    got.append(m)
                    lock.unlock()
                    switch m["t"] as? String {
                    case "hello": say(["t": "welcome", "v": 1, "name": "Living room TV", "modes": ["photo"]])
                    case let t? where ["media", "photo", "doc", "open_app"].contains(t):
                        for r in replies(t) { say(r) }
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
        lock.lock()
        let c = client
        lock.unlock()
        _ = d.withUnsafeBytes { write(c, $0.baseAddress, d.count) }
    }

    func heard(_ t: String) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return got.filter { $0["t"] as? String == t }
    }

    var receiver: Receiver {
        Receiver(id: "test", name: "Living room TV", model: "", address: "127.0.0.1", interfaceName: "",
                 interfaceIndex: 0, port: port, service: "")
    }
}

final class ScreenNotShownTests: XCTestCase {
    private func wait(_ what: String, _ ok: () -> Bool) {
        let end = Date().addingTimeInterval(3)
        while !ok() && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(ok(), what)
    }

    private func files() throws -> FileServer {
        let files = FileServer()
        try files.start(port: 0, address: "127.0.0.1")
        return files
    }

    private func video() -> String {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("luch-film-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: f.path, contents: Data(repeating: 0, count: 64))
        return f.path
    }

    func testTheFirstAnswerIsWaitedForAtLeastTenSeconds() {
        // The TV says screen_not_shown at about 6.5 s; a sender that gave up sooner would fail a show still coming.
        XCTAssertGreaterThanOrEqual(CastSession.firstAnswer, 10)
    }

    func testScreenNotShownIsNoFailureAndTheShowGoesOn() throws {
        let tv = HiddenScreenReceiver()
        let session = try runBlocking { try await CastSession.open(tv.receiver) }
        let files = try files()
        defer { files.stop() }
        var states: [String] = []
        let statesLock = NSLock()
        session.onState = { s in statesLock.withLock { states.append(s.state ?? "") } }

        let kind = try runBlocking { try await session.cast([self.video()], options: CastOptions(json: [:]), server: files) }
        XCTAssertEqual(kind, "media", "the cast stands: the TV waits for someone to open Luch")
        XCTAssertEqual(session.waiting, "media")
        XCTAssertEqual(session.showing, "media")
        XCTAssertFalse(session.isOver, "the link stays open")
        XCTAssertEqual(session.state?.state, "waiting")
        XCTAssertEqual(session.state?.reason, "screen_not_shown")
        XCTAssertEqual(statesLock.withLock { states }, ["waiting"])

        // Its commands still go to the TV meanwhile.
        try runBlocking { await session.command(MediaCmdPayload(do: "pause")) }
        wait("the command reached the TV") { tv.heard("media_cmd").count == 1 }

        // Opened on the TV a little later: the ready comes late and clears the wait.
        tv.say(["t": "media_ready"])
        wait("the late ready ends the wait") { session.waiting == nil }
        XCTAssertNotEqual(session.state?.state, "waiting")
        tv.say(["t": "media_state", "state": "playing", "pos": 1, "dur": 60])
        wait("the TV's own state follows") { session.state?.state == "playing" }
        XCTAssertFalse(session.isOver)
    }

    func testNobodyOpenedItEndsTheShowWithThatReason() throws {
        let tv = HiddenScreenReceiver()
        let session = try runBlocking { try await CastSession.open(tv.receiver) }
        let files = try files()
        defer { files.stop() }
        var ends: [MediaStatePayload] = []
        let endsLock = NSLock()
        session.onState = { s in if s.state == "stopped" { endsLock.withLock { ends.append(s) } } }
        _ = try runBlocking { try await session.cast([self.video()], options: CastOptions(json: [:]), server: files) }

        tv.say(["t": "stop", "by": "receiver", "reason": "screen_not_shown"])
        wait("the stop ends the session") { session.isOver }
        XCTAssertNil(session.waiting)
        XCTAssertEqual(session.endReason, "screen_not_shown")
        XCTAssertEqual(endsLock.withLock { ends.map(\.reason) }, ["screen_not_shown"])
    }

    func testAPhotoWaitsTooAndItsLateReadyClearsIt() throws {
        let tv = HiddenScreenReceiver()
        let session = try runBlocking { try await CastSession.open(tv.receiver) }
        let files = try files()
        defer { files.stop() }
        let photo = FileManager.default.temporaryDirectory.appendingPathComponent("luch-\(UUID().uuidString).jpg")
        FileManager.default.createFile(atPath: photo.path, contents: Data([0xff, 0xd8, 0xff, 0xd9]))
        let kind = try runBlocking { try await session.cast([photo.path], options: CastOptions(json: [:]), server: files) }
        XCTAssertEqual(kind, "photo")
        XCTAssertEqual(session.waiting, "photo")
        XCTAssertNil(session.state, "a photo has no media_state to wait in")
        tv.say(["t": "photo_ready"])
        wait("the late photo_ready ends the wait") { session.waiting == nil }
    }

    /// A refused media_cmd's error (PROTOCOL.md 4o: for media_cmd) that comes while a show waits for its answer is
    /// not that answer: the show's own ready is.
    func testAnErrorForAnotherRequestIsNotTheShowsAnswer() throws {
        let tv = HiddenScreenReceiver { _ in
            [["t": "error", "code": "cannot", "for": "media_cmd"], ["t": "photo_ready"]]
        }
        let session = try runBlocking { try await CastSession.open(tv.receiver) }
        let files = try files()
        defer { files.stop() }
        let photo = FileManager.default.temporaryDirectory.appendingPathComponent("luch-\(UUID().uuidString).jpg")
        FileManager.default.createFile(atPath: photo.path, contents: Data([0xff, 0xd8, 0xff, 0xd9]))
        let kind = try runBlocking { try await session.cast([photo.path], options: CastOptions(json: [:]), server: files) }
        XCTAssertEqual(kind, "photo")
        XCTAssertNil(session.waiting)
    }

    /// Another show sent while one waits for the TV's screen ends that wait: its note goes and the waiting state is
    /// no longer said, though the new one's ready finds no wait to end.
    func testANewShowEndsTheWaitOfTheOneBefore() throws {
        let tv = HiddenScreenReceiver { t in
            t == "media" ? [["t": "error", "code": "screen_not_shown", "for": t]] : [["t": "photo_ready"]]
        }
        let session = try runBlocking { try await CastSession.open(tv.receiver) }
        let files = try files()
        defer { files.stop() }
        var waits: [ScreenWait] = []
        let waitsLock = NSLock()
        session.onWait = { w in waitsLock.withLock { waits.append(w) } }
        _ = try runBlocking { try await session.cast([self.video()], options: CastOptions(json: [:]), server: files) }
        XCTAssertEqual(session.state?.state, "waiting")
        let photo = FileManager.default.temporaryDirectory.appendingPathComponent("luch-\(UUID().uuidString).jpg")
        FileManager.default.createFile(atPath: photo.path, contents: Data([0xff, 0xd8, 0xff, 0xd9]))
        let kind = try runBlocking { try await session.cast([photo.path], options: CastOptions(json: [:]), server: files) }
        XCTAssertEqual(kind, "photo")
        XCTAssertNil(session.waiting)
        XCTAssertNil(session.state, "the media's waiting state went with it")
        XCTAssertNil(session.stateForBrowser)
        XCTAssertEqual(waitsLock.withLock { waits }, [.waiting("media"), .shown])
    }

    /// The local API: the cast answers ok with the note, and media_state says the TV waits; after the TV's stop it
    /// says why it ended, so luchctl's browser host passes the reason on to the extension.
    func testTheLocalAPISaysTheWaitAndWhyItEnded() throws {
        let tv = HiddenScreenReceiver()
        let caster = Caster()
        let answer = caster.handle(["cmd": "cast", "items": [video()]], receivers: [tv.receiver])
        XCTAssertEqual(answer["ok"] as? Bool, true, "\(answer)")
        XCTAssertEqual(answer["kind"] as? String, "media")
        XCTAssertEqual(answer["note"] as? String, Plain.screenNotShown)
        let state = caster.handle(["cmd": "media_state"], receivers: [tv.receiver])["state"] as? [String: Any]
        XCTAssertEqual(state?["state"] as? String, "waiting")
        XCTAssertEqual(state?["reason"] as? String, "screen_not_shown")

        tv.say(["t": "stop", "by": "receiver", "reason": "screen_not_shown"])
        wait("the stop reached the session") { caster.existing("test") == nil }
        let after = caster.handle(["cmd": "media_state"], receivers: [tv.receiver])["state"] as? [String: Any]
        XCTAssertEqual(after?["state"] as? String, "stopped")
        XCTAssertEqual(after?["reason"] as? String, "screen_not_shown")
    }

    func testThePersonIsToldInWordsNotTheCode() {
        XCTAssertEqual(Plain.screenNotShown,
                       "The TV did not open the player. Open Luch on the TV and the show opens (it waits a minute). "
                       + "To have it open by itself: Luch's settings on the TV, \"Open shows by itself\".")
        XCTAssertEqual(Plain.stopped("screen_not_shown"), "Nobody opened the show on the TV")
        XCTAssertEqual(Plain.problem("screen_not_shown"), Plain.screenNotShown)
        XCTAssertTrue(Plain.theirs("screen_not_shown"), "the TV's setting, not a fault to report")
        // The way to let it open by itself names the package of each build.
        XCTAssertTrue(Plain.screenAdb.contains("ru.toxblh.luch "))
        XCTAssertTrue(Plain.screenAdb.contains("ru.toxblh.luch.dev"))
    }

    /// Review: a late error other than screen_not_shown (the TV opened, then could not play it) ends the wait with
    /// what the first answer would have said, not a wait that never ends.
    func testALateErrorEndsTheWaitWithItsOwnWords() throws {
        let tv = HiddenScreenReceiver()
        let session = try runBlocking { try await CastSession.open(tv.receiver) }
        let files = try files()
        defer { files.stop() }
        var waits: [ScreenWait] = []
        let waitsLock = NSLock()
        session.onWait = { w in waitsLock.withLock { waits.append(w) } }
        _ = try runBlocking { try await session.cast([self.video()], options: CastOptions(json: [:]), server: files) }
        XCTAssertEqual(session.waiting, "media")

        tv.say(["t": "error", "code": "media_failed", "for": "media", "detail": "404"])
        wait("the late error ends the wait") { session.waiting == nil }
        XCTAssertNil(session.showing, "nothing is shown any more")
        XCTAssertEqual(session.state?.state, "error")
        XCTAssertEqual(session.state?.detail, "media_failed: 404")
        XCTAssertFalse(session.isOver, "the link stays: the TV is there, only this show failed")
        XCTAssertEqual(waitsLock.withLock { waits }, [.waiting("media"), .failed("media_failed: 404")])
        XCTAssertEqual(CastSession.refusal(ErrorPayload(code: "no_app", for: "open_app")), "the TV has no YouTube app")
        XCTAssertEqual(CastSession.refusal(ErrorPayload(code: "unknown", for: "doc")),
                       "this receiver version cannot show that yet: update it")
    }

    /// Review: open_app has no stop in the protocol, so the wait ends here after about 70 s (as on Windows).
    func testAnAppNobodyOpenedEndsTheWaitByItself() throws {
        XCTAssertEqual(CastSession.appWait, 70, accuracy: 5)
        let tv = HiddenScreenReceiver()
        let session = try runBlocking { try await CastSession.open(tv.receiver) }
        session.appWaitForTests = 0.3
        let files = try files()
        defer { files.stop() }
        var waits: [ScreenWait] = []
        let waitsLock = NSLock()
        session.onWait = { w in waitsLock.withLock { waits.append(w) } }
        let kind = try runBlocking {
            try await session.cast(["https://www.youtube.com/watch?v=dQw4w9WgXcQ"], options: CastOptions(json: [:]), server: files)
        }
        XCTAssertEqual(kind, "app")
        XCTAssertEqual(session.waiting, "app")
        wait("nobody opened it: the wait ends by itself") { session.waiting == nil }
        XCTAssertNil(session.showing)
        XCTAssertEqual(waitsLock.withLock { waits }, [.waiting("app"), .nobody])
    }

    /// Review: a screen_not_shown that comes after the ready (out of order) does not start a wait again.
    func testScreenNotShownAfterTheReadyIsIgnored() throws {
        let tv = HiddenScreenReceiver { t in
            [["t": "\(t)_ready"], ["t": "error", "code": "screen_not_shown", "for": t]]
        }
        let session = try runBlocking { try await CastSession.open(tv.receiver) }
        let files = try files()
        defer { files.stop() }
        XCTAssertEqual(try runBlocking {
            try await session.cast([self.video()], options: CastOptions(json: [:]), server: files)
        }, "media")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNil(session.waiting, "the ready came first: the show is on")
        XCTAssertNotEqual(session.state?.state, "waiting")
    }

    /// Review: the browser's host passes these on as they are (PROTOCOL.md 4): the wait exactly as
    /// {"state":"waiting","reason":"screen_not_shown"}, and after a late media_ready a plain {"state":"loading"}.
    func testTheBrowserHostGetsTheWaitAndTheLateReadyExactly() throws {
        let tv = HiddenScreenReceiver()
        let caster = Caster()
        _ = caster.handle(["cmd": "cast", "items": [video()]], receivers: [tv.receiver])
        let state = caster.handle(["cmd": "media_state"], receivers: [tv.receiver])["state"] as? [String: Any]
        XCTAssertEqual(state as NSDictionary?, ["state": "waiting", "reason": "screen_not_shown"] as NSDictionary)
        tv.say(["t": "media_ready"])
        wait("the late ready") { caster.existing("test")?.waiting == nil }
        let after = caster.handle(["cmd": "media_state"], receivers: [tv.receiver])["state"] as? [String: Any]
        XCTAssertEqual(after as NSDictionary?, ["state": "loading"] as NSDictionary)
    }

    /// Review: the notification waits for the permission, and the steps keep their order: a wait cleared before the
    /// permission came shows nothing.
    func testNoticesKeepTheirOrderAcrossThePermission() {
        let center = FakeNoticeCenter()
        let notices = ScreenNotices(center: center)
        let r = Receiver(id: "tv", name: "TV", model: "", address: "127.0.0.1", interfaceName: "", interfaceIndex: 0,
                         port: 1, service: "")
        notices.tell(r, .waiting("media"))
        notices.tell(r, .shown)
        center.grant()
        notices.flush()
        XCTAssertEqual(center.log, ["remove luch-screen-tv"], "nothing posted for a wait already over: the later step replaces it")
        notices.tell(r, .waiting("photo"))
        notices.flush()
        notices.tell(r, .nobody)
        notices.flush()
        XCTAssertEqual(center.log.suffix(2), ["add luch-screen-tv: \(Plain.screenNotShown)",
                                              "add luch-screen-tv: \(Plain.nobodyOpened)"])
    }

    /// PROTOCOL.md 4, "When sound comes and no picture": the one window shared going off the screen is told, in the
    /// person's words, and the notification goes when it is back.
    func testAHiddenSharedWindowIsToldAndGoesWhenBack() {
        let center = FakeNoticeCenter()
        center.grant()
        let notices = ScreenNotices(center: center)
        let r = Receiver(id: "tv", name: "TV", model: "", address: "127.0.0.1", interfaceName: "", interfaceIndex: 0,
                         port: 1, service: "")
        notices.windowHidden(r, true)
        notices.flush()
        notices.windowHidden(r, false)
        notices.flush()
        XCTAssertEqual(center.log, ["add luch-window-tv: \(NoPictureWords.appHidden(tv: "TV"))", "remove luch-window-tv"])
    }
}

/// A notification center whose permission comes when the test says.
private final class FakeNoticeCenter: NoticeCenter, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [@Sendable (Bool) -> Void] = []
    private var granted: Bool?
    private(set) var log: [String] = []

    func authorize(_ done: @escaping @Sendable (Bool) -> Void) {
        let now = lock.withLock { () -> Bool? in
            if granted == nil { waiting.append(done) }
            return granted
        }
        if let now { done(now) }
    }

    func grant() {
        let all = lock.withLock { () -> [@Sendable (Bool) -> Void] in
            granted = true
            defer { waiting = [] }
            return waiting
        }
        all.forEach { $0(true) }
    }

    func add(_ id: String, title: String, body: String) { lock.withLock { log.append("add \(id): \(body)") } }
    func remove(_ id: String) { lock.withLock { log.append("remove \(id)") } }
}
