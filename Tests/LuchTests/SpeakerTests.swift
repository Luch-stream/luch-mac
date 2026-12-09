// This Mac's sound on speakers without Luch (LiveSound.swift): Cast speakers and speaker groups, DLNA renderers of
// sound alone, found the way real ones are and fed a live stream through the FileServer. The cases are luchd's
// (luch-linux luchd/src/tv/tests.rs, mod speakers), so both senders agree.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import XCTest
@testable import LuchApp
@testable import LuchCast
@testable import LuchTV

final class SpeakerTests: XCTestCase {
    private func files() throws -> FileServer {
        let s = FileServer()
        try s.start(port: 0, address: "127.0.0.1")
        return s
    }

    private func cast(_ port: UInt16, id: String = "5f1c3a2b9d8e7f60a1b2c3d4e5f60718", md: String, fn: String,
                      ca: String) -> Device {
        CastDNS.device(address: "127.0.0.1", port: port, txt: ["id": id, "md": md, "fn": fn, "ca": ca])!
    }

    private let lpcm = "http-get:*:audio/L16;rate=48000;channels=2:DLNA.ORG_PN=LPCM"

    /// Pushes 5 ms of a tone every 5 ms until stopped, as the capture does.
    private final class Feeder: @unchecked Sendable {
        private let lock = NSLock()
        private var running = true
        init(_ push: @escaping @Sendable (Data, UInt64) -> Void) {
            Thread.detachNewThread { [weak self] in
                var t: UInt64 = 0
                let frame = Data((0..<(240 * 4)).map { UInt8(truncatingIfNeeded: $0 * 7) })
                while self?.lock.withLock({ self?.running }) == true {
                    push(frame, t)
                    t += 5000
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
        }

        func stop() { lock.withLock { running = false } }
    }

    // MARK: - found

    func testCastSpeakersAndGroupsAreRowsOfSoundOnly() {
        // `ca` 4: audio out, no video bit: a Nest speaker.
        let speaker = cast(8009, md: "Google Nest Mini", fn: "Kitchen", ca: "2052")
        XCTAssertFalse(speaker.screen)
        XCTAssertEqual(speaker.can, ["audio", "volume"])
        XCTAssertFalse(speaker.castGroup)
        XCTAssertEqual(Entry(speaker).soundMs, LiveSound.castStreamMs)

        let group = cast(32187, id: "aa1c3a2b9d8e7f60a1b2c3d4e5f60718", md: LiveSound.castGroupModel, fn: "Downstairs",
                         ca: "2084")
        XCTAssertTrue(group.castGroup)
        XCTAssertFalse(group.screen)
        XCTAssertEqual(Entry(group).soundMs, LiveSound.castHTTPMs)

        let tv = cast(8009, id: "bb1c3a2b9d8e7f60a1b2c3d4e5f60718", md: "Chromecast", fn: "Living room", ca: "4101")
        XCTAssertTrue(tv.screen)
        XCTAssertNil(Entry(tv).soundMs)

        // The group is announced at its leader's address: its own row, never a way to that device.
        let groups = LuchTV.group([Entry(speaker), Entry(group)])
        XCTAssertEqual(groups.count, 2)
        XCTAssertTrue(isSpeaker(groups, id: group.id))
        XCTAssertEqual(pickSound(groups, id: group.id)?.id, group.id)
        XCTAssertNil(pickMirror(groups, id: group.id, forced: nil))
        XCTAssertEqual(soundWords(Entry(group)), "Play This Computer's Sound (about 3 s behind)")
        XCTAssertEqual(soundWords(Entry(speaker)), "Play This Computer's Sound")
    }

    func testACastSpeakerThatFellBackIsSecondsLate() {
        let speaker = cast(8009, id: "cc1c3a2b9d8e7f60a1b2c3d4e5f60718", md: "Google Home", fn: "Bedroom", ca: "4")
        XCTAssertEqual(Entry(speaker).soundMs, LiveSound.castStreamMs)
        LiveSound.noteFellBack(speaker.id)
        XCTAssertEqual(Entry(speaker).soundMs, LiveSound.castHTTPMs)
    }

    func testOnlyAMissingAudioAppFallsBackToTheLiveStream() {
        XCTAssertTrue(LiveSound.castStreamingMissing("the Chromecast could not start its player: NOT_FOUND"))
        XCTAssertTrue(LiveSound.castStreamingMissing("the TV did not take the sound (Opus or AAC)"))
        XCTAssertTrue(LiveSound.castStreamingMissing("no supported streams"))
        XCTAssertFalse(LiveSound.castStreamingMissing("the Chromecast went away"))
        XCTAssertFalse(LiveSound.castStreamingMissing("the Chromecast did not answer"))
    }

    func testASpeakerWithoutTheAudioAppSaysNotFound() throws {
        let fake = try FakeCast(dur: 1)
        fake.with { $0.lacks = [CastMirror.audioApp] }
        let d = cast(fake.port, md: "Google Home", fn: "Bedroom", ca: "4")
        let want = MirrorWant(codecs: [], width: 0, height: 0, fps: 0, kbps: 0, audio: true)
        XCTAssertThrowsError(try CastMirror.start(d, want: want, delayMs: 100) { _ in }) { e in
            XCTAssertEqual((e as? TVError)?.code, "NOT_FOUND")
            XCTAssertTrue(LiveSound.castStreamingMissing(e), e.localizedDescription)
        }
        XCTAssertFalse(LiveSound.castStreamingMissing(TVError("anything", code: "CANCELLED")))
        // A refusal worded otherwise still goes by its words.
        XCTAssertTrue(LiveSound.castStreamingMissing(TVError("the TV refused the stream: did not take the sound",
                                                             code: "REFUSED")))
        XCTAssertFalse(LiveSound.castStreamingMissing(TVError("the TV refused the stream: busy", code: "REFUSED")))
        let refused = CastOffer.answer(["type": "ANSWER", "seqNum": 3, "result": "error",
                                        "error": ["description": "No supported streams"]], seq: 3)
        guard case .failure(let e)? = refused else { return XCTFail("not a refusal") }
        XCTAssertEqual(e.code, "NO_SOUND")
        XCTAssertTrue(LiveSound.castStreamingMissing(e))
        XCTAssertTrue(LiveSound.castStreamingMissing(TVError("anything", code: "NO_SOUND")))
    }

    // MARK: - formats

    func testTheDLNAFormatIsWhatTheRendererLists() throws {
        XCTAssertEqual(try LiveSound.forDLNA([], aac: true).kind, .l16)
        XCTAssertEqual(try LiveSound.forDLNA(["http-get:*:*:*"], aac: true).kind, .l16)
        XCTAssertEqual(try LiveSound.forDLNA(["http-get:*:audio/*:*"], aac: true).kind, .l16)
        XCTAssertEqual(try LiveSound.forDLNA(["http-get:*:audio/mpeg:*", lpcm], aac: true).kind, .l16)
        XCTAssertEqual(try LiveSound.forDLNA(["http-get:*:audio/L16:*"], aac: true).kind, .l16)
        // L16 at 44.1 kHz only is no use: 48 kHz stereo is what is captured.
        XCTAssertEqual(try LiveSound.forDLNA(["http-get:*:audio/L16;rate=44100;channels=2:*", "http-get:*:audio/x-wav:*"],
                                             aac: true), LiveSound.Format(.wav, mime: "audio/x-wav"))
        XCTAssertEqual(try LiveSound.forDLNA(["http-get:*:audio/vnd.dlna.adts:DLNA.ORG_PN=AAC_ADTS"], aac: true),
                       LiveSound.Format(.adts, mime: "audio/vnd.dlna.adts"))
        XCTAssertThrowsError(try LiveSound.forDLNA(["http-get:*:audio/aac:*"], aac: false))
        XCTAssertThrowsError(try LiveSound.forDLNA(["http-get:*:audio/mpeg:*"], aac: true)) { e in
            XCTAssertTrue(e.localizedDescription.contains("LPCM, WAV or AAC"))
        }
        XCTAssertEqual(LiveSound.forCast(aac: true).mime, "audio/aac")
        XCTAssertEqual(LiveSound.forCast(aac: false).mime, "audio/wav")
        XCTAssertEqual(LiveSound.Format(.l16).dlnaFeatures,
                       "DLNA.ORG_PN=LPCM;DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000")
    }

    func testARendererOfSoundAloneIsASpeaker() {
        XCTAssertTrue(LiveSound.sinkIsSpeaker(["http-get:*:audio/mpeg:*", lpcm]))
        XCTAssertFalse(LiveSound.sinkIsSpeaker(["http-get:*:audio/mpeg:*", "http-get:*:video/mp4:*"]))
        XCTAssertFalse(LiveSound.sinkIsSpeaker(["http-get:*:image/jpeg:*", "http-get:*:audio/mpeg:*"]))
        XCTAssertFalse(LiveSound.sinkIsSpeaker([]))
        XCTAssertFalse(LiveSound.sinkIsSpeaker(["http-get:*:*:*"]))
    }

    func testTheLiveWAVHeaderHasNoEnd() {
        let h = LiveSound.wavHeader()
        XCTAssertEqual(h.count, 44)
        XCTAssertEqual(String(decoding: h.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(Array(h[4..<8]), [0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertEqual(String(decoding: h[36..<40], as: UTF8.self), "data")
        XCTAssertEqual(Array(h[40..<44]), [0xFF, 0xFF, 0xFF, 0xFF], "the data size is unknown, not finite")
        XCTAssertEqual(Array(h[22..<28]), [2, 0, 0x80, 0xBB, 0, 0])
    }

    func testL16IsBigEndian() throws {
        let s = try LiveStream(LiveSound.Format(.l16))
        let l = s.listen()
        s.push(Data([0x01, 0x02, 0x03, 0x04]), ptsUS: 0)
        XCTAssertEqual(l.next(within: 1).0, Data([0x02, 0x01, 0x04, 0x03]))
        s.close()
        XCTAssertNil(l.next(within: 1).0)
    }

    // MARK: - the HTTP answer

    /// A raw GET: the head, then the body until the server ends it (or `seconds`); `ended` when it did.
    private func get(_ url: String, range: String? = nil, close: (() -> Void)? = nil, after: Int = 0,
                     seconds: Double = 3) throws -> (head: String, body: Data, ended: Bool) {
        let u = try XCTUnwrap(URL(string: url))
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(UInt16(u.port!)).bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(ok, 0)
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var req = "GET \(u.path) HTTP/1.1\r\nHost: x\r\ngetcontentFeatures.dlna.org: 1\r\ntransferMode.dlna.org: Streaming\r\n"
        if let range { req += "Range: \(range)\r\n" }
        req += "\r\n"
        _ = req.withCString { send(fd, $0, strlen($0), 0) }
        var all = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        let until = Date().addingTimeInterval(seconds)
        var ended = false
        var closed = false
        while Date() < until {
            let n = recv(fd, &buf, buf.count, 0)
            if n == 0 {
                ended = true
                break
            }
            if n > 0 { all.append(contentsOf: buf[0..<n]) }
            if !closed, let close, all.count > after {
                closed = true
                close()
            }
        }
        let text = String(decoding: all, as: UTF8.self)
        guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { return (text, Data(), ended) }
        return (String(decoding: all[..<end.lowerBound], as: UTF8.self), all[end.upperBound...], ended)
    }

    func testTheLiveStreamIsServedWithoutALengthAndEndsWithTheSession() throws {
        let srv = try files()
        let stream = try LiveStream(LiveSound.Format(.wav, mime: "audio/x-wav"))
        let token = srv.shareLive(stream, client: "127.0.0.1")
        let url = srv.url(host: "127.0.0.1", token: token, name: "sound.wav")
        let feed = Feeder { stream.push($0, ptsUS: $1) }
        defer { feed.stop() }

        // A later start than the first byte: nothing of it is kept.
        let late = try get(url, range: "bytes=1000-")
        XCTAssertTrue(late.head.hasPrefix("HTTP/1.1 416"), late.head)
        XCTAssertTrue(late.head.contains("Content-Range: bytes */*"))

        // Read a while, then the session ends: the fetch ends too, its listener gone.
        let r = try get(url, range: "bytes=0-", close: { stream.close() }, after: 20_000)
        XCTAssertTrue(r.head.hasPrefix("HTTP/1.1 200"), r.head)
        XCTAssertTrue(r.head.contains("Content-Type: audio/x-wav"))
        XCTAssertFalse(r.head.lowercased().contains("content-length"))
        XCTAssertTrue(r.head.contains("transferMode.dlna.org: Streaming"))
        XCTAssertTrue(r.head.contains("contentFeatures.dlna.org: DLNA.ORG_OP=00;"))
        XCTAssertTrue(r.head.contains("Accept-Ranges: none"))
        XCTAssertEqual(String(decoding: r.body.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertGreaterThan(r.body.count, 20_000)
        XCTAssertTrue(r.ended, "the fetch did not end with the stream")
        XCTAssertEqual(stream.stats()["listeners"] as? Int, 0)

        srv.unshare(token)
        XCTAssertTrue(try get(url).head.hasPrefix("HTTP/1.1 404"))
    }

    // MARK: - playing

    func testACastGroupPlaysTheSoundAsALiveLoad() throws {
        let fake = try FakeCast(dur: 1)
        let srv = try files()
        let d = cast(fake.port, md: LiveSound.castGroupModel, fn: "Downstairs", ca: "2084")
        let link = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "Mac (Luch)")
        let feed = Feeder { link.audio($0, ptsUS: $1) }
        defer { feed.stop() }
        try link.play()
        fake.with { tv in
            XCTAssertEqual(tv.appID, CastV2.defaultMediaReceiver)
            XCTAssertEqual(tv.load["streamType"] as? String, "LIVE")
            XCTAssertEqual((tv.load["metadata"] as? [String: Any])?["metadataType"] as? Int, 3)
            let mime = LiveSound.aacAvailable ? "audio/aac" : "audio/wav"
            XCTAssertEqual(tv.load["contentType"] as? String, mime)
            XCTAssertEqual(tv.fetchedType, mime)
        }
        var ended: String?
        link.onEnd = { ended = $0 }
        link.stop()
        XCTAssertNil(fake.with { $0.app }, "the group still plays")
        XCTAssertNil(ended, "stopped from here is not an end from there")
        XCTAssertEqual(srv.sharedCount, 0)
    }

    func testACastGroupStoppedThereEndsTheSound() throws {
        let fake = try FakeCast(dur: 1)
        let srv = try files()
        let d = cast(fake.port, md: LiveSound.castGroupModel, fn: "Downstairs", ca: "2084")
        let link = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "Mac (Luch)")
        let feed = Feeder { link.audio($0, ptsUS: $1) }
        defer { feed.stop() }
        let ended = expectation(description: "ended")
        link.onEnd = { why in
            // Home pressed on the speaker: its app went, something else is there now.
            XCTAssertEqual(why, "replaced")
            ended.fulfill()
        }
        try link.play()
        fake.pressHome()
        wait(for: [ended], timeout: 10)
        XCTAssertEqual(srv.sharedCount, 0)
    }

    func testStoppedBeforeTheSpeakerTookItItDoesNotPlay() throws {
        let fake = try FakeCast(dur: 1)
        let srv = try files()
        let d = cast(fake.port, md: LiveSound.castGroupModel, fn: "Downstairs", ca: "2084")
        let link = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "Mac (Luch)")
        link.stop()
        XCTAssertThrowsError(try link.play())
        XCTAssertNil(fake.with { $0.app })
        XCTAssertEqual(srv.sharedCount, 0)
    }

    func testADLNASpeakerIsFoundAndPlaysLPCM() throws {
        let fake = FakeRenderer(dur: 600)
        fake.with { $0.sink = "http-get:*:audio/mpeg:*,\(self.lpcm)" }
        let d = try XCTUnwrap(try SSDP.describe(fake.location).get())
        XCTAssertFalse(d.screen)
        XCTAssertEqual(d.can, ["media", "volume", "audio"])
        XCTAssertEqual(Entry(d).soundMs, LiveSound.dlnaMs)
        let srv = try files()
        let link = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "Mac (Luch)")
        let feed = Feeder { link.audio($0, ptsUS: $1) }
        defer { feed.stop() }
        try link.play()
        XCTAssertEqual(Array(fake.actions.prefix(4)), ["GetProtocolInfo", "Stop", "SetAVTransportURI", "Play"])
        fake.with { a in
            XCTAssertTrue(a.meta.contains("http-get:*:audio/L16;rate=48000;channels=2:DLNA.ORG_PN=LPCM;DLNA.ORG_OP=00;"), a.meta)
            XCTAssertTrue(a.meta.contains("object.item.audioItem.musicTrack"))
            XCTAssertEqual(a.fetches.first?.status, 200)
            XCTAssertEqual(a.fetches.first?.headers["content-type"], "audio/L16;rate=48000;channels=2")
            XCTAssertEqual(a.fetches.first?.headers["transfermode.dlna.org"], "Streaming")
        }
        link.stop()
        XCTAssertEqual(fake.actions.last, "Stop")
        XCTAssertEqual(srv.sharedCount, 0)
    }

    func testADLNATVStaysATVAndASpeakerStaysOneWhenItDoesNotAnswer() throws {
        let fake = FakeRenderer(dur: 600)
        let tv = try XCTUnwrap(try SSDP.describe(fake.location).get())
        XCTAssertTrue(tv.screen)
        XCTAssertTrue(tv.can.contains("audio"))
        XCTAssertEqual(Entry(tv).soundMs, LiveSound.dlnaMs)

        var speaker = tv
        speaker.sink = ["http-get:*:audio/mpeg:*"]
        speaker.screen = false
        let tvs = TVs()
        tvs.saw(speaker)
        var silent = speaker
        silent.sink = []
        silent.screen = true
        tvs.saw(silent)
        XCTAssertEqual(tvs.device(speaker.id)?.screen, false)
        XCTAssertEqual(tvs.device(speaker.id)?.sink, ["http-get:*:audio/mpeg:*"])
    }

    func testAStopWhileTheSpeakerLoadsStopsIt() throws {
        let fake = try FakeCast(dur: 1)
        fake.with { $0.loadDelay = 0.8 }
        let srv = try files()
        let d = cast(fake.port, md: LiveSound.castGroupModel, fn: "Downstairs", ca: "2084")
        let link = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "Mac (Luch)")
        let feed = Feeder { link.audio($0, ptsUS: $1) }
        defer { feed.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { link.stop() }
        XCTAssertThrowsError(try link.play())
        XCTAssertTrue(fake.with { $0.log.contains("media LOAD") })
        XCTAssertNil(fake.with { $0.app }, "the speaker was left playing a dead link")
        XCTAssertEqual(srv.sharedCount, 0)
    }

    func testASpeakerThatEndsTheLoadAtOnceIsAFailure() throws {
        let fake = try FakeCast(dur: 1)
        fake.with { $0.loadEnds = "ERROR" }
        let srv = try files()
        let d = cast(fake.port, md: LiveSound.castGroupModel, fn: "Downstairs", ca: "2084")
        let link = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "Mac (Luch)")
        let feed = Feeder { link.audio($0, ptsUS: $1) }
        defer { feed.stop() }
        var ended: String?
        link.onEnd = { ended = $0 }
        XCTAssertThrowsError(try link.play())
        XCTAssertNil(ended, "play() tells it, not onEnd")
        XCTAssertNil(fake.with { $0.app }, "the receiver app was left launched")
        XCTAssertEqual(srv.sharedCount, 0)
    }

    func testASpeakerTakenByAnotherSenderDuringTheLoadIsNotStopped() throws {
        let fake = try FakeCast(dur: 1)
        fake.with { $0.loadEnds = "INTERRUPTED" }
        let srv = try files()
        let d = cast(fake.port, md: LiveSound.castGroupModel, fn: "Downstairs", ca: "2084")
        let link = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "Mac (Luch)")
        let feed = Feeder { link.audio($0, ptsUS: $1) }
        defer { feed.stop() }
        XCTAssertThrowsError(try link.play())
        XCTAssertNotNil(fake.with { $0.app }, "another sender's media was stopped")
        XCTAssertFalse(fake.with { $0.log.contains("receiver STOP") })
    }

    func testAStartThatEndsLeavesALaterStartsLinkToStop() throws {
        let srv = try files()
        let d = cast(8009, md: LiveSound.castGroupModel, fn: "Downstairs", ca: "2084")
        let a = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "A")
        let b = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "B")
        let box = TVMirroring.InFlight()
        let since = box.count
        XCTAssertTrue(box.begin(a, since: since))
        XCTAssertTrue(box.begin(b, since: since))
        box.end(a)
        XCTAssertTrue(box.stop() === b, "A's end forgot B: a Stop during B's load would miss it")
        // A start begun before that stop does not register.
        let c = try LiveSoundLink(d, server: srv, me: "127.0.0.1", title: "C")
        XCTAssertFalse(box.begin(c, since: since))
        XCTAssertNil(box.stop())
        for l in [a, b, c] { l.stop() }
    }

    func testAnotherSessionEndingAtTheAddressKeepsTheStream() throws {
        let srv = try files()
        let stream = try LiveStream(LiveSound.Format(.wav))
        let token = srv.shareLive(stream, client: "127.0.0.1")
        let other = srv.share(.provided(key: "x"), client: "127.0.0.1", mime: "video/mp4")
        let url = srv.url(host: "127.0.0.1", token: token, name: "sound.wav")
        let feed = Feeder { stream.push($0, ptsUS: $1) }
        defer { feed.stop() }
        srv.forget(client: "127.0.0.1")
        let r = try get(url, close: { stream.close() }, after: 1000)
        XCTAssertTrue(r.head.hasPrefix("HTTP/1.1 200"), r.head)
        XCTAssertEqual(srv.sharedCount, 1)
        _ = other
        srv.unshare(token)
        XCTAssertEqual(srv.sharedCount, 0)
    }

    func testASpeakerRowOffersSoundFilesOnly() throws {
        let r = FakeRenderer(dur: 600)
        r.with { $0.sink = "http-get:*:audio/mpeg:*" }
        let d = try XCTUnwrap(try SSDP.describe(r.location).get())
        let offer = TVOffer.of([Entry(d)], row: d.id)
        XCTAssertTrue(offer.audioOnly)
        XCTAssertEqual(offer.types, [.audio])
        let tvR = FakeRenderer(dur: 600)
        let tv = try XCTUnwrap(try SSDP.describe(tvR.location).get())
        XCTAssertFalse(TVOffer.of([Entry(tv)], row: tv.id).audioOnly)
    }

    // MARK: - volume and the list

    func testASpeakersVolumeIsSetWithNothingCastToIt() throws {
        let fake = try FakeCast(dur: 1)
        let d = cast(fake.port, md: "Google Nest Mini", fn: "Kitchen", ca: "4")
        let v = try CastV2.setVolume(d, VolumePayload(level: 40))
        XCTAssertEqual(v.level, 40)
        XCTAssertEqual(fake.with { $0.volume }, 0.4, accuracy: 0.001)

        let r = FakeRenderer(dur: 600)
        r.with { $0.sink = "http-get:*:audio/mpeg:*" }
        let dl = try XCTUnwrap(try SSDP.describe(r.location).get())
        XCTAssertEqual(try DLNA.setVolume(dl, VolumePayload(level: 7)).level, 7)
        XCTAssertEqual(r.with { $0.volume }, 7)

        // Through the local API's command, as the menu sends it.
        let tvs = TVs()
        tvs.saw(d)
        var changed = 0
        tvs.onChange = { changed += 1 }
        let out = tvs.handle(["cmd": "volume", "what": "25"], row: d.id, luch: [], files: { throw TVError("none") })
        XCTAssertEqual(out?["ok"], .bool(true))
        XCTAssertEqual(fake.with { $0.volume }, 0.25, accuracy: 0.001)
        XCTAssertEqual(tvs.ownVolume(d.id)?.level, 25, "the menu shows what was set")
        XCTAssertEqual(changed, 1)
        _ = tvs.handle(["cmd": "volume", "what": "mute"], row: d.id, luch: [], files: { throw TVError("none") })
        XCTAssertEqual(tvs.ownVolume(d.id)?.muted, true)

        // A DLNA TV (a screen) has its own volume while it plays this Mac's sound only.
        let tvR = FakeRenderer(dur: 600)
        var tv = try XCTUnwrap(try SSDP.describe(tvR.location).get())
        tv.address = "127.0.0.9" // its own row, not a way of the Cast speaker at 127.0.0.1
        tvs.saw(tv)
        let groups = tvs.groups(luch: [])
        XCTAssertNil(tvs.ownVolumeWay(groups, row: tv.id))
        tvs.playsSound(tv.id, true)
        XCTAssertEqual(tvs.ownVolumeWay(groups, row: tv.id)?.id, tv.id)
        _ = tvs.handle(["cmd": "volume", "what": "9"], row: tv.id, luch: [], files: { throw TVError("none") })
        XCTAssertEqual(tvR.with { $0.volume }, 9)
        tvs.playsSound(tv.id, false)
        XCTAssertNil(tvs.ownVolumeWay(groups, row: tv.id))
    }

    func testSpeakersAreListedAfterTheTVsWithTheirDelay() throws {
        let caster = Caster()
        let tv = cast(8009, id: "dd1c3a2b9d8e7f60a1b2c3d4e5f60718", md: "Chromecast", fn: "A TV", ca: "4101")
        var group = cast(32187, id: "ee1c3a2b9d8e7f60a1b2c3d4e5f60718", md: LiveSound.castGroupModel, fn: "All speakers",
                         ca: "2084")
        group.address = "127.0.0.2"
        var tv2 = cast(8009, id: "ff1c3a2b9d8e7f60a1b2c3d4e5f60718", md: "Chromecast", fn: "Z TV", ca: "4101")
        tv2.address = "127.0.0.3"
        caster.tvs.saw(group)
        caster.tvs.saw(tv)
        caster.tvs.saw(tv2)
        let rows = caster.rows([])
        XCTAssertEqual(rows.map(\.name), ["A TV", "Z TV", "All speakers"])
        XCTAssertTrue(caster.isSpeakerRow(group.id, luch: []))
        XCTAssertFalse(caster.isSpeakerRow(tv.id, luch: []))
    }
}
