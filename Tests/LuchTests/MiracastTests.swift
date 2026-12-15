// Miracast over MS-MICE: the MICE messages byte for byte against MS-MICE's examples, the WFD choice against real
// TVs' M3 answers, the transport stream against H.222.0, and whole sessions against the fake sink
// (FakeMiceSink.swift). The cases and vectors are luchd's (luch-linux luchd/src/tv/wfd/tests.rs), so both senders
// agree.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import LuchTV

private func hex(_ s: String) -> [UInt8] {
    let s = s.filter { !$0.isWhitespace }
    return stride(from: 0, to: s.count, by: 2).map {
        UInt8(s[s.index(s.startIndex, offsetBy: $0)..<s.index(s.startIndex, offsetBy: $0 + 2)], radix: 16)!
    }
}

private func toHex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

/// Real sinks' M3 answers (luchd tests.rs).
enum Sinks {
    static let samsung: [(String, String)] = [
        ("wfd_video_formats", "40 00 01 10 000001e3 0f3fffff 00000fff 00 0000 00c8 01 none none"),
        ("wfd_audio_codecs", "LPCM 00000003 00, AAC 00000001 00"),
        ("wfd_content_protection", "HDCP2.1 port=9999"),
        ("wfd_uibc_capability", "input_category_list=GENERIC, HIDC; generic_cap_list=SingleTouch, MultiTouch; "
            + "hidc_cap_list=Keyboard/USB, Keyboard/BT, MultiTouch/USB;port=none"),
        ("wfd_display_edid", "none"), ("wfd2_video_formats", "none"), ("wfd2_audio_codecs", "none"),
        ("microsoft_latency_management_capability", "supported"),
    ]
    static let lg: [(String, String)] = [
        ("wfd_video_formats", "40 00 01 10 000194FF 155575DF 00000555 00 0000 0000 1F none none"),
        ("wfd2_video_formats", "20 01 01 0040 0000000F97FF 0001555575DF 000000000555 00 0000 0000 1F, "
            + "01 02 0040 0000000F97FF 0001555575DF 000000000555 00 0000 0000 1F, "
            + "01 20 0040 0000000F97FF 0001555575DF 000000000555 00 0000 0000 1F 00"),
        ("wfd_audio_codecs", "LPCM 00000002 00"), ("wfd_content_protection", "none"),
    ]
    static let roku: [(String, String)] = [
        ("wfd_video_formats", "00 00 03 10 0001ffff 1fffffff 00000fff 00 0000 0000 11 none none"),
        ("wfd_audio_codecs", "LPCM 00000003 00, AAC 0000000f 00"), ("wfd_content_protection", "none"),
    ]
    static let microsoft: [(String, String)] = [
        ("wfd_video_formats", "00 00 01 01 00000001 00000000 00000000 00 0000 0000 00 none none"),
        ("wfd_audio_codecs", "LPCM 00000003 00"), ("wfd_content_protection", "none"),
        ("microsoft_latency_management_capability", "supported"),
    ]
    static let uhd: [(String, String)] = [
        ("wfd_video_formats", "00 00 01 10 00000100 00000000 00000000 00 0000 0000 00 none none"),
        ("wfd2_video_formats", "00 02 01 0010 000000200100 000000000000 000000000000 00 0000 0000 00, "
            + "01 01 0010 000000000100 000000000000 000000000000 00 0000 0000 00 00"),
        ("wfd_audio_codecs", "LPCM 00000002 00"), ("wfd_content_protection", "none"),
    ]
    /// An XGIMI MoGo 4's M3 (seen live, over Wi-Fi Direct): 1080p30 and 720p30, and at 60 only the mandatory 640x480.
    static let xgimiMogo4: [(String, String)] = [
        ("wfd_video_formats", "00 00 03 10 000000a1 00000000 00000000 00 0000 0000 00 none none"),
    ]
}

private let h264 = WFD.Ours(codecs: [.h264], max: (1920, 1080), fps: 60)

private func choose(_ caps: [(String, String)], _ ours: WFD.Ours = h264, agent: String = "", name: String = "",
                    r1Only: Bool = false) -> (WFD.Choice?, [String]) {
    let p = WFD.Params(caps)
    let (q, rules) = WFDQuirks.of(WFDQuirks.Sink(agent: agent, name: name, caps: p), env: [:])
    var o = ours
    o.baselineOnly = q.baselineOnly
    let c = WFD.choose(p.get("wfd_video_formats").flatMap(WFD.videoFormats),
                       r1Only ? nil : p.get("wfd2_video_formats").flatMap(WFD.wfd2VideoFormats), o)
    return (c, rules)
}

final class MiceTests: XCTestCase {
    let id = hex("91F4ABE9EFF5464AAEE269722AED11B5")

    func testSourceReadyBytes() {
        let b = Mice.sourceReady(name: "Dummy1-Kabylake", rtspPort: 7236, id: id).bytes
        XCTAssertEqual(b, hex("003D0101 00001E") + Mice.utf16("Dummy1-Kabylake") + hex("0200021C44 030010") + id)
        XCTAssertEqual(Mice.utf16("Dummy1-Kabylake").count, 30)
    }

    func testStopProjectionBytes() {
        let b = Mice.stopProjection(name: "Dummy1-Kabylake", id: id).bytes
        XCTAssertEqual(Array(b.prefix(7)), hex("00380102 00001E"))
        XCTAssertEqual(Array(b[37...]), hex("030010") + id)
    }

    func testPinHash() {
        XCTAssertEqual(toHex(Mice.pinHash("12345678", sender: "192.0.2.100")),
                       "605409f832308ad0b893a7f91be42b264c7372b36e9077506e1b4cc183de79da")
        XCTAssertEqual(toHex(Mice.pinHash("98765432", sender: "2001:db8:1f::4242")),
                       "b3452b2c46c83d28d8d464b6697a81d1af3f356107e1d0731ea9bb183803f9c7")
    }

    func testPinChallengeAndSessionRequest() {
        let pc = Mice.pinChallenge(hash: Mice.pinHash("12345678", sender: "192.0.2.100"), id: id).bytes
        XCTAssertEqual(Array(pc.prefix(7)), hex("003A0105 060020"))
        XCTAssertEqual(Array(pc[39..<42]), hex("030010"))
        XCTAssertEqual(pc.count, 58)
        let sr = Mice.sessionRequest(name: "Dummy1-Kabylake", id: id, options: Mice.optDTLS | Mice.optPIN).bytes
        XCTAssertEqual(Array(sr.prefix(7)), hex("003C0104 050001"))
        XCTAssertEqual(sr[7], 3)
    }

    func testParse() throws {
        let b = Mice.sourceReady(name: "Office PC", rtspPort: 7236, id: id).bytes
        XCTAssertNil(try Mice.Msg.parse(Array(b.prefix(10))), "a partial message waits")
        let (m, used) = try XCTUnwrap(Mice.Msg.parse(b + [0, 0]))
        XCTAssertEqual(used, b.count)
        XCTAssertEqual(Mice.fromUTF16(m.tlv(Mice.tlvFriendlyName)!), "Office PC")
        var long = b
        long[5] = 0xff
        XCTAssertThrowsError(try Mice.Msg.parse(long))
        var v2 = b
        v2[2] = 2
        XCTAssertThrowsError(try Mice.Msg.parse(v2))
        XCTAssertEqual(Mice.utf16(String(repeating: "ж", count: 400)).count, 520)
    }

    func testCleanPin() {
        XCTAssertEqual(Mice.cleanPin("1234 5678"), "12345678")
        XCTAssertEqual(Mice.cleanPin("1234-5678"), "12345678")
        XCTAssertNil(Mice.cleanPin("1234567"))
        XCTAssertNil(Mice.cleanPin("1234567a"))
        XCTAssertNil(Mice.cleanPin("123456789"))
    }

    func testDNS() throws {
        let d = try XCTUnwrap(MiceDNS.device(address: "192.168.1.20", port: 0,
                                             txt: ["container_id": "{5B5EE3B8-0F9C-4D1B-9E5F-AB12CD34EF56}"],
                                             instance: "Living room TV"))
        XCTAssertEqual(d.id, "miracast:5b5ee3b8-0f9c-4d1b-9e5f-ab12cd34ef56")
        XCTAssertEqual(d.port, 7250)
        XCTAssertEqual(d.kind, .miracast)
        XCTAssertEqual(d.control, .mice)
        XCTAssertEqual(d.name, "Living room TV")
        XCTAssertEqual(d.model, "Miracast")
        let e = try XCTUnwrap(MiceDNS.device(address: "192.168.1.21", port: 7251, txt: [:], instance: "Office PC"))
        XCTAssertEqual(e.id, "miracast:Office PC@192.168.1.21")
        XCTAssertEqual(e.port, 7251)
        XCTAssertEqual(MiceDNS.browser().type, "_display._tcp")
    }
}

final class WFDTests: XCTestCase {
    func testTables() {
        XCTAssertEqual(WFD.cea.count, 27)
        XCTAssertEqual(WFD.vesa.count, 29)
        XCTAssertEqual(WFD.hh.count, 12)
        XCTAssertEqual(WFD.vesa[28].description, "1920x1200p30")
        XCTAssertEqual(WFD.cea[8].description, "1920x1080p60")
    }

    func testDecoder() throws {
        var d = WFD.Decoder()
        d.feed(Data("\r\n\r\nOPTIONS * RTSP/1.0\ncseq: 1\nrequire: org.wfa.wfd1.0\n\nRTSP/1.0 200 OK\r\nCSeq: 2\r\n".utf8))
        let m = try XCTUnwrap(d.next())
        XCTAssertEqual(m.method, "OPTIONS")
        XCTAssertEqual(m.cseq, 1)
        XCTAssertEqual(m.get("Require"), "org.wfa.wfd1.0")
        XCTAssertNil(try d.next(), "the answer is not whole yet")
        d.feed(Data("Content-Length: 22\r\n\r\nwfd_video_formats\r\nwf".utf8))
        XCTAssertNil(try d.next())
        d.feed(Data("d".utf8))
        let r = try XCTUnwrap(d.next())
        XCTAssertEqual(r.code, 200)
        XCTAssertEqual(WFD.Params.parse(r.body).names, ["wfd_video_formats", "wfd"])
        var bad = WFD.Decoder()
        bad.feed(Data("HELLO\r\n\r\n".utf8))
        XCTAssertThrowsError(try bad.next())
        // A negative length is refused, not a range that traps.
        var negative = WFD.Decoder()
        negative.feed(Data("RTSP/1.0 200 OK\r\nCSeq: 2\r\nContent-Length: -5\r\n\r\nabc".utf8))
        XCTAssertThrowsError(try negative.next())
    }

    func testBytes() {
        let m = WFD.Message.request("SET_PARAMETER", "rtsp://localhost/wfd1.0").header("CSeq", "3")
            .body("wfd_trigger_method: SETUP\r\n")
        XCTAssertEqual(String(decoding: m.bytes, as: UTF8.self),
                       "SET_PARAMETER rtsp://localhost/wfd1.0 RTSP/1.0\r\nCSeq: 3\r\nContent-Type: text/parameters\r\n"
                           + "Content-Length: 27\r\n\r\nwfd_trigger_method: SETUP\r\n")
        XCTAssertEqual(WFD.Message.response(200, "OK").header("Session", "ABCD0123;timeout=30").session, "ABCD0123")
    }

    func testSamsung() throws {
        let (c, rules) = choose(Sinks.samsung, agent: "SVDTZ6_5/SEC-UIBC3")
        let x = try XCTUnwrap(c)
        XCTAssertEqual(x.mode.description, "1920x1080p60")
        XCTAssertEqual(x.profile, WFD.cbp)
        XCTAssertEqual(x.level, 42)
        XCTAssertEqual(x.m4, "00 00 01 10 00000100 00000000 00000000 00 0000 0000 00 none none")
        XCTAssertEqual(rules, ["samsung-sec", "samsung-agent", "samsung-cbp", "microsoft-latency"])
        let p = WFD.Params(Sinks.samsung)
        XCTAssertTrue(WFD.playsLPCM(WFD.audioCodecs(p.get("wfd_audio_codecs")!)))
        XCTAssertTrue(WFD.hasHDCP(p.get("wfd_content_protection")!))
        XCTAssertEqual(WFD.uibcCategories(p.get("wfd_uibc_capability")!), ["GENERIC", "HIDC"])
    }

    func testLG() throws {
        let x = try XCTUnwrap(choose(Sinks.lg).0)
        XCTAssertEqual(x.mode.description, "1920x1080p60")
        XCTAssertEqual(x.codec, .h264)
        XCTAssertEqual(x.profile, WFD.chp)
        XCTAssertEqual(x.level, 42)
        XCTAssertTrue(x.r2)
        XCTAssertEqual(x.m4, "00 01 02 0010 000000000100 000000000000 000000000000 00 0000 0000 00 00")
        let r1 = try XCTUnwrap(choose(Sinks.lg, r1Only: true).0)
        XCTAssertEqual(r1.mode.description, "1366x768p60")
        XCTAssertEqual(r1.m4, "00 00 01 10 00000000 00002000 00000000 00 0000 0000 00 none none")
        let both = try XCTUnwrap(choose(Sinks.lg, WFD.Ours(codecs: [.h264, .h265], max: (3840, 2160), fps: 60)).0)
        XCTAssertEqual(both.mode.description, "1920x1080p60")
    }

    func testRoku() throws {
        let x = try XCTUnwrap(choose(Sinks.roku).0)
        XCTAssertEqual(x.mode.description, "1920x1080p60")
        XCTAssertEqual(x.profile, WFD.cbp)
        XCTAssertEqual(x.level, 42)
        let small = try XCTUnwrap(choose(Sinks.roku, WFD.Ours(codecs: [.h264], max: (1280, 720), fps: 60)).0)
        XCTAssertEqual(small.mode.description, "1280x720p60")
    }

    func testMicrosoft() throws {
        let (c, rules) = choose(Sinks.microsoft)
        let x = try XCTUnwrap(c)
        XCTAssertEqual(x.mode.description, "640x480p60")
        XCTAssertEqual(x.level, 31)
        XCTAssertEqual(x.m4, "00 00 01 01 00000001 00000000 00000000 00 0000 0000 00 none none")
        XCTAssertEqual(rules, ["microsoft-latency"])
        let (q, _) = WFDQuirks.of(WFDQuirks.Sink(name: "Microsoft Wireless Display Adapter"), env: [:])
        XCTAssertFalse(q.keepalive)
        XCTAssertTrue(q.msLowLatency)
    }

    /// The same rule as luchd's tests.rs (a_sink_with_only_480p_at_60_gets_its_1080p30).
    func testASinkWithOnly480pAt60GetsIts1080p30() throws {
        let x = try XCTUnwrap(choose(Sinks.xgimiMogo4).0)
        XCTAssertEqual(x.mode.description, "1920x1080p30")
        XCTAssertEqual(x.profile, WFD.cbp)
        XCTAssertEqual(x.level, 40)
        XCTAssertEqual(x.m4, "00 00 01 04 00000080 00000000 00000000 00 0000 0000 00 none none")
        let small = try XCTUnwrap(choose(Sinks.xgimiMogo4, WFD.Ours(codecs: [.h264], max: (1280, 720), fps: 60)).0)
        XCTAssertEqual(small.mode.description, "1280x720p30")
    }

    /// luchd's sixty_frames_win_from_720p_up_and_a_lower_rate_only_below_it, case for case.
    func testSixtyFramesWinFrom720pUpAndALowerRateOnlyBelowIt() throws {
        func mode(_ cea: UInt32) throws -> String {
            let f = String(format: "00 00 01 10 %08x 00000000 00000000 00 0000 0000 00 none none", cea)
            return try XCTUnwrap(choose([("wfd_video_formats", f)]).0).mode.description
        }
        XCTAssertEqual(try mode(1 | 1 << 6 | 1 << 7), "1280x720p60")
        XCTAssertEqual(try mode(0x1ff), "1920x1080p60")
        XCTAssertEqual(try mode(1 | 1 << 11), "1280x720p50")
        XCTAssertEqual(try mode(1 | 1 << 7 | 1 << 13), "1920x1080p50")
        XCTAssertEqual(try mode(1 | 1 << 12 | 1 << 16), "640x480p60")
        XCTAssertEqual(try mode(1 | 1 << 9), "640x480p60")
    }

    func test4K() throws {
        let x = try XCTUnwrap(choose(Sinks.uhd, WFD.Ours(codecs: [.h264, .h265], max: (3840, 2160), fps: 60)).0)
        XCTAssertEqual(x.codec, .h265)
        XCTAssertEqual(x.mode.description, "3840x2160p60")
        XCTAssertEqual(x.level, 51)
        XCTAssertEqual(x.m4, "00 02 01 0010 000000200000 000000000000 000000000000 00 0000 0000 00 00")
        let h = try XCTUnwrap(choose(Sinks.uhd).0)
        XCTAssertEqual(h.mode.description, "1920x1080p60")
    }

    func testOddAnswers() {
        XCTAssertEqual(WFD.rtpPort("RTP/AVP/UDP;unicast 1028 0 mode=play"), 1028)
        XCTAssertNil(WFD.rtpPort("RTP/AVP/TCP;unicast 1028 0 mode=play"))
        XCTAssertNil(WFD.rtpPort("RTP/AVP/UDP;unicast 0 0 mode=play"))
        XCTAssertNil(WFD.videoFormats("none"))
        XCTAssertNil(WFD.videoFormats("00 00"))
        XCTAssertNil(WFD.wfd2VideoFormats("none"))
        XCTAssertEqual(WFD.audioCodecs("AAC 00000001"), [])
        XCTAssertFalse(WFD.playsLPCM(WFD.audioCodecs("AAC 00000001 00")))
        XCTAssertEqual(WFD.uibcCategories("none"), [])
        XCTAssertFalse(WFD.hasHDCP("none"))
    }

    func testQuirkEnv() {
        let (q, _) = WFDQuirks.of(WFDQuirks.Sink(), env: ["LUCH_WFD_LEAD_MS": "5000", "LUCH_WFD_FLOOR_KBPS": "100000"])
        XCTAssertEqual(q.leadMs, 1000)
        XCTAssertEqual(q.floorKbps, 50_000)
        let (d, rules) = WFDQuirks.of(WFDQuirks.Sink(), env: [:])
        XCTAssertEqual(d, WFDQuirks.Quirks())
        XCTAssertEqual(rules, [])
        let (s, sr) = WFDQuirks.of(WFDQuirks.Sink(caps: WFD.Params([("wfd_sec_view_mode", "full")])), env: [:])
        XCTAssertTrue(s.secLowLatency)
        XCTAssertFalse(s.baselineOnly)
        XCTAssertEqual(sr, ["samsung-sec"])
    }
}

final class TSTests: XCTestCase {
    static func au(idr: Bool, _ n: Int) -> [UInt8] {
        var b: [UInt8] = idr ? [0, 0, 0, 1, 0x67, 0x42, 0xc0, 0x2a, 0x95, 0xa8, 0, 0, 0, 1, 0x68, 0xce, 0x3c, 0x80,
                                0, 0, 0, 1, 0x65] : [0, 0, 0, 1, 0x41]
        b += (0..<n).map { UInt8(0x10 + $0 % 200) }
        return b
    }

    func testCRCAndStamps() {
        XCTAssertEqual(TS.crc32(Array("123456789".utf8)), 0x0376_e6e7)
        XCTAssertEqual(TS.ptsBytes(0), [0x21, 0, 1, 0, 1])
        XCTAssertEqual(TS.ptsBytes((1 << 33) - 1), [0x2f, 0xff, 0xff, 0xff, 0xff])
        let pcr = TS.pcrBytes(27_000_000 + 299)
        let base = UInt64(pcr[0]) << 25 | UInt64(pcr[1]) << 17 | UInt64(pcr[2]) << 9 | UInt64(pcr[3]) << 1
            | UInt64(pcr[4] >> 7)
        XCTAssertEqual(base, 90_000)
        XCTAssertEqual(UInt16(pcr[4] & 1) << 8 | UInt16(pcr[5]), 299)
    }

    func testTables() {
        var m = TS.Mux(video: TS.VideoInfo(codec: .h264, profile: WFD.cbp, level: 42), audio: true)
        var out: [UInt8] = []
        m.tables(&out)
        XCTAssertEqual(out.count, 2 * TS.size)
        XCTAssertEqual(Array(out[13..<17]), [0, 1, 0xe1, 0], "PAT: program 1 on 0x100")
        XCTAssertEqual(TS.crc32(out[5..<(5 + 3 + 13)]), 0, "the PAT's CRC")
        let pmt = Array(out[TS.size...])
        let len = Int(pmt[6] & 0x0f) << 8 | Int(pmt[7])
        XCTAssertEqual(TS.crc32(pmt[5..<(5 + 3 + len)]), 0)
        let body = Array(pmt[13..<(5 + 3 + len - 4)])
        XCTAssertEqual(Array(body.prefix(4)), [0xf0, 0x00, 0xf0, 0x00])
        XCTAssertEqual(Array(body[4..<19]), [TS.stH264, 0xf0, 0x11, 0xf0, 10, 0x28, 4, 66, 0xc0, 42, 0x3f, 0x2a, 2, 0x7e,
                                              0x1f])
        XCTAssertEqual(Array(body[19...]), [TS.stLPCM, 0xf1, 0x00, 0xf0, 4, 0x83, 2, (2 << 5) | (3 << 1), (1 << 5) | 0x0f])
    }

    func testVideoAndAudio() {
        var m = TS.Mux(video: TS.VideoInfo(codec: .h264, profile: WFD.cbp, level: 42), audio: true)
        var out: [UInt8] = []
        m.video(Self.au(idr: true, 1000), pts90: 900, &out)
        XCTAssertEqual(out.count % TS.size, 0)
        XCTAssertEqual(out[1] & 0x40, 0x40)
        XCTAssertEqual(Array(out[4..<13]), [0, 0, 1, 0xe0, 0, 0, 0x84, 0x80, 5])
        XCTAssertEqual(Array(out[18..<24]), [0, 0, 0, 1, 9, 0xf0], "an AUD in front")
        // The last packet is stuffed: payload ends the packet.
        let last = Array(out.suffix(TS.size))
        XCTAssertEqual(last[3] >> 4, 3)
        XCTAssertEqual(last.last, 0x10 + UInt8(999 % 200))
        let check = TSCheck()
        var rtp = TS.RTP(ssrc: 1, seq: 65535)
        var a: [UInt8] = []
        m.lpcm(ArraySlice(repeating: 0, count: TS.lpcmBytes), pts90: 900, &a)
        XCTAssertEqual(Array(a[4..<10]), [0, 0, 1, 0xbd, 0x07, 0x8e], "PES length 1934")
        for p in rtp.packets(out + a, ts90: 0) { check.rtp(p) }
        check.read {
            XCTAssertEqual($0.problems, [])
            XCTAssertEqual($0.audioPES.count, 1)
        }
        XCTAssertEqual(rtp.seq, UInt16(((out.count + a.count) / TS.size + 6) / 7 - 1), "wrapped past 65535")
    }

    func testH265AUD() {
        var m = TS.Mux(video: TS.VideoInfo(codec: .h265, profile: WFD.cbp, level: 51), audio: false)
        var out: [UInt8] = []
        let data = [UInt8](repeating: 0xaa, count: 300)
        m.video([0, 0, 0, 1, 0x26, 1] + data, pts90: 0, &out)
        XCTAssertEqual(Array(out[18..<25]), [0, 0, 0, 1, 0x46, 1, 0x50])
        var o2: [UInt8] = []
        m.video([0, 0, 0, 1, 0x46, 1, 0x50, 0, 0, 0, 1, 0x26, 1] + data, pts90: 0, &o2)
        XCTAssertEqual(Array(o2[18..<25]), [0, 0, 0, 1, 0x46, 1, 0x50])
        XCTAssertEqual(Array(o2[25..<29]), [0, 0, 0, 1], "no second AUD")
    }
}

/// Whole sessions against the fake sink on loopback.
final class MiracastSessionTests: XCTestCase {
    let want = MirrorWant(codecs: [MirrorCodec.avc], width: 1920, height: 1080, fps: 60, kbps: 8000, audio: true)

    private func open(_ sink: FakeMiceSink, name: String? = nil, keepalive: Double = 20, wait: Double = 5)
        throws -> MiracastLink {
        var d = sink.device
        if let name { d.name = name }
        return try MiracastLink.open(d, want: want, sourceName: "Office PC", connectWait: wait,
                                     keepaliveEvery: keepalive, env: [:])
    }

    private func feed(_ l: MiracastLink, frames: Int, from: Int = 0) {
        let t0 = hostMicros()
        for i in 0..<frames {
            l.video(Data(TSTests.au(idr: i == 0, 3000)), key: i == 0, ptsUS: t0 + UInt64(i) * 16_667)
            l.audio(Data(count: 1920), ptsUS: t0 + UInt64(i) * 10_000)
        }
    }

    /// A Samsung that sends no `wfd_sec_*` of its own (a UE50TU7002) is asked for low latency all the same.
    func testSamsungThatSaysNothingGetsLowLatency() throws {
        let sink = try FakeMiceSink(.init(agent: "SVDTZ6_5/SEC-UIBC3", caps: Sinks.samsung))
        let link = try open(sink, keepalive: 30)
        feed(link, frames: 10)
        XCTAssertTrue(soon { sink.read { $0.sets.contains { $0.get("wfd_sec_low_latency_mode") == "on" } } })
        XCTAssertEqual(link.stats()["latency_mode"] as? String, "wfd_sec_low_latency_mode on")
        link.stop()
    }

    func testSamsungSession() throws {
        let sink = try FakeMiceSink(.init(agent: "SVDTZ6_5/SEC-UIBC3", caps: Sinks.samsung, multiView: true))
        let link = try open(sink, keepalive: 0.3)
        var keys = 0
        let lock = NSLock()
        link.onKeyframe = { lock.withLock { keys += 1 } }
        var ended: String?
        link.onEnd = { w in lock.withLock { ended = w } }
        XCTAssertEqual(link.picture, MirrorPicture(codec: "video/avc", width: 1920, height: 1080, fps: 60, kbps: 8000,
                                                     profile: "baseline"), "the encoder keeps to CBP")
        XCTAssertEqual(link.sound, .pcm(frameMs: 10))
        XCTAssertTrue(link.baseline)
        sink.read {
            XCTAssertEqual($0.problems, [])
            XCTAssertEqual($0.m4Problems, [])
            XCTAssertEqual($0.m4?.get("wfd_audio_codecs"), WFD.lpcm48k)
            XCTAssertEqual($0.m4?.get("microsoft_latency_management_capability"), "low")
            let r = $0.sourceReady!
            XCTAssertEqual(Mice.fromUTF16(r.tlv(Mice.tlvFriendlyName)!), "Office PC")
            XCTAssertEqual(r.tlv(Mice.tlvSourceID)?.count, 16)
        }
        feed(link, frames: 30)
        sink.send(.idr)
        XCTAssertTrue(soon { lock.withLock { keys } == 1 })
        // Multi View answered with full view; low latency once the TV spoke wfd_sec_.
        XCTAssertTrue(soon { sink.read { $0.sets.contains { $0.get("wfd_sec_view_mode") == "full" } } })
        XCTAssertTrue(soon { sink.read { $0.sets.contains { $0.get("wfd_sec_low_latency_mode") == "on" } } })
        XCTAssertTrue(soon { sink.read { $0.keepalives >= 2 } })
        XCTAssertTrue(soon { sink.ts.read { $0.videoPES.count >= 29 } })
        sink.ts.read {
            XCTAssertEqual($0.problems, [])
            XCTAssertGreaterThan($0.pcrs, 0)
            XCTAssertGreaterThan($0.pats, 0)
            XCTAssertEqual($0.pats, $0.pmts)
            XCTAssertEqual(TSCheck.nals($0.videoPES[0]), [9, 7, 8, 5])
            XCTAssertGreaterThan($0.audioPES.count, 20)
        }
        let s = link.stats()
        XCTAssertEqual(s["way"] as? String, "miracast")
        XCTAssertEqual(s["codec"] as? String, "H264 CBP level 4.2")
        XCTAssertEqual(s["sound"] as? String, "lpcm")
        XCTAssertEqual(s["latency_mode"] as? String, "wfd_sec_low_latency_mode on")
        XCTAssertEqual(s["idr_requests"] as? Int, 1)
        XCTAssertEqual(s["hdcp_offered"] as? Bool, true)
        XCTAssertEqual(s["uibc_offered"] as? [String], ["GENERIC", "HIDC"])
        XCTAssertEqual(s["quirks"] as? [String], ["samsung-sec", "samsung-agent", "samsung-cbp", "microsoft-latency"])
        link.stop()
        XCTAssertEqual(link.ended, MiracastLink.stopped)
        sink.read {
            XCTAssertTrue($0.teardownTrigger)
            XCTAssertEqual($0.keepaliveProblems, [])
        }
        XCTAssertTrue(soon { sink.read { $0.stopProjection } })
        XCTAssertNil(lock.withLock { ended }, "our own stop is not told back")
    }

    /// The XGIMI's 30 fps mode reaches the encoder and the still screen's repeat (`picture.fps`).
    func testASinkGiven1080p30GetsAPictureAt30() throws {
        let caps = Sinks.xgimiMogo4 + [("wfd_audio_codecs", "LPCM 00000003 00"), ("wfd_content_protection", "none")]
        let sink = try FakeMiceSink(.init(agent: "", caps: caps))
        let link = try open(sink)
        XCTAssertEqual(link.picture?.fps, 30)
        XCTAssertEqual(link.picture?.width, 1920)
        XCTAssertEqual(link.picture?.height, 1080)
        link.stop()
    }

    func testR1SinkAskedAgain() throws {
        let sink = try FakeMiceSink(.init(agent: "Roku/DVP-14.0", caps: Sinks.roku, refusesUnknown: true))
        let link = try open(sink)
        sink.read {
            XCTAssertEqual($0.m3Asks.count, 2)
            XCTAssertEqual($0.m3Asks[1], RTSPConn.m3R1)
            XCTAssertEqual($0.m4Problems, [])
        }
        XCTAssertEqual(link.picture?.width, 1920)
        link.stop()
    }

    func testLGRefusesKeepalive() throws {
        let sink = try FakeMiceSink(.init(agent: "LG-webOS", caps: Sinks.lg, refusesKeepalive: true))
        let link = try open(sink, keepalive: 0.2)
        XCTAssertFalse(link.baseline, "CHP over R2")
        sink.read { XCTAssertNotNil($0.m4?.get("wfd2_video_formats")) }
        XCTAssertTrue(soon { sink.read { $0.keepalives == 1 } })
        Thread.sleep(forTimeInterval: 0.8)
        sink.read { XCTAssertEqual($0.keepalives, 1, "no more after a refusal") }
        XCTAssertNil(link.ended)
        link.stop()
    }

    func testMicrosoftAdapterNoKeepalive() throws {
        let sink = try FakeMiceSink(.init(agent: "MSMiracastSink", caps: Sinks.microsoft))
        let link = try open(sink, name: "Microsoft Wireless Display Adapter", keepalive: 0.1)
        XCTAssertEqual(link.picture?.width, 640)
        Thread.sleep(forTimeInterval: 0.6)
        sink.read { XCTAssertEqual($0.keepalives, 0) }
        XCTAssertEqual(link.stats()["latency_mode"] as? String, "microsoft low")
        link.stop()
    }

    func testSinkTeardown() throws {
        let sink = try FakeMiceSink(.init(agent: "Roku/DVP-14.0", caps: Sinks.roku))
        let link = try open(sink)
        let got = expectation(description: "end")
        link.onEnd = { w in
            XCTAssertEqual(w, MiracastLink.sinkEnded)
            got.fulfill()
        }
        sink.send(.teardown)
        wait(for: [got], timeout: 5)
        XCTAssertTrue(soon { sink.read { $0.stopProjection } })
    }

    func testSinkStopsProjection() throws {
        let sink = try FakeMiceSink(.init(agent: "Roku/DVP-14.0", caps: Sinks.roku))
        let link = try open(sink)
        let got = expectation(description: "end")
        link.onEnd = { w in
            XCTAssertEqual(w, MiracastLink.sinkStopped)
            got.fulfill()
        }
        sink.send(.stopProjection)
        wait(for: [got], timeout: 5)
    }

    func testPauseAndPlay() throws {
        let sink = try FakeMiceSink(.init(agent: "Roku/DVP-14.0", caps: Sinks.roku))
        let link = try open(sink)
        var keys = 0
        let lock = NSLock()
        link.onKeyframe = { lock.withLock { keys += 1 } }
        feed(link, frames: 5)
        XCTAssertTrue(soon { sink.ts.read { $0.videoPES.count >= 4 } })
        sink.send(.pause)
        XCTAssertTrue(soon { link.stats()["paused"] as? Bool == true })
        let before = link.sender.counters.frames
        feed(link, frames: 5)
        XCTAssertEqual(link.sender.counters.frames, before, "nothing while paused")
        sink.send(.play)
        XCTAssertTrue(soon { lock.withLock { keys } == 1 })
        let t = hostMicros()
        link.video(Data(TSTests.au(idr: false, 100)), key: false, ptsUS: t)
        XCTAssertEqual(link.sender.counters.frames, before, "a P-frame waits for the keyframe")
        link.video(Data(TSTests.au(idr: true, 100)), key: true, ptsUS: t + 16_667)
        XCTAssertEqual(link.sender.counters.frames, before + 1)
        link.stop()
    }

    func testPinSinkRefuses() throws {
        let sink = try FakeMiceSink(.init(agent: "", caps: Sinks.roku, pin: true))
        XCTAssertThrowsError(try open(sink)) { e in
            XCTAssertTrue("\(e.localizedDescription)".contains("PIN"), e.localizedDescription)
        }
    }

    func testTheRightPinOpensASealedSession() throws {
        for askCert in [false, true] {
            let sink = try FakeMiceSink(.init(agent: "SVDTZ6_5/SEC-UIBC3", caps: Sinks.samsung, pin: true,
                                              askCert: askCert))
            var asked: [String] = []
            var d = sink.device
            d.id = "miracast:pin-\(askCert)"
            let link = try MiracastLink.open(d, want: want, sourceName: "Office PC",
                                             askPIN: { asked.append($0); return "1234 5678" }, env: [:])
            XCTAssertEqual(asked, ["Living room TV"])
            sink.read {
                XCTAssertEqual($0.refusedPlain, 1, "a plain invitation first, closed")
                XCTAssertEqual($0.pinChecks, [true])
                XCTAssertTrue($0.sealed)
                XCTAssertEqual($0.problems, [])
                XCTAssertEqual(Mice.fromUTF16($0.sourceReady!.tlv(Mice.tlvFriendlyName)!), "Office PC")
            }
            XCTAssertNotNil(link.mice.dtls)
            feed(link, frames: 10)
            XCTAssertTrue(soon { sink.ts.read { $0.videoPES.count >= 9 } })
            link.stop()
            XCTAssertTrue(soon { sink.read { $0.stopProjection } }, "STOP_PROJECTION sealed, and opened by the sink")
        }
    }

    func testAWrongPinIsRefusedAndTheNextMirrorAsksAtOnce() throws {
        let sink = try FakeMiceSink(.init(agent: "", caps: Sinks.roku, pin: true))
        var d = sink.device
        d.id = "miracast:pin-wrong"
        XCTAssertThrowsError(try MiracastLink.open(d, want: want, sourceName: "Office PC",
                                                   askPIN: { _ in "87654321" }, env: [:])) { e in
            XCTAssertTrue(e.localizedDescription.contains("wrong PIN"), e.localizedDescription)
        }
        XCTAssertTrue(soon { sink.read { $0.pinChecks == [false] } })
        // The sink is known to want a PIN now: no plain invitation the second time.
        let link = try MiracastLink.open(d, want: want, sourceName: "Office PC", askPIN: { _ in "12345678" }, env: [:])
        sink.read {
            XCTAssertEqual($0.refusedPlain, 1)
            XCTAssertEqual($0.pinChecks, [false, true])
        }
        link.stop()
    }

    func testAPinNotTypedOrNotEightDigitsEndsIt() throws {
        let sink = try FakeMiceSink(.init(agent: "", caps: Sinks.roku, pin: true))
        var d = sink.device
        d.id = "miracast:pin-none"
        XCTAssertThrowsError(try MiracastLink.open(d, want: want, sourceName: "Office PC", askPIN: { _ in nil },
                                                   env: [:])) { e in
            XCTAssertTrue(e.localizedDescription.contains("no PIN was entered"), e.localizedDescription)
        }
        XCTAssertThrowsError(try MiracastLink.open(d, want: want, sourceName: "Office PC", askPIN: { _ in "1234" },
                                                   env: [:])) { e in
            XCTAssertTrue(e.localizedDescription.contains("8 digits"), e.localizedDescription)
        }
    }

    func testSinkNeverConnects() throws {
        let sink = try FakeMiceSink(.init(agent: "", caps: Sinks.roku, silent: true))
        XCTAssertThrowsError(try open(sink, wait: 0.5)) { e in
            XCTAssertTrue(e.localizedDescription.contains("did not connect"), e.localizedDescription)
        }
    }

    func testUnreachable() {
        let d = Device(id: "miracast:x", kind: .miracast, name: "Living room TV", model: "Miracast",
                       address: "127.0.0.1", port: 1, control: .mice)
        XCTAssertThrowsError(try MiracastLink.open(d, want: want, sourceName: "Office PC")) { e in
            XCTAssertTrue(e.localizedDescription.contains("cannot be reached over MS-MICE"), e.localizedDescription)
        }
    }
}
