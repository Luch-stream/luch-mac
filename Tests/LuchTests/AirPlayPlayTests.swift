// Videos and photos by link on an AirPlay TV, against the fake device (FakeAppleTV.swift), as luchd's play.rs and
// still.rs tests: the play queue's commands and the states the TV tells back, a JPEG by `/photo`, and a photo on a TV
// without `/photo` shown as a still picture of I_PCM macroblocks.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import ImageIO
import LuchProto
import UniformTypeIdentifiers
import XCTest
@testable import LuchTV

final class AirPlayPlayTests: XCTestCase {
    func device(_ tv: FakeAppleTV) -> Device {
        var info = AirPlayInfo(deviceID: "AA:BB:CC:00:11:22", features: tv.features, model: "AppleTV14,1")
        info.flags = 0
        return Device(id: "airplay:aabbcc001122", kind: .airplay, name: "Living room TV", model: "AppleTV14,1",
                      address: "127.0.0.1", port: tv.port, control: .airplay(info))
    }

    /// The states a session told, in order.
    final class States: @unchecked Sendable {
        let lock = NSLock()
        var all: [MediaStatePayload] = []
        var sink: StateSink {
            { [self] _, m in
                if case .mediaState(let s) = m { lock.withLock { all.append(s) } }
            }
        }
        var names: [String] { lock.withLock { all.compactMap(\.state) } }

        func wait(for state: String, _ seconds: Double = 5) -> Bool {
            let until = Date().addingTimeInterval(seconds)
            while Date() < until {
                if names.contains(state) { return true }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return false
        }
    }

    func link(_ tv: FakeAppleTV) throws -> AirPlayLink { try AirPlayLink.open(tv.target(), pairing: nil) }

    func testPlayQueueTakesTheLinkAndTellsTheTVsStates() throws {
        let tv = try FakeAppleTV()
        defer { tv.stop() }
        let states = States()
        var m = Media()
        m.url = "http://192.0.2.10:8080/film.mp4"
        m.mime = "video/mp4"
        m.title = "Film"
        m.start = 12
        let s = try AirPlayPlay.play(device(tv), m, link: link(tv), onState: states.sink)
        XCTAssertTrue(states.wait(for: "playing"), "\(states.names)")
        XCTAssertEqual(states.names.first, "loading")
        tv.log.with { l in
            XCTAssertEqual(l.commands.compactMap { PL.string($0["type"]) }.prefix(3),
                           ["insertPlayQueueItem", "setProperty", "setRate"])
            let item = PL.dict(l.commands.first?["item"])
            XCTAssertEqual(PL.string(item?["Content-Location"]), m.url)
            XCTAssertEqual(PL.string(item?["mediaType"]), "file")
            XCTAssertEqual(AirPlayPlay.seconds(item?["Start-Position"]), 12)
            XCTAssertEqual(PL.string(item?["title"]), "Film")
            XCTAssertEqual(PL.string(PL.dict(PL.array(l.setupStream?["streams"])?.first)?["channelID"]), nil,
                           "the remote-control SETUP is no sound stream")
            XCTAssertTrue(l.requests.contains("RECORD *") || l.requests.contains { $0.hasPrefix("RECORD") })
        }
        XCTAssertNoThrow(try s.ask(.cmd(MediaCmdPayload(do: "seek", pos: 30))).get())
        XCTAssertNoThrow(try s.ask(.cmd(MediaCmdPayload(do: "pause"))).get())
        XCTAssertTrue(states.wait(for: "paused"))
        XCTAssertNoThrow(try s.ask(.cmd(MediaCmdPayload(do: "state"))).get())
        XCTAssertThrowsError(try s.ask(.cmd(MediaCmdPayload(do: "sub", id: "s1"))).get())
        tv.log.with { l in
            let seek = l.commands.first { PL.string($0["type"]) == "seek" }
            XCTAssertEqual(AirPlayPlay.seconds(seek?["time"]), 30)
            XCTAssertTrue(l.commands.contains { PL.string($0["type"]) == "playbackInfo" })
        }
        XCTAssertNoThrow(try s.ask(.stop).get())
        XCTAssertTrue(states.wait(for: "stopped"))
        XCTAssertEqual(states.all.last?.reason, "sender")
        XCTAssertTrue(tv.wait { $0.teardown && $0.commands.contains { PL.string($0["type"]) == "stop" } })
    }

    /// An XGIMI's AirPlay (the old way, keyed by FairPlay; `_airplay._tcp` without `deviceid`) plays a video by AirPlay
    /// 1's `/play` on its `_airplay._tcp` port, with no pairing; its `/playback-info` says nothing (`readyToPlay` 0
    /// throughout, 2026-12-06), so what it plays is told from what it was asked, and it plays until stopped (luch-win
    /// 4697b0f).
    func testAnOldWayTVPlaysAVideoByPlayOnItsAirPlayPort() throws {
        let tv = try FakeAppleTV(.init(oldWay: true))
        defer { tv.stop() }
        let txt = ["model": "AppleTV3,2", "srcvers": "220.68", "features": "0x527FFFF7,0x1E", "flags": "0x4", "vv": "2"]
        let d = try XCTUnwrap(AirPlayDNS.device(address: "127.0.0.1", port: tv.port, txt: txt, instance: "Projector"))
        XCTAssertTrue(d.can.contains("media"), "\(d.can)")
        var photo = Media()
        photo.url = "http://192.0.2.10:8080/a.jpg"
        photo.photo = true
        XCTAssertThrowsError(try LuchTV.play(d, photo)) { e in
            XCTAssertEqual((e as? TVError)?.message,
                           "Projector plays videos and links from here, not photos (those would need FairPlay)")
        }
        var m = Media()
        m.url = "http://192.0.2.10:8080/Film.mp4"
        m.mime = "video/mp4"
        let states = States()
        let s = try LuchTV.play(d, m, onState: states.sink)
        XCTAssertTrue(states.wait(for: "playing"), "\(states.names)")
        tv.log.with { l in
            XCTAssertTrue(l.requests.contains("POST /play"), "\(l.requests)")
            XCTAssertFalse(l.requests.contains { $0.contains("pair") || $0.contains("fp-setup") || $0 == "GET /info" },
                           "\(l.requests)")
            XCTAssertEqual(PL.string(l.plays.first?["Content-Location"]), m.url)
        }
        XCTAssertNoThrow(try s.ask(.cmd(MediaCmdPayload(do: "pause"))).get())
        XCTAssertTrue(states.wait(for: "paused"), "\(states.names)")
        XCTAssertNoThrow(try s.ask(.cmd(MediaCmdPayload(do: "seek", pos: 20))).get())
        XCTAssertEqual(s.state.pos ?? 0, 20, accuracy: 0.5)
        XCTAssertEqual(s.state.state, "paused")
        XCTAssertNoThrow(try s.ask(.cmd(MediaCmdPayload(do: "play"))).get())
        XCTAssertEqual(s.state.state, "playing")
        let resumed = Date()
        // Its silence is not taken for an end: more than six polls of nothing (2 s apart) end other TVs' videos.
        Thread.sleep(forTimeInterval: 13)
        XCTAssertFalse(s.ended)
        XCTAssertEqual(s.state.state, "playing")
        // The position goes on from the seek, told from the clock between polls (a loaded CI machine polls late).
        let pos = s.state.pos ?? 0
        XCTAssertGreaterThan(pos, 22)
        XCTAssertLessThanOrEqual(pos, 20 + Date().timeIntervalSince(resumed) + 0.5)
        XCTAssertNoThrow(try s.ask(.stop).get())
        XCTAssertTrue(states.wait(for: "stopped"))
        XCTAssertEqual(states.all.last?.reason, "sender")
        tv.log.with { l in
            for r in ["POST /rate?value=0.000000", "POST /scrub?position=20.000000", "POST /rate?value=1.000000",
                      "POST /stop"] {
                XCTAssertTrue(l.requests.contains(r), "\(r): \(l.requests)")
            }
        }
    }

    func testHLSGoesAsStreaming() {
        var m = Media()
        m.url = "https://192.0.2.10/live/index.m3u8?token=1"
        XCTAssertEqual(AirPlayPlay.queueItem("U", m)["mediaType"] as? String, "streaming")
        XCTAssertNil(AirPlayPlay.queueItem("U", m)["Start-Position"], "a live stream starts where it is")
        m.url = "https://192.0.2.10/a.mp4"
        XCTAssertEqual(AirPlayPlay.queueItem("U", m)["mediaType"] as? String, "file")
        XCTAssertEqual(AirPlayPlay.Player.colons("airplay:a28cc9004060"), "A2:8C:C9:00:40:60")
    }

    /// A small picture written to a file: `jpeg` or PNG, `w`x`h`, red on the left half, blue on the right.
    func picture(jpeg: Bool, _ w: Int = 64, _ h: Int = 32) throws -> URL {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("still-\(UUID().uuidString)."
            + (jpeg ? "jpg" : "png"))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, (jpeg ? UTType.jpeg : UTType.png).identifier as CFString,
                                                   1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    func testJPEGGoesByPhoto() throws {
        let tv = try FakeAppleTV()
        defer { tv.stop() }
        let file = try picture(jpeg: true)
        defer { try? FileManager.default.removeItem(at: file) }
        var m = Media()
        m.url = file.absoluteString
        m.photo = true
        let states = States()
        let s = try AirPlayPlay.play(device(tv), m, link: link(tv), onState: states.sink)
        XCTAssertEqual(states.names, ["playing"])
        XCTAssertEqual(tv.log.with { $0.photos.first?.prefix(2) }, [0xff, 0xd8])
        XCTAssertNil(tv.log.with { $0.setupVideo }, "no mirroring for a JPEG the TV shows itself")
        XCTAssertNoThrow(try s.ask(.stop).get())
    }

    func testPhotoOnATVWithoutPhotoIsShownAsAStill() throws {
        let tv = try FakeAppleTV(.init(photo: false))
        defer { tv.stop() }
        let file = try picture(jpeg: false)
        defer { try? FileManager.default.removeItem(at: file) }
        var m = Media()
        m.url = file.absoluteString
        m.photo = true
        let states = States()
        let s = try AirPlayPlay.play(device(tv), m, link: link(tv), onState: states.sink)
        XCTAssertTrue(tv.wait { $0.frames.count >= 1 && $0.codecPackets.count == 1 })
        tv.log.with { l in
            XCTAssertEqual(l.badFrames, [])
            XCTAssertEqual(l.photos.count, 0)
            XCTAssertEqual(Array(l.codecPackets[0].1.prefix(4)), [1, 66, 0xc0, 42], "Constrained Baseline 4.2")
            let au = l.frames[0].1
            XCTAssertEqual(au[4] & 0x1f, 5, "one IDR slice")
            // 1280x720 is 3600 macroblocks of 384 samples each.
            XCTAssertGreaterThan(au.count, 3600 * 384)
        }
        XCTAssertEqual(states.names, ["playing"])
        XCTAssertThrowsError(try s.ask(.cmd(MediaCmdPayload(do: "pause"))).get())
        XCTAssertNoThrow(try s.ask(.stop).get())
        XCTAssertTrue(tv.wait { $0.teardown })
    }

    func testIPCMPictureCarriesEverySample() throws {
        // 40x24: three macroblocks across, two down, cropped to the picture.
        var img = AirPlayStill.I420.filled(40, 24, (16, 128, 128))
        for i in 0..<(40 * 24) { img.data[i] = UInt8(i % 200 + 20) }
        let au = AirPlayStill.pcmIDR(img, idrID: 1)
        let units = AirPlayScreen.nalUnits(au)
        XCTAssertEqual(units.map { $0.first! }, [0x67, 0x68, 0x65])
        XCTAssertEqual(Array(units[0].dropFirst().prefix(3)), [66, 0xc0, 42])
        let slice = Array(units[2])
        XCTAssertFalse((0..<(slice.count - 2)).contains { slice[$0] == 0 && slice[$0 + 1] == 0 && slice[$0 + 2] <= 2 },
                       "no 00 00 0x left unescaped")
        XCTAssertTrue((6 * 384..<(6 * 384 + 200)).contains(slice.count), "\(slice.count)")
        // The first macroblock's luma follows its header: row 0 of the picture, then row 1.
        let row0 = Array(img.data[0..<16])
        let at = try XCTUnwrap((0...(slice.count - 16)).first { Array(slice[$0..<($0 + 16)]) == row0 })
        XCTAssertEqual(Array(slice[(at + 16)..<(at + 32)]), Array(img.data[40..<56]))
        XCTAssertNotEqual(AirPlayStill.pcmIDR(img, idrID: 0), au)
        XCTAssertEqual(AirPlayStill.pcmIDR(img, idrID: 0).count, au.count)
        var packer = AirPlayScreen.Packer(codec: .h264, size: (40, 24))
        let p = try XCTUnwrap(packer.pack(au))
        XCTAssertTrue(p.idr && p.config != nil)
        if let path = ProcessInfo.processInfo.environment["LUCH_DUMP_STILL"] {
            // For a check by a real decoder: ffmpeg -i <path> -f rawvideo -pix_fmt yuv420p out.yuv
            try Data(au).write(to: URL(fileURLWithPath: path))
            try Data(img.data).write(to: URL(fileURLWithPath: path + ".yuv"))
        }
    }

    func testPicturesAreFittedWithBars() throws {
        let file = try picture(jpeg: false, 64, 32)
        defer { try? FileManager.default.removeItem(at: file) }
        let img = try AirPlayStill.decode(Array(try Data(contentsOf: file)), into: 64, 64)
        XCTAssertEqual(img.data.count, 64 * 64 * 3 / 2)
        XCTAssertEqual(img.at(0, 32, 2), 16, "a black bar above")
        XCTAssertEqual(Int(img.at(0, 8, 32)), 82, accuracy: 3, "red's luma on the left")
        XCTAssertEqual(Int(img.at(0, 56, 32)), 41, accuracy: 3, "blue's on the right")
        XCTAssertEqual(Int(img.at(2, 4, 16)), 240, accuracy: 3, "red's V")
    }
}
