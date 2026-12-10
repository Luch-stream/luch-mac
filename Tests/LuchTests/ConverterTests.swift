// Converting a file a TV cannot play as it is (PROTOCOL.md 4b, LuchConvert): the pieces' grid and playlist as
// luchd's, a DTS film's sound converted and served, a remux's pieces the same in order and after a seek, and a receiver
// that says cannot_decode getting the film once more, converted, once. Skipped in a build without FFmpeg
// (Tools/build-ffmpeg.sh not run).
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto
import XCTest
@testable import LuchCast
@testable import LuchConvert
@testable import LuchNet
@testable import LuchTV

private func media(_ name: String) -> String {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("media/\(name)").path
}

/// A receiver that answers each `media` from `replies` (by how many came before), then says what it is told to.
private final class PickyReceiver: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private var client: Int32 = -1
    private let lock = NSLock()
    private var got: [[String: Any]] = []

    init(welcome: [String: Any], replies: @escaping (Int) -> [[String: Any]]) {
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
            var medias = 0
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
                    case "hello": say(["t": "welcome", "v": 1, "name": "Living room TV", "modes": ["media"]].merging(welcome) { $1 })
                    case "media":
                        for r in replies(medias) { say(r) }
                        medias += 1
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

    /// The TV goes away: the connection closes.
    func hangUp() {
        let c = lock.withLock { client }
        if c >= 0 { shutdown(c, SHUT_RDWR) }
    }

    func heard(_ t: String) -> [[String: Any]] {
        lock.withLock { got.filter { $0["t"] as? String == t } }
    }

    var receiver: Receiver {
        Receiver(id: "test", name: "Living room TV", model: "", address: "127.0.0.1", interfaceName: "",
                 interfaceIndex: 0, port: port, service: "")
    }
}

/// The converter's C, and the films its tests read, are luch-linux's (luchd/src/conv.c, luchd/tests/media): the same.
final class ConverterCopyTests: XCTestCase {
    func testTheConverterIsLuchdsOwn() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        for (mine, theirs) in [("Sources/CLuchConv/conv.c", "luchd/src/conv.c"),
                               ("Sources/CLuchConv/include/conv.h", "luchd/src/conv.h"),
                               ("Tests/LuchTests/media/clip-dts.mkv", "luchd/tests/media/clip-dts.mkv"),
                               ("Tests/LuchTests/media/clip-vp9.webm", "luchd/tests/media/clip-vp9.webm"),
                               ("Tests/LuchTests/media/clip-ts.ts", "luchd/tests/media/clip-ts.ts")] {
            let a = try Data(contentsOf: here.appendingPathComponent(mine))
            let b = try Data(contentsOf: try LuchLinux.file(theirs))
            XCTAssertEqual(a, b, "\(mine) differs from luch-linux's \(theirs)")
        }
    }

    /// A build without FFmpeg compiles stub.c instead of conv.c: it must define every function conv.h declares, or
    /// that build fails to link (as it did once, with luch_conv_set_reader missing). Checked here, with FFmpeg or not.
    func testTheStubDefinesEverythingConvHDeclares() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/CLuchConv")
        let names = { (path: String) throws -> Set<String> in
            let text = try String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8)
            let re = try NSRegularExpression(pattern: "\\b(luch_conv_[A-Za-z0-9_]+)\\s*\\(")
            return Set(re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
                Range($0.range(at: 1), in: text).map { String(text[$0]) }
            })
        }
        let declared = try names("include/conv.h"), stubbed = try names("stub.c")
        XCTAssertGreaterThan(declared.count, 5, "conv.h's functions were not found")
        XCTAssertEqual(declared.subtracting(stubbed).sorted(), [], "stub.c lacks these (a build without FFmpeg won't link)")
    }
}

final class ConverterTests: XCTestCase {
    let avc = "video/avc", hevc = "video/hevc"

    override func setUpWithError() throws {
        try XCTSkipUnless(Converter.available, "a build without FFmpeg converts nothing")
    }

    /// A TV that plays H.264 and HEVC to 1080p, AAC (and Opus) in MP4 or HLS.
    func tv(_ extra: [String: Any] = [:]) -> [String: Any] {
        let rate: [String: Any] = ["1080": 60, "720": 60, "480": 60]
        return ["media_types": ["video/mp4", Convert.hls],
                "hw": ["display": ["current": "1920x1080@60"],
                       "play": ["v": 1, "video": [avc: ["decoder": "a", "hw": true, "max": "1920x1080", "max_fps": 60, "fps": rate],
                                                 hevc: ["decoder": "h", "hw": true, "max": "1920x1080", "max_fps": 60, "fps": rate]],
                                "audio": [Convert.aac: ["by": "decoder"], "audio/opus": ["by": "decoder"]]]]]
            .merging(extra) { $1 }
    }

    func files() throws -> FileServer {
        let s = FileServer()
        try s.start(port: 0, address: "127.0.0.1")
        Converter.serve(on: s)
        return s
    }

    func get(_ url: String) throws -> Data {
        var out: Result<Data, Error> = .failure(CastError.bad("no answer"))
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: URL(string: url)!) { d, r, e in
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            out = code == 200 ? .success(d ?? Data()) : .failure(e ?? CastError.bad("HTTP \(code)"))
            done.signal()
        }.resume()
        done.wait()
        return try out.get()
    }

    /// The playlist, init and every piece of `job`, fetched in `order` through `server`; read back.
    func fetchAll(_ job: Converter.Job, _ server: FileServer, order: [Int]) throws -> (Converter.Probed, [Data]) {
        let t = Converter.share(job, server: server, client: "127.0.0.1")
        let base = server.url(host: "127.0.0.1", token: t, name: "")
        let list = String(decoding: try get(base + "index.m3u8"), as: UTF8.self)
        XCTAssertTrue(list.hasPrefix("#EXTM3U"))
        var pieces = [Data](repeating: Data(), count: job.starts.count)
        for i in order { pieces[i] = try get(base + "\(i).m4s") }
        var all = try get(base + "init.mp4")
        for p in pieces { all.append(p) }
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("luch-conv-\(UUID().uuidString).mp4")
        try all.write(to: f)
        defer { try? FileManager.default.removeItem(at: f) }
        server.unshare(t)
        return (try Converter.probe(f.path), pieces)
    }

    /// A converted playlist is served as HLS, and under the name a DLNA TV was told in its DIDL once it is set
    /// (FileServer.setMime); the master playlist too, through the file server. Its pieces keep their own type.
    func testThePlaylistsAreServedUnderTheNameTold() throws {
        let server = try files()
        defer { server.stop() }
        guard let (job, _) = try Converter.prepare(path: media("clip-dts.mkv"), welcome: JSONValue.values(tv())) else {
            return XCTFail("DTS plays nowhere here")
        }
        defer { job.stop() }
        let t = Converter.share(job, server: server, client: "127.0.0.1")
        let url = server.url(host: "127.0.0.1", token: t, name: "index.m3u8")
        func kind(_ u: String) throws -> String {
            var out = ""
            let done = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: URL(string: u)!) { _, r, _ in
                out = (r as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
                done.signal()
            }.resume()
            done.wait()
            return out
        }
        XCTAssertEqual(try kind(url), "application/vnd.apple.mpegurl")
        server.setMime(url: url, mime: "application/x-mpegurl")
        XCTAssertEqual(try kind(url), "application/x-mpegurl")
        XCTAssertEqual(try kind(url.replacingOccurrences(of: "index.m3u8", with: "master.m3u8")), "application/x-mpegurl")
        XCTAssertEqual(try kind(url.replacingOccurrences(of: "index.m3u8", with: "init.mp4")), "video/mp4")
    }

    /// HDR to SDR, a pixel: as luchd's hdr_is_tone_mapped_into_sdr (the same conv.c).
    func testHdrIsToneMappedIntoSdr() {
        let pq: Int32 = 16, hlg: Int32 = 18
        XCTAssertEqual(Converter.tonemap(trc: pq, peak: 1000, [0, 0, 0]), [0, 0, 0])
        let white = Converter.tonemap(trc: pq, peak: 1000, [38055, 38055, 38055])
        XCTAssertTrue(white.allSatisfy { (49000..<51000).contains($0) }, "\(white)")
        XCTAssertTrue(Converter.tonemap(trc: pq, peak: 1000, [49271, 49271, 49271]).allSatisfy { $0 > 65000 })
        XCTAssertGreaterThan(Converter.tonemap(trc: pq, peak: 400, [38055, 38055, 38055])[0], white[0])
        let green = Converter.tonemap(trc: pq, peak: 1000, [0, 38055, 0])
        XCTAssertTrue(green[0] == 0 && green[2] == 0 && green[1] > 40000, "\(green)")
        XCTAssertTrue(Converter.tonemap(trc: hlg, peak: 1000, [49151, 49151, 49151]).allSatisfy { (45000..<60000).contains($0) })
    }

    /// An HDR10 film re-encoded for a screen without HDR (nor HEVC) goes out in 8 bits, tagged SDR, tone-mapped.
    func testHdrGoesToAnSdrScreenToneMapped() throws {
        var t = tv()
        var hw = t["hw"] as! [String: Any], play = hw["play"] as! [String: Any], video = play["video"] as! [String: Any]
        video[hevc] = nil
        play["video"] = video
        hw["play"] = play
        t["hw"] = hw
        guard let (job, _) = try Converter.prepare(path: media("clip-hdr10.mkv"), welcome: JSONValue.values(t)) else {
            return XCTFail("HEVC plays nowhere here")
        }
        defer { job.stop() }
        XCTAssertEqual(job.plan.video?.bits, 8)
        for i in job.starts.indices { XCTAssertFalse(samples(try job.piece(i).get()).0.isEmpty, "piece \(i)") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("luch-tm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var whole = try job.piece(nil).get()
        for i in job.starts.indices { whole.append(try job.piece(i).get()) }
        let f = dir.appendingPathComponent("out.mp4")
        try whole.write(to: f)
        let back = try Converter.probe(f.path)
        XCTAssertEqual(back.probe.v?.bits, 8)
        XCTAssertEqual(back.probe.v?.hdr, "", "SDR out")
    }

    /// A film of two sound tracks: its master playlist offers both (EXT-X-MEDIA, named and tagged as the file has
    /// them, the chosen one the default) beside the picture alone, each part made when asked for, its playlist the
    /// whole one's (PROTOCOL.md 4b). luchd's every_sound_track_is_offered_beside_the_picture.
    func testEverySoundTrackIsOfferedBesideThePicture() throws {
        let server = try files()
        defer { server.stop() }
        guard let (job, probed) = try Converter.prepare(path: media("clip-two-sounds.mkv"),
                                                        welcome: JSONValue.values(tv()), track: 1) else {
            return XCTFail("a Matroska file goes as HLS here")
        }
        defer { job.stop() }
        XCTAssertEqual(probed.names.map(\.lang), ["eng", "fre"])
        XCTAssertEqual(probed.names.map(\.title), ["English", "Français"])
        let t = Converter.share(job, server: server, client: "127.0.0.1")
        let base = server.url(host: "127.0.0.1", token: t, name: "")
        let text = { (u: String) throws -> String in String(decoding: try self.get(u), as: UTF8.self) }
        let master = try text(base + "master.m3u8")
        XCTAssertTrue(master.contains("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"English\",LANGUAGE=\"eng\",DEFAULT=NO,AUTOSELECT=YES,CHANNELS=\"1\",URI=\"a0/index.m3u8\"\n"), master)
        XCTAssertTrue(master.contains("NAME=\"Français\",LANGUAGE=\"fre\",DEFAULT=YES"), master)
        XCTAssertTrue(master.contains(",AUDIO=\"a\"\nv/index.m3u8\n"), master)
        XCTAssertTrue(master.contains("CODECS=\"hvc1.1.6.L60.90,mp4a.40.2\""), master)
        XCTAssertEqual(try text(base + "v/index.m3u8"), job.playlist)
        XCTAssertEqual(try text(base + "a0/index.m3u8"), job.playlist)
        XCTAssertEqual(Convert.initCodecs(try get(base + "v/init.mp4")), ["hvc1.1.6.L60.90"])
        XCTAssertEqual(Convert.initCodecs(try get(base + "a0/init.mp4")), ["mp4a.40.2"])
        XCTAssertFalse(samples(try get(base + "a1/1.m4s")).0.isEmpty)
        XCTAssertFalse(samples(try get(base + "v/1.m4s")).0.isEmpty)
        XCTAssertThrowsError(try get(base + "a7/index.m3u8"), "no such track")
    }

    /// A conversion made for a cast that is no longer the last is not shared: the last one's stays served. Ending a
    /// receiver's conversion stops serving it; a piece past the end is none.
    func testAStaleConversionLeavesTheCurrentOne() throws {
        let server = try files()
        defer { server.stop() }
        let welcome = JSONValue.values(tv())
        let src = try XCTUnwrap(Converter.convert(path: media("clip-dts.mkv"), welcome: welcome, failed: nil,
                                                  server: server, client: "127.0.0.1", me: "127.0.0.1") { true }).src
        XCTAssertFalse(try get(src.url!).isEmpty)
        XCTAssertNil(Converter.convert(path: media("clip-dts.mkv"), welcome: welcome, failed: nil, server: server,
                                       client: "127.0.0.1", me: "127.0.0.1") { false })
        XCTAssertFalse(try get(src.url!).isEmpty, "the current conversion is still served")
        Converter.end(server: server, client: "127.0.0.1")
        XCTAssertThrowsError(try get(src.url!), "ended")
        guard let (job, _) = try Converter.prepare(path: media("clip-dts.mkv"), welcome: welcome) else { return XCTFail() }
        if case .success = job.piece(job.starts.count + 3, wait: 1) { XCTFail("no such piece") }
    }

    func testPiecesStartAtKeyframesOrEveryFourSeconds() {
        let (s, tol) = Converter.starts(dur: 10, keys: nil)
        XCTAssertEqual(s, [0, 4, 8])
        XCTAssertEqual(tol, 0.25)
        let (k, ktol) = Converter.starts(dur: 10, keys: [0, 1, 2, 3, 4.1, 5, 9])
        XCTAssertEqual(k, [0, 4.1, 9])
        XCTAssertEqual(ktol, 0.25)
        let list = Converter.playlist(starts: [0, 4.1], dur: 10)
        XCTAssertTrue(list.contains("#EXT-X-TARGETDURATION:6\n"))
        XCTAssertTrue(list.contains("#EXTINF:4.100,\n0.m4s\n#EXTINF:5.900,\n1.m4s\n#EXT-X-ENDLIST\n"))
    }

    /// A link the Mac relays to the TV (not a playlist) goes converted like a local file, read through range
    /// requests to the same relay on the loopback, in order and sought (CastSession.mediaLink; luchd's
    /// a_relayed_link_the_tv_cannot_play_goes_converted). A relayed playlist and a local file's link are not such links.
    func testARelayedLinkIsConvertedAsAFile() throws {
        let server = try files()
        defer { server.stop() }
        let o = server.share(.file(URL(fileURLWithPath: media("clip-dts.mkv"))), client: "127.0.0.1", mime: "video/x-matroska")
        let relay = CastItem.relay(url: server.url(host: "127.0.0.1", token: o, name: "clip.mkv"),
                                   headers: ["Referer": "http://site/"])
        let t = server.share(relay, client: "127.0.0.1", mime: "video/x-matroska")
        func payload(_ mime: String, _ url: String) -> MediaPayload {
            MediaPayload(src: [MediaSource(url: url, mime: mime)], title: "clip", via: "sender")
        }
        let m = payload("video/x-matroska", server.url(host: "127.0.0.1", token: t, name: "clip.mkv"))
        guard let path = CastSession.mediaLink(m, server: server) else { return XCTFail("a relayed file") }
        XCTAssertTrue(path.hasPrefix("luchio:") && !path.contains("127.0.0.1"), "a key, not the link: \(path)")
        XCTAssertEqual(CastSession.mediaLink(m, server: server), path, "one path and token per link")
        // A receiver that lists the link's type is sent it as is (a cannot_decode converts it then).
        XCTAssertTrue(CastSession.playsAsIs(m, welcome: ["media_types": .array([.string("video/x-matroska")])]))
        XCTAssertFalse(CastSession.playsAsIs(m, welcome: JSONValue.values(tv())))
        guard let (job, probed) = try Converter.prepare(path: path, welcome: JSONValue.values(tv())) else {
            return XCTFail("DTS plays nowhere here")
        }
        XCTAssertEqual(probed.probe.a.first?.codec, "audio/vnd.dts")
        XCTAssertEqual(job.starts.count, 3, "the keyframes read from the link")
        let (back, pieces) = try fetchAll(job, server, order: [2, 0, 1])
        job.stop()
        XCTAssertEqual(back.probe.a.first?.codec, Convert.aac)
        XCTAssertTrue(pieces.allSatisfy { !$0.isEmpty })
        // Not such links.
        XCTAssertNil(CastSession.mediaLink(payload(Convert.hls, server.url(host: "127.0.0.1", token: t, name: "x.m3u8")), server: server))
        XCTAssertNil(CastSession.mediaLink(payload("video/x-matroska", server.url(host: "127.0.0.1", token: o, name: "clip.mkv")), server: server))
        // A link that does not answer is no conversion, not a hang.
        XCTAssertThrowsError(try Converter.probe(Cast.linkPath("http://127.0.0.1:9/none.mkv")))
        // A playlist known by its name is no such link.
        let live = server.share(.relay(url: "http://site/live/index.m3u8?s=1", headers: [:]), client: "127.0.0.1", mime: "")
        XCTAssertNil(CastSession.mediaLink(payload("", server.url(host: "127.0.0.1", token: live, name: "x")), server: server))
    }

    /// A file's subtitle tracks as the probe reads them, and its text tracks as WebVTT whose cues sit on the pieces'
    /// times (X-TIMESTAMP-MAP), as luchd's.
    func testTextSubtitlesBecomeWebVTT() throws {
        let probed = try Converter.probe(media("clip-subs.mkv"))
        XCTAssertEqual(probed.probe.s.map(\.codec), ["application/x-subrip", "text/x-ssa", "application/pgs"])
        XCTAssertEqual(probed.probe.s.map(\.lang), ["eng", "rus", "eng"])
        XCTAssertEqual(probed.probe.s.map(\.title), ["English", "", "Signs"])
        XCTAssertEqual(probed.probe.s.map(\.isDefault), [false, false, true])
        XCTAssertEqual(probed.probe.s.map(\.forced), [false, false, true])
        XCTAssertEqual(probed.subStreams, [2, 3, 4])
        let both = try Converter.vtts(media("clip-subs.mkv"), index: [2, 3]).map { String(decoding: $0, as: UTF8.self) }
        XCTAssertTrue(both[0].hasPrefix("WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n\n"), both[0])
        XCTAssertTrue(both[0].contains("\nHello <i>world</i> &amp; friends\n"), both[0])
        XCTAssertTrue(both[1].contains("\nПривет, мир\nвторая строка\n"), both[1])
        XCTAssertThrowsError(try Converter.vtts(media("clip-subs.mkv"), index: [0]), "the picture is none")
        let mp4 = try Converter.vtts(media("clip-subs.mp4"), index: [2])
        XCTAssertTrue(String(decoding: mp4[0], as: UTF8.self).contains("\nHello world &amp; friends\n"))
        let odd = String(decoding: try Converter.vtts(media("clip-subs-odd.mkv"), index: [0])[0], as: UTF8.self)
        XCTAssertTrue(odd.hasSuffix("00:00:01.000 --> 00:00:02.000\na &lt; b and c &gt; d x y\n\u{FFFD}\n\n"), odd)
        var stop: Int32 = 1
        XCTAssertThrowsError(try Converter.vtts(media("clip-subs.mkv"), index: [2], stop: &stop), "stopped")
    }

    /// A picture subtitle track comes out as a Matroska file of it alone, in the same pass as the text ones: its marks
    /// as the film's, with an index (Cues) (luchd's a_picture_track_comes_out_as_matroska).
    func testAPictureTrackComesOutAsMatroska() throws {
        try XCTSkipUnless(Converter.available, "a build without FFmpeg converts nothing")
        let both = try Converter.vtts(media("clip-subs.mkv"), index: [2, 4])
        XCTAssertEqual(both[0], try Converter.vtts(media("clip-subs.mkv"), index: [2])[0])
        let mks = both[1]
        XCTAssertEqual(Array(mks.prefix(4)), [0x1a, 0x45, 0xdf, 0xa3], "EBML")
        XCTAssertNotNil(mks.range(of: Data([0x1c, 0x53, 0xbb, 0x6b])), "Cues")
        let file = NSTemporaryDirectory() + "luch-pics-\(getpid()).mks"
        try mks.write(to: URL(fileURLWithPath: file))
        defer { try? FileManager.default.removeItem(atPath: file) }
        let p = try Converter.probe(file).probe
        XCTAssertEqual(p.s, [Convert.SubTrack(codec: "application/pgs", lang: "eng", title: "Signs", isDefault: true,
                                              forced: true)])
        XCTAssertNil(p.v)
        let film = try Converter.probe(media("clip-subs.mkv")).probe.dur
        XCTAssertTrue(p.dur > 1 && p.dur <= film + 0.5, "\(p.dur) of \(film)")
    }

    /// To a receiver that shows picture subtitles (sub_types), each picture track goes beside the conversion as
    /// p<k>.mks, named in media's subs with its marks; nothing burnt in (luchd's
    /// picture_tracks_are_served_beside_the_film).
    func testPictureTracksAreServedBesideTheFilm() throws {
        try XCTSkipUnless(Converter.available, "a build without FFmpeg converts nothing")
        let welcome = JSONValue.values(tv(["sub_types": ["application/pgs"]]))
        guard let (job, probed) = try Converter.prepare(path: media("clip-subs.mkv"), welcome: welcome) else {
            return XCTFail("converted: its container")
        }
        defer { job.stop() }
        XCTAssertEqual(job.plan.way, .remux, "\(job.plan.why)")
        XCTAssertEqual(job.plan.subs, [0, 1])
        XCTAssertEqual(job.plan.pics, [2])
        XCTAssertNil(job.plan.burn)
        XCTAssertEqual(job.entry, "subs.m3u8")
        let got = job.answer("p2.mks", head: false)
        XCTAssertEqual(got.status, 200)
        XCTAssertEqual(got.mime, "video/x-matroska")
        XCTAssertEqual(got.body, try Converter.vtts(media("clip-subs.mkv"), index: [4])[0])
        XCTAssertEqual(job.answer("p2.mks", head: true).body, Data())
        for p in ["p0.mks", "p3.mks", "p02.mks", "p2.mkv"] { XCTAssertEqual(job.answer(p, head: false).status, 404, p) }
        XCTAssertEqual(Converter.picSubs(url: { "http://h/t/\($0)" }, probed: probed, plan: job.plan),
                       [MediaSubtitle(id: "p2", url: "http://h/t/p2.mks", mime: "application/pgs", lang: "eng",
                                      label: "Signs", default: true, forced: true)])
    }

    /// A picture track with nothing in it comes out as no file, and the text tracks read with it still come; served,
    /// it is not found (luchd's a_picture_track_with_nothing_in_it_is_no_file).
    func testAPictureTrackWithNothingInItIsNoFile() throws {
        try XCTSkipUnless(Converter.available, "a build without FFmpeg converts nothing")
        let path = media("clip-pgs-empty.mkv")
        let both = try Converter.vtts(path, index: [1, 2])
        XCTAssertEqual(both[0], try Converter.vtts(path, index: [1])[0])
        XCTAssertTrue(both[1].isEmpty)
        let welcome = JSONValue.values(tv(["sub_types": ["application/pgs"]]))
        guard let (job, _) = try Converter.prepare(path: path, welcome: welcome) else {
            return XCTFail("converted: its container")
        }
        defer { job.stop() }
        XCTAssertEqual(job.plan.pics, [1])
        XCTAssertEqual(job.answer("p1.mks", head: false).status, 404)
        XCTAssertEqual(job.answer("s0/index.m3u8", head: false).status, 200)
    }

    /// A converted film's text tracks are renditions of its master playlist (and of subs.m3u8, a Luch receiver's),
    /// each a playlist of one WebVTT piece; its picture track shown first, marked forced, is burnt in (VideoToolbox).
    func testTextSubtitlesAreRenditionsOfTheMasterPlaylist() throws {
        try XCTSkipIf(Converter.Tools.here.hw.isEmpty, "no VideoToolbox encoder here")
        guard let (job, probed) = try Converter.prepare(path: media("clip-subs.mkv"), welcome: JSONValue.values(tv())) else {
            return XCTFail("converted: its picture track is burnt in")
        }
        defer { job.stop() }
        XCTAssertEqual(job.plan.subs, [0, 1])
        XCTAssertEqual(job.plan.burn, 2)
        XCTAssertEqual(job.plan.way, .video)
        XCTAssertEqual(job.entry, "subs.m3u8")
        let master = try job.master().get()
        XCTAssertTrue(master.contains(
            "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",NAME=\"English\",LANGUAGE=\"eng\",DEFAULT=NO,AUTOSELECT=YES,URI=\"s0/index.m3u8\"\n"
            + "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",NAME=\"rus\",LANGUAGE=\"rus\",DEFAULT=NO,AUTOSELECT=YES,URI=\"s1/index.m3u8\"\n"),
            master)
        XCTAssertTrue(master.hasSuffix(",SUBTITLES=\"s\"\nindex.m3u8\n"), master)
        let subs = job.answer("subs.m3u8", head: false)
        XCTAssertEqual(String(decoding: subs.body, as: UTF8.self), master)
        let list = job.answer("s1/index.m3u8", head: false)
        XCTAssertEqual(String(decoding: list.body, as: UTF8.self), Convert.subsPlaylist(dur: probed.probe.dur))
        let cues = job.answer("s1/0.vtt", head: false)
        XCTAssertEqual(cues.status, 200)
        XCTAssertTrue(String(decoding: cues.body, as: UTF8.self).contains("Привет, мир"))
        for p in ["s2/index.m3u8", "s01/0.vtt", "s0/1.vtt"] { XCTAssertEqual(job.answer(p, head: false).status, 404, p) }
        // The pieces are made with the bitmap blended in.
        XCTAssertEqual(job.answer("init.mp4", head: false).status, 200)
        XCTAssertFalse(job.answer("0.m4s", head: false).body.isEmpty)
    }

    func testDtsIsConvertedToAacAndServed() throws {
        let server = try files()
        defer { server.stop() }
        guard let (job, probed) = try Converter.prepare(path: media("clip-dts.mkv"), welcome: JSONValue.values(tv())) else {
            return XCTFail("DTS plays nowhere here")
        }
        XCTAssertEqual(probed.probe.a.first?.codec, "audio/vnd.dts")
        XCTAssertEqual(job.plan.way, .sound)
        let (back, pieces) = try fetchAll(job, server, order: Array(job.starts.indices))
        XCTAssertEqual(back.probe.a.first?.codec, Convert.aac)
        XCTAssertEqual(back.probe.v?.codec, avc)
        XCTAssertTrue(pieces.allSatisfy { !$0.isEmpty })
        // A Cast TV's master playlist names what the pieces hold, as luchd's does.
        let master = try job.master().get()
        XCTAssertTrue(master.contains("CODECS=\"avc1.64000C,mp4a.40.2\",RESOLUTION=320x180\nindex.m3u8\n"), master)
        XCTAssertEqual(job.answer("master.m3u8", head: false).status, 200)
        job.stop()
    }

    /// The boxes of an MP4 piece: mdat's bytes and each tfdt, which a piece made after a seek has the same.
    func samples(_ d: Data) -> (Data, [Data]) {
        var mdat = Data(), tfdt: [Data] = []
        func walk(_ d: Data, _ from: Int, _ to: Int) {
            var at = from
            while at + 8 <= to {
                let size = Int(d[at]) << 24 | Int(d[at + 1]) << 16 | Int(d[at + 2]) << 8 | Int(d[at + 3])
                let type = String(decoding: d[(at + 4)..<(at + 8)], as: UTF8.self)
                guard size >= 8, at + size <= to else { return }
                if type == "mdat" { mdat.append(d[(at + 8)..<(at + size)]) }
                if type == "tfdt" { tfdt.append(d[(at + 8)..<(at + size)]) }
                if type == "moof" || type == "traf" { walk(d, at + 8, at + size) }
                at += size
            }
        }
        walk(d, d.startIndex, d.endIndex)
        return (mdat, tfdt)
    }

    func testRemuxPiecesAreTheSameWhicheverOrder() throws {
        let server = try files()
        defer { server.stop() }
        var w = tv()
        var hw = w["hw"] as! [String: Any], play = hw["play"] as! [String: Any], video = play["video"] as! [String: Any]
        video["video/x-vnd.on2.vp9"] = video[avc]
        play["video"] = video
        hw["play"] = play
        w["hw"] = hw
        for clip in ["clip-vp9.webm", "clip-ts.ts"] {
            var tvw = w
            if clip.hasSuffix(".ts") {
                var p = (tvw["hw"] as! [String: Any])["play"] as! [String: Any]
                var a = p["audio"] as! [String: Any]
                a[Convert.ac3] = ["by": "passthrough"]
                p["audio"] = a
                var h = tvw["hw"] as! [String: Any]
                h["play"] = p
                tvw["hw"] = h
            }
            let welcome = JSONValue.values(tvw)
            guard let (job, _) = try Converter.prepare(path: media(clip), welcome: welcome) else { return XCTFail(clip) }
            XCTAssertEqual(job.plan.way, .remux, clip)
            let n = job.starts.count
            XCTAssertGreaterThanOrEqual(n, 2, clip)
            let (_, inOrder) = try fetchAll(job, server, order: Array(0..<n))
            job.stop()
            guard let (again, _) = try Converter.prepare(path: media(clip), welcome: welcome) else { return XCTFail(clip) }
            let (_, seeked) = try fetchAll(again, server, order: Array((0..<n).reversed()) + [0])
            again.stop()
            for i in 0..<n {
                XCTAssertEqual(samples(seeked[i]).0, samples(inOrder[i]).0, "\(clip): piece \(i)'s samples")
                XCTAssertEqual(samples(seeked[i]).1, samples(inOrder[i]).1, "\(clip): piece \(i)'s start")
            }
        }
    }

    /// The receiver says at once that it cannot decode the film: it gets it once more, converted (re-encoded by
    /// VideoToolbox), and a second cannot_decode while playing is not answered again.
    func testCannotDecodeHasItSentOnceMoreConverted() throws {
        try XCTSkipIf(Converter.Tools.here.hw.isEmpty, "no VideoToolbox encoder here")
        // The TV plays this film's H.264 and DTS (by its extension) as they are, it says.
        var w = tv(["media_types": ["video/x-matroska", "video/mp4", Convert.hls]])
        var hw = w["hw"] as! [String: Any], play = hw["play"] as! [String: Any], audio = play["audio"] as! [String: Any]
        audio["audio/vnd.dts"] = ["by": "ext"]
        play["audio"] = audio
        hw["play"] = play
        w["hw"] = hw
        let tvr = PickyReceiver(welcome: w) { n in
            n == 0 ? [["t": "error", "for": "media", "code": "media_failed", "why": "cannot_decode",
                       "format": ["codec": "video/avc", "w": 320, "h": 180]]]
                   : [["t": "media_ready"]]
        }
        let server = try files()
        defer { server.stop() }
        CastSession.convert = Converter.convert
        defer { CastSession.convert = nil }
        let session = try runBlocking { try await CastSession.open(tvr.receiver) }
        let kind = try runBlocking { try await session.cast([media("clip-dts.mkv")], options: CastOptions(json: [:]), server: server) }
        XCTAssertEqual(kind, "media")
        let sent = tvr.heard("media")
        XCTAssertEqual(sent.count, 2)
        let first = (sent[0]["src"] as? [[String: Any]])?.first
        XCTAssertNotEqual(first?["mime"] as? String, Convert.hls, "as it is first")
        let second = (sent[1]["src"] as? [[String: Any]])?.first
        XCTAssertEqual(second?["mime"] as? String, Convert.hls)
        XCTAssertEqual(second?["codec"] as? String, "hevc", "another codec than the one that failed")
        XCTAssertEqual(sent[1]["via"] as? String, "sender")
        let url = try XCTUnwrap(second?["url"] as? String)
        XCTAssertFalse(try get(url.replacingOccurrences(of: "index.m3u8", with: "0.m4s")).isEmpty)
        // Once only.
        tvr.say(["t": "media_state", "state": "error", "why": "cannot_decode", "pos": 3.0])
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(tvr.heard("media").count, 2)
        try runBlocking { await session.close() }
    }

    /// The conversion a receiver plays ends with its session (the TV went away), and with a show of something else.
    func testAConversionEndsWithTheSessionOrAnotherShow() throws {
        let server = try files()
        defer { server.stop() }
        CastSession.convert = Converter.convert
        CastSession.unconvert = { Converter.end(server: $0, client: $1, url: $2) }
        defer { (CastSession.convert, CastSession.unconvert) = (nil, nil) }
        func playing(_ tvr: PickyReceiver) throws -> (CastSession, String) {
            let session = try runBlocking { try await CastSession.open(tvr.receiver) }
            _ = try runBlocking { try await session.cast([media("clip-dts.mkv")], options: CastOptions(json: [:]), server: server) }
            let url = try XCTUnwrap(((tvr.heard("media").last?["src"] as? [[String: Any]])?.first)?["url"] as? String)
            XCTAssertTrue(url.hasSuffix("index.m3u8"), "converted")
            XCTAssertFalse(try get(url).isEmpty)
            return (session, url)
        }
        func gone(_ url: String) -> Bool {
            let end = Date().addingTimeInterval(5)
            while Date() < end {
                if (try? get(url)) == nil { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return false
        }
        let a = PickyReceiver(welcome: tv()) { _ in [["t": "media_ready"]] }
        let (held, url) = try playing(a)
        a.hangUp()
        XCTAssertTrue(gone(url), "the TV went away: its conversion ended")
        _ = held

        let b = PickyReceiver(welcome: tv()) { _ in [["t": "media_ready"]] }
        let (session, url2) = try playing(b)
        Task { _ = try? await session.show(.stop(StopPayload(reason: "user"))) }
        XCTAssertTrue(gone(url2), "something else shown: the conversion ended")
        try runBlocking { await session.close() }
    }

    /// While playing: the receiver's media_state error, cannot_decode, has it sent converted from where it was.
    func testCannotDecodeWhilePlayingResumesConverted() throws {
        try XCTSkipIf(Converter.Tools.here.hw.isEmpty, "no VideoToolbox encoder here")
        var w = tv(["media_types": ["video/x-matroska", "video/mp4", Convert.hls]])
        var hw = w["hw"] as! [String: Any], play = hw["play"] as! [String: Any], audio = play["audio"] as! [String: Any]
        audio["audio/vnd.dts"] = ["by": "ext"]
        play["audio"] = audio
        hw["play"] = play
        w["hw"] = hw
        let tvr = PickyReceiver(welcome: w) { _ in [["t": "media_ready"]] }
        let server = try files()
        defer { server.stop() }
        CastSession.convert = Converter.convert
        defer { CastSession.convert = nil }
        let session = try runBlocking { try await CastSession.open(tvr.receiver) }
        _ = try runBlocking { try await session.cast([media("clip-dts.mkv")], options: CastOptions(json: [:]), server: server) }
        tvr.say(["t": "media_state", "state": "error", "why": "cannot_decode", "pos": 4.5,
                 "format": ["codec": "video/avc"]])
        let end = Date().addingTimeInterval(10)
        while tvr.heard("media").count < 2 && Date() < end { Thread.sleep(forTimeInterval: 0.05) }
        let sent = tvr.heard("media")
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.last?["start"] as? Double, 4.5)
        XCTAssertEqual(((sent.last?["src"] as? [[String: Any]])?.first)?["mime"] as? String, Convert.hls)
        try runBlocking { await session.close() }
    }
}

/// A Cast, AirPlay or DLNA TV's file is planned for as their models play (PROTOCOL.md 4b, "Cast, AirPlay and DLNA
/// TVs"), as luch-proto's tv_welcome; a converted playlist is loaded on Cast as fMP4. Needs no FFmpeg.
final class TVConvertTests: XCTestCase {
    func file(_ codec: String, _ bits: Int, _ w: Int, _ h: Int, _ sound: String, _ ch: Int) -> Convert.Probe {
        Convert.Probe(container: "video/x-matroska", dur: 60,
                      v: .init(codec: codec, profile: "", bits: bits, w: w, h: h, fps: 24, hdr: ""),
                      a: [.init(codec: sound, ch: ch)])
    }
    var hevc4K: Convert.Probe { file("video/hevc", 10, 3840, 2160, "audio/vnd.dts", 6) }
    let enc = Convert.Encoders(hw: ["video/hevc", "video/avc"], tenBit: ["video/hevc"])

    func plan(_ way: String, _ model: String, _ sink: [String] = [], _ p: Convert.Probe? = nil) -> Convert.Plan {
        Convert.plan(welcome: Convert.tvWelcome(way: way, model: model, sink: sink), probe: p ?? hevc4K, encoders: enc)
    }

    /// The same as luch-proto's cast_airplay_and_dlna_tvs_are_planned_for_as_their_models_play.
    func testTheirModelsSayWhatTheyPlay() {
        let cast = plan("cast", "Chromecast")
        XCTAssertEqual(cast.way, .sound, "HEVC 10-bit 4K as it is: it went as it is before")
        XCTAssertEqual(cast.sound?.codec, Convert.ac3, "DTS 5.1 as AC-3, passed through")
        XCTAssertEqual(plan("cast", "Chromecast HD").video.map { "\($0.w)x\($0.h)" }, "1920x1080")
        XCTAssertEqual(plan("cast", "BRAVIA UHD").way, .sound, "HD as a word only")
        let avc4K = file("video/avc", 8, 3840, 2160, Convert.aac, 2)
        XCTAssertEqual(plan("cast", "Chromecast Ultra", [], avc4K).video.map { [$0.codec, "\($0.w)x\($0.h)"] },
                       ["video/hevc", "3840x2160"], "H.264 past 1080p on Cast: HEVC")
        let flac = Convert.Probe(container: "audio/flac", dur: 60, v: nil, a: [.init(codec: "audio/flac", ch: 2)])
        XCTAssertEqual(plan("cast", "Chromecast", [], flac).way, .direct)
        XCTAssertEqual(plan("airplay", "AppleTV11,1").way, .sound)
        XCTAssertEqual(plan("airplay", "AppleTV5,3").way, .video)
        XCTAssertEqual(plan("airplay", "BRAVIA 4K").way, .sound)
        let sink = { (l: [String]) in l.map { "http-get:*:\($0):DLNA.ORG_PN=X" } }
        let mkv = Convert.tvWelcome(way: "dlna", model: "", sink: sink(["video/mp4", "video/x-mkv"]))
        XCTAssertEqual(mkv["media_types"], .array([.string("video/mp4"), .string("video/x-matroska")]))
        XCTAssertEqual(plan("dlna", "", sink(["video/mp4", "video/x-mkv"])).way, .direct, "no HLS: as it is")
        let l = sink(["video/mp4", "application/x-mpegURL", "audio/x-ac3"]) + ["rtsp-rtp-udp:*:video/x-msvideo:*"]
        XCTAssertEqual(Convert.tvWelcome(way: "dlna", model: "", sink: l)["media_types"],
                       .array([.string("video/mp4"), .string(Convert.hls), .string(Convert.ac3)]))
        let dlna = plan("dlna", "", l)
        XCTAssertEqual(dlna.way, .sound)
        XCTAssertEqual(dlna.sound?.codec, Convert.ac3)
    }

    func testTheTVsKindPicksItsWelcome() {
        func device(_ kind: TVKind, _ control: Device.Control, model: String = "", screen: Bool = true) -> Device {
            var d = Device(id: "x", kind: kind, name: "Living room TV", model: model, address: "192.168.1.30", port: 8009,
                           control: control)
            d.screen = screen
            return d
        }
        let cast = TVs.welcome(device(.cast, .cast, model: "Chromecast Ultra"))
        XCTAssertEqual(cast?["hw"]?.object?["display"]?.object?["output"], .string("3840x2160@60"))
        var dlna = device(.dlna, .dlna(avTransport: "", avType: "", rendering: nil))
        dlna.sink = ["http-get:*:video/mp4:*"]
        XCTAssertEqual(TVs.welcome(dlna)?["media_types"], .array([.string("video/mp4")]))
        XCTAssertNil(TVs.welcome(device(.cast, .cast, screen: false)), "a speaker takes no file")
        XCTAssertNil(TVs.welcome(device(.miracast, .mice)))
    }

    func testAConvertedPlaylistIsLoadedOnCastAsFmp4() {
        var m = Media()
        m.url = "http://192.168.1.20:47810/t/index.m3u8"
        m.mime = Convert.hls
        XCTAssertNil((CastV2.load(m, session: "s")["media"] as? [String: Any])?["hlsSegmentFormat"])
        m.fmp4 = true
        let media = CastV2.load(m, session: "s")["media"] as? [String: Any]
        XCTAssertEqual(media?["hlsSegmentFormat"] as? String, "fmp4")
        XCTAssertEqual(media?["hlsVideoSegmentFormat"] as? String, "fmp4")
        XCTAssertEqual(media?["contentId"] as? String, "http://192.168.1.20:47810/t/master.m3u8",
                       "by its master playlist, with its codecs")
    }

    /// A converted playlist goes to a DLNA TV under its sink's own name for HLS, without byte seeks (PROTOCOL.md 4b).
    func testADlnaTvIsToldTheConvertedPlaylistItsOwnWay() {
        XCTAssertEqual(DLNA.hlsName(["http-get:*:video/mp4:*", "http-get:*:application/x-mpegURL:*"], video: true),
                       "application/x-mpegurl")
        XCTAssertNil(DLNA.hlsName(["rtsp-rtp-udp:*:application/x-mpegurl:*"], video: true))
        // An audio/ name listed first is passed over for a video (a TV would take it for music), kept for sound.
        XCTAssertEqual(DLNA.hlsName(["http-get:*:audio/x-mpegurl:*", "http-get:*:application/x-mpegurl:*"], video: true),
                       "application/x-mpegurl")
        XCTAssertNil(DLNA.hlsName(["http-get:*:audio/mpegurl:*"], video: true))
        XCTAssertEqual(DLNA.hlsName(["http-get:*:audio/mpegurl:*"], video: false), "audio/mpegurl")
        var m = Media()
        m.url = "http://192.168.1.20:47810/t/index.m3u8"
        m.mime = "application/x-mpegurl"
        m.ours = true
        m.fmp4 = true
        XCTAssertTrue(DLNA.didl(m).contains("application/x-mpegurl:\(FileServer.dlnaMade)"))
    }

    /// AVI, FLV, WMV and MPEG program streams are offered as video (PROTOCOL.md 4b).
    func testOddContainersAreVideo() {
        XCTAssertEqual(["a.avi", "a.flv", "a.wmv", "a.asf", "a.mpg", "a.vob"].map(Cast.mime),
                       ["video/x-msvideo", "video/x-flv", "video/x-ms-asf", "video/x-ms-asf", "video/mpeg",
                        "video/mpeg"])
    }
}

final class InitCodecsTests: XCTestCase {
    /// VP9 by its vpcC; Opus and FLAC by their entries' own codes; xHE-AAC's escaped audio object type; and a track
    /// that cannot be named names none at all (as luch-proto's every_track_is_named_or_none_is; spec/codecs.json).
    func testEveryTrackIsNamedOrNoneIs() {
        func codecs(_ b64: String) -> [String] { Convert.initCodecs(Data(base64Encoded: b64)!) }
        XCTAssertEqual(codecs("AAAAEGZ0eXBpc282AAAAAAAAAPVtb292AAAAZ3RyYWsAAABfbWRpYQAAAFdtaW5mAAAAT3N0YmwAAABHc3RzZAAAAAAAAAABAAAAN09wdXMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE2RPcHMAAAAAAAAAAAAAAAAAAIZ0cmFrAAAAfm1kaWEAAAB2bWluZgAAAG5zdGJsAAAAZnN0c2QAAAAAAAAAAQAAAFZmTGFDAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADJkZkxhAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"), ["Opus", "fLaC"])
        XCTAssertEqual(codecs("AAAAEGZ0eXBpc282AAAAAAAAAQltb292AAAAmnRyYWsAAACSbWRpYQAAAIptaW5mAAAAgnN0YmwAAAB6c3RzZAAAAAAAAAABAAAAanZwMDkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAUdnBjQwEAAAAAH4IBAQEAAAAAAGd0cmFrAAAAX21kaWEAAABXbWluZgAAAE9zdGJsAAAAR3N0c2QAAAAAAAAAAQAAADdPcHVzAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABNkT3BzAAAAAAAAAAAAAAA="), ["vp09.00.31.08", "Opus"])
        XCTAssertEqual(codecs("AAAAEGZ0eXBpc282AAAAAAAAAPVtb292AAAAhnRyYWsAAAB+bWRpYQAAAHZtaW5mAAAAbnN0YmwAAABmc3RzZAAAAAAAAAABAAAAVnZwMDkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABndHJhawAAAF9tZGlhAAAAV21pbmYAAABPc3RibAAAAEdzdHNkAAAAAAAAAAEAAAA3T3B1cwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAATZE9wcwAAAAAAAAAAAAAA"), [], "a picture that cannot be named: no CODECS rather than a sound-only one")
        XCTAssertEqual(codecs("AAAAEGZ0eXBpc282AAAAAAAAAIBtb292AAAAeHRyYWsAAABwbWRpYQAAAGhtaW5mAAAAYHN0YmwAAABYc3RzZAAAAAAAAAABAAAASG1wNGEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAJGVzZHMAAAAAAxYAAQAEEUAVAAAAAAAAAAAAAAAFAvlA"), ["mp4a.40.42"])
    }
}

final class StartedLaterTests: XCTestCase {
    /// A moved show converted starts where the old TV is by then, not where it was asked: unless it was paused.
    func testAMovedShowStartsLaterByItsConversion() {
        var m = MediaPayload(start: 100)
        Convert.startedLater(&m, took: 3)
        XCTAssertEqual(m.start, 103)
        m = MediaPayload(start: 100)
        Convert.startedLater(&m, took: 0.00049)
        XCTAssertEqual(m.start, 100, "to the millisecond")
        XCTAssertTrue(try CastOptions(json: ["moved": true]).moved)
        XCTAssertFalse(try CastOptions(json: ["start": 5]).moved, "a plain cast starts where it was asked")
        m = MediaPayload(rate: 2, start: 100)
        Convert.startedLater(&m, took: 3)
        XCTAssertEqual(m.start, 106)
        m = MediaPayload(paused: true, start: 100)
        Convert.startedLater(&m, took: 3)
        XCTAssertEqual(m.start, 100)
        m = MediaPayload()
        Convert.startedLater(&m, took: 3)
        XCTAssertNil(m.start)
    }
}
