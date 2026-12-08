// Previous and next episode (PROTOCOL.md 4b, "Episodes"): the page's `nav` rides in `media` and in `media_nav`, the
// TV's `media_go` waits for the browser's host to take it, and the TV hears `nav_failed` from the extension or, when
// nothing came in time, from this Mac itself. Against GallerySessionTests' fake receiver on loopback.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import XCTest
@testable import LuchApp
@testable import LuchCast
@testable import LuchLocal
@testable import LuchNet

final class EpisodesTests: XCTestCase {
    private let nav: [String: Any] = [
        "show": "Office", "season": 1, "episode": 5, "title": "Five",
        "prev": ["season": 1, "episode": 4, "title": "Four"], "next": ["season": 2, "episode": 1], "by": "kodik",
    ]

    private func wait(_ what: String, _ ok: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !ok() && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(ok(), what)
    }

    private func open(_ tv: GalleryReceiver) throws -> CastSession {
        try runBlocking { try await CastSession.open(tv.receiver, id: "mac-test", name: "Mac", app: "luch-mac/test") }
    }

    private func navFailed(_ tv: GalleryReceiver) -> [[String: Any]] {
        tv.heard("error").filter { $0["code"] as? String == "nav_failed" && $0["for"] as? String == "media_go" }
    }

    func testTheCastsNavRidesInTheMediaMessage() throws {
        let server = FileServer()
        try server.start(port: 0, address: "127.0.0.1")
        defer { server.stop() }
        let o = try CastOptions(json: ["title": "Five", "nav": nav])
        let msg = try Cast.build(["https://office.test/v/5.mp4"], o: o, server: server, client: "127.0.0.1", me: "127.0.0.1")
        let sent = msg.dictionary.jsonObject
        XCTAssertEqual(sent["t"] as? String, "media")
        let got = try XCTUnwrap(sent["nav"] as? [String: Any])
        XCTAssertEqual(got["show"] as? String, "Office")
        XCTAssertEqual((got["next"] as? [String: Any])?["season"] as? Int, 2)
        XCTAssertEqual(got["by"] as? String, "kodik")
        // As the local socket reads it (NSNumbers): a 1 stays a number, not true; 12.5 stays 12.5.
        var wire = nav
        wire["episode"] = 12.5
        let read = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: wire)) as? [String: Any])
        let fromSocket = try Cast.build(["https://office.test/v/5.mp4"], o: try CastOptions(json: ["nav": read]),
                                        server: server, client: "127.0.0.1", me: "127.0.0.1")
        guard case let .object(n)? = fromSocket.dictionary["nav"] else { return XCTFail("no nav") }
        XCTAssertEqual(n["season"], .int(1))
        XCTAssertEqual(n["episode"], .double(12.5))
        guard case let .object(prev)? = n["prev"] else { return XCTFail("no prev") }
        XCTAssertEqual(prev["season"], .int(1))
        XCTAssertEqual(prev["title"], .string("Four"))
        // none, or null: a media without nav
        for options in [["title": "x"], ["title": "x", "nav": NSNull()]] as [[String: Any]] {
            let plain = try Cast.build(["https://office.test/v/5.mp4"], o: try CastOptions(json: options), server: server,
                                       client: "127.0.0.1", me: "127.0.0.1")
            XCTAssertNil(plain.dictionary["nav"])
        }
    }

    func testMediaNavReachesTheTVAndAnOlderOneIsNotAskedAgain() throws {
        let tv = GalleryReceiver()
        let s = try open(tv)
        try runBlocking { await s.nav(.object(JSONValue.values(self.nav))) }
        wait("media_nav reached the TV") { tv.heard("media_nav").count == 1 }
        XCTAssertEqual((tv.heard("media_nav").first?["nav"] as? [String: Any])?["title"] as? String, "Five")
        try runBlocking { await s.nav(.null) }
        wait("null takes the offer away") { tv.heard("media_nav").count == 2 }
        XCTAssertTrue(tv.heard("media_nav")[1]["nav"] is NSNull)
        // An older receiver does not know it: no more media_nav to it.
        tv.say(["t": "error", "code": "unknown", "for": "media_nav"])
        wait("the session heard the receiver does not know media_nav") { !s.takesNav }
        try runBlocking { await s.nav(.object(JSONValue.values(self.nav))) }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(tv.heard("media_nav").count, 2)
        try? runBlocking { await s.close() }
    }

    func testTheTVsMediaGoIsTakenOnceAndTheBrowsersFailureReachesTheTV() throws {
        let tv = GalleryReceiver()
        let s = try open(tv)
        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits to be taken") { s.pendingGo == "next" }
        let go = try XCTUnwrap(s.offeredGo)
        XCTAssertEqual(go.to, "next")
        XCTAssertEqual(s.offeredGo?.seq, go.seq, "offered until acknowledged")
        s.ackGo(go.seq)
        XCTAssertNil(s.offeredGo, "acknowledged")
        tv.say(["t": "media_go", "to": "sideways"])
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertNil(s.offeredGo, "only next or prev")
        try runBlocking { await s.navFailed("the page was closed") }
        wait("nav_failed reached the TV") { self.navFailed(tv).count == 1 }
        XCTAssertEqual(navFailed(tv).first?["detail"] as? String, "the page was closed")
        try? runBlocking { await s.close() }
    }

    /// The browser said nothing within the time: this Mac answers nav_failed itself, once; a new media in time stops it.
    func testNothingFromTheBrowserInTimeAnswersNavFailed() throws {
        let old = CastSession.navTimeout
        CastSession.navTimeout = 0.4
        defer { CastSession.navTimeout = old }
        let tv = GalleryReceiver()
        let s = try open(tv)
        tv.say(["t": "media_go", "to": "prev"])
        wait("this Mac gave up for the browser") { self.navFailed(tv).count == 1 }
        XCTAssertEqual(navFailed(tv).first?["detail"] as? String, "the browser did not switch the episode")
        XCTAssertNil(s.offeredGo, "a request given up on is not offered any more")
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(navFailed(tv).count, 1)

        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits to be taken") { s.pendingGo == "next" }
        _ = try runBlocking {
            try await s.show(.media(MediaPayload(src: [MediaSource(url: "https://office.test/v/6.mp4")], title: "Six")))
        }
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(navFailed(tv).count, 1, "the new episode came in time")
        XCTAssertNil(s.offeredGo)

        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits to be taken") { s.pendingGo == "next" }
        try runBlocking { await s.navFailed("no next episode on the page") }
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(navFailed(tv).map { $0["detail"] as? String },
                       ["the browser did not switch the episode", "no next episode on the page"],
                       "the browser's own failure, and no second one from this Mac")
        try? runBlocking { await s.close() }
    }

    /// The local socket's commands as Luch.app answers them (the browser's host follows media_state every second).
    func testTheLocalCommands() throws {
        let tv = GalleryReceiver()
        let caster = Caster()
        let r = tv.receiver
        // No session with it: nothing to send, nothing waits, and none is opened for it.
        XCTAssertEqual(caster.handle(["cmd": "media_nav", "id": r.id, "nav": nav], receivers: [r])["ok"] as? Bool, true)
        XCTAssertEqual(caster.handle(["cmd": "media_state", "id": r.id, "host": "h"], receivers: [r])["ok"] as? Bool, true)
        XCTAssertFalse(Caster.commands.contains("media_go_take"), "the go comes with media_state")
        XCTAssertNil(caster.existing(r.id))
        XCTAssertTrue(tv.heard("hello").isEmpty)

        let s = try open(tv)
        caster.adopt(s)
        let server = FileServer()
        try server.start(port: 0, address: "127.0.0.1")
        defer { server.stop() }
        caster.useFiles(server)
        // Host "c" casts; its episodes are heard (another's are refused: testOnlyTheHostThatCastSetsTheEpisodesOrFails).
        let cast: [String: Any] = ["cmd": "cast", "id": r.id, "items": ["https://office.test/v/5.mp4"], "host": "c"]
        XCTAssertEqual(caster.handle(cast, receivers: [r])["kind"] as? String, "media")
        XCTAssertEqual(caster.handle(["cmd": "media_nav", "id": r.id, "nav": nav, "host": "c"], receivers: [r])["ok"] as? Bool, true)
        wait("media_nav reached the TV") { tv.heard("media_nav").count == 1 }
        XCTAssertEqual((tv.heard("media_nav")[0]["nav"] as? [String: Any])?["show"] as? String, "Office")
        _ = caster.handle(["cmd": "media_nav", "id": r.id, "nav": NSNull(), "host": "c"], receivers: [r])
        wait("null too") { tv.heard("media_nav").count == 2 }
        XCTAssertTrue(tv.heard("media_nav")[1]["nav"] is NSNull)

        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits") { s.pendingGo != nil }
        XCTAssertNil(caster.handle(["cmd": "media_state", "id": r.id, "host": "h"], receivers: [r])["go"],
                     "nothing was cast by that host")
        XCTAssertEqual(s.offeredGo?.to, "next")

        let failed = caster.handle(["cmd": "nav_failed", "id": r.id, "detail": "the tab was closed", "host": "c"], receivers: [r])
        XCTAssertEqual(failed["ok"] as? Bool, true)
        wait("nav_failed reached the TV") { self.navFailed(tv).first?["detail"] as? String == "the tab was closed" }
        try? runBlocking { await s.close() }
    }

    /// The browser's host (luchctl's NativeHost): the extension's `nav` op becomes the local command, and a taken
    /// media_go the `go` event, the same as luch-linux's luchctl and luch-win's browser.rs.
    func testTheHostsNavOpAndGoEvent() {
        let n = BrowserNav.local(["id": 3, "op": "nav", "receiver": "tv1", "nav": nav])
        XCTAssertEqual(n?["cmd"] as? String, "media_nav")
        XCTAssertEqual(n?["id"] as? String, "tv1")
        XCTAssertEqual((n?["nav"] as? [String: Any])?["title"] as? String, "Five")
        let off = BrowserNav.local(["id": 4, "op": "nav", "receiver": "tv1", "nav": NSNull()])
        XCTAssertEqual(off?["cmd"] as? String, "media_nav")
        XCTAssertTrue(off?["nav"] is NSNull)
        let none = BrowserNav.local(["id": 4, "op": "nav", "receiver": "tv1"])
        XCTAssertTrue(none?["nav"] is NSNull, "no nav is none")
        let failed = BrowserNav.local(["id": 5, "op": "nav", "receiver": "tv1", "failed": "no next episode"])
        XCTAssertEqual(failed?["cmd"] as? String, "nav_failed")
        XCTAssertEqual(failed?["id"] as? String, "tv1")
        XCTAssertEqual(failed?["detail"] as? String, "no next episode")
        XCTAssertNil(BrowserNav.local(["id": 6, "op": "state", "receiver": "tv1"]))

        var goes = BrowserNav.GoFollower()
        let poll = goes.state("tv1")
        XCTAssertEqual(poll["cmd"] as? String, "media_state")
        XCTAssertEqual(poll["id"] as? String, "tv1")
        XCTAssertEqual(poll["host"] as? String, BrowserNav.hostID)
        XCTAssertNil(poll["go_ack"], "no go yet")
        let answer: [String: Any] = ["ok": true, "state": [:] as [String: Any], "go": "prev", "go_seq": 4]
        let go = goes.event("tv1", answer)
        XCTAssertEqual(go?["event"] as? String, "go")
        XCTAssertEqual(go?["receiver"] as? String, "tv1")
        XCTAssertEqual(go?["to"] as? String, "prev")
        XCTAssertEqual(goes.state("tv1")["go_ack"] as? UInt64, 4, "acknowledged on the next poll")
        XCTAssertNil(goes.event("tv1", answer), "the same go again (the ack was lost): one event")
        XCTAssertEqual(goes.state("tv1")["go_ack"] as? UInt64, 4, "and acknowledged again")
        XCTAssertNil(goes.state("tv2")["go_ack"], "each receiver its own")
        XCTAssertEqual(goes.event("tv1", ["ok": true, "go": "next", "go_seq": 5])?["to"] as? String, "next", "a newer go")
        XCTAssertNil(goes.event("tv1", ["ok": true]))
        XCTAssertNil(goes.event("tv1", ["error": "Luch.app is not running"]))
        XCTAssertNil(goes.event("tv1", ["ok": true, "go": "sideways", "go_seq": 6]))
        XCTAssertNil(goes.event("tv1", ["ok": true, "go": "next"]), "a go without its number")
    }

    /// A `failed` that is not text is still a failure (the same words as luch-linux's luchctl), and its reason is cut
    /// at 300 characters as luch-linux and luch-win cut it.
    func testTheBrowsersFailureIsAFailureWhateverItsTypeAndIsCut() {
        for odd in [42, NSNull(), ["why": "x"], true] as [Any] {
            let q = BrowserNav.local(["id": 1, "op": "nav", "receiver": "tv1", "failed": odd])
            XCTAssertEqual(q?["cmd"] as? String, "nav_failed", "\(odd)")
            XCTAssertEqual(q?["detail"] as? String, "the page could not switch the episode", "\(odd)")
        }
        let long = BrowserNav.local(["id": 2, "op": "nav", "receiver": "tv1", "failed": String(repeating: "я", count: 1000)])
        XCTAssertEqual((long?["detail"] as? String)?.unicodeScalars.count, 300)
    }

    /// What a page might give: every kind of character the shared rule (PROTOCOL.md 4b) turns into a space, fields the
    /// schema does not know, numbers as text, beyond 2^53−1 or below 0, an emoji where the cut falls.
    private let dirty: [String: Any] = [
        "show": "Of\u{202E}fice\r\n", "title": "\u{0}Five\u{2066}\u{200F}  \u{2028}x\u{2029}y\u{200B}z\u{FEFF}",
        "season": 1, "episode": "5",
        "prev": ["title": "Four\u{061C}\u{85}\u{7F}x\u{1B}[2J\u{2060}\u{2065}\u{FFF9}\u{FFFB}\u{200D}.", "season": 9_007_199_254_740_992,
                 "episode": 4, "evil": "x"],
        "next": ["title": String(repeating: "й", count: 199) + "😀👍", "episode": 9_007_199_254_740_991],
        "by": "Kodik", "outro_at": -3, "evil": "x",
    ]

    private func checkClean(_ n: [String: Any], _ file: StaticString = #filePath, _ line: UInt = #line) {
        XCTAssertEqual(n["show"] as? String, "Of fice", file: file, line: line)
        XCTAssertEqual(n["title"] as? String, "Five x y z", "runs of spaces become one", file: file, line: line)
        XCTAssertEqual(n["season"] as? Int, 1, file: file, line: line)
        XCTAssertNil(n["episode"], "a number as text is no number", file: file, line: line)
        XCTAssertEqual(n["by"] as? String, "kodik", "an adapter's id, lowercased", file: file, line: line)
        XCTAssertNil(n["outro_at"], "below 0", file: file, line: line)
        XCTAssertNil(n["evil"], "not in the schema", file: file, line: line)
        let prev = n["prev"] as? [String: Any] ?? [:]
        XCTAssertEqual(prev["title"] as? String, "Four x [2J .", file: file, line: line)
        XCTAssertNil(prev["season"], "beyond 2^53−1", file: file, line: line)
        XCTAssertEqual(prev["episode"] as? Int, 4, file: file, line: line)
        XCTAssertNil(prev["evil"], file: file, line: line)
        let next = n["next"] as? [String: Any] ?? [:]
        XCTAssertEqual(next["title"] as? String, String(repeating: "й", count: 199) + "😀", "200 code points, the emoji whole",
                       file: file, line: line)
        XCTAssertEqual(next["episode"] as? Int, 9_007_199_254_740_991, file: file, line: line)
    }

    /// The rest of the rule: empty text is no field, a `by` that is no adapter's id is dropped, a prev or next that is
    /// not an object is null, only JSON numbers that are finite count.
    func testTheSharedNavRule() throws {
        let server = FileServer()
        try server.start(port: 0, address: "127.0.0.1")
        defer { server.stop() }
        func cleaned(_ nav: [String: Any]) throws -> [String: Any] {
            let msg = try Cast.build(["https://office.test/v/5.mp4"], o: try CastOptions(json: ["nav": nav]), server: server,
                                     client: "127.0.0.1", me: "127.0.0.1")
            return try XCTUnwrap(msg.dictionary.jsonObject["nav"] as? [String: Any])
        }
        let n = try cleaned(["show": " \u{200B}\n ", "title": "", "by": "Kodik <b>", "prev": "Four", "next": 5,
                             "season": true, "episode": 2.5, "outro_at": 1280.5])
        XCTAssertNil(n["show"], "only spaces once cleaned")
        XCTAssertNil(n["title"])
        XCTAssertNil(n["by"])
        XCTAssertTrue(n["prev"] is NSNull, "not an object")
        XCTAssertTrue(n["next"] is NSNull)
        XCTAssertNil(n["season"], "a boolean is no number")
        XCTAssertEqual(n["episode"] as? Double, 2.5)
        XCTAssertEqual(n["outro_at"] as? Double, 1280.5)
        let e = try cleaned(["prev": ["title": "\u{2028}"], "next": NSNull()])
        XCTAssertEqual((e["prev"] as? [String: Any])?.isEmpty, true, "an episode with nothing left")
        XCTAssertTrue(e["next"] is NSNull)
    }

    /// The page's text goes to the TV's buttons as one clean line: no line breaks, controls or direction marks
    /// (a right-to-left override would turn the title around), at most 200 characters, only the schema's fields.
    func testNavTextFromThePageIsOneCleanLineOnTheTV() throws {
        let tv = GalleryReceiver()
        let s = try open(tv)
        try runBlocking { await s.nav(.object(JSONValue.values(self.dirty))) }
        wait("media_nav reached the TV") { tv.heard("media_nav").count == 1 }
        checkClean(try XCTUnwrap(tv.heard("media_nav").first?["nav"] as? [String: Any]))

        let server = FileServer()
        try server.start(port: 0, address: "127.0.0.1")
        defer { server.stop() }
        let msg = try Cast.build(["https://office.test/v/5.mp4"], o: try CastOptions(json: ["nav": dirty]), server: server,
                                 client: "127.0.0.1", me: "127.0.0.1")
        checkClean(try XCTUnwrap(msg.dictionary.jsonObject["nav"] as? [String: Any]))

        try runBlocking { await s.navFailed("bad\npage\u{202E}" + String(repeating: "x", count: 400)) }
        wait("nav_failed reached the TV") { self.navFailed(tv).count == 1 }
        let detail = try XCTUnwrap(navFailed(tv).first?["detail"] as? String)
        XCTAssertTrue(detail.hasPrefix("bad page x"), detail)
        XCTAssertEqual(detail.unicodeScalars.count, 300)
        try? runBlocking { await s.close() }
    }

    /// Each media_go's timer is its own: one that fires late (its cancel raced it) neither gives up on a newer
    /// media_go nor answers one the browser already answered.
    func testALateTimerLeavesANewerMediaGoAlone() throws {
        let tv = GalleryReceiver()
        let s = try open(tv)
        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits") { s.pendingGo == "next" }
        let first = try XCTUnwrap(s.goToken)
        tv.say(["t": "media_go", "to": "prev"])
        wait("a newer media_go waits") { s.pendingGo == "prev" }
        s.goTimedOut(first)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(s.pendingGo, "prev", "the newer media_go still waits")
        XCTAssertTrue(navFailed(tv).isEmpty, "no nav_failed for it")

        let second = try XCTUnwrap(s.goToken)
        try runBlocking { await s.navFailed("no previous episode") }
        wait("the browser's answer reached the TV") { self.navFailed(tv).count == 1 }
        s.goTimedOut(second)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(navFailed(tv).count, 1, "an answered media_go is not answered again")

        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits") { s.pendingGo == "next" }
        s.goTimedOut(try XCTUnwrap(s.goToken))
        wait("its own timer gives up") { self.navFailed(tv).count == 2 }
        XCTAssertEqual(navFailed(tv).last?["detail"] as? String, "the browser did not switch the episode")
        try? runBlocking { await s.close() }
    }

    /// The TV's media_go goes to the browser's host that cast, in the answer to the media_state it asks every second:
    /// another browser's host (another luchctl) following the same TV is not given it, nor can it take it away.
    func testTheMediaGoGoesToTheHostThatCast() throws {
        let tv = GalleryReceiver()
        let caster = Caster()
        let server = FileServer()
        try server.start(port: 0, address: "127.0.0.1")
        defer { server.stop() }
        caster.useFiles(server)
        let r = tv.receiver
        let s = try open(tv)
        caster.adopt(s)
        func cast(_ host: String?) {
            var q: [String: Any] = ["cmd": "cast", "id": r.id, "items": ["https://office.test/v/5.mp4"], "options": ["nav": nav]]
            q["host"] = host
            XCTAssertEqual(caster.handle(q, receivers: [r])["kind"] as? String, "media")
        }
        var lastSeq: Any?
        func poll(_ host: String?, ack: Bool = false) -> String? {
            var q: [String: Any] = ["cmd": "media_state", "id": r.id]
            q["host"] = host
            if ack { q["go_ack"] = lastSeq }
            let a = caster.handle(q, receivers: [r])
            XCTAssertEqual(a["ok"] as? Bool, true)
            if a["go_seq"] != nil { lastSeq = a["go_seq"] }
            return a["go"] as? String
        }

        cast("host-a")
        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits") { s.pendingGo == "next" }
        XCTAssertNil(poll("host-b"), "another browser's host")
        XCTAssertNil(poll(nil), "luchctl media state, the extension's own state op")
        XCTAssertEqual(poll("host-a"), "next", "the host that cast, though another asked first")
        XCTAssertNil(poll("host-a", ack: true), "once the host acknowledged it (testTheGoStaysUntilTheHostAcknowledgesIt)")

        // Another browser casts to the TV: its host is the one asked now.
        cast("host-b")
        tv.say(["t": "media_go", "to": "prev"])
        wait("media_go waits") { s.pendingGo == "prev" }
        XCTAssertNil(poll("host-a"))
        XCTAssertEqual(poll("host-b"), "prev")

        // luchctl cast (no host): no browser switches; the 30 s timer answers.
        cast(nil)
        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits") { s.pendingGo == "next" }
        XCTAssertNil(poll("host-a"))
        XCTAssertNil(poll("host-b"))
        XCTAssertEqual(s.pendingGo, "next")
        try? runBlocking { await s.close() }
    }

    /// A receiver's episodes are the cast's: media_nav and nav_failed from another browser's host (or with none) are
    /// refused with an error and not sent; the host that cast is heard.
    func testOnlyTheHostThatCastSetsTheEpisodesOrFails() throws {
        let tv = GalleryReceiver()
        let caster = Caster()
        let server = FileServer()
        try server.start(port: 0, address: "127.0.0.1")
        defer { server.stop() }
        caster.useFiles(server)
        let r = tv.receiver
        let s = try open(tv)
        caster.adopt(s)
        let cast: [String: Any] = ["cmd": "cast", "id": r.id, "items": ["https://office.test/v/5.mp4"], "host": "host-a"]
        XCTAssertEqual(caster.handle(cast, receivers: [r])["kind"] as? String, "media")

        for host in ["host-b", nil] as [String?] {
            var q: [String: Any] = ["cmd": "media_nav", "id": r.id, "nav": nav]
            q["host"] = host
            XCTAssertNotNil(caster.handle(q, receivers: [r])["error"], "media_nav from \(host ?? "no host")")
            var f: [String: Any] = ["cmd": "nav_failed", "id": r.id, "detail": "not mine"]
            f["host"] = host
            XCTAssertNotNil(caster.handle(f, receivers: [r])["error"], "nav_failed from \(host ?? "no host")")
        }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(tv.heard("media_nav").isEmpty)
        XCTAssertTrue(navFailed(tv).isEmpty)

        XCTAssertEqual(caster.handle(["cmd": "media_nav", "id": r.id, "nav": nav, "host": "host-a"], receivers: [r])["ok"] as? Bool,
                       true)
        wait("the owner's media_nav reached the TV") { tv.heard("media_nav").count == 1 }
        XCTAssertEqual(caster.handle(["cmd": "nav_failed", "id": r.id, "detail": "mine", "host": "host-a"],
                                     receivers: [r])["ok"] as? Bool, true)
        wait("the owner's nav_failed reached the TV") { self.navFailed(tv).first?["detail"] as? String == "mine" }
        XCTAssertEqual(BrowserNav.local(["op": "nav", "receiver": "tv1", "nav": NSNull()])?["host"] as? String, BrowserNav.hostID)
        XCTAssertEqual(BrowserNav.local(["op": "nav", "receiver": "tv1", "failed": "x"])?["host"] as? String, BrowserNav.hostID)
        try? runBlocking { await s.close() }
    }

    /// A reply lost on its way to the host must not leave the TV waiting out the 30 s: the go stays in the owner's
    /// media_state answers, with its number, until the host acknowledges that number (go_ack on its next poll).
    func testTheGoStaysUntilTheHostAcknowledgesIt() throws {
        let tv = GalleryReceiver()
        let caster = Caster()
        let server = FileServer()
        try server.start(port: 0, address: "127.0.0.1")
        defer { server.stop() }
        caster.useFiles(server)
        let r = tv.receiver
        let s = try open(tv)
        caster.adopt(s)
        let cast: [String: Any] = ["cmd": "cast", "id": r.id, "items": ["https://office.test/v/5.mp4"], "host": "host-a"]
        XCTAssertEqual(caster.handle(cast, receivers: [r])["kind"] as? String, "media")
        func poll(_ host: String, ack: Any? = nil) -> [String: Any] {
            var q: [String: Any] = ["cmd": "media_state", "id": r.id, "host": host]
            q["go_ack"] = ack
            return caster.handle(q, receivers: [r])
        }

        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits") { s.pendingGo == "next" }
        let first = poll("host-a")
        XCTAssertEqual(first["go"] as? String, "next")
        let seq = try XCTUnwrap(first["go_seq"] as? NSNumber)
        // That answer never reached the host: the next poll, without an ack, has the same go again.
        let again = poll("host-a")
        XCTAssertEqual(again["go"] as? String, "next", "the go stays until acknowledged")
        XCTAssertEqual(again["go_seq"] as? NSNumber, seq)
        XCTAssertNil(poll("host-b", ack: seq)["go"], "another host's ack is not the owner's")
        XCTAssertEqual(poll("host-a", ack: seq.uint64Value + 7)["go"] as? String, "next", "an ack for another go")
        XCTAssertNil(poll("host-a", ack: seq)["go"], "acknowledged: gone")
        XCTAssertNil(poll("host-a", ack: seq)["go"])
        XCTAssertEqual(s.pendingGo, nil)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(navFailed(tv).isEmpty, "the wait for the browser's switch goes on")

        // A newer media_go has a newer number; an old ack does not take it.
        tv.say(["t": "media_go", "to": "prev"])
        wait("media_go waits") { s.pendingGo == "prev" }
        let newer = poll("host-a", ack: seq)
        XCTAssertEqual(newer["go"] as? String, "prev")
        XCTAssertNotEqual(newer["go_seq"] as? NSNumber, seq)
        try? runBlocking { await s.close() }
    }

    /// A slow TV takes a while to open its player: a cast waits for its media_ready as long as luch-win does (30 s, the
    /// time a page has to switch an episode), not 10 s that would answer "did not answer" for a cast that plays.
    func testACastWaitsForASlowTVsMediaReady() throws {
        let tv = GalleryReceiver()
        tv.mediaReadyDelay = 12
        let s = try open(tv)
        let kind = try runBlocking {
            try await s.show(.media(MediaPayload(src: [MediaSource(url: "https://office.test/v/5.mp4")], title: "Five")))
        }
        XCTAssertEqual(kind, "media")
        try? runBlocking { await s.close() }
    }

    /// The browser's host tells a Luch.app that did not answer in time from one that is not running (a cast may take up
    /// to the TV's 30 s; the host waits longer, the extension longer still).
    func testTheHostsWordsForALocalFailure() {
        XCTAssertEqual(LocalClient.failure(LocalError.notRunning), "Luch.app is not running")
        XCTAssertEqual(LocalClient.failure(LocalError.socket("no response")), "Luch.app did not answer in time")
        XCTAssertGreaterThan(LocalClient.castTimeout, 30 + 5, "the TV's 30 s for media_ready and the connection's 5 s")
        XCTAssertLessThan(LocalClient.castTimeout, 180, "the extension's own wait for a cast (CAST_WAIT_MS)")
    }
}
