// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import XCTest
@testable import LuchNet
@testable import LuchProto
@testable import LuchScreenSend

/// The phone's screen sender (the iOS broadcast extension): its sound format, its 48 kHz / 5 ms frames, its turning,
/// and what the app tells it over the line.
final class PhoneScreenTests: XCTestCase {
    // MARK: - the sound format (PROTOCOL.md 5)

    func testTheReceiversFirstMatchingFormatIsSent() {
        let both = ["audio/opus", "audio/pcm"]
        XCTAssertEqual(ScreenSender.chooseAudio(["hw": ["audio": ["audio/pcm", "audio/opus"]]], from: both), "audio/pcm")
        XCTAssertEqual(ScreenSender.chooseAudio(["hw": ["audio": ["audio/opus", "audio/pcm"]]], from: both), "audio/opus")
        XCTAssertEqual(ScreenSender.chooseAudio(["hw": ["audio": ["audio/aac", "audio/pcm"]]], from: both), "audio/pcm",
                       "one it cannot send is passed over")
        XCTAssertEqual(ScreenSender.chooseAudio(["hw": ["audio": ["audio/opus"]]], from: ["audio/pcm"]), nil,
                       "none in common: no sound")
        XCTAssertEqual(ScreenSender.chooseAudio(["hw": ["audio": [String]()]], from: both), nil)
    }

    func testNoListMeansOpus() {
        XCTAssertEqual(ScreenSender.chooseAudio(["decoders": ["video/avc", "audio/pcm"]], from: ["audio/opus", "audio/pcm"]),
                       "audio/opus", "an older receiver plays Opus only")
        XCTAssertNil(ScreenSender.chooseAudio([:], from: ["audio/pcm"]))
    }

    // MARK: - frames of 5 ms at 48 kHz

    private func tone(frames: Int, rate: Double, phase: inout Double) -> [Float] {
        var out = [Float]()
        for _ in 0..<frames {
            let v = Float(0.5 * sin(phase))
            out.append(v)
            out.append(v)
            phase += 2 * .pi * 440 / rate
        }
        return out
    }

    func testFortyEightKilohertzIsFramedIn960Bytes() {
        let framer = AudioFramer()
        var got: [(Int, Int, UInt32)] = []
        framer.onFrame = { pcm, floats, pts in got.append((pcm.count, floats.count, pts)) }
        var phase = 0.0
        framer.push(tone(frames: 1024, rate: 48_000, phase: &phase), rate: 48_000, ptsUS: 1_000_000)
        XCTAssertEqual(got.count, 4, "1024 samples: four whole frames of 240, the rest waits")
        XCTAssertTrue(got.allSatisfy { $0.0 == 960 && $0.1 == 480 }, "\(got)")
        XCTAssertEqual(got.map(\.2), [1_000_000, 1_005_000, 1_010_000, 1_015_000])
        // The next buffer carries on where the last ended: the waiting samples make the next frame.
        framer.push(tone(frames: 1024, rate: 48_000, phase: &phase), rate: 48_000, ptsUS: 1_021_333)
        XCTAssertEqual(got.count, 8)
        XCTAssertEqual(got.last?.2, 1_035_000)
    }

    func testFortyFourPointOneIsResampledToFortyEight() {
        let framer = AudioFramer()
        var frames = 0
        var pts: [UInt32] = []
        var peak: Float = 0
        framer.onFrame = { pcm, floats, p in
            XCTAssertEqual(pcm.count, AudioFramer.pcmBytes)
            frames += 1
            pts.append(p)
            peak = max(peak, floats.map(abs).max() ?? 0)
        }
        var phase = 0.0
        var at: Int64 = 0
        // One second of ReplayKit's 1024-sample buffers at 44.1 kHz.
        for _ in 0..<43 {
            framer.push(tone(frames: 1024, rate: 44_100, phase: &phase), rate: 44_100, ptsUS: at)
            at += Int64((1024.0 / 44_100 * 1_000_000).rounded())
        }
        let seconds = Double(43 * 1024) / 44_100
        XCTAssertEqual(Double(frames), seconds * 200, accuracy: 2, "200 frames a second")
        XCTAssertEqual(zip(pts, pts.dropFirst()).map { $1 - $0 }.allSatisfy { $0 == 5_000 }, true)
        XCTAssertEqual(peak, 0.5, accuracy: 0.05, "the tone keeps its level")
    }

    func testTheClockStartsAgainAfterAGap() {
        let framer = AudioFramer()
        var pts: [UInt32] = []
        framer.onFrame = { _, _, p in pts.append(p) }
        var phase = 0.0
        framer.push(tone(frames: 1000, rate: 48_000, phase: &phase), rate: 48_000, ptsUS: 0)
        XCTAssertEqual(pts.last, 15_000)
        // ReplayKit dropped half a second: the frames go on from the new buffer's time, not 20 ms on.
        pts.removeAll()
        framer.push(tone(frames: 1000, rate: 48_000, phase: &phase), rate: 48_000, ptsUS: 520_000)
        XCTAssertEqual(pts.first, 520_000)
        XCTAssertEqual(pts.count, 4, "the 40 samples left before the gap were dropped")
    }

    // MARK: - the app tells the extension its frame divisor

    func testTheDivisorGoesOverTheLine() {
        for divisor in [0, 1, 2, 4] {
            let target = BroadcastLink.Target(id: "tv-1", name: "Living room TV", host: "192.168.1.20", port: 7001,
                                              tlsPort: 7002, interfaceIndex: 4, divisor: divisor)
            XCTAssertEqual(BroadcastLink.decode(BroadcastLink.encode(.target(target))), .target(target))
        }
        let older = #"{"target":{"id":"tv-1","name":"Living room TV","host":"192.168.1.20","port":7001}}"#
        guard case let .target(t)? = BroadcastLink.decode(Data((older + "\n").utf8)) else { return XCTFail() }
        XCTAssertEqual(t.divisor, 1, "an app that says nothing: every frame")
    }

    func testFramesAreTakenByTime() {
        var full = FramePacer(setting: 1)
        // A ProMotion screen's 120 a second: every other one is taken.
        let taken = (0..<120).filter { full.take(ptsUS: Int64($0) * 8_333) }.count
        XCTAssertEqual(taken, 60)
        var half = FramePacer(setting: 2)
        XCTAssertEqual(half.fps, 30)
        XCTAssertEqual((0..<60).filter { half.take(ptsUS: Int64($0) * 16_667) }.count, 30)
    }

    func testAutoStepsDownAndBackUp() {
        var auto = FramePacer(setting: 0)
        XCTAssertEqual(auto.fps, 60)
        XCTAssertEqual(auto.memory(46 * 1024 * 1024, nowUS: 0), 2)
        XCTAssertEqual(auto.memory(46 * 1024 * 1024, nowUS: 1_000_000), 4)
        XCTAssertNil(auto.memory(46 * 1024 * 1024, nowUS: 2_000_000), "a quarter at most")
        XCTAssertNil(auto.memory(20 * 1024 * 1024, nowUS: 3_000_000))
        XCTAssertNil(auto.memory(20 * 1024 * 1024, nowUS: 6_000_000), "not before it stayed low a while")
        XCTAssertEqual(auto.memory(20 * 1024 * 1024, nowUS: 8_000_000), 2)
        XCTAssertEqual(auto.memory(20 * 1024 * 1024, nowUS: 13_000_000), 1)
        var fixed = FramePacer(setting: 2)
        XCTAssertNil(fixed.memory(49 * 1024 * 1024, nowUS: 0), "a fixed setting stays")
    }

    // MARK: - turning: the sender alone

    func testUpAndDownArePortraitLeftAndRightLandscape() {
        XCTAssertEqual(ScreenShape.turn(exif: 1), .none)
        XCTAssertEqual(ScreenShape.turn(exif: 3), .none, "upside down goes as it is")
        XCTAssertEqual(ScreenShape.turn(exif: 6), .clockwise)
        XCTAssertEqual(ScreenShape.turn(exif: 8), .counterclockwise)
        XCTAssertEqual(ScreenShape.shape(.none), .portrait)
        XCTAssertEqual(ScreenShape.shape(.clockwise), .landscape)
        XCTAssertEqual(ScreenShape.shape(.counterclockwise), .landscape)
    }

    func testTheWireSizeIsCappedAndSwapped() {
        let p = ScreenShape.wireSize(naturalWidth: 1179, naturalHeight: 2556, shape: .portrait)
        XCTAssertEqual(p.width, 1178)
        XCTAssertEqual(p.height, 2556)
        let l = ScreenShape.wireSize(naturalWidth: 1179, naturalHeight: 2556, shape: .landscape)
        XCTAssertEqual(l.width, 2556)
        XCTAssertEqual(l.height, 1178)
        let pad = ScreenShape.wireSize(naturalWidth: 1640, naturalHeight: 2360, shape: .landscape)
        XCTAssertEqual(pad.height, 1280, "an iPad is capped on its shorter side")
        XCTAssertEqual(pad.width, 1840)
    }

    func testAShapeIsTakenOnceItSettled() {
        var t = ShapeTracker(settle: 3)
        XCTAssertEqual(t.see(.portrait), .portrait, "the first one at once")
        XCTAssertNil(t.see(.landscape))
        XCTAssertNil(t.see(.portrait), "passing through")
        XCTAssertNil(t.see(.landscape))
        XCTAssertNil(t.see(.landscape))
        XCTAssertEqual(t.see(.landscape), .landscape)
        XCTAssertNil(t.see(.landscape))
    }

    /// A turn: a new `start` on the same connection with the new size; nothing goes to the old ports meanwhile; the
    /// TV's `ready` brings the new ports and an IDR is wanted; the OpusHead goes before it.
    func testATurnSendsANewStartAndWantsAnIDR() throws {
        let dir = try tempDir()
        let mine = try SenderCertificate.load(dir: dir)
        let connector = Connector(dir: dir, certificate: { mine })
        let tv = PlainTV()
        let r = Receiver(id: "tv-1", name: "Living room TV", model: "Acme Box", address: "127.0.0.1",
                         interfaceName: "lo0", interfaceIndex: 0, port: tv.port, service: "tv", tlsPort: 0)
        let setup = ScreenSendSetup(receiver: r, id: "phone-1", name: "iPhone", app: "luch-ios/test",
                                    width: 1178, height: 2556, fps: 60, audioCodecs: ["audio/opus", "audio/pcm"])
        var timing = ScreenSender.Timing()
        timing.allowRetry = 0.1
        let s = ScreenSender(setup, connector: connector, timing: timing) { _ in "video/avc" }
        let states = StateLog()
        s.onState = { states.add($0) }
        let resized = expectation(description: "resized")
        s.onResized = { w, h in
            XCTAssertEqual(w, 2556)
            XCTAssertEqual(h, 1178)
            resized.fulfill()
        }
        s.start()
        _ = states.wait { if case .streaming = $0 { return true } else { return false } }
        XCTAssertTrue(s.takeKeyframeRequest(), "the first frame is an IDR")
        XCTAssertFalse(s.resize(width: 1178, height: 2556), "the same size is no new start")

        XCTAssertTrue(s.resize(width: 2556, height: 1178, fps: 30))
        s.sendVideo([0, 0, 0, 1, 0x65, 9], ptsUS: 1, keyframe: true)
        wait(for: [resized], timeout: 5)
        let starts = tv.heard.filter { $0["t"] as? String == "start" }
        XCTAssertEqual(starts.count, 2, "\(tv.heard)")
        let video = starts.last?["video"] as? [String: Any]
        XCTAssertEqual(video?["width"] as? Int, 2556)
        XCTAssertEqual(video?["height"] as? Int, 1178)
        XCTAssertEqual(video?["fps"] as? Int, 30)
        XCTAssertEqual(video?["codec"] as? String, "video/avc", "the same codec")
        let audio = starts.last?["audio"] as? [String: Any]
        XCTAssertEqual(audio?["codec"] as? String, "audio/pcm", "the TV's hw.audio chose PCM; the same again")
        XCTAssertEqual(audio?["rate"] as? Int, 48_000)
        XCTAssertEqual(audio?["frame_ms"] as? Double, 5)
        XCTAssertTrue(s.takeKeyframeRequest(), "the new size starts with an IDR")

        // The OpusHead (were the sound Opus) comes before every IDR on the sound's port.
        let head = Proto.opusHead(preSkip: 120)
        s.setAudioHead(head)
        s.sendVideo([0, 0, 0, 1, 0x65, 1, 2, 3], ptsUS: 2000, keyframe: true)
        let first = tv.media.receive()
        XCTAssertEqual(first?.first, MediaKind.audio.rawValue, "nothing was sent while the start was unanswered")
        XCTAssertEqual(first.map { Array($0.dropFirst(Proto.headerSize)) }, head)
        XCTAssertEqual(tv.media.receive()?.first, MediaKind.video.rawValue)
        s.sendVideo([0, 0, 0, 1, 0x41, 1], ptsUS: 3000, keyframe: false)
        XCTAssertEqual(tv.media.receive()?.first, MediaKind.video.rawValue, "no head before a P frame")
        try runBlocking { await s.stop() }
    }

    /// Opus: the OpusHead is the first thing on the sound's port, before any sound frame, after `ready` and again on
    /// the new ports of a later start (PROTOCOL.md 4, Audio): a receiver never gets Opus it has no head for.
    func testNoOpusFrameGoesBeforeTheOpusHead() throws {
        let dir = try tempDir()
        let mine = try SenderCertificate.load(dir: dir)
        let connector = Connector(dir: dir, certificate: { mine })
        let tv = PlainTV()
        tv.hwAudio = ["audio/opus", "audio/pcm"]
        let r = Receiver(id: "tv-1", name: "Living room TV", model: "Acme Box", address: "127.0.0.1",
                         interfaceName: "lo0", interfaceIndex: 0, port: tv.port, service: "tv", tlsPort: 0)
        let setup = ScreenSendSetup(receiver: r, id: "phone-1", name: "iPhone", app: "luch-ios/test",
                                    width: 1178, height: 2556, fps: 60, audioCodecs: ["audio/opus", "audio/pcm"])
        var timing = ScreenSender.Timing()
        timing.allowRetry = 0.1
        let s = ScreenSender(setup, connector: connector, timing: timing) { _ in "video/avc" }
        let head = Proto.opusHead(preSkip: 312)
        let chosen = Box<String?>(nil)
        // As the app does: the encoder (and its head) made when the format is known.
        s.onAudioCodec = { [weak s] codec in
            chosen.value = codec
            s?.setAudioHead(head)
        }
        let states = StateLog()
        s.onState = { states.add($0) }
        let resized = expectation(description: "resized")
        s.onResized = { _, _ in resized.fulfill() }
        s.start()
        _ = states.wait { if case .streaming = $0 { return true } else { return false } }
        XCTAssertEqual(chosen.value, "audio/opus")

        let opus: [UInt8] = [0xfc, 1, 2, 3]
        func expectHeadThenFrame(_ what: String) {
            let a = tv.media.receive()
            XCTAssertEqual(a?.first, MediaKind.audio.rawValue, what)
            XCTAssertTrue(a.map { PacketFlags(rawValue: $0[1]).contains(.config) } ?? false, "\(what): the head first")
            XCTAssertEqual(a.map { Array($0.dropFirst(Proto.headerSize)) }, head, what)
            let b = tv.media.receive()
            XCTAssertFalse(b.map { PacketFlags(rawValue: $0[1]).contains(.config) } ?? true, what)
            XCTAssertEqual(b.map { Array($0.dropFirst(Proto.headerSize)) }, opus, what)
        }
        // The first sound before any picture: the head goes before it.
        s.sendAudio(opus, ptsUS: 1000)
        expectHeadThenFrame("after ready")
        s.sendAudio(opus, ptsUS: 6000)
        let next = tv.media.receive()
        XCTAssertFalse(next.map { PacketFlags(rawValue: $0[1]).contains(.config) } ?? true, "the head once")
        // The IDR still brings it again.
        s.sendVideo([0, 0, 0, 1, 0x65, 9], ptsUS: 7000, keyframe: true)
        XCTAssertEqual(tv.media.receive().map { Array($0.dropFirst(Proto.headerSize)) }, head, "again with the IDR")
        XCTAssertEqual(tv.media.receive()?.first, MediaKind.video.rawValue)

        // A turn: new ports; their first sound frame again after a head.
        XCTAssertTrue(s.resize(width: 2556, height: 1178))
        wait(for: [resized], timeout: 5)
        s.sendAudio(opus, ptsUS: 20_000)
        expectHeadThenFrame("after the later start")
        try runBlocking { await s.stop() }
    }
}
