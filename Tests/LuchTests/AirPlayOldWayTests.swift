// Photos on an AirPlay TV of the old way (XGIMI's projectors: `_airplay._tcp` without `deviceid`, no HomeKit pairing,
// FairPlay SAP), against the fake device's old way (FakeAppleTV.swift), as luch-win's tests.rs and still.rs tests:
// the RTSP on its `_raop._tcp` port, the raw pairing and FairPlay's setup, the session keyed by `ekey`, each picture
// one IDR under the stream's AES-CTR, three times in a row with ids taking turns; an album turned; a TV that ends the
// picture at once woken and shown it again; the IDRs VideoToolbox makes for it.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import ImageIO
import LuchProto
import UniformTypeIdentifiers
import XCTest
@testable import LuchTV

final class AirPlayOldWayTests: XCTestCase {
    /// The fake's `_raop._tcp` is not left behind for other tests at 127.0.0.1.
    override func tearDown() {
        AirPlayDNS.forgetRAOP(address: "127.0.0.1")
        super.tearDown()
    }

    /// A projector heard at a new address is no longer at the old one, which another device may take.
    func testARAOPHeardAtANewAddressLeavesTheOld() {
        let txt = ["ft": "0x527FFFF7,0x1E", "et": "0,3,5"]
        AirPlayDNS.noteRAOP(address: "192.168.1.40", port: 7001, txt: txt, instance: "AABBCCDDEEFF@Projector")
        AirPlayDNS.noteRAOP(address: "192.168.1.41", port: 7001, txt: txt, instance: "AABBCCDDEEFF@Projector")
        XCTAssertNil(AirPlayDNS.raop(at: "192.168.1.40"))
        XCTAssertEqual(AirPlayDNS.raop(at: "192.168.1.41")?.port, 7001)
        AirPlayDNS.forgetRAOP(address: "192.168.1.41")
        XCTAssertNil(AirPlayDNS.raop(at: "192.168.1.41"))
    }

    /// The projector as `dns-sd` shows it (luch-win's tests): `_airplay._tcp` on the fake's web port, `_raop._tcp`
    /// with its RTSP port and `ft` (bit 27: the raw pairing).
    func projector(_ tv: FakeAppleTV) throws -> Device {
        let txt = ["model": "AppleTV3,2", "srcvers": "220.68", "features": "0x527FFFF7,0x1E", "flags": "0x4", "vv": "2"]
        AirPlayDNS.noteRAOP(address: "127.0.0.1", port: tv.raopPort,
                            txt: ["ft": tv.cfg.rawPairing ? "0x5A7FFFF7,0x1E" : "0x527FFFF7,0x1E", "et": "0,3,5",
                                  "pw": "false", "am": "AppleTV3,2"])
        return try XCTUnwrap(AirPlayDNS.device(address: "127.0.0.1", port: tv.port, txt: txt, instance: "Projector"))
    }

    func info(_ d: Device) throws -> AirPlayInfo {
        guard case .airplay(let i) = d.control else { throw TVError("not AirPlay") }
        return i
    }

    /// A PNG of one grey (`w`x`h`), as a file link.
    func grey(_ g: UInt8, _ w: Int = 64, _ h: Int = 36) throws -> URL {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let c = CGFloat(g) / 255
        ctx.setFillColor(CGColor(red: c, green: c, blue: c, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("luch-still-\(UUID().uuidString).png")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    /// The requests of the old way's setup on its RTSP port, before the first SETUP.
    func setup(_ l: FakeAppleTV.Log) -> [String] {
        Array(l.rtspRequests.prefix { !$0.hasPrefix("SETUP") })
    }

    /// The grey of an I_PCM frame (AVCC): the first run of four equal samples after the slice header.
    func greyOf(_ au: [UInt8]) -> UInt8? {
        guard au.count > 8 else { return nil }
        // A plain loop: as one chained expression the compiler gave up type-checking it in time.
        for i in 4..<(au.count - 3) {
            let v: UInt8 = au[i]
            if au[i + 1] == v, au[i + 2] == v, au[i + 3] == v { return v }
        }
        return nil
    }

    func testAnOldWayProjectorShowsAnAlbumAsStillsKeyedByFairPlay() throws {
        let tv = try FakeAppleTV(.init(oldWay: true))
        defer { tv.stop() }
        let d = try projector(tv)
        XCTAssertEqual(d.can, ["mirror", "media", "photo"])
        let files = try [60, 100, 140].map { try grey(UInt8($0)) }
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        let states = AirPlayPlayTests.States()
        let s = try AirPlayStill.showOldWay(d, info: try info(d), photos: files.map(\.absoluteString), index: 0,
                                            coder: .pcm, wake: nil, onState: states.sink)
        XCTAssertTrue(tv.wait { $0.frames.count >= 3 }, "\(tv.log.with { $0.badFrames })")
        XCTAssertEqual(states.names, ["playing"])
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNoThrow(try s.ask(.cmd(MediaCmdPayload(do: "next"))).get())
        var to = MediaCmdPayload(do: "photo_index")
        to.extra["index"] = .int(2)
        XCTAssertNoThrow(try s.ask(.cmd(to)).get())
        XCTAssertNoThrow(try s.ask(.cmd(MediaCmdPayload(do: "prev"))).get())
        to.extra["index"] = .int(7)
        XCTAssertThrowsError(try s.ask(.cmd(to)).get())
        XCTAssertThrowsError(try s.ask(.cmd(MediaCmdPayload(do: "pause"))).get())
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNoThrow(try s.ask(.stop).get())
        XCTAssertTrue(states.wait(for: "stopped"))
        XCTAssertEqual(states.all.last?.reason, "sender")
        XCTAssertTrue(tv.wait { $0.teardown })
        tv.log.with { l in
            // On its RAOP port: /info, the raw pairing, FairPlay's two steps; the RTSP never sealed (the fake checks).
            XCTAssertEqual(setup(l), ["GET /info", "POST /pair-setup", "POST /pair-verify", "POST /pair-verify",
                                      "POST /fp-setup", "POST /fp-setup"])
            XCTAssertTrue(l.rawPaired)
            XCTAssertNotNil(l.fair, "the session's SETUP carried ekey, eiv and et 32")
            XCTAssertFalse(l.requests.contains { $0.contains("pair") || $0.contains("fp-setup") },
                           "nothing of it on its AirPlay 1 web port: \(l.requests)")
            XCTAssertEqual(l.badFrames, [])
            XCTAssertEqual(l.codecPackets.count, 1, "one size, one codec packet")
            for (h, au) in l.frames {
                XCTAssertEqual(h[5], 0x10, "every still is an IDR")
                XCTAssertEqual(au[4] & 0x1f, 5, "the IDR's unit first")
                XCTAssertGreaterThan(au.count, 3600 * 384, "a whole 1280x720 picture")
            }
            // Two IDRs in a row never share an id: the picture's two take turns.
            for i in 1..<l.frames.count { XCTAssertNotEqual(l.frames[i].1, l.frames[i - 1].1, "frame \(i)") }
            // Each turn goes three times over (XGIMI's decoder shows a picture once two more have come after it).
            var runs: [(UInt8, Int)] = []
            for g in l.frames.compactMap({ greyOf($0.1) }) {
                if let last = runs.last, last.0 == g { runs[runs.count - 1].1 += 1 } else { runs.append((g, 1)) }
            }
            XCTAssertTrue(runs.allSatisfy { $0.1 >= 3 }, "\(runs)")
            // Photos 0, 1, 2, 1 (next, photo_index 2, prev); the greys as drawn (sRGB to video range), in their order.
            let g = runs.map(\.0)
            XCTAssertEqual(g.count, 4, "\(runs)")
            if g.count == 4 { XCTAssertTrue(g[0] < g[1] && g[1] < g[2] && g[3] == g[1], "\(g)") }
        }
    }

    /// A photo by the TV's own play (as the menu sends it): the TV woken through its Cast way first, the picture made
    /// by VideoToolbox.
    func testAPhotoGoesByPlayAfterTheTVIsWoken() throws {
        let tv = try FakeAppleTV(.init(oldWay: true, rawPairing: false))
        defer { tv.stop() }
        let d = try projector(tv)
        let file = try grey(200, 320, 180)
        defer { try? FileManager.default.removeItem(at: file) }
        var m = Media()
        m.url = file.absoluteString
        m.photo = true
        let woken = Locked(0)
        let states = AirPlayPlayTests.States()
        let s = try LuchTV.play(d, m, wake: { woken.withLock { $0 += 1 } }, onState: states.sink)
        XCTAssertTrue(tv.wait { $0.frames.count >= 3 }, "\(tv.log.with { $0.badFrames })")
        XCTAssertEqual(woken.withLock { $0 }, 1, "woken before the picture")
        tv.log.with { l in
            XCTAssertEqual(setup(l), ["GET /info", "POST /fp-setup", "POST /fp-setup"],
                           "no raw pairing without feature 27: the key as it is")
            XCTAssertFalse(l.rawPaired)
            XCTAssertEqual(l.badFrames, [])
            let au = l.frames[0].1
            XCTAssertEqual(au[4] & 0x1f, 5, "the IDR's unit first")
            XCTAssertLessThan(au.count, 3600 * 384 / 4, "encoded, not I_PCM")
        }
        XCTAssertNoThrow(try s.ask(.stop).get())
        XCTAssertTrue(tv.wait { $0.teardown })
    }

    /// An Android TV behind its screensaver ends any AirPlay picture within a second or two (XGIMI's, 2026-12-04):
    /// woken through its Cast way, linked to again and shown the picture once more.
    func testAPhotoTheTVEndsAtOnceIsShownAgainAfterAWake() throws {
        let tv = try FakeAppleTV(.init(oldWay: true, endsAtOnce: 1))
        defer { tv.stop() }
        let d = try projector(tv)
        let file = try grey(90)
        defer { try? FileManager.default.removeItem(at: file) }
        let woken = Locked(0)
        let states = AirPlayPlayTests.States()
        let s = try AirPlayStill.showOldWay(d, info: try info(d), photos: [file.absoluteString], index: 0, coder: .pcm,
                                            wake: { woken.withLock { $0 += 1 } }, onState: states.sink)
        XCTAssertTrue(tv.wait(10) { $0.mirrorSessions == 2 && $0.framesOf(session: 2) >= 3 },
                      "\(tv.log.with { ($0.mirrorSessions, $0.badFrames) })")
        XCTAssertEqual(woken.withLock { $0 }, 2, "before the first picture, and once it ended at once")
        XCTAssertFalse(s.ended)
        XCTAssertFalse(states.names.contains("stopped"))
        XCTAssertNoThrow(try s.ask(.stop).get())
        XCTAssertTrue(states.wait(for: "stopped"))
    }

    /// Without a way to wake it, a TV that ends the picture at once ends the session.
    func testWithoutAWayToWakeItTheEndIsTheTVs() throws {
        let tv = try FakeAppleTV(.init(oldWay: true, endsAtOnce: 1))
        defer { tv.stop() }
        let d = try projector(tv)
        let file = try grey(90)
        defer { try? FileManager.default.removeItem(at: file) }
        let states = AirPlayPlayTests.States()
        _ = try AirPlayStill.showOldWay(d, info: try info(d), photos: [file.absoluteString], index: 0, coder: .pcm,
                                        wake: nil, onState: states.sink)
        XCTAssertTrue(states.wait(for: "stopped", 10))
        XCTAssertEqual(states.all.last?.reason, "receiver")
        XCTAssertEqual(tv.log.with { $0.mirrorSessions }, 1)
    }

    /// XGIMI's `_airplay._tcp` port is AirPlay 1's web server (a bare 200 to everything): without its `_raop._tcp`
    /// announcement the old way's link says so instead of failing somewhere in FairPlay.
    func testAnOldWayPortThatAnswersAsAWebServerIsToldApart() throws {
        let tv = try FakeAppleTV(.init(oldWay: true))
        defer { tv.stop() }
        XCTAssertThrowsError(try AirPlayLink.fairPlay(tv.target())) { e in
            XCTAssertTrue(e.localizedDescription.contains("AirPlay 1's web server"), e.localizedDescription)
            XCTAssertTrue(e.localizedDescription.contains("_raop._tcp"), e.localizedDescription)
        }
    }

    /// A still as VideoToolbox makes it: SPS, PPS and an IDR slice, no other slice; its SPS says nothing is held
    /// back for reordering (an XGIMI's decoder otherwise keeps the picture); two IDRs of their own (`idr_pic_id`).
    func testAStillIsTwoIDRsOfTheirOwn() throws {
        var img = AirPlayStill.I420.filled(1280, 720, (180, 128, 128))
        for y in 0..<720 { for x in stride(from: 0, to: 1280, by: 7) where (x / 40 + y / 40) % 2 == 0 { img.data[y * 1280 + x] = 40 } }
        for coder in [AirPlayStill.Coder.videoToolbox, .pcm] {
            let pics = try coder.pictures(img)
            for au in pics {
                let types = AirPlayScreen.nalUnits(au).map { $0[$0.startIndex] & 0x1f }
                for t: UInt8 in [7, 8, 5] { XCTAssertTrue(types.contains(t), "\(coder): NAL types \(types)") }
                XCTAssertFalse(types.contains(1), "\(coder): a non-IDR slice")
                XCTAssertFalse(types.contains(6), "\(coder): SEI")
                var p = AirPlayScreen.Packer(codec: .h264, size: (1280, 720))
                let packed = try XCTUnwrap(p.pack(au))
                XCTAssertTrue(packed.idr && packed.config != nil)
            }
            let ids = try pics.map { try XCTUnwrap(AirPlayStill.idrPicID($0), "\(coder)") }
            XCTAssertNotEqual(ids[0], ids[1], "\(coder): two IDRs of their own")
            if coder == .videoToolbox {
                let sps = try XCTUnwrap(AirPlayScreen.nalUnits(pics[0]).lazy.compactMap { H264.readSPS(Array($0)) }.first)
                XCTAssertEqual(sps.restriction?.reorder, 0, "\(sps)")
                XCTAssertLessThan(pics[0].count, 1 << 20, "well under a receiver's input buffer")
            }
        }
    }

    /// `idr_pic_id` put in place: the rest of the slice unmoved, the id read back.
    func testAnIDRsIDIsPutInPlace() throws {
        let img = AirPlayStill.I420.filled(48, 32, (100, 128, 128))
        let au = AirPlayStill.pcmIDR(img, idrID: 0)
        XCTAssertEqual(AirPlayStill.idrPicID(au), 0)
        let other = AirPlayStill.otherIDRPicID(0)
        XCTAssertNotEqual(other, 0)
        let (b, was) = try XCTUnwrap(AirPlayStill.withIDRPicID(au, other))
        XCTAssertEqual(was, 0)
        XCTAssertEqual(AirPlayStill.idrPicID(b), other)
        XCTAssertEqual(b.count, au.count + 1, "a byte longer, nothing else moved")
        XCTAssertNil(AirPlayStill.withIDRPicID(au, 1), "an id whose code would shift the slice's bits")
    }
}
