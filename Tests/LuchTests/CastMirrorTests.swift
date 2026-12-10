// Cast mirroring end to end against the fake Chromecast (FakeCast.swift, FakeCastMirror.swift), as luchd's
// tv/tests.rs `cast_mirroring` does: the mirroring app launched as Chrome launches it, the OFFER answered, every frame
// received on loopback UDP, decrypted and put together with its ids, references, key flags, timestamps and the delay
// extension; Sender Reports answered, a lost packet NACKed and sent again, a PLI turned into a key frame; Opus or, for
// a TV without it, AAC in ADTS; the TV's limits kept; the end from either side.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import LuchTV

final class CastMirrorTests: XCTestCase {
    func testTheSoundOfferedIsOpusThenAACOrOneAloneWhenAsked() {
        let (o, a) = (CastOffer.opus, CastOffer.aac)
        XCTAssertEqual(CastMirror.soundOffer(audio: true, aac: true, environment: [:]), [o, a])
        XCTAssertEqual(CastMirror.soundOffer(audio: true, aac: false, environment: [:]), [o])
        XCTAssertEqual(CastMirror.soundOffer(audio: true, aac: true, environment: ["LUCH_CAST_SOUND": "aac"]), [a])
        XCTAssertEqual(CastMirror.soundOffer(audio: true, aac: false, environment: ["LUCH_CAST_SOUND": "aac"]), [o])
        XCTAssertEqual(CastMirror.soundOffer(audio: true, aac: true, environment: ["LUCH_CAST_SOUND": "opus"]), [o])
        XCTAssertEqual(CastMirror.soundOffer(audio: false, aac: true, environment: ["LUCH_CAST_SOUND": "aac"]), [])
    }

    func device(_ port: UInt16) -> Device {
        CastDNS.device(address: "127.0.0.1", port: port,
                       txt: ["id": "1c4f3a2b9d8e7f60a1b2c3d4e5f60718", "md": "Chromecast", "fn": "Living room TV", "ca": "4101"])!
    }

    let want = MirrorWant(codecs: [MirrorCodec.avc, MirrorCodec.hevc], width: 1920, height: 1080, fps: 60, kbps: 8000,
                          audio: true)

    /// Waits until `ok` holds, up to `seconds`.
    func until(_ seconds: Double = 5, _ what: String, _ ok: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            if Date() > end { return XCTFail("waited for \(what)") }
            usleep(5000)
        }
    }

    /// A made-up access unit: `n` bytes counting from `seed`.
    func unit(_ n: Int, _ seed: Int) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: $0 + seed) }) }

    func testAChromecastShowsTheScreenFrameByFrame() throws {
        let fake = try FakeCast(dur: 1)
        fake.with { $0.mirrorLimits = ["video": ["maxDimensions": ["width": 1280, "height": 720], "maxBitRate": 5_000_000]] }
        var steps: [MirrorStep] = []
        let link = try CastMirror.start(device(fake.port), want: want, delayMs: 100) { steps.append($0) }
        defer { link.stop() }
        XCTAssertEqual(steps, [.launching, .offering])
        fake.with { tv in
            XCTAssertEqual(tv.appID, CastMirror.mirroringApp)
            XCTAssertEqual(tv.launchExtra["supportedAppTypes"] as? [String], ["WEB"])
        }
        // H.264 first of what it takes; the picture fitted to its limits, the rate capped.
        XCTAssertEqual(link.picture, MirrorPicture(codec: MirrorCodec.avc, width: 1280, height: 720, fps: 60, kbps: 5000))
        XCTAssertEqual(link.sound, .opus(frameMs: 5))
        let mirror = try XCTUnwrap(fake.with { $0.mirror })

        var keyframes = 0
        link.onKeyframe = { keyframes += 1 }
        let t0 = hostMicros()
        var sent: [Data] = []
        for i in 0..<30 {
            let au = unit(i == 0 ? 9000 : 700 + i, i)
            sent.append(au)
            link.video(au, key: i == 0 || i == 20, ptsUS: t0 + UInt64(i) * 16_667)
            usleep(2000)
        }
        for i in 0..<20 { link.audio(unit(160, 100 + i), ptsUS: t0 + UInt64(i) * 5000) }
        until(5, "every frame") { mirror.frames(video: true).count == 30 && mirror.frames(video: false).count == 20 }

        let frames = mirror.frames(video: true)
        XCTAssertEqual(frames.map(\.id), Array(0..<30))
        XCTAssertEqual(frames.map { Data($0.data) }, sent, "decrypted with the stream's key and mask")
        XCTAssertEqual(frames.filter(\.key).map(\.id), [0, 20])
        XCTAssertEqual(frames[5].referenced, 4)
        XCTAssertEqual(frames[20].referenced, 20, "a key frame names itself")
        XCTAssertTrue(frames.allSatisfy { $0.payloadType == 96 })
        // A picture's time is rounded from the start, so a frame 16 667 µs on is 1500 ticks of 90 kHz, or 1501.
        XCTAssertTrue((1500...1501).contains(frames[1].rtpTimestamp &- frames[0].rtpTimestamp))
        let sound = mirror.frames(video: false)
        XCTAssertTrue(sound.allSatisfy { $0.key && $0.payloadType == 127 })
        XCTAssertEqual(sound[1].rtpTimestamp &- sound[0].rtpTimestamp, 240)
        XCTAssertEqual(Data(sound[3].data), unit(160, 103))
        XCTAssertGreaterThan(mirror.senderReports, 0)

        // Its feedback is read: the round trip from the reports, and a PLI asks for a key frame.
        until(3, "a round trip") { link.stats()["rtt_ms"] != nil }
        XCTAssertEqual(link.stats()["way"] as? String, "cast-stream")
        until(2, "everything acknowledged") { (link.stats()["video"] as? [String: Any])?["in_flight"] as? Int == 0 }
        usleep(600_000) // past the last key frame's time in flight
        mirror.pictureLoss()
        until(2, "a key frame asked for") { keyframes == 1 }

        // A new playout delay goes with the next frame.
        link.setDelay(60)
        link.video(unit(500, 7), key: true, ptsUS: t0 + 31 * 16_667)
        until(2, "the frame with the delay") { mirror.frames(video: true).count == 31 }
        XCTAssertEqual(mirror.frames(video: true).last?.newDelayMs, 60)
        XCTAssertEqual(link.delayMs, 60)

        // Stopped from here: the TV's app is closed.
        link.stop()
        until(3, "the app closed") { fake.with { $0.app == nil } }
        XCTAssertTrue(fake.with { $0.log.contains("receiver STOP") })
    }

    func testALostPacketIsNackedAndSentAgain() throws {
        let fake = try FakeCast(dur: 1)
        let link = try CastMirror.start(device(fake.port), want: want, delayMs: 400)
        defer { link.stop() }
        let mirror = try XCTUnwrap(fake.with { $0.mirror })
        let ssrc = try XCTUnwrap(mirror.ssrc(video: true))
        mirror.lose = (ssrc, 1, 1)
        let t0 = hostMicros()
        link.video(unit(4000, 0), key: true, ptsUS: t0)
        link.video(unit(4000, 1), key: false, ptsUS: t0 + 16_667)
        link.video(unit(300, 2), key: false, ptsUS: t0 + 33_333)
        until(5, "the lost packet sent again and the frame whole") { mirror.frames(video: true).count == 3 }
        XCTAssertEqual(mirror.lost, 1)
        XCTAssertEqual(mirror.resent, 1)
        XCTAssertEqual(Data(mirror.frames(video: true)[1].data), unit(4000, 1))
        XCTAssertGreaterThanOrEqual((link.stats()["retransmits"] as? Int) ?? 0, 1)
    }

    func testATVWithoutOpusGetsAACIn1024SampleFrames() throws {
        let fake = try FakeCast(dur: 1)
        fake.with { $0.mirrorTakes = ["h264", "aac"] }
        let link = try CastMirror.start(device(fake.port), want: want, delayMs: 100)
        defer { link.stop() }
        XCTAssertEqual(link.sound, .pcm(frameMs: 5), "it takes PCM and encodes AAC itself")
        let mirror = try XCTUnwrap(fake.with { $0.mirror })
        let t0 = hostMicros()
        // In real time, as capture gives it: all at once, half a second is more than the 100 ms the sender keeps in
        // flight, and what the fake TV has not acknowledged yet is dropped.
        for k in 0..<100 {
            link.audio(Data(count: 240 * 4), ptsUS: t0 + UInt64(k) * 5000)
            usleep(5000)
        }
        until(5, "AAC frames") { mirror.frames(video: false).count >= 20 }
        let aac = mirror.frames(video: false)
        XCTAssertTrue(aac.allSatisfy { Array($0.data.prefix(2)) == [0xff, 0xf1] }, "each an ADTS frame")
        XCTAssertEqual(aac[1].rtpTimestamp &- aac[0].rtpTimestamp, 1024)
    }

    func testSoundOnlyLaunchesTheAudioReceiver() throws {
        let fake = try FakeCast(dur: 1)
        let link = try CastMirror.start(device(fake.port), want: MirrorWant(codecs: [], width: 0, height: 0, fps: 0, kbps: 0, audio: true))
        defer { link.stop() }
        XCTAssertEqual(fake.with { $0.appID }, CastMirror.audioApp)
        XCTAssertNil(link.picture)
        XCTAssertEqual(link.sound, .opus(frameMs: 5))
    }

    func testATVThatTakesNoneOfThePicturesSaysSoAndIsLeftAlone() throws {
        let fake = try FakeCast(dur: 1)
        fake.with { $0.mirrorTakes = ["vp8"] }
        XCTAssertThrowsError(try CastMirror.start(device(fake.port), want: want)) { e in
            XCTAssertEqual((e as? TVError)?.message, "the TV refused the stream: no supported streams")
        }
        until(3, "the app closed") { fake.with { $0.app == nil } }
        fake.with { $0.mirrorTakes = ["opus"] }
        XCTAssertThrowsError(try CastMirror.start(device(fake.port), want: want)) { e in
            XCTAssertEqual((e as? TVError)?.message, "the TV took none of the pictures offered (video/avc, video/hevc)")
        }
    }

    func testTheEndOnTheTVIsTold() throws {
        for (end, why) in [("home", "receiver"), ("takeover", "replaced")] {
            let fake = try FakeCast(dur: 1)
            let link = try CastMirror.start(device(fake.port), want: want)
            let told = Box<String?>(nil)
            link.onEnd = { told.value = $0 }
            end == "home" ? fake.pressHome() : fake.takeOver()
            until(3, "the end told") { told.value != nil }
            XCTAssertEqual(told.value, why)
            link.stop() // a no-op now
            XCTAssertEqual(told.value, why)
        }
    }

    func testTheMirroringOrderAndAPickedWay() {
        let groups = group([
            Entry(kind: .cast, id: "cast:a", name: "Living room TV", model: "", address: "192.168.1.20", port: 8009),
            Entry(kind: .dlna, id: "dlna:a", name: "Living room TV", model: "", address: "192.168.1.20", port: 1400),
            Entry(kind: .miracast, id: "miracast:a", name: "Living room TV", model: "", address: "192.168.1.20", port: 7250),
            Entry(kind: .airplay, id: "airplay:a", name: "Bedroom TV", model: "", address: "192.168.1.21", port: 7000),
            Entry(kind: .dlna, id: "dlna:b", name: "Kitchen TV", model: "", address: "192.168.1.22", port: 1400),
        ])
        XCTAssertEqual(pickMirror(groups, id: "cast:a", forced: nil)?.kind, .cast)
        XCTAssertEqual(pickMirror(groups, id: "cast:a", forced: .miracast)?.kind, .miracast)
        XCTAssertNil(pickMirror(groups, id: "cast:a", forced: .dlna), "DLNA never mirrors")
        XCTAssertEqual(pickMirror(groups, id: "airplay:a", forced: nil)?.kind, .airplay)
        XCTAssertNil(pickMirror(groups, id: "dlna:b", forced: nil))
        // For media the row stays Cast's; DLNA before the ways that show the screen only.
        XCTAssertEqual(groups.first { $0[0].id == "cast:a" }?.map(\.kind), [.cast, .dlna, .miracast])
        XCTAssertEqual(TVKind.of("miracast:x"), .miracast)
        XCTAssertEqual(TVKind.of("airplay:x"), .airplay)
        XCTAssertEqual(TVKind(way: "mice"), .miracast)
        XCTAssertEqual(TVKind.miracast.way, "mice")
        XCTAssertTrue(TVKind.cast.can.contains("mirror"))
    }

    /// XGIMI's projectors announce `_airplay._tcp` without a `deviceid` (luch-win c698674): the device goes by its
    /// address, joins the TV's other ways there, and links go to Cast or DLNA first when the TV has them.
    func testAnAirPlayAnnouncementWithoutDeviceIDGoesByItsAddress() throws {
        let txt = ["model": "AppleTV3,2", "srcvers": "220.68", "features": "0x527FFFF7,0x1E", "flags": "0x4", "vv": "2"]
        let d = try XCTUnwrap(AirPlayDNS.device(address: "192.0.2.82", port: 7000, txt: txt, instance: "Projector"),
                              "an _airplay._tcp announcement without deviceid is still a device")
        XCTAssertEqual(d.id, "airplay:at-192.0.2.82")
        XCTAssertEqual(TVKind.of(d.id), .airplay)
        guard case .airplay(let info) = d.control else { return XCTFail("not an AirPlay control") }
        XCTAssertEqual(info.deviceID, "")
        XCTAssertTrue(info.fairPlayOnly)
        XCTAssertEqual(d.can, ["mirror", "media", "photo"], "photos as stills, keyed by FairPlay")
        let ap = Entry(d)
        let cast = Entry(kind: .cast, id: "cast:p", name: "Projector", model: "", address: "192.0.2.82", port: 8009)
        let dlna = Entry(kind: .dlna, id: "dlna:p", name: "Projector", model: "", address: "192.0.2.82", port: 1400)
        let mice = Entry(kind: .miracast, id: "miracast:p", name: "Projector", model: "", address: "192.0.2.82",
                         port: 7250)
        XCTAssertEqual(group([ap, cast, dlna]).map { $0.map(\.kind) }, [[.cast, .dlna, .airplay]])
        XCTAssertEqual(pickMedia(group([ap, cast, dlna]), id: d.id, forced: nil)?.kind, .cast)
        XCTAssertEqual(pickMedia(group([ap, dlna]), id: d.id, forced: nil)?.kind, .dlna, "the old way after DLNA")
        // Miracast shows the screen only: a link goes to the AirPlay way past it.
        XCTAssertEqual(pickMedia(group([ap, mice]), id: d.id, forced: nil)?.kind, .airplay)
        XCTAssertEqual(pickMedia(group([ap, cast]), id: "cast:p", forced: .airplay)?.kind, .airplay)
        XCTAssertNil(pickMedia(group([ap, mice]), id: d.id, forced: .miracast))
    }

    func testAirPlayScreensAndSpeakersAreRows() {
        let tv = AirPlayDNS.device(address: "192.168.1.21", port: 7000,
                                   txt: ["deviceid": "A2:8C:C9:00:40:60", "features": "0x4A7FDFD5,0x3C155FDE", "model": "AppleTV14,1"],
                                   instance: "Bedroom TV")
        XCTAssertEqual(tv?.id, "airplay:a28cc9004060")
        XCTAssertEqual(tv?.kind, .airplay)
        guard case .airplay(let info)? = tv?.control else { return XCTFail("not an AirPlay control") }
        XCTAssertEqual(info.deviceID, "A2:8C:C9:00:40:60")
        XCTAssertTrue(info.mirrors)
        XCTAssertEqual(tv?.can, ["mirror", "media", "photo", "audio", "volume"])
        XCTAssertEqual(tv?.name, "Bedroom TV")
        // A HomePod announces the screen bit; its model says it has none: sound only.
        let pod = AirPlayDNS.device(address: "192.168.1.30", port: 7000,
                                    txt: ["deviceid": "AA:BB:CC:DD:EE:FF", "features": "0x4A7FDFD5,0x3C155FDE", "model": "AudioAccessory5,1"],
                                    instance: "Kitchen")
        XCTAssertEqual(pod?.can, ["audio", "volume"])
        XCTAssertNil(pickMirror([[Entry(pod!)]], id: pod!.id, forced: nil), "a speaker never mirrors")
        // A speaker that pairs only the old way (AirPlay 1, no HomeKit pairing): nothing Luch sends it.
        XCTAssertNil(AirPlayDNS.device(address: "192.168.1.31", port: 7000,
                                       txt: ["deviceid": "AA:BB:CC:DD:EE:00", "features": "0x400", "model": "Speaker1,1"],
                                       instance: "Speaker"), "no screen bit, no HomeKit pairing")
        // A screen that pairs only the old way: mirrored by macOS, with the reason.
        let old = AirPlayDNS.device(address: "192.168.1.32", port: 7000,
                                    txt: ["deviceid": "AA:BB:CC:DD:EE:01", "features": "0x5A7FFFF7", "model": "AppleTV3,2"],
                                    instance: "Old TV")
        guard case .airplay(let oldInfo)? = old?.control else { return XCTFail("not an AirPlay control") }
        XCTAssertTrue(oldInfo.fairPlayOnly)
        XCTAssertEqual(AirPlayDNS.noScreen(oldInfo), AirPlayDNS.fairPlayWords)
        // Its videos and links go by AirPlay 1's `/play`, unpaired (its `features` have bits 0 and 14); its photos as
        // stills mirrored the old way, keyed by FairPlay.
        XCTAssertEqual(old?.can, ["mirror", "media", "photo"])
        // Without FairPlay's bit or AirPlay 1's video bit, still only mirrored by macOS.
        let older = AirPlayDNS.device(address: "192.168.1.33", port: 7000,
                                      txt: ["deviceid": "AA:BB:CC:DD:EE:02", "features": "0x5A7FBFF6", "model": "AppleTV3,2"],
                                      instance: "Older TV")
        XCTAssertEqual(older?.can, ["mirror"])
        XCTAssertEqual(AirPlayDNS.features("0x4A7FCFD5,0x38174FDE"), 0x38174FDE_4A7FCFD5)
        XCTAssertEqual(AirPlayDNS.features("0x80"), 0x80)
    }
}
