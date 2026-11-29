// The browser's way (`via: browser`): Luch.app's relay asks luchctl's gateway, the gateway asks the extension, and a
// fake extension here answers as background.js does (head, body in pieces within its credit, end).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import LuchCast
@testable import LuchLocal

/// The extension's side: answers each `fetch` from `files` (link → status, headers, body), honouring the credit.
final class FakeExtension {
    struct File {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
    }

    var files: [String: File] = [:]
    /// Every message the gateway sent, in order.
    private(set) var heard: [[String: Any]] = []
    private let lock = NSLock()
    private let cond = NSCondition()
    private var credit: [Int: Int] = [:]
    private var cancelled: Set<Int> = []
    /// What stops after the head instead of sending the body (a fetch the browser could not finish).
    var failAfterHead = false
    /// Never answers (a browser that hangs).
    var silent = false
    weak var gateway: BrowserGateway?

    func heardFetches() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return heard.filter { $0["t"] as? String == "fetch" }
    }

    func heard(_ t: String) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return heard.filter { $0["t"] as? String == t }
    }

    func receive(_ m: [String: Any]) {
        lock.lock()
        heard.append(m)
        lock.unlock()
        let id = (m["id"] as? NSNumber)?.intValue ?? 0
        switch m["t"] as? String {
        case "fetch":
            if silent { return }
            let url = m["url"] as? String ?? ""
            let range = m["range"] as? String
            Thread.detachNewThread { self.answer(id, url, range) }
        case "more":
            cond.lock()
            credit[id, default: 0] += BrowserGateway.window
            cond.broadcast()
            cond.unlock()
        case "cancel":
            cond.lock()
            cancelled.insert(id)
            cond.broadcast()
            cond.unlock()
        default: break
        }
    }

    private func answer(_ id: Int, _ url: String, _ range: String?) {
        guard let g = gateway else { return }
        guard var f = files[url] else {
            g.take(["t": "head", "id": id, "status": 404, "url": url, "headers": [:]])
            g.take(["t": "end", "id": id])
            return
        }
        var status = f.status
        if let range, status == 200, let (a, b) = FileServer.parseRange(range, size: UInt64(f.body.count)) {
            f.headers["content-range"] = "bytes \(a)-\(b)/\(f.body.count)"
            f.body = f.body.subdata(in: Int(a)..<Int(b) + 1)
            status = 206
        }
        if f.headers["content-length"] == nil { f.headers["content-length"] = String(f.body.count) }
        g.take(["t": "head", "id": id, "status": status, "url": url, "headers": f.headers])
        if failAfterHead {
            g.take(["t": "fail", "id": id, "why": "net::ERR_CONNECTION_RESET"])
            return
        }
        cond.lock()
        credit[id] = 2 * BrowserGateway.window
        cond.unlock()
        var at = 0
        while at < f.body.count {
            let n = min(256 * 1024, f.body.count - at)
            cond.lock()
            while (credit[id] ?? 0) < n && !cancelled.contains(id) { cond.wait() }
            let stop = cancelled.contains(id)
            credit[id, default: 0] -= n
            cond.unlock()
            if stop { return }
            g.take(["t": "body", "id": id, "data": f.body.subdata(in: at..<at + n).base64EncodedString()])
            at += n
        }
        g.take(["t": "end", "id": id])
    }
}

final class BrowserWayTests: XCTestCase {
    private func gateway() throws -> (BrowserGateway, FakeExtension) {
        let ext = FakeExtension()
        let g = BrowserGateway(send: { ext.receive($0) })
        ext.gateway = g
        try g.start()
        return (g, ext)
    }

    private func server() throws -> FileServer {
        let s = FileServer()
        try s.start(port: 0, address: "127.0.0.1")
        return s
    }

    private func bytes(_ n: Int) -> Data { Data((0..<n).map { UInt8(($0 * 31) % 251) }) }

    func testTheGatewayPassesTheBrowsersAnswerOnWithRangeAndCredit() throws {
        let (g, ext) = try gateway()
        let film = bytes(11 * 1024 * 1024 + 5)
        ext.files["https://office.test/v/film.mp4"] = .init(headers: ["content-type": "video/mp4", "accept-ranges": "bytes"], body: film)
        let link = FileServer.throughURL(g.prefix, "https://office.test/v/film.mp4")
        let whole = testFetch(link, headers: ["Referer": "https://office.test/watch"])
        XCTAssertEqual(whole.0, 200)
        XCTAssertEqual(whole.1["content-type"], "video/mp4")
        XCTAssertEqual(whole.1["x-luch-url"], "https://office.test/v/film.mp4")
        XCTAssertEqual(whole.2, film)
        let ask = ext.heardFetches()[0]
        XCTAssertEqual(ask["url"] as? String, "https://office.test/v/film.mp4")
        XCTAssertEqual(ask["referer"] as? String, "https://office.test/watch")
        XCTAssertEqual(ask["method"] as? String, "GET")
        // 11 MB passed on: a credit after each 4 MB of it
        XCTAssertEqual(ext.heard("more").count, 2)
        let part = testFetch(link, headers: ["Range": "bytes=100-199"])
        XCTAssertEqual(part.0, 206)
        XCTAssertEqual(part.1["content-range"], "bytes 100-199/\(film.count)")
        XCTAssertEqual(part.2, film.subdata(in: 100..<200))
        XCTAssertEqual(ext.heardFetches()[1]["range"] as? String, "bytes=100-199")
        // not ours: no secret, or not a link
        XCTAssertEqual(testFetch("http://127.0.0.1:\(g.port)/nope/x").0, 404)
        XCTAssertEqual(testFetch(g.prefix + "file%3A%2F%2F%2Fetc%2Fpasswd").0, 404)
        XCTAssertEqual(ext.heardFetches().count, 2)
    }

    /// The TV let go (a seek, a stop): the browser is told to stop fetching.
    func testAConnectionClosedEarlyCancelsTheBrowsersFetch() throws {
        let (g, ext) = try gateway()
        ext.files["https://office.test/big.mp4"] = .init(body: bytes(40 * 1024 * 1024))
        let path = String(FileServer.throughURL(g.prefix, "https://office.test/big.mp4").dropFirst("http://127.0.0.1:\(g.port)".count))
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = g.port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        let req = "GET \(path) HTTP/1.1\r\nHost: x\r\n\r\n"
        _ = req.withCString { send(fd, $0, strlen($0), 0) }
        var buf = [UInt8](repeating: 0, count: 65536)
        var got = 0
        while got < 1024 * 1024 { let n = recv(fd, &buf, buf.count, 0); if n <= 0 { break }; got += n }
        close(fd)
        let deadline = Date().addingTimeInterval(5)
        while ext.heard("cancel").isEmpty && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(ext.heard("cancel").count, 1)
        XCTAssertLessThan(ext.heard("more").count, 3, "the browser was not asked for the whole film")
        let wait = Date().addingTimeInterval(3)
        while g.pending > 0 && Date() < wait { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(g.pending, 0)
    }

    func testTheBrowserGoingFailsWhatWaitsAndAllThatFollows() throws {
        let (g, ext) = try gateway()
        ext.silent = true
        let link = FileServer.throughURL(g.prefix, "https://office.test/a.mp4")
        var first: (Int, [String: String], Data) = (0, [:], Data())
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            first = testFetch(link)
            done.signal()
        }
        let deadline = Date().addingTimeInterval(3)
        while ext.heardFetches().isEmpty && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        g.close()
        _ = done.wait(timeout: .now() + 6)
        XCTAssertEqual(first.0, 502)
        XCTAssertEqual(testFetch(link).0, 0, "nothing listens any more")
    }

    func testABrowserThatDoesNotAnswerTimesOut() throws {
        let (g, ext) = try gateway()
        ext.silent = true
        let old = BrowserGateway.headTimeout
        BrowserGateway.headTimeout = 0.5
        defer { BrowserGateway.headTimeout = old }
        XCTAssertEqual(testFetch(FileServer.throughURL(g.prefix, "https://office.test/a.mp4")).0, 504)
        XCTAssertEqual(ext.heard("cancel").count, 1)
    }

    /// Luch.app's relay with `through`: the TV gets our links, every one of them (relative, root-relative, another
    /// host's) fetched by the browser, resolved against where the playlist ended up.
    func testARelayThroughTheBrowserRewritesPlaylistsAndFetchesEveryPieceThere() throws {
        let (g, ext) = try gateway()
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000\nlow/index.m3u8?t=1\n"
        let media = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"/keys/k.bin\"\n#EXTINF:4,\nseg0.ts\n#EXTINF:4,\nhttps://cdn.office.test/s/seg1.ts\n"
        ext.files["https://office.test/v/master.m3u8"] = .init(headers: ["content-type": "application/vnd.apple.mpegurl"], body: Data(master.utf8))
        ext.files["https://office.test/v/low/index.m3u8?t=1"] = .init(body: Data(media.utf8))
        ext.files["https://office.test/keys/k.bin"] = .init(body: Data("key".utf8))
        ext.files["https://office.test/v/low/seg0.ts"] = .init(body: Data("zero".utf8))
        ext.files["https://cdn.office.test/s/seg1.ts"] = .init(body: Data("one".utf8))
        let relay = try server()
        var o = try CastOptions(json: ["via": "sender", "through": g.prefix, "headers": ["Referer": "https://office.test/watch"]])
        o.title = "x"
        let msg = try Cast.build(["https://office.test/v/master.m3u8"], o: o, server: relay, client: "127.0.0.1", me: "127.0.0.1")
        XCTAssertEqual(msg["via"] as? String, "sender")
        XCTAssertNil(msg["headers"], "the page's headers stay here")
        let top = ((msg["src"] as? [[String: Any]])?.first?["url"] as? String) ?? ""
        let (code, _, body) = testFetch(top)
        XCTAssertEqual(code, 200)
        let variant = String(decoding: body, as: UTF8.self).split(separator: "\n").first { !$0.hasPrefix("#") }.map(String.init) ?? ""
        XCTAssertTrue(variant.hasPrefix("http://127.0.0.1:\(relay.port)/"), variant)
        let list = String(decoding: testFetch(variant).2, as: UTF8.self)
        let links = list.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init)
        let key = list.components(separatedBy: "URI=\"")[1].components(separatedBy: "\"")[0]
        XCTAssertEqual(links.count, 2, list)
        XCTAssertEqual(String(decoding: testFetch(key).2, as: UTF8.self), "key")
        XCTAssertEqual(String(decoding: testFetch(links[0]).2, as: UTF8.self), "zero")
        XCTAssertEqual(String(decoding: testFetch(links[1]).2, as: UTF8.self), "one")
        let asked = ext.heardFetches().map { $0["url"] as? String ?? "" }
        XCTAssertEqual(asked, ["https://office.test/v/master.m3u8", "https://office.test/v/low/index.m3u8?t=1",
                               "https://office.test/keys/k.bin", "https://office.test/v/low/seg0.ts",
                               "https://cdn.office.test/s/seg1.ts"])
        XCTAssertEqual(ext.heardFetches()[0]["referer"] as? String, "https://office.test/watch")
    }

    /// A DASH manifest through the browser: its folder is shared, and a piece under it is asked of the browser too.
    func testADashManifestThroughTheBrowserFetchesItsPiecesThere() throws {
        let (g, ext) = try gateway()
        let mpd = "<MPD><Period><AdaptationSet><SegmentTemplate media=\"chunk-$Number$.m4s\"/></AdaptationSet></Period></MPD>"
        ext.files["https://office.test/d/clip.mpd"] = .init(headers: ["content-type": "application/dash+xml"], body: Data(mpd.utf8))
        ext.files["https://office.test/d/chunk-7.m4s"] = .init(body: Data("seven".utf8))
        let relay = try server()
        let t = relay.share(.relay(url: "https://office.test/d/clip.mpd", headers: [:], through: g.prefix), client: "127.0.0.1", mime: "")
        let out = String(decoding: testFetch(relay.url(host: "127.0.0.1", token: t, name: "clip.mpd")).2, as: UTF8.self)
        let base = out.components(separatedBy: "<BaseURL>")[1].components(separatedBy: "</BaseURL>")[0]
        XCTAssertTrue(base.hasPrefix("http://127.0.0.1:\(relay.port)/"), out)
        XCTAssertEqual(String(decoding: testFetch(base + "chunk-7.m4s").2, as: UTF8.self), "seven")
        XCTAssertEqual(ext.heardFetches().last?["url"] as? String, "https://office.test/d/chunk-7.m4s")
    }

    /// The origin's refusal reaches the TV as it is, so its player fails with that error instead of playing nothing
    /// (a CDN's 410 for an expired link), both through the browser and through this Mac.
    func testAnOriginsRefusalReachesTheTVAsItIs() throws {
        let (g, ext) = try gateway()
        ext.files["https://cdn.example/gone.mp4"] = .init(status: 410, headers: ["content-type": "text/html"], body: Data("<h1>Gone</h1>".utf8))
        let relay = try server()
        let viaBrowser = relay.share(.relay(url: "https://cdn.example/gone.mp4", headers: [:], through: g.prefix), client: "127.0.0.1", mime: "")
        let a = testFetch(relay.url(host: "127.0.0.1", token: viaBrowser, name: "gone.mp4"), headers: ["Range": "bytes=0-"])
        XCTAssertEqual(a.0, 410)
        let origin = TestHTTPServer { _ in TestResponse(status: 410, headers: [("Content-Type", "text/html")], body: Data("gone".utf8)) }
        let own = relay.share(.relay(url: "http://127.0.0.1:\(origin.port)/v.mp4", headers: [:]), client: "127.0.0.1", mime: "")
        XCTAssertEqual(testFetch(relay.url(host: "127.0.0.1", token: own, name: "v.mp4"), headers: ["Range": "bytes=0-"]).0, 410)
        // a body the browser could not finish: the TV sees it cut short, not a whole one
        ext.failAfterHead = true
        ext.files["https://office.test/cut.mp4"] = .init(body: bytes(1000))
        let cut = relay.share(.relay(url: "https://office.test/cut.mp4", headers: [:], through: g.prefix), client: "127.0.0.1", mime: "")
        let c = testFetch(relay.url(host: "127.0.0.1", token: cut, name: "cut.mp4"))
        XCTAssertNotEqual(c.2.count, 1000)
    }

    func testThroughIsOnlyEverTheLoopback() {
        XCTAssertNoThrow(try CastOptions(json: ["through": "http://127.0.0.1:5000/abc/"]))
        XCTAssertThrowsError(try CastOptions(json: ["through": "http://192.168.1.9:5000/abc/"]))
        XCTAssertThrowsError(try CastOptions(json: ["through": "http://127.0.0.1.example.com/"]))
    }
}
