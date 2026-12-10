// Luch's own AirPlay sender against the fake device (FakeAppleTV.swift), as luchd's airplay/tests.rs: a whole
// mirroring session, a TV that wants the sound's SETUP first, a pairing with a code and then on the kept pairing, a
// device that refuses, and sound alone on a speaker. Nothing is played aloud: the "device" only logs what it got.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchTV

final class AirPlaySessionTests: XCTestCase {
    /// An access unit as VideoToolbox gives it: SPS, PPS and an IDR (or a P frame), Annex-B.
    static func unit(idr: Bool, n: UInt8) -> Data {
        let sps: [UInt8] = [0x67, 0x64, 0x00, 0x1f, 0xac, 0xd9]
        let pps: [UInt8] = [0x68, 0xeb, 0xe3, 0xcb]
        let slice: [UInt8] = idr ? [0x65, 0x88, 0x84, n] : [0x41, 0x9a, 0x3b, n]
        return Data((idr ? [0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps : []) + [0, 0, 0, 1] + slice)
    }

    /// 5 ms of the capture's sound (48 kHz stereo, little endian), quiet and never played.
    static func pcm48(_ k: Int) -> Data {
        var out = Data()
        for i in 0..<240 {
            let s = Int16(1000 * sin(Double(k * 240 + i) * 2 * .pi * 440 / 48000))
            for _ in 0..<2 { withUnsafeBytes(of: s.littleEndian) { out.append(contentsOf: $0) } }
        }
        return out
    }

    /// Feeds a mirroring session for about `seconds`: 30 pictures a second, 5 ms sound chunks.
    /// Feeds pictures and sound for `seconds`, then on until `until` holds (a minute at most): what a session does
    /// over time (heartbeats, syncs, timing) takes longer on a busy Mac.
    func feed(_ m: MirrorLink, seconds: Double, until: (() -> Bool)? = nil) {
        let start = Date()
        var k = 0
        while Date().timeIntervalSince(start) < seconds
            || (until.map { !$0() } ?? false) && Date().timeIntervalSince(start) < 60 {
            if k % 7 == 0 { m.video(Self.unit(idr: k == 0, n: UInt8(k & 0xff)), key: k == 0, ptsUS: hostMicros()) }
            m.audio(Self.pcm48(k), ptsUS: hostMicros())
            k += 1
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    func testMirroringSessionEndToEnd() throws {
        let tv = try FakeAppleTV()
        defer { tv.stop() }
        let link = try AirPlayLink.open(tv.target(), pairing: nil)
        XCTAssertEqual(link.how, "transient")
        var steps: [MirrorStep] = []
        let m = try AirPlayMirror.start(link, options: .init(latency: "normal", audio: true)) { steps.append($0) }
        XCTAssertEqual(steps, [.offering, .connecting])
        XCTAssertEqual(m.picture?.codec, MirrorCodec.avc)
        XCTAssertTrue(m.size == (1280, 720), "the TV's 720p canvas")
        let keyframe = expectation(description: "the TV asked for a keyframe")
        keyframe.assertForOverFulfill = false
        m.onKeyframe = { keyframe.fulfill() }
        let seen: (FakeAppleTV.Log) -> Bool = {
            $0.heartbeats >= 1 && $0.syncs.count >= 2 && !$0.resent.isEmpty && $0.eventAnswered && $0.timingAnswered >= 3
        }
        feed(m, seconds: 2.3, until: { tv.log.with(seen) && tv.pcm.count > 30 * 1408 })
        wait(for: [keyframe], timeout: 60)
        XCTAssertTrue(tv.wait { $0.heartbeats >= 1 && $0.syncs.count >= 2 && !$0.resent.isEmpty && $0.eventAnswered })
        XCTAssertTrue(tv.wait { $0.timingAnswered >= 3 })
        tv.log.with { l in
            let s = l.setupSession!
            XCTAssertEqual(PL.bool(s["isScreenMirroringSession"]), true)
            XCTAssertEqual(PL.string(s["macAddress"]), "02:11:22:33:44:55")
            XCTAssertEqual(PL.int(PL.dict(PL.array(l.setupStream?["streams"])?.first)?["ct"]), 2, "verbatim ALAC")
            XCTAssertEqual(l.badFrames, [])
            XCTAssertEqual(l.badPackets, 0)
            XCTAssertEqual(l.codecPackets.count, 1, "one codec packet: the same SPS and PPS each IDR")
            XCTAssertEqual(l.codecPackets.first?.1.prefix(4), [1, 0x64, 0x00, 0x1f])
            XCTAssertGreaterThan(l.frames.count, 5)
            XCTAssertEqual(l.frames.first?.0[5], 0x10, "the first frame is an IDR")
            XCTAssertEqual(l.frames.first?.1, [0, 0, 0, 3, 0x65, 0x88, 0x84], "a trailing zero is the next start code's")
            XCTAssertEqual(l.syncs.first?.prefix(4), [0x90, 0xd4, 0, 4], "the first sync marked, flags 4")
            // Picture times rise.
            let times = l.frames.map { AirPlayRTP.u64(Array($0.0[8..<16].reversed()), 0) }
            XCTAssertEqual(times, times.sorted())
            XCTAssertEqual(l.requests.filter { $0.hasPrefix("RECORD") }.count, 1)
        }
        XCTAssertGreaterThan(tv.pcm.count, 30 * 1408, "sound came, the lost packet resent")
        let st = m.stats()
        XCTAssertEqual(st["way"] as? String, "airplay-mirror")
        XCTAssertEqual(st["res"] as? String, "1280x720")
        _ = try m.setVolume(level: 50)
        XCTAssertTrue(tv.wait { $0.volumes.contains("volume: -15.000000") })
        var said: String?
        m.onEnd = { said = $0 }
        m.stop()
        XCTAssertTrue(tv.wait { $0.teardown })
        XCTAssertNil(said, "our own stop is not told back as an end")
    }

    func testTVThatWantsTheSoundsSetupFirst() throws {
        let tv = try FakeAppleTV(.init(mediaFirst: true))
        defer { tv.stop() }
        let m = try AirPlayMirror.start(try AirPlayLink.open(tv.target(), pairing: nil), options: .init(latency: "low"))
        feed(m, seconds: 0.6)
        XCTAssertTrue(tv.wait { $0.frames.count >= 2 })
        tv.log.with { l in
            let order = l.requests.filter { !$0.hasPrefix("POST /pair") && !$0.hasPrefix("POST /feedback") }
            XCTAssertEqual(order.prefix(5).map { $0.components(separatedBy: " ")[0] + ($0.contains("/info") ? " /info" : "") },
                           ["GET /info", "SETUP", "SETUP", "GET /info", "SETUP"])
            XCTAssertEqual(order.last { $0.hasPrefix("RECORD") } != nil, true, "RECORD after the streams")
            // The session's keys came with the sound's SETUP.
            XCTAssertEqual(PL.bool(l.setupSession?["isScreenMirroringSession"]), true)
            XCTAssertNotNil(PL.dict(PL.array(l.setupSession?["streams"])?.first)?["shk"])
            XCTAssertEqual(l.badFrames, [])
        }
        m.stop()
    }

    func testPairingWithACodeThenOnTheKeptPairing() throws {
        let tv = try FakeAppleTV(.init(pairing: .code("4821")))
        defer { tv.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airplay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AirPlayPairings(dir: dir)
        let id = "airplay:aabbcc001122"
        // A wrong code first: refused, nothing kept.
        XCTAssertThrowsError(try airPlayLink(tv.target(), id: id, pairings: store) { _ in "1111" })
        XCTAssertNil(store.pairing(id))
        var asked: [Bool] = []
        let link = try airPlayLink(tv.target(), id: id, pairings: store) { password in
            asked.append(password)
            return "4821"
        }
        XCTAssertEqual(asked, [false], "asked for the code once, not a password")
        XCTAssertEqual(link.how, "paired")
        XCTAssertTrue(tv.log.with { $0.pinShown })
        XCTAssertNotNil(store.pairing(id))
        XCTAssertEqual(store.paired.map(\.name), ["Living room TV"])
        let mode = try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        link.close()
        // Again: the kept pairing is verified; nobody is asked.
        let again = try airPlayLink(tv.target(), id: id, pairings: store) { _ in
            XCTFail("asked again")
            return nil
        }
        XCTAssertEqual(again.how, "paired")
        XCTAssertEqual(tv.log.with { $0.paired.count }, 1)
        // A pairing the device no longer knows: dropped, and the code asked once more.
        let other = try FakeAppleTV(.init(pairing: .code("0007")))
        defer { other.stop() }
        var askedOther = 0
        let fresh = try airPlayLink(other.target(), id: id, pairings: store) { _ in
            askedOther += 1
            return "0007"
        }
        XCTAssertEqual(askedOther, 1)
        XCTAssertEqual(fresh.how, "paired")
        again.close()
        fresh.close()
    }

    func testDeviceThatRefusesSaysHowToAllowIt() throws {
        let tv = try FakeAppleTV(.init(pairing: .refuse))
        defer { tv.stop() }
        XCTAssertThrowsError(try AirPlayLink.open(tv.target(), pairing: nil)) { e in
            guard case AirPlayFail.refused(let why)? = e as? AirPlayFail else { return XCTFail("\(e)") }
            XCTAssertTrue(why.contains("Allow AirPlay"), why)
        }
        var homeOnly = tv.target()
        homeOnly.homeOnly = true
        XCTAssertThrowsError(try AirPlayLink.open(homeOnly, pairing: nil)) { e in
            XCTAssertTrue((e as? AirPlayFail)?.errorDescription?.contains("Apple Home") == true, "\(e)")
        }
    }

    func testATVThatAsksTheTimeDuringTheSetupGetsIt() throws {
        let tv = try FakeAppleTV(.init(clockFirst: true))
        defer { tv.stop() }
        let m = try AirPlayMirror.start(try AirPlayLink.open(tv.target(), pairing: nil),
                                        options: .init(latency: "normal", audio: true))
        m.stop()
    }

    func testASpeakerThatAsksTheTimeDuringTheSetupGetsIt() throws {
        let sp = try FakeAppleTV(.init(tv: false, clockFirst: true))
        defer { sp.stop() }
        let s = try AirPlaySpeaker.start(try AirPlayLink.open(sp.target(name: "Kitchen"), pairing: nil), delayMs: 300,
                                         resample: false)
        s.stop()
    }

    func testSpeakerPlaysTheSoundAlone() throws {
        let sp = try FakeAppleTV(.init(tv: false))
        defer { sp.stop() }
        let link = try AirPlayLink.open(sp.target(name: "Kitchen"), pairing: nil)
        XCTAssertThrowsError(try AirPlayMirror.start(link, options: .init()), "a speaker takes no screen")
        let s = try AirPlaySpeaker.start(try AirPlayLink.open(sp.target(name: "Kitchen"), pairing: nil), delayMs: 300,
                                         resample: false)
        XCTAssertNil(s.picture)
        // 44.1 kHz big endian as AirPlay carries it: what the speaker opens must be exactly this.
        var sent: [UInt8] = []
        for k in 0..<60 {
            var chunk: [UInt8] = []
            for i in 0..<352 {
                let v = UInt16(bitPattern: Int16(truncatingIfNeeded: (k * 352 + i) * 37))
                chunk += AirPlayRTP.be16(v) + AirPlayRTP.be16(~v)
            }
            sent += chunk
            s.audio(Data(chunk), ptsUS: hostMicros())
            Thread.sleep(forTimeInterval: 0.008)
        }
        XCTAssertTrue(sp.wait { $0.audio.count >= 60 && !$0.resent.isEmpty })
        XCTAssertTrue(sp.wait(3) { $0.syncs.count >= 2 })
        XCTAssertEqual(Array(sp.pcm.prefix(sent.count)), sent, "every sample, the lost packet resent")
        sp.log.with { l in
            XCTAssertEqual(l.marked.count, 1, "only the first packet marked")
            XCTAssertEqual(l.syncs.first?.prefix(4), [0x90, 0xd4, 0, 7])
            XCTAssertEqual(PL.int(PL.dict(PL.array(l.setupStream?["streams"])?.first)?["ct"]), 1, "PCM")
            XCTAssertNil(l.setupVideo)
        }
        XCTAssertTrue(sp.wait { $0.timingAnswered >= 2 })
        _ = try s.setVolume(muted: true)
        XCTAssertTrue(sp.wait { $0.volumes.contains("volume: -144.000000") })
        s.stop()
        XCTAssertTrue(sp.wait { $0.teardown })
    }
}
