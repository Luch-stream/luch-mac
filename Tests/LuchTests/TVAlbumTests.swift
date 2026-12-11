// Several pictures on a TV without Luch, as luchd's album.rs and luch-win's src/tvs/album.rs show them: an album (a
// `photo` message with several items) turns with `next`, `prev` and `photo_index` on every way (DLNA and Google Cast
// by each picture's link, AirPlay as stills); a slideshow (`interval`) turns it by itself; a PDF goes as pictures of
// its pages (PDFKit, 1920 px, made as they come). Every state says `photos` and `photo_index`. Also: the order of a
// TV's ways for files (a paired AirPlay ahead of DLNA, the old way after it) and the menu's page turns.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import ImageIO
import LuchProto
import UniformTypeIdentifiers
import XCTest
@testable import LuchCast
@testable import LuchTV

final class TVAlbumTests: XCTestCase {
    private func files() throws -> FileServer {
        let s = FileServer()
        try s.start(port: 0, address: "127.0.0.1")
        return s
    }

    private func dir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("luch-album-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// A JPEG of one colour.
    func jpeg(_ name: String, in d: URL, grey: CGFloat, _ w: Int = 64, _ h: Int = 48) throws -> String {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: grey, green: grey, blue: grey, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let u = d.appendingPathComponent(name)
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(u as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return u.path
    }

    func album(_ n: Int) throws -> [String] {
        let d = dir()
        return try (0..<n).map { try jpeg("photo\($0 + 1).jpg", in: d, grey: CGFloat($0 + 1) / CGFloat(n + 1)) }
    }

    /// A PDF of `pages` landscape pages (A4 turned), each a different grey.
    func pdf(_ pages: Int) throws -> String {
        let u = dir().appendingPathComponent("slides.pdf")
        var box = CGRect(x: 0, y: 0, width: 842, height: 595)
        let ctx = try XCTUnwrap(CGContext(u as CFURL, mediaBox: &box, nil))
        for p in 0..<pages {
            ctx.beginPDFPage(nil)
            let g = CGFloat(p + 1) / CGFloat(pages + 1)
            ctx.setFillColor(CGColor(red: g, green: g, blue: g, alpha: 1))
            ctx.fill(box)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return u.path
    }

    func run(_ tvs: TVs, _ row: String, _ srv: FileServer, _ r: [String: Any]) -> [String: Any] {
        tvs.handle(r, row: row, luch: [], files: { srv })?.jsonObject ?? ["error": "not a TV's command"]
    }

    // MARK: - DLNA

    func testAnAlbumTurnsOnADLNATV() throws {
        let fake = FakeRenderer(dur: 600)
        let tvs = TVs()
        let d = try XCTUnwrap(try SSDP.describe(fake.location).get())
        tvs.saw(d)
        let srv = try files()
        let states = States()
        tvs.onState = { _, m in states.add(m.dictionary.jsonObject) }
        let items = try album(3)
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "cast", "items": items])["kind"] as? String, "photo")
        let first = states.until("the first of three") { $0["photos"] as? Int == 3 && $0["photo_index"] as? Int == 0 }
        XCTAssertEqual(first["state"] as? String, "playing")
        let set = { fake.actions.filter { $0 == "SetAVTransportURI" }.count }
        XCTAssertEqual(set(), 1)
        XCTAssertTrue(fake.with { $0.meta.contains("object.item.imageItem.photo") && $0.uri.contains("photo1") },
                      fake.with { $0.uri })

        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "next"]])["error"])
        states.until("the second") { $0["photo_index"] as? Int == 1 }
        XCTAssertTrue(fake.with { $0.uri.contains("photo2") })
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "photo_index", "index": 2]])["error"])
        states.until("the third") { $0["photo_index"] as? Int == 2 }
        XCTAssertTrue(fake.with { $0.uri.contains("photo3") })
        // The menu's and luchctl's page turns work on a TV's album too.
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "page", "what": "prev"])["page"] as? String, "2/3")
        states.until("the second again") { $0["photo_index"] as? Int == 1 }
        XCTAssertNotNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "photo_index", "index": 3]])["error"])
        XCTAssertNotNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "seek", "pos": 3]])["error"])
        XCTAssertEqual(set(), 4)
        XCTAssertTrue(fake.with { av in av.fetches.allSatisfy { $0.status == 200 || $0.status == 206 } })
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "stop_cast"])["error"])
        XCTAssertEqual(states.until("stopped")["reason"] as? String, "sender")
        XCTAssertEqual(fake.actions.last, "Stop")
    }

    /// A turn the TV took the link of but refused to Play (701, busy a moment) is a failed turn, not the end of the
    /// album: the TV now holding another of the album's pictures is no other sender's media.
    func testATurnTheTVWouldNotPlayLeavesTheAlbumOn() throws {
        let fake = FakeRenderer(dur: 600)
        let tvs = TVs()
        let d = try XCTUnwrap(try SSDP.describe(fake.location).get())
        tvs.saw(d)
        let srv = try files()
        let states = States()
        tvs.onState = { _, m in states.add(m.dictionary.jsonObject) }
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "cast", "items": try album(3)])["kind"] as? String, "photo")
        states.until("the first") { $0["photo_index"] as? Int == 0 && $0["photos"] as? Int == 3 }
        fake.with { $0.failPlays = 1 }
        XCTAssertNotNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "next"]])["error"])
        XCTAssertTrue(fake.with { $0.uri.contains("photo2") })
        // Two polls of the TV (DLNA.picturePoll) while it holds the picture it would not play.
        Thread.sleep(forTimeInterval: DLNA.picturePoll * 2 + 0.5)
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "next"]])["error"])
        states.until("the second, the album still on") { $0["photo_index"] as? Int == 1 }
        // Another sender's link is still the end.
        fake.with { $0.uri = "http://192.0.2.7/other.mp4" }
        XCTAssertEqual(states.until("replaced", timeout: DLNA.picturePoll * 3) { $0["state"] as? String == "stopped" }["reason"]
                       as? String, "replaced")
    }

    /// The parity runner's `dlna/album`: three photos with `interval` 2 go one after another by themselves.
    func testASlideshowTurnsByItselfAndPauses() throws {
        let fake = FakeRenderer(dur: 600)
        let tvs = TVs()
        let d = try XCTUnwrap(try SSDP.describe(fake.location).get())
        tvs.saw(d)
        let srv = try files()
        let states = States()
        tvs.onState = { _, m in states.add(m.dictionary.jsonObject) }
        let r = run(tvs, d.id, srv, ["cmd": "cast", "items": try album(3), "options": ["interval": 2]])
        XCTAssertEqual(r["kind"] as? String, "photo", "\(r)")
        let s0 = states.until("the first") { $0["photo_index"] as? Int == 0 }
        XCTAssertEqual(s0["interval"] as? Double, 2)
        states.until("the second, by itself", timeout: 4) { $0["photo_index"] as? Int == 1 }
        states.until("the third, by itself", timeout: 4) { $0["photo_index"] as? Int == 2 }
        XCTAssertEqual(fake.actions.filter { $0 == "SetAVTransportURI" }.count, 3)
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "pause"]])["error"])
        states.until("paused") { $0["state"] as? String == "paused" }
        Thread.sleep(forTimeInterval: 2.6)
        XCTAssertEqual(fake.actions.filter { $0 == "SetAVTransportURI" }.count, 3, "paused: no turn")
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "play"]])["error"])
        // After the last, the first again.
        states.until("the first again", timeout: 4) { $0["photo_index"] as? Int == 0 && $0["state"] as? String == "playing" }
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "stop_cast"])["error"])
        states.until("stopped")
    }

    // MARK: - Google Cast

    func testAnAlbumTurnsOnAChromecastInOneSession() throws {
        let fake = try FakeCast(dur: 600)
        let d = CastDNS.device(address: "127.0.0.1", port: fake.port,
                               txt: ["id": "1c4f3a2b9d8e7f60a1b2c3d4e5f60718", "md": "Chromecast", "fn": "Living room TV",
                                     "ca": "4101"])!
        let tvs = TVs()
        tvs.saw(d)
        let srv = try files()
        let states = States()
        tvs.onState = { _, m in states.add(m.dictionary.jsonObject) }
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "cast", "items": try album(2)])["kind"] as? String, "photo")
        states.until("the first") { $0["photo_index"] as? Int == 0 && $0["photos"] as? Int == 2 }
        XCTAssertTrue(fake.with { $0.content.contains("photo1") })
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "next"]])["error"])
        states.until("the second") { $0["photo_index"] as? Int == 1 }
        fake.with { tv in
            XCTAssertTrue(tv.content.contains("photo2"), tv.content)
            XCTAssertEqual(tv.log.filter { $0 == "receiver LAUNCH" }.count, 1, "one app session: \(tv.log)")
            XCTAssertEqual(tv.log.filter { $0 == "media LOAD" }.count, 2)
        }
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "stop_cast"])["error"])
        XCTAssertEqual(states.until("stopped")["reason"] as? String, "sender")
        XCTAssertNil(fake.with { $0.app })
    }

    /// Another phone's media loaded into the album's app session ends the album (replaced); the album's own pictures'
    /// statuses do not.
    func testAnotherSendersMediaInTheAppEndsAChromecastAlbum() throws {
        let fake = try FakeCast(dur: 600)
        let d = CastDNS.device(address: "127.0.0.1", port: fake.port,
                               txt: ["id": "1c4f3a2b9d8e7f60a1b2c3d4e5f60718", "md": "Chromecast", "fn": "Living room TV",
                                     "ca": "4101"])!
        let tvs = TVs()
        tvs.saw(d)
        let srv = try files()
        let states = States()
        tvs.onState = { _, m in states.add(m.dictionary.jsonObject) }
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "cast", "items": try album(2)])["kind"] as? String, "photo")
        states.until("the first") { $0["photo_index"] as? Int == 0 && $0["photos"] as? Int == 2 }
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "next"]])["error"])
        states.until("the second") { $0["photo_index"] as? Int == 1 }
        fake.loadFromAnother("http://192.0.2.7/other.mp4")
        XCTAssertEqual(states.until("replaced") { $0["state"] as? String == "stopped" }["reason"] as? String, "replaced")
    }

    /// A picture the TV takes long to load holds nothing up: a stop meanwhile ends the show at once, and the turn
    /// asked for is told it did not happen.
    func testAStopWhileAChromecastLoadsAPictureIsNotHeldUp() throws {
        let fake = try FakeCast(dur: 600)
        let d = CastDNS.device(address: "127.0.0.1", port: fake.port,
                               txt: ["id": "1c4f3a2b9d8e7f60a1b2c3d4e5f60718", "md": "Chromecast", "fn": "Living room TV",
                                     "ca": "4101"])!
        let tvs = TVs()
        tvs.saw(d)
        let srv = try files()
        let states = States()
        tvs.onState = { _, m in states.add(m.dictionary.jsonObject) }
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "cast", "items": try album(2)])["kind"] as? String, "photo")
        states.until("the first") { $0["photo_index"] as? Int == 0 }
        fake.with { $0.loadsUnanswered = 1 }
        let turned = Box<[String: Any]?>(nil)
        let asked = expectation(description: "the turn answered")
        DispatchQueue.global().async {
            turned.value = self.run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "next"]])
            asked.fulfill()
        }
        XCTAssertTrue(waitUntil(3) { fake.with { $0.log.filter { $0 == "media LOAD" }.count == 2 } })
        let t0 = Date()
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "stop_cast"])["error"])
        XCTAssertLessThan(Date().timeIntervalSince(t0), 5, "not held up by the LOAD")
        XCTAssertEqual(states.until("stopped", timeout: 5)["reason"] as? String, "sender")
        wait(for: [asked], timeout: 5)
        XCTAssertNotNil(turned.value?["error"], "the turn did not happen: \(turned.value ?? [:])")
    }

    /// While a picture loads, the app closed on the TV is noticed (its RECEIVER_STATUS no longer names it).
    func testAnAppClosedOnTheTVWhileAPictureLoadsIsNoticed() throws {
        let fake = try FakeCast(dur: 600)
        let d = CastDNS.device(address: "127.0.0.1", port: fake.port,
                               txt: ["id": "1c4f3a2b9d8e7f60a1b2c3d4e5f60718", "md": "Chromecast", "fn": "Living room TV",
                                     "ca": "4101"])!
        let tvs = TVs()
        tvs.saw(d)
        let srv = try files()
        let states = States()
        tvs.onState = { _, m in states.add(m.dictionary.jsonObject) }
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "cast", "items": try album(2)])["kind"] as? String, "photo")
        states.until("the first") { $0["photo_index"] as? Int == 0 }
        fake.with { $0.loadsUnanswered = 1 }
        DispatchQueue.global().async { _ = self.run(tvs, d.id, srv, ["cmd": "media_cmd", "media": ["do": "next"]]) }
        XCTAssertTrue(waitUntil(3) { fake.with { $0.log.filter { $0 == "media LOAD" }.count == 2 } })
        fake.with { t in
            t.app = nil
            t.push = t.receiverStatus(0)
        }
        XCTAssertEqual(states.until("stopped", timeout: 5)["state"] as? String, "stopped")
    }

    private func waitUntil(_ seconds: Double, _ done: () -> Bool) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while !done(), Date() < until { Thread.sleep(forTimeInterval: 0.05) }
        return done()
    }

    // MARK: - AirPlay, paired

    /// Several photos to a paired AirPlay TV: mirrored as stills (one `/photo` each would not turn), as luch-win.
    func testAnAlbumOnAPairedAirPlayTVGoesAsStills() throws {
        let tv = try FakeAppleTV()
        defer { tv.stop() }
        var info = AirPlayInfo(deviceID: "AA:BB:CC:00:11:22", features: tv.features, model: "AppleTV14,1")
        info.flags = 0
        let d = Device(id: "airplay:aabbcc001122", kind: .airplay, name: "Living room TV", model: "AppleTV14,1",
                       address: "127.0.0.1", port: tv.port, control: .airplay(info))
        let items = try album(2)
        var m = Media()
        m.photo = true
        m.photos = items.map { p in
            var i = Media()
            i.url = URL(fileURLWithPath: p).absoluteString
            i.mime = "image/jpeg"
            i.photo = true
            return i
        }
        m.url = m.photos[0].url
        let states = AirPlayPlayTests.States()
        let s = try AirPlayPlay.play(d, m, link: try AirPlayLink.open(tv.target(), pairing: nil), onState: states.sink)
        XCTAssertTrue(tv.wait { $0.frames.count >= 3 })
        XCTAssertEqual(tv.log.with { $0.photos.count }, 0, "not by /photo")
        XCTAssertEqual(s.state.extra["photos"], .int(2))
        let before = tv.log.with { $0.frames.count }
        XCTAssertNoThrow(try s.ask(.cmd(MediaCmdPayload(do: "next"))).get())
        XCTAssertTrue(tv.wait { $0.frames.count >= before + 3 })
        XCTAssertEqual(s.state.extra["photo_index"], .int(1))
        XCTAssertNoThrow(try s.ask(.stop).get())
        XCTAssertTrue(tv.wait { $0.teardown })
    }

    // MARK: - PDF

    /// Pages asked for from several threads (the TV's turn, the next one drawn aside) are drawn one at a time: one
    /// PDFKit document is not drawn on two threads at once.
    func testAPDFsPagesAreDrawnOneAtATime() throws {
        let doc = try PDFPages(URL(fileURLWithPath: try pdf(8)))
        let failed = Guarded(0)
        DispatchQueue.concurrentPerform(iterations: 8) { n in
            do { try doc.ready(n) } catch { failed.change { $0 += 1 } }
        }
        XCTAssertEqual(failed.value, 0)
        for n in 0..<8 { XCTAssertTrue(doc.wait(made: n, within: 10), "page \(n + 1)") }
        XCTAssertEqual(doc.mostAtOnce, 1)
    }

    func testAPDFsPagesAreDrawn1920Wide() throws {
        let doc = try PDFPages(URL(fileURLWithPath: try pdf(3)))
        XCTAssertEqual(doc.count, 3)
        let p = try doc.ready(1)
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(p as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 1920)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 1357, "A4's sides kept")
        XCTAssertEqual(CGImageSourceGetType(src) as String?, UTType.jpeg.identifier)
        // The next page is made on the side, ready when it is asked for.
        XCTAssertTrue(doc.wait(made: 2, within: 5))
        XCTAssertThrowsError(try doc.ready(3))
        XCTAssertThrowsError(try PDFPages(URL(fileURLWithPath: "/nonexistent.pdf")))
    }

    /// The parity runner's `dlna/pdf`: a PDF to a DLNA TV goes as pictures of its pages, turned as pages.
    func testAPDFGoesToADLNATVAsPicturesOfItsPages() throws {
        let fake = FakeRenderer(dur: 600)
        let tvs = TVs()
        let d = try XCTUnwrap(try SSDP.describe(fake.location).get())
        tvs.saw(d)
        let srv = try files()
        let states = States()
        tvs.onState = { _, m in states.add(m.dictionary.jsonObject) }
        let r = run(tvs, d.id, srv, ["cmd": "cast", "items": [try pdf(3)]])
        XCTAssertEqual(r["kind"] as? String, "doc", "\(r)")
        states.until("page 1 of 3") { $0["photos"] as? Int == 3 && $0["photo_index"] as? Int == 0 }
        fake.with { av in
            XCTAssertTrue(av.meta.contains("object.item.imageItem.photo"), av.meta)
            XCTAssertTrue(av.meta.contains("image/jpeg"), av.meta)
            XCTAssertTrue([200, 206].contains(av.fetches.last?.status ?? 0), "\(av.fetches)")
            XCTAssertEqual(av.fetches.last?.headers["content-type"], "image/jpeg")
        }
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "page", "what": "next"])["page"] as? String, "2/3")
        states.until("page 2") { $0["photo_index"] as? Int == 1 }
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "page", "what": "3"])["page"] as? String, "3/3")
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "stop_cast"])["error"])
        states.until("stopped")
    }

    func testAPDFGoesToAChromecastAsPictures() throws {
        let fake = try FakeCast(dur: 600)
        let d = CastDNS.device(address: "127.0.0.1", port: fake.port,
                               txt: ["id": "1c4f3a2b9d8e7f60a1b2c3d4e5f60718", "md": "Chromecast", "fn": "Living room TV",
                                     "ca": "4101"])!
        let tvs = TVs()
        tvs.saw(d)
        let srv = try files()
        let states = States()
        tvs.onState = { _, m in states.add(m.dictionary.jsonObject) }
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "cast", "items": [try pdf(2)]])["kind"] as? String, "doc")
        states.until("page 1") { $0["photos"] as? Int == 2 }
        XCTAssertTrue(fake.with { $0.content.contains(".jpg") }, fake.with { $0.content })
        XCTAssertEqual(run(tvs, d.id, srv, ["cmd": "page", "what": "next"])["page"] as? String, "2/2")
        XCTAssertNil(run(tvs, d.id, srv, ["cmd": "stop_cast"])["error"])
        states.until("stopped")
    }

    // MARK: - the order of ways for files

    /// As luchd and luch-win: Luch, Cast, a paired AirPlay, DLNA, an old-way AirPlay last (its `/play` tells nothing
    /// of what plays).
    func testAPairedAirPlayGoesAheadOfDLNAAndTheOldWayAfterIt() throws {
        let paired = try XCTUnwrap(AirPlayDNS.device(address: "192.0.2.9", port: 7000,
                                                     txt: ["deviceid": "A2:8C:C9:00:40:60", "features": "0x4A7FDFD5,0x3C155FDE",
                                                           "model": "AppleTV14,1", "flags": "0x4"],
                                                     instance: "TV"))
        let old = try XCTUnwrap(AirPlayDNS.device(address: "192.0.2.9", port: 7000,
                                                  txt: ["model": "AppleTV3,2", "srcvers": "220.68",
                                                        "features": "0x527FFFF7,0x1E", "flags": "0x4", "vv": "2"],
                                                  instance: "TV"))
        let dlna = Entry(kind: .dlna, id: "dlna:t", name: "TV", model: "", address: "192.0.2.9", port: 1400)
        let cast = Entry(kind: .cast, id: "cast:t", name: "TV", model: "", address: "192.0.2.9", port: 8009)
        let luch = Entry(kind: .luch, id: "3f0c", name: "TV", model: "", address: "192.0.2.9", port: 47800)
        for need in ["media", "photo"] {
            XCTAssertEqual(pickMedia(group([dlna, Entry(paired)]), id: dlna.id, forced: nil, need: need)?.kind, .airplay, need)
            XCTAssertEqual(pickMedia(group([dlna, Entry(old)]), id: dlna.id, forced: nil, need: need)?.kind, .dlna, need)
            XCTAssertEqual(pickMedia(group([dlna, Entry(paired), cast]), id: dlna.id, forced: nil, need: need)?.kind, .cast)
            XCTAssertEqual(pickMedia(group([dlna, Entry(paired), cast, luch]), id: dlna.id, forced: nil, need: need)?.kind,
                           .luch)
            XCTAssertEqual(pickMedia(group([Entry(old)]), id: old.id, forced: nil, need: need)?.kind, .airplay)
        }
        XCTAssertEqual(pickMedia(group([dlna, Entry(paired)]), id: dlna.id, forced: nil)?.kind, .airplay)
        XCTAssertEqual(pickMedia(group([dlna, Entry(old)]), id: dlna.id, forced: .airplay)?.kind, .airplay)
    }

    /// A picture is named in the log by its place and the TV's model only; a refusal keeps the UPnP error and nothing
    /// that may name an address (as luchd's and luch-win's dlna.rs).
    func testAPictureIsLoggedByItsPlaceAndARefusalByItsUpnpErrorOnly() {
        XCTAssertEqual(DLNA.label(1, of: 5, model: "50UK6550PLD"), "photo 2/5 on dlna (50UK6550PLD)")
        XCTAssertEqual(DLNA.whyRefused("Play: UPnP error 701 (Transition not available)"),
                       "Play: UPnP error 701 (Transition not available)")
        XCTAssertEqual(DLNA.whyRefused("SetAVTransportURI: could not connect to http://192.0.2.7:1400/AVTransport"),
                       "the TV did not answer")
    }
}
