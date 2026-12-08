// The phone's gallery against a fake receiver on loopback: the photo list goes with links to files made only when the
// TV fetches them (with a plain HTTP/1.0 GET, as the Android receiver does), and the TV's own turns come back.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto
import XCTest
@testable import LuchCast
@testable import LuchGallery
@testable import LuchNet

/// A receiver that shows photos and plays media: answers photo with photo_ready, fetches what it is told to.
final class GalleryReceiver: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private var client: Int32 = -1
    private let lock = NSLock()
    private var got: [[String: Any]] = []
    /// How long it takes to answer a media with media_ready: a slow TV opening its player.
    var mediaReadyDelay: TimeInterval = 0

    init() {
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
                if more.isEmpty {
                    // The reader closes it: closed under a read, availableData throws (EBADF) and ends the tests.
                    lock.withLock { if client == c { close(c); client = -1 } }
                    return
                }
                buffer.append(more)
                while let nl = buffer.firstIndex(of: 10) {
                    let one = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    guard let m = (try? JSONSerialization.jsonObject(with: one)) as? [String: Any] else { continue }
                    lock.withLock { got.append(m) }
                    switch m["t"] as? String {
                    case "hello":
                        say(["t": "welcome", "v": 0, "name": "Living room TV", "modes": ["photo", "media"],
                             "decoders": ["video/avc", "video/hevc"], "max": "3840x2160"])
                    case "photo": say(["t": "photo_ready"])
                    case "media":
                        if mediaReadyDelay > 0 {
                            DispatchQueue.global().asyncAfter(deadline: .now() + mediaReadyDelay) { self.say(["t": "media_ready"]) }
                        } else {
                            say(["t": "media_ready"])
                        }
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

    /// The app killed (reinstalled, swiped away): the system closes its connection, nothing said before.
    func die() {
        lock.withLock { if client >= 0 { shutdown(client, SHUT_RDWR) } } // the reader sees the end and closes it
    }

    func heard(_ t: String) -> [[String: Any]] {
        lock.withLock { got.filter { $0["t"] as? String == t } }
    }

    /// The receiver's own fetch: `HTTP/1.0 GET`, the whole answer, its body after the head.
    static func fetch(_ link: String) -> (status: Int, body: Data) {
        guard let u = URL(string: link), let host = u.host, let port = u.port else { return (0, Data()) }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(port).bigEndian
        a.sin_addr.s_addr = inet_addr(host)
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { return (0, Data()) }
        let req = "GET \(u.path) HTTP/1.0\r\nHost: \(host)\r\n\r\n"
        _ = req.withCString { write(fd, $0, strlen($0)) }
        var all = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            all.append(contentsOf: chunk[0..<n])
        }
        guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { return (0, Data()) }
        let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
        let status = Int(head.split(separator: " ").dropFirst().first ?? "") ?? 0
        return (status, all[end.upperBound...])
    }

    var receiver: Receiver {
        Receiver(id: "test", name: "Living room TV", model: "", address: "127.0.0.1", interfaceName: "",
                 interfaceIndex: 0, port: port, service: "")
    }
}

final class GallerySessionTests: XCTestCase {
    private func wait(_ what: String, _ ok: () -> Bool) {
        let end = Date().addingTimeInterval(3)
        while !ok() && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(ok(), what)
    }

    func testAPhotoListIsServedOnDemandAndTheTVsTurnsComeBack() throws {
        let tv = GalleryReceiver()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("luch-gallery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Three "originals" of different sizes; the second is what the phone made from a HEIC (a JPEG).
        let originals: [Data] = (0..<3).map { (i: Int) -> Data in
            Data((0..<(20_000 * (i + 1))).map { (n: Int) -> UInt8 in UInt8((n + i) % 256) })
        }
        for (i, d) in originals.enumerated() { try d.write(to: dir.appendingPathComponent("\(i)")) }
        let files = FileServer()
        try files.start(port: 0, address: "127.0.0.1")
        defer { files.stop() }
        let made = NSLock()
        nonisolated(unsafe) var asked: [String] = []
        files.provide = { key in
            made.withLock { asked.append(key) }
            return dir.appendingPathComponent(key)
        }

        let session = try runBlocking {
            try await CastSession.open(tv.receiver, id: "phone-test", name: "iPhone", app: "luch-ios/test")
        }
        XCTAssertTrue(ReceiverAbilities(session.welcome).showsPhotos)
        XCTAssertEqual(tv.heard("hello").first?["name"] as? String, "iPhone")
        nonisolated(unsafe) var show = TVShow()
        let showLock = NSLock()
        session.onMessage = { m in showLock.withLock { _ = show.receive(m) } }

        let step = ShowPlan.at([false, false, false], 1)
        var items: [PhotoItem] = []
        for p in step.positions {
            let name = "IMG_\(p).jpg"
            let token = files.share(.provided(key: String(p)), client: tv.receiver.address, mime: "image/jpeg")
            let link: String = files.url(host: session.localAddress, token: token, name: name)
            items.append(PhotoItem(url: link, mime: "image/jpeg", name: name))
        }
        XCTAssertEqual(try runBlocking { try await session.show(.photo(PhotoPayload(index: step.index, items: items))) },
                       "photo")
        showLock.withLock { show.sent(step) }
        let sent = try XCTUnwrap(tv.heard("photo").first)
        XCTAssertEqual(sent["index"] as? Int, 1)
        let links = (sent["items"] as? [[String: Any]] ?? []).compactMap { $0["url"] as? String }
        XCTAssertEqual(links.count, 3)
        XCTAssertTrue(links.allSatisfy { $0.hasPrefix("http://127.0.0.1:\(files.port)/") }, "links point at this sender")
        XCTAssertEqual(made.withLock { asked }, [], "no file is made before the TV asks")

        // The TV fetches the one up, then its neighbour, as it turns.
        let up = GalleryReceiver.fetch(links[1])
        XCTAssertEqual(up.status, 200)
        XCTAssertEqual(up.body, originals[1], "the original bytes, whole")
        XCTAssertEqual(made.withLock { asked }, ["1"])

        tv.say(["t": "photo_index", "index": 2])
        wait("the TV's turn reached the phone") { showLock.withLock { show.step?.up == 2 && show.tvTurns == 1 } }
        XCTAssertEqual(GalleryReceiver.fetch(links[2]).body, originals[2])

        // The phone turns back: a photo_index, not a new list.
        guard case let .index(i) = ShowPlan.turn(showLock.withLock { show.step }, [false, false, false], to: 0) else {
            return XCTFail("a photo in the list is turned to, not sent again")
        }
        try runBlocking { await session.send(.photoIndex(PhotoIndexPayload(index: i))) }
        wait("the turn reached the TV") { tv.heard("photo_index").last?["index"] as? Int == 0 }
        XCTAssertEqual(tv.heard("photo").count, 1)

        tv.say(["t": "stop", "by": "receiver", "reason": "back"])
        wait("Back on the TV ends the show on the phone") { showLock.withLock { show.endedBy == "back" } }
        try? runBlocking { await session.close() }
    }

    func testATVWhoseAppDiesMidShowEndsTheShowOnThePhone() throws {
        let tv = GalleryReceiver()
        let session = try runBlocking {
            try await CastSession.open(tv.receiver, id: "phone-test", name: "iPhone", app: "luch-ios/test")
        }
        nonisolated(unsafe) var show = TVShow()
        let showLock = NSLock()
        session.onMessage = { m in showLock.withLock { _ = show.receive(m) } }
        let items = (0..<2).map { PhotoItem(url: "http://127.0.0.1:1/t/\($0)", mime: "image/jpeg", name: "\($0).jpg") }
        _ = try runBlocking { try await session.show(.photo(PhotoPayload(index: 0, items: items))) }
        showLock.withLock { show.sent(ShowStep(video: false, positions: [0, 1], index: 0)) }

        tv.die()
        wait("the phone sees the TV gone") { showLock.withLock { show.step == nil && show.endedBy != nil } }
        XCTAssertTrue(session.isOver)
    }

    func testZoomGoesBothWaysAndStopsWhereTheReceiverDoesNotKnowIt() throws {
        let tv = GalleryReceiver()
        let session = try runBlocking {
            try await CastSession.open(tv.receiver, id: "phone-test", name: "iPhone", app: "luch-ios/test")
        }
        nonisolated(unsafe) var show = TVShow()
        let showLock = NSLock()
        session.onMessage = { m in showLock.withLock { _ = show.receive(m) } }
        let items = (0..<2).map { PhotoItem(url: "http://127.0.0.1:1/t/\($0)", mime: "image/jpeg", name: "\($0).jpg") }
        _ = try runBlocking { try await session.show(.photo(PhotoPayload(index: 0, items: items))) }
        showLock.withLock { show.sent(ShowStep(video: false, positions: [0, 1], index: 0)) }

        // The phone pinches: one photo_view, the centre as fractions of the photo.
        let pinch = showLock.withLock { show.zoomed(PhotoView(index: 0, zoom: 2.5, cx: 0.25, cy: 0.75)) }
        try runBlocking { await session.send(try XCTUnwrap(pinch)) }
        wait("the zoom reached the TV") { tv.heard("photo_view").count == 1 }
        let sent = tv.heard("photo_view")[0]
        XCTAssertEqual(sent["index"] as? Int, 0)
        XCTAssertEqual(sent["zoom"] as? Double, 2.5)
        XCTAssertEqual(sent["cx"] as? Double, 0.25)

        // The TV's remote zooms: the phone follows and says nothing back.
        tv.say(["t": "photo_view", "index": 0, "zoom": 4, "cx": 0.5, "cy": 0.5])
        wait("the TV's zoom reached the phone") { showLock.withLock { show.view?.zoom == 4 && show.tvZooms == 1 } }
        XCTAssertNil(showLock.withLock { show.zoomed(PhotoView(index: 0, zoom: 4)) })

        // A receiver that does not know photo_view: no more of it.
        tv.say(["t": "error", "code": "unknown", "for": "photo_view"])
        wait("unknown is heard") { showLock.withLock { !show.zoomWorks } }
        XCTAssertNil(showLock.withLock { show.zoomed(PhotoView(index: 0, zoom: 2)) })
        XCTAssertEqual(tv.heard("photo_view").count, 1)
        try? runBlocking { await session.close() }
    }

    func testAVideoGoesAsMediaAndItsControlsAsMediaCmd() throws {
        let tv = GalleryReceiver()
        let session = try runBlocking {
            try await CastSession.open(tv.receiver, id: "phone-test", name: "iPhone", app: "luch-ios/test")
        }
        let media = MediaPayload(src: [MediaSource(url: "http://127.0.0.1:1/t/IMG_0002.MOV", mime: "video/quicktime",
                                                   w: 3840, h: 2160, codec: "hevc")],
                                 title: "IMG_0002", via: "sender")
        XCTAssertEqual(try runBlocking { try await session.show(.media(media)) }, "media")
        try runBlocking {
            await session.command(MediaCommand.seek(42, dur: 60))
            await session.command(MediaCommand.rate(1.5))
            await session.command(MediaCommand.subtitles(nil))
        }
        wait("three commands") { tv.heard("media_cmd").count == 3 }
        let cmds = tv.heard("media_cmd")
        XCTAssertEqual(cmds[0]["do"] as? String, "seek")
        XCTAssertEqual(cmds[0]["pos"] as? Double, 42)
        XCTAssertEqual(cmds[1]["rate"] as? Double, 1.5)
        XCTAssertTrue(cmds[2]["id"] is NSNull)
        XCTAssertEqual((tv.heard("media").first?["src"] as? [[String: Any]])?.first?["w"] as? Int, 3840)
        try? runBlocking { await session.close() }
    }
}
