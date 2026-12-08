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
        XCTAssertEqual(s.takeGo(), "next")
        XCTAssertNil(s.takeGo(), "taken once")
        tv.say(["t": "media_go", "to": "sideways"])
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertNil(s.takeGo(), "only next or prev")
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
        XCTAssertNil(s.takeGo(), "a request given up on is not taken any more")
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(navFailed(tv).count, 1)

        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits to be taken") { s.pendingGo == "next" }
        _ = try runBlocking {
            try await s.show(.media(MediaPayload(src: [MediaSource(url: "https://office.test/v/6.mp4")], title: "Six")))
        }
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(navFailed(tv).count, 1, "the new episode came in time")
        XCTAssertNil(s.takeGo())

        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits to be taken") { s.pendingGo == "next" }
        try runBlocking { await s.navFailed("no next episode on the page") }
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(navFailed(tv).map { $0["detail"] as? String },
                       ["the browser did not switch the episode", "no next episode on the page"],
                       "the browser's own failure, and no second one from this Mac")
        try? runBlocking { await s.close() }
    }

    /// The local socket's commands as Luch.app answers them (the browser's host polls media_go_take every second).
    func testTheLocalCommands() throws {
        let tv = GalleryReceiver()
        let caster = Caster()
        let r = tv.receiver
        // No session with it: nothing to send, nothing waits, and none is opened for it.
        XCTAssertEqual(caster.handle(["cmd": "media_nav", "id": r.id, "nav": nav], receivers: [r])["ok"] as? Bool, true)
        XCTAssertEqual(caster.handle(["cmd": "media_go_take", "id": r.id], receivers: [r])["ok"] as? Bool, true)
        XCTAssertNil(caster.existing(r.id))
        XCTAssertTrue(tv.heard("hello").isEmpty)

        let s = try open(tv)
        caster.adopt(s)
        XCTAssertEqual(caster.handle(["cmd": "media_nav", "id": r.id, "nav": nav], receivers: [r])["ok"] as? Bool, true)
        wait("media_nav reached the TV") { tv.heard("media_nav").count == 1 }
        XCTAssertEqual((tv.heard("media_nav")[0]["nav"] as? [String: Any])?["show"] as? String, "Office")
        _ = caster.handle(["cmd": "media_nav", "id": r.id, "nav": NSNull()], receivers: [r])
        wait("null too") { tv.heard("media_nav").count == 2 }
        XCTAssertTrue(tv.heard("media_nav")[1]["nav"] is NSNull)

        tv.say(["t": "media_go", "to": "next"])
        wait("media_go waits") { s.pendingGo != nil }
        let taken = caster.handle(["cmd": "media_go_take", "id": r.id], receivers: [r])
        XCTAssertEqual(taken["to"] as? String, "next")
        XCTAssertNil(caster.handle(["cmd": "media_go_take", "id": r.id], receivers: [r])["to"])

        let failed = caster.handle(["cmd": "nav_failed", "id": r.id, "detail": "the tab was closed"], receivers: [r])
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

        XCTAssertEqual(BrowserNav.take("tv1")["cmd"] as? String, "media_go_take")
        let go = BrowserNav.event("tv1", ["ok": true, "to": "prev"])
        XCTAssertEqual(go?["event"] as? String, "go")
        XCTAssertEqual(go?["receiver"] as? String, "tv1")
        XCTAssertEqual(go?["to"] as? String, "prev")
        XCTAssertNil(BrowserNav.event("tv1", ["ok": true]))
        XCTAssertNil(BrowserNav.event("tv1", ["error": "Luch.app is not running"]))
        XCTAssertNil(BrowserNav.event("tv1", ["ok": true, "to": "sideways"]))
    }
}
