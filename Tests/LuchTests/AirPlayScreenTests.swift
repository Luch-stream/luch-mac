// What AirPlay mirroring puts on the wire, against the vectors luchd's screen.rs tests carry (tvpipe's sender spec,
// Apache-2.0): the picture key, sealed frames, the codec packet and heartbeat, sound packets and syncs, resends, a
// verbatim ALAC frame, the Annex-B packer for H.264 and HEVC, the canvas, latency profiles, sound formats and the volume
// at the start.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchTV

final class AirPlayScreenTests: XCTestCase {
    let secret = apHex("404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f")

    func le64(_ s: String) -> UInt64 { apHex(s).reversed().reduce(0) { $0 << 8 | UInt64($1) } }

    func testPictureKeyComesFromThePairingAndTheStreamID() {
        XCTAssertEqual(AirPlayScreen.pictureKey(secret, streamID: 1_794_957_874_731_085_000),
                       apHex("5d664458f05910f73b85ca0e447b5de96ca5421dd54bbcdfe58f0b17c3aafd8b"))
        XCTAssertEqual(AirPlayScreen.pictureKey(secret, streamID: 42),
                       apHex("743263973dd44a72ccba2b532f56f7c57d3eaa6213a02c1c6e2fb1894d161b93"))
        // The events connection: the device writes what the sender reads.
        XCTAssertEqual(HAP.derive(salt: "Events-Salt", info: "Events-Write-Encryption-Key", secret),
                       apHex("606e587efbcc23dd0b3bae773101dda7ecd5169f9de1b846259ee01997496c6f"))
        XCTAssertEqual(HAP.derive(salt: "Events-Salt", info: "Events-Read-Encryption-Key", secret),
                       apHex("d58f120c19a87e3897cc1bf7e34a3a8e39f0a032a3057317c4ebefc2c69ffae6"))
    }

    func testFramesAreSealedWithTheirHeaderAsAAD() throws {
        let key = apHex("5d664458f05910f73b85ca0e447b5de96ca5421dd54bbcdfe58f0b17c3aafd8b")
        var seal = AirPlayScreen.FrameSeal(key: key)
        let t0 = le64("382addc92b561200")
        let plain = apHex("000000086588840033fffef6")
        let f0 = seal.frame(idr: true, time: t0, plain)
        let vectorHeader = apHex("""
            1c00000000100000382addc92b56120000000000000000000000000000000000
            00000000000000000a0000feffccbbaa00000000000000000000000000000000
            """) + [UInt8](repeating: 0, count: 64)
        // The vector's header carries a PTP timeline at 40; with NTP timing it is 0.
        var ours = vectorHeader
        ours.replaceSubrange(40..<48, with: [UInt8](repeating: 0, count: 8))
        XCTAssertEqual(Array(f0[0..<128]), ours)
        XCTAssertEqual(HAP.seal(key, HAP.le(0), aad: vectorHeader, plain),
                       apHex("d29472ada8bc096f4f49463fbc6b76a32b1f7d3cdede0bdf694ff898"))
        let h1 = apHex("""
            1900000000000000c0b265d22b56120000000000000000000000000000000000
            00000000000000000a0000feffccbbaa00000000000000000000000000000000
            """) + [UInt8](repeating: 0, count: 64)
        XCTAssertEqual(HAP.seal(key, HAP.le(1), aad: h1, apHex("00000005419a3b118f")),
                       apHex("5a8f3c428e5be4fd0ea71e8d7fe32d2dd8cc63e9d4a318d5fe"))
        XCTAssertEqual(try HAP.open(key, HAP.le(0), aad: Array(f0[0..<128]), Array(f0[128...])), plain)
        let f1 = seal.frame(idr: false, time: t0 + 1, [0x78])
        XCTAssertNoThrow(try HAP.open(key, HAP.le(1), aad: Array(f1[0..<128]), Array(f1[128...])))
    }

    func testCodecPacketAndHeartbeat() {
        let sps = apHex("67640028acb200f0044fcb8088000003000800000301e478c19240")
        let pps = apHex("68ebc3cb22c0")
        let rec = AirPlayScreen.avcc(sps: sps, pps: pps)
        XCTAssertEqual(rec, apHex("""
            01640028ffe1001b67640028acb200f0044fcb8088000003000800000301e478
            c1924001000668ebc3cb22c002000000
            """))
        let t = le64("382addc92b561200")
        XCTAssertEqual(AirPlayScreen.codecHeader(payload: rec.count, time: t, size: (1920, 1080), codec: .h264), apHex("""
            3000000001001601382addc92b5612000000f044000087440000000000000000
            00000000000000000000f0440000874400000000000000000000f04400008744
            """) + [UInt8](repeating: 0, count: 64))
        XCTAssertEqual(AirPlayScreen.heartbeat(), apHex("0000000002001e00") + [UInt8](repeating: 0, count: 120))
        XCTAssertEqual(AirPlayScreen.frameHeader(sealedLength: 5, idr: false, time: t),
                       apHex("0500000000000000382addc92b561200") + [UInt8](repeating: 0, count: 112))
    }

    func testSoundPacketsSyncsAndResends() {
        let key = apHex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f")
        XCTAssertEqual(AirPlayScreen.audioPacket(seq: 1, time: 352, apHex("202122232425262728292a2b2c2d2e2f3031323334"),
                                                 key: key, n: 0), apHex("""
            8060000100000160000000000a7d388e1a7fc8ece5180fd488f0830546f9588a
            f74f0e190c3cd5f7c5b6ea8db153f4aee30000000000000000
            """))
        XCTAssertEqual(AirPlayScreen.audioPacket(seq: 2, time: 704, apHex("50515253545556"), key: key, n: 1), apHex("""
            80600002000002c000000000b340265e2a2a71e35541bd762b58d5f44730fb09
            964de10100000000000000
            """))
        let l = AirPlayScreen.Latency.pick("normal", wireless: false, lg: false, audio: true).audioSamples
        XCTAssertEqual(l, 3748)
        XCTAssertEqual(AirPlayRTP.sync(first: true, play: 352 &- l, ntp: 0x83bc_d4ab_72b0_20c4, head: 352, flags: 4),
                       apHex("90d40004fffff2bc83bcd4ab72b020c400000160"))
        let kept = apHex("8060000100000160000000002b5e19a9ddc6ba09cf19a4b7a323f6db912e54010000000000000000")
        XCTAssertEqual(AirPlayRTP.resendAnswers(apHex("80d5000700010002")) { $0 == 1 ? kept : nil }, [
            apHex("80d60007") + kept,
            apHex("80d6000700020000"),
        ])
    }

    func testVerbatimALACFrame() {
        var pcm: [UInt8] = []
        for i in 0..<352 {
            pcm += AirPlayRTP.be16(UInt16(bitPattern: Int16(64 * i - 11264)))
            pcm += AirPlayRTP.be16(UInt16(bitPattern: Int16(-3 * i)))
        }
        let f = AirPlayRTP.alacVerbatim(pcm)
        XCTAssertEqual(f.count, 1416)
        // The whole frame, as ffmpeg's ALAC decoder took it in tvpipe's check.
        XCTAssertEqual(f, apHex(Self.alacFrame))
    }

    func testAnnexBUnitsBecomeLengthPrefixedAndParameterSetsACodecPacket() {
        let sps: [UInt8] = [0x67, 0x64, 0x00, 0x28, 0xac]
        let pps: [UInt8] = [0x68, 0xeb, 0xc3]
        let au: [UInt8] = [0, 0, 0, 1, 0x09, 0xf0, 0, 0, 0, 1] + sps + [0, 0, 1] + pps + [0, 0, 1, 0x65, 0x88, 0x84, 0x00]
        var p = AirPlayScreen.Packer(codec: .h264, size: (1280, 720))
        let first = p.pack(au)
        XCTAssertEqual(first?.idr, true)
        XCTAssertEqual(first?.config, AirPlayScreen.avcc(sps: sps, pps: pps))
        // Zero bytes after a unit belong to the next start code (or are padding), not to the unit.
        XCTAssertEqual(first?.unit, [0, 0, 0, 3, 0x65, 0x88, 0x84])
        XCTAssertNil(p.pack(au)?.config, "the same parameter sets: no new codec packet")
        let pf = p.pack([0, 0, 0, 1, 0x41, 0x9a, 0x3b])
        XCTAssertEqual(pf?.idr, false)
        XCTAssertEqual(pf?.unit, [0, 0, 0, 3, 0x41, 0x9a, 0x3b])
        var fresh = AirPlayScreen.Packer(codec: .h264, size: (8, 8))
        XCTAssertNil(fresh.pack([0, 0, 1, 0x41, 1]), "nothing to show before parameter sets")
    }

    /// Encoders may put SEI before the slices. XGIMI's receiver (APS) takes a picture whose first unit is not the
    /// IDR's as no key frame, and its decoder shows nothing until a later one: SEI is left out, so the IDR comes first
    /// (luch-win b47add2).
    func testSEIIsLeftOutSoAnIDRComesFirst() throws {
        let sps: [UInt8] = [0x67, 0x4d, 0x00, 0x28, 0xac]
        let pps: [UInt8] = [0x68, 0xeb, 0xc3]
        var au: [UInt8] = [0, 0, 0, 1, 0x09, 0xf0, 0, 0, 0, 1] + sps + [0, 0, 1] + pps
        au += [0, 0, 1, 0x06, 0x05, 0x01, 0xaa, 0x80]
        au += [0, 0, 1, 0x06, 0x01, 0x01, 0xbb, 0x80]
        au += [0, 0, 1, 0x65, 0x88, 0x84]
        var packer = AirPlayScreen.Packer(codec: .h264, size: (1920, 1080))
        let p = try XCTUnwrap(packer.pack(au))
        XCTAssertTrue(p.idr)
        XCTAssertEqual(p.unit, [0, 0, 0, 3, 0x65, 0x88, 0x84])
    }

    func testHEVCGoesAsAnHvc1SampleEntry() throws {
        let vps: [UInt8] = [0x40, 0x01, 0x0c, 0x01]
        let sps: [UInt8] = [0x42, 0x01, 0x01, 0x01, 0x60, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 0x5d, 0xa0]
        let pps: [UInt8] = [0x44, 0x01, 0xc1]
        var au: [UInt8] = []
        for n in [vps, sps, pps, [0x26, 0x01, 0xaf]] { au += [0, 0, 0, 1] + n }
        var packer = AirPlayScreen.Packer(codec: .hevc, size: (1920, 1080))
        let p = try XCTUnwrap(packer.pack(au))
        XCTAssertTrue(p.idr, "IDR_W_RADL (19) is a keyframe")
        let c = try XCTUnwrap(p.config)
        XCTAssertEqual(Array(c[4..<8]), Array("hvc1".utf8))
        XCTAssertEqual(Int(AirPlayRTP.u32(c, 0)), c.count)
        XCTAssertEqual(AirPlayRTP.u16(c, 32), 1920)
        let at = try XCTUnwrap(AirPlayRTSP.find(c, Array("hvcC".utf8))) + 4
        let rec = Array(c[at...])
        XCTAssertEqual(rec[0], 1)
        XCTAssertEqual(Array(rec[1..<13]), Array(sps[3..<15]))
        XCTAssertEqual(rec[21] & 3, 3, "4-byte lengths")
        XCTAssertEqual(rec[22], 3, "VPS, SPS, PPS")
        XCTAssertEqual(p.unit, [0, 0, 0, 3, 0x26, 0x01, 0xaf])
    }

    func testCanvasAndTheSizeSent() {
        let info: [String: Any] = ["displays": [["widthPixels": 1280, "heightPixels": 720, "widthPixelsMax": 3840,
                                                 "heightPixelsMax": 2160, "maxFPS": 60]]]
        let c = AirPlayScreen.Canvas.of(info, features: 0)
        XCTAssertEqual([c.width, c.height, c.maxFPS], [1280, 720, 60])
        XCTAssertTrue(c.size() == (1280, 720), "a 4K decoder keeps the 720p canvas")
        XCTAssertTrue(c.size(asked: (1920, 1080)) == (1280, 720), "scaled into it")
        XCTAssertTrue(c.size(asked: (1000, 600)) == (1000, 600))
        let small: [String: Any] = ["displays": [["width": 1280, "height": 720, "widthPixelsMax": 1920,
                                                  "heightPixelsMax": 1080]]]
        XCTAssertTrue(AirPlayScreen.Canvas.of(small, features: 0).size() == (1920, 1080))
        XCTAssertTrue(AirPlayScreen.Canvas.of([:], features: 1 << 28).size() == (1920, 1080))
        XCTAssertTrue(AirPlayScreen.Canvas.of([:], features: 0).size() == (1280, 720))
    }

    func testLatencyProfiles() {
        func p(_ a: String, _ w: Bool, _ lg: Bool, _ au: Bool) -> String {
            let l = AirPlayScreen.Latency.pick(a, wireless: w, lg: lg, audio: au)
            return "\(l.name) \(l.videoMs) \(l.audioMs) \(l.fixedAudio)"
        }
        XCTAssertEqual(p("", false, false, true), "normal 75 85 false")
        XCTAssertEqual(p("auto", true, false, true), "wireless 100 170 false")
        XCTAssertEqual(p("", true, true, true), "lg 300 300 true")
        XCTAssertEqual(p("", true, true, false), "wireless 100 170 true")
        XCTAssertEqual(p("low", true, false, true), "low 40 50 false")
        XCTAssertEqual(p("9000", false, false, true), "fixed 2000 2000 false")
        XCTAssertEqual(AirPlayScreen.Latency.pick("wireless", wireless: false, lg: false, audio: true).audioSamples, 7497)
        XCTAssertEqual(AirPlayScreen.Latency.pick("", wireless: true, lg: true, audio: true).audioSamples, 13230)
    }

    func testSoundFormatsAndTheVolumeAtTheStart() {
        func fmt(_ m: UInt64) -> [String: Any] { ["supportedFormats": ["screenStream": m]] }
        XCTAssertEqual(AirPlayScreen.Sound.of(fmt(0x1440800), features: 0), .alac)
        XCTAssertEqual(AirPlayScreen.Sound.of(fmt(0x800), features: 0), .pcm)
        XCTAssertNil(AirPlayScreen.Sound.of(fmt(0x1000000), features: 0), "AAC-ELD only")
        XCTAssertEqual(AirPlayScreen.Sound.of([:], features: 1 << 18), .pcm)
        XCTAssertEqual(AirPlayScreen.Sound.of([:], features: 0), .alac)
        let v = AirPlayScreen.startVolume
        XCTAssertNil(v("AppleTV6,2", "Apple Inc.", 0, 0))
        XCTAssertEqual(v("AppleTV6,2", "Apple Inc.", 0, -30), -27)
        XCTAssertEqual(v("AppleTV6,2", "Apple Inc.", 0, nil), -20)
        let lg: UInt64 = 1 << 49 | 1 << 51
        XCTAssertEqual(v("OLED65C5", "LG", lg, -144), -144)
        XCTAssertNil(v("OLED65C5", "LG", lg, -10))
        XCTAssertEqual(v("Frame", "Samsung", 0, 0), -20)
        XCTAssertEqual(v("Frame", "Samsung", 0, -12), -12)
        XCTAssertEqual(v("Frame", "Samsung", 0, -144), -27)
        XCTAssertEqual(AirPlayScreen.db(level: 0, muted: false), -144)
        XCTAssertEqual(AirPlayScreen.db(level: 100, muted: false), 0)
        XCTAssertEqual(AirPlayScreen.level(db: -15), 50)
    }

    /// The 48 kHz capture comes out at 44.1 kHz, big endian, about 441 frames for 480 (the converter keeps a few back).
    func testResamplerMakesAirPlaysRate() throws {
        let r = try XCTUnwrap(AirPlayResampler())
        var le: [UInt8] = []
        for i in 0..<4800 {
            let s = Int16(10000 * sin(Double(i) * 2 * .pi * 440 / 48000))
            for _ in 0..<2 { le += withUnsafeBytes(of: s.littleEndian, Array.init) }
        }
        var out: [UInt8] = []
        for k in 0..<10 { out += r.push(Array(le[(k * 1920)..<((k + 1) * 1920)])) }
        let frames = out.count / 4
        XCTAssertTrue((4300...4410).contains(frames), "\(frames) frames")
        // Big endian: the loudest sample is about 10000, not byte-swapped noise.
        let peak = stride(from: 0, to: out.count, by: 2).map { abs(Int(Int16(bitPattern: AirPlayRTP.u16(out, $0)))) }.max()
        XCTAssertTrue((9000...10100).contains(peak ?? 0), "peak \(peak ?? 0)")
    }

    /// An RTSP message's length is the device's word: a negative or unreadable one is refused, not a range that traps.
    func testRTSPContentLengthIsChecked() throws {
        let ok = Array("RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Length: 2\r\n\r\nhi".utf8)
        let (m, used) = try XCTUnwrap(AirPlayRTSP.parse(ok))
        XCTAssertEqual(m.body, Array("hi".utf8))
        XCTAssertEqual(used, ok.count)
        XCTAssertNil(try AirPlayRTSP.parse(Array(ok.dropLast())))
        for v in ["-5", "-9223372036854775808", "x", "99999999999999999999"] {
            XCTAssertThrowsError(try AirPlayRTSP.parse(Array("RTSP/1.0 200 OK\r\nContent-Length: \(v)\r\n\r\nhi".utf8)), v)
        }
    }

    /// A port a device names in its answer is 1 to 65535; anything else is no port, not a trap in UInt16(_:).
    func testDevicePortsAreCheckedNotTrapped() {
        XCTAssertEqual(PL.port(NSNumber(value: 7000)), 7000)
        XCTAssertEqual(PL.port(NSNumber(value: 65535)), 65535)
        for bad: Any? in [nil, NSNumber(value: 0), NSNumber(value: -1), NSNumber(value: 65536),
                          NSNumber(value: Int64.max), NSNumber(value: true), "7000"] {
            XCTAssertNil(PL.port(bad), "\(String(describing: bad))")
        }
    }

    /// A speaker's realtime stream numbers its nonces by packet, not by the 16-bit sequence number that comes round
    /// after 65536 packets under the same key; the nonce rides in the packet's tail and the packet opens with it.
    func testRealtimeSoundNoncesArePacketCounters() throws {
        let key = [UInt8](repeating: 7, count: 32)
        var sent: [[UInt8]] = []
        let out = AirPlaySoundOut(kind: .realtime(delayMs: 200), key: key, clock: AirPlayRTP.Clock(), resample: false,
                                  ssrc: 9, send: { sent.append($0) }, sendSync: { _ in })
        out.take([UInt8](repeating: 1, count: 3 * AirPlayRTP.payload), us: hostMicros() + 2_000_000)
        XCTAssertEqual(sent.count, 3)
        let seq0 = AirPlayRTP.u16(sent[0], 2)
        for (n, p) in sent.enumerated() {
            XCTAssertEqual(Array(p.suffix(8)), HAP.le(UInt64(n)))
            XCTAssertEqual(AirPlayRTP.u16(p, 2), seq0 &+ UInt16(n))
            XCTAssertEqual(try AirPlayRTP.open(p, key: key), [UInt8](repeating: 1, count: AirPlayRTP.payload))
        }
        XCTAssertEqual(out.answer([0x80, 0xd5, 0, 1] + AirPlayRTP.be16(seq0 &+ 1) + [0, 1]).first.map { Array($0.suffix(8)) },
                       HAP.le(1), "a resent packet is the same bytes")
    }

    static let alacFrame = 
        "200012000002c1a8000001a881fffba901fff5a981ffefaa01ffe9aa81ffe3ab01ffddab81ffd7ac01ffd1ac81ffcbad01ff" +
        "c5ad81ffbfae01ffb9ae81ffb3af01ffadaf81ffa7b001ffa1b081ff9bb101ff95b181ff8fb201ff89b281ff83b301ff7db3" +
        "81ff77b401ff71b481ff6bb501ff65b581ff5fb601ff59b681ff53b701ff4db781ff47b801ff41b881ff3bb901ff35b981ff" +
        "2fba01ff29ba81ff23bb01ff1dbb81ff17bc01ff11bc81ff0bbd01ff05bd81feffbe01fef9be81fef3bf01feedbf81fee7c0" +
        "01fee1c081fedbc101fed5c181fecfc201fec9c281fec3c301febdc381feb7c401feb1c481feabc501fea5c581fe9fc601fe" +
        "99c681fe93c701fe8dc781fe87c801fe81c881fe7bc901fe75c981fe6fca01fe69ca81fe63cb01fe5dcb81fe57cc01fe51cc" +
        "81fe4bcd01fe45cd81fe3fce01fe39ce81fe33cf01fe2dcf81fe27d001fe21d081fe1bd101fe15d181fe0fd201fe09d281fe" +
        "03d301fdfdd381fdf7d401fdf1d481fdebd501fde5d581fddfd601fdd9d681fdd3d701fdcdd781fdc7d801fdc1d881fdbbd9" +
        "01fdb5d981fdafda01fda9da81fda3db01fd9ddb81fd97dc01fd91dc81fd8bdd01fd85dd81fd7fde01fd79de81fd73df01fd" +
        "6ddf81fd67e001fd61e081fd5be101fd55e181fd4fe201fd49e281fd43e301fd3de381fd37e401fd31e481fd2be501fd25e5" +
        "81fd1fe601fd19e681fd13e701fd0de781fd07e801fd01e881fcfbe901fcf5e981fcefea01fce9ea81fce3eb01fcddeb81fc" +
        "d7ec01fcd1ec81fccbed01fcc5ed81fcbfee01fcb9ee81fcb3ef01fcadef81fca7f001fca1f081fc9bf101fc95f181fc8ff2" +
        "01fc89f281fc83f301fc7df381fc77f401fc71f481fc6bf501fc65f581fc5ff601fc59f681fc53f701fc4df781fc47f801fc" +
        "41f881fc3bf901fc35f981fc2ffa01fc29fa81fc23fb01fc1dfb81fc17fc01fc11fc81fc0bfd01fc05fd81fbfffe01fbf9fe" +
        "81fbf3ff01fbedff81fbe60001fbe00081fbda0101fbd40181fbce0201fbc80281fbc20301fbbc0381fbb60401fbb00481fb" +
        "aa0501fba40581fb9e0601fb980681fb920701fb8c0781fb860801fb800881fb7a0901fb740981fb6e0a01fb680a81fb620b" +
        "01fb5c0b81fb560c01fb500c81fb4a0d01fb440d81fb3e0e01fb380e81fb320f01fb2c0f81fb261001fb201081fb1a1101fb" +
        "141181fb0e1201fb081281fb021301fafc1381faf61401faf01481faea1501fae41581fade1601fad81681fad21701facc17" +
        "81fac61801fac01881faba1901fab41981faae1a01faa81a81faa21b01fa9c1b81fa961c01fa901c81fa8a1d01fa841d81fa" +
        "7e1e01fa781e81fa721f01fa6c1f81fa662001fa602081fa5a2101fa542181fa4e2201fa482281fa422301fa3c2381fa3624" +
        "01fa302481fa2a2501fa242581fa1e2601fa182681fa122701fa0c2781fa062801fa002881f9fa2901f9f42981f9ee2a01f9" +
        "e82a81f9e22b01f9dc2b81f9d62c01f9d02c81f9ca2d01f9c42d81f9be2e01f9b82e81f9b22f01f9ac2f81f9a63001f9a030" +
        "81f99a3101f9943181f98e3201f9883281f9823301f97c3381f9763401f9703481f96a3501f9643581f95e3601f9583681f9" +
        "523701f94c3781f9463801f9403881f93a3901f9343981f92e3a01f9283a81f9223b01f91c3b81f9163c01f9103c81f90a3d" +
        "01f9043d81f8fe3e01f8f83e81f8f23f01f8ec3f81f8e64001f8e04081f8da4101f8d44181f8ce4201f8c84281f8c24301f8" +
        "bc4381f8b64401f8b04481f8aa4501f8a44581f89e4601f8984681f8924701f88c4781f8864801f8804881f87a4901f87449" +
        "81f86e4a01f8684a81f8624b01f85c4b81f8564c01f8504c81f84a4d01f8444d81f83e4e01f8384e81f8324f01f82c4f81f8" +
        "265001f8205081f81a5101f8145181f80e5201f8085281f8025301f7fc5381f7f65401f7f05481f7ea5501f7e45581f7de56" +
        "01f7d85681f7d25701f7cc5781f7c7c0"
}
