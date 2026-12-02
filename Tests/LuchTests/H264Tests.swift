// The low-delay SPS (LuchProto's H264): the same bits out as luch-proto's h264.rs (luch-linux) for the same SPS in, its
// own vectors and this Mac's encoders' (the expected outputs printed by that implementation), and what the encoder now
// sends. HEVC needs nothing: VideoToolbox's VPS and SPS already say no reordering, which is checked too.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import XCTest
@testable import LuchMedia
@testable import LuchProto

private func unhex(_ s: String) -> [UInt8] {
    let c = Array(s.utf8)
    return stride(from: 0, to: c.count, by: 2).map { UInt8(String(decoding: c[$0..<$0 + 2], as: UTF8.self), radix: 16)! }
}

private func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

final class H264Tests: XCTestCase {
    /// h264.rs's own vectors: FFmpeg's h264_vaapi (High 1080p, a buffer of one picture), VideoToolbox (no VUI), x264.
    static let vaapi = "67640c2aac2b403c0113f2e02d10000003001000000788f08042a0"
    static let videotoolbox = "27640028ac5680780227e540"
    static let x264 = "6742c015da0507ec05a830303528000003000800000301e478b175"

    /// Input → what h264.rs's `low_delay_sps` gives for it (its outputs, printed by a build of that file at 7651f66):
    /// its three vectors, then this Mac's VideoToolbox SPSes (High, Main, 4K, Baseline, the low-latency encoder with
    /// its own VUI, the software encoder).
    static let reference: [(String, String)] = [
        (vaapi, "67640c2aac2b403c0113f2e02d10000003001000000788f08042e0"),
        (videotoolbox, "27640028ac5680780227e5806d040217"),
        (x264, "6742c015da0507ec05a830303528000003000800000301e478b177"),
        ("2764002aac5680780227e540", "2764002aac5680780227e5806d040217"),
        ("274d0020ab402802dc80", "274d0020ab402802dd00da08042e"),
        ("27640034ac56803c0043e4", "27640034ac56803c0043e806d0402170"),
        ("2742002aab403c0113f2a0", "2742002aab403c0113f2c03682010b80"),
        ("2764002aac1314501e0089f966a0404040f0804258", "2764002aac1314501e0089f966a0404040f0804268"),
        ("27640020ac56805005b9", "27640020ac56805005ba01b410085c"),
    ]

    func testTheSameBitsAsLuchLinux() {
        for (input, want) in Self.reference {
            XCTAssertEqual(H264.lowDelaySPS(unhex(input)).map(hex), want, input)
        }
    }

    func testRealEncodersSPSAreRead() throws {
        let va = try XCTUnwrap(H264.readSPS(unhex(Self.vaapi)))
        XCTAssertEqual([va.profileIDC, va.levelIDC], [100, 42])
        XCTAssertEqual(va.picOrderCntType, 2)
        XCTAssertEqual([va.widthMbs, va.heightMapUnits], [120, 68])
        XCTAssertEqual(va.maxNumRefFrames, 1)
        XCTAssertEqual(va.restriction, .init(0, 1))
        let vt = try XCTUnwrap(H264.readSPS(unhex(Self.videotoolbox)))
        XCTAssertEqual(vt.profileIDC, 100)
        XCTAssertEqual(vt.picOrderCntType, 0)
        XCTAssertEqual([vt.widthMbs, vt.heightMapUnits], [120, 68])
        XCTAssertFalse(vt.vui)
        XCTAssertNil(vt.restriction)
        let x = try XCTUnwrap(H264.readSPS(unhex(Self.x264)))
        XCTAssertEqual([x.widthMbs, x.heightMapUnits], [20, 15])
        XCTAssertEqual(x.profileIDC, 66)
        XCTAssertEqual(x.restriction, .init(0, 1))
    }

    func testTheBufferGetsOnePictureMoreThanTheReferencesAndNothingElseChanges() throws {
        for (input, _) in Self.reference {
            let before = try XCTUnwrap(H264.readSPS(unhex(input)), input)
            let new = try XCTUnwrap(H264.lowDelaySPS(unhex(input)), input)
            var after = try XCTUnwrap(H264.readSPS(new))
            XCTAssertEqual(after.restriction, .init(0, before.maxNumRefFrames + 1), input)
            XCTAssertTrue(after.vui)
            after.vui = before.vui
            after.restriction = before.restriction
            XCTAssertEqual(after, before, input)
            XCTAssertEqual(new[0], unhex(input)[0], "the NAL header")
            XCTAssertNil(H264.lowDelaySPS(new), "done once")
        }
    }

    func testAVUIKeepsItsColoursAndTiming() throws {
        let old = H264.unescape(unhex(Self.vaapi)[1...])
        let new = H264.unescape(try XCTUnwrap(H264.lowDelaySPS(unhex(Self.vaapi)))[1...])
        let (_, oldAt) = try XCTUnwrap(H264.parse(old))
        let (_, newAt) = try XCTUnwrap(H264.parse(new))
        let r = try XCTUnwrap(oldAt.restrictionFlag)
        XCTAssertEqual(newAt.restrictionFlag, r)
        var a = H264.BitReader(old), b = H264.BitReader(new)
        XCTAssertEqual(a.bits(r / 2), b.bits(r / 2))
        XCTAssertEqual(a.bits(r - r / 2), b.bits(r - r / 2))
        XCTAssertTrue(oldAt.restrictionKept! == newAt.restrictionKept!)
    }

    func testAnSPSThatReordersOrIsDamagedIsLeftAlone() throws {
        let rbsp = H264.unescape(unhex(Self.vaapi)[1...])
        let (_, at) = try XCTUnwrap(H264.parse(rbsp))
        var w = H264.BitWriter()
        w.copy(rbsp, 0, at.restrictionFlag!)
        w.put(1, 1)
        w.put(1, 1)
        for v: UInt32 in [2, 1, 15, 15, 2, 3] { w.ue(v) }
        w.trailing()
        let nal = [0x67] + H264.escape(w.bytes)
        XCTAssertEqual(H264.readSPS(nal)?.restriction, .init(2, 3))
        XCTAssertNil(H264.lowDelaySPS(nal), "B-frames declared: not a Luch stream, not touched")
        XCTAssertNil(H264.lowDelaySPS(Array(unhex(Self.vaapi).prefix(8))), "cut short")
        XCTAssertNil(H264.lowDelaySPS([0x68, 0xce, 0x3c, 0x80]), "a PPS")
        XCTAssertNil(H264.lowDelaySPS([]))
    }

    func testAnAccessUnitChangesInItsSPSOnly() throws {
        let sps = unhex(Self.vaapi)
        let pps: [UInt8] = [0x68, 0xee, 0x3c, 0xb0]
        let idr: [UInt8] = [0x65, 0x88, 0x84, 0x00, 0x00, 0x03, 0x00, 0x21]
        let au = [0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps + [0, 0, 1] + idr
        let new = try XCTUnwrap(H264.lowDelayAccessUnit(au))
        XCTAssertEqual(new, [0, 0, 0, 1] + H264.lowDelaySPS(sps)! + [0, 0, 0, 1] + pps + [0, 0, 1] + idr)
        XCTAssertNil(H264.lowDelayAccessUnit(new))
        XCTAssertNil(H264.lowDelayAccessUnit([0, 0, 0, 1, 0x41, 0x9a, 0, 0, 0]), "a P frame")
    }

    func testEscapingRoundTrips() {
        let raw: [UInt8] = [0, 0, 0, 0, 0, 1, 0, 0, 2, 0, 0, 3, 0, 0, 4, 7]
        let e = H264.escape(raw)
        XCTAssertFalse(zip(e, zip(e.dropFirst(), e.dropFirst(2))).contains { $0 == 0 && $1.0 == 0 && $1.1 <= 2 })
        XCTAssertEqual(H264.unescape(e[...]), raw)
    }

    // MARK: - HEVC and the encoder

    /// What an HEVC VPS or SPS says about reordering: (max_dec_pic_buffering_minus1, max_num_reorder_pics,
    /// max_latency_increase_plus1) of its highest sub-layer.
    static func hevcOrdering(_ nal: [UInt8], vps: Bool) -> (UInt32, UInt32, UInt32)? {
        var r = H264.BitReader(H264.unescape(nal[2...]))
        let sub: UInt32
        if vps {
            guard r.bits(12) != nil, let n = r.bits(3), r.bits(17) != nil else { return nil }
            sub = n
        } else {
            guard r.bits(4) != nil, let n = r.bits(3), r.bits(1) != nil else { return nil }
            sub = n
        }
        guard r.bits(96) != nil else { return nil }  // general profile, tier and level
        var profile: [UInt32] = [], level: [UInt32] = []
        for _ in 0..<sub {
            profile.append(r.bits(1) ?? 0)
            level.append(r.bits(1) ?? 0)
        }
        if sub > 0 { for _ in sub..<8 { _ = r.bits(2) } }
        for i in 0..<Int(sub) {
            if profile[i] == 1 { _ = r.bits(88) }
            if level[i] == 1 { _ = r.bits(8) }
        }
        if !vps {
            guard r.ue() != nil, let chroma = r.ue() else { return nil }
            if chroma == 3 { _ = r.bits(1) }
            guard r.ue() != nil, r.ue() != nil, let window = r.bits(1) else { return nil }
            if window == 1 { for _ in 0..<4 { _ = r.ue() } }
            guard r.ue() != nil, r.ue() != nil, r.ue() != nil else { return nil }
        }
        guard let all = r.bits(1) else { return nil }
        var last: (UInt32, UInt32, UInt32)?
        for _ in (all == 1 ? 0 : sub)...sub {
            guard let a = r.ue(), let b = r.ue(), let c = r.ue() else { return nil }
            last = (a, b, c)
        }
        return last
    }

    /// This Mac's HEVC parameter sets (the hardware encoder at 1080p and 4K, the low-latency one with two temporal
    /// layers): no reordering, and a picture buffer larger than the references, so nothing waits.
    func testVideoToolboxHEVCSaysNoReorderingAlready() throws {
        let sets = [
            ("40010c01ffff016000000300b0000003000003007b170240",
             "420101016000000300b0000003000003007ba003c0801107cb8817b916452ffcb9fc4fe880"),
            ("40010c01ffff216000000300b00000030000030099170240",
             "420101216000000300b00000030000030099a001e020021c58817b916452ffcb9fc4fe88"),
            ("40010c03ffff016000000300b0000003000003007b00001b0240",
             "420103016000000300b0000003000003007b0000a003c0801107cb881bb9148cb9f84f42fa86f54a6a04040407f08041"),
        ]
        for (vps, sps) in sets {
            let v = try XCTUnwrap(Self.hevcOrdering(unhex(vps), vps: true), vps)
            let s = try XCTUnwrap(Self.hevcOrdering(unhex(sps), vps: false), sps)
            XCTAssertEqual(v.1, 0, vps)
            XCTAssertEqual(s.1, 0, sps)
            XCTAssertGreaterThan(s.0, 1, "a buffer larger than the one reference")
        }
    }

    /// What the encoder sends now: an H.264 IDR's SPS with no reordering and refs + 1 pictures; HEVC's VPS and SPS
    /// with none. Skipped where VideoToolbox has no encoder.
    func testTheEncodersParameterSetsSayNoReordering() throws {
        for codec in [VideoCodec.h264, .hevc] {
            guard let enc = VideoEncoder(codec: codec, width: 1280, height: 720, fps: 60, kbps: 8_000) else {
                throw XCTSkip("no \(codec) encoder here")
            }
            let got = expectation(description: "an IDR")
            got.assertForOverFulfill = false
            let first = FirstUnit()
            enc.onPacket = { d, idr, _ in
                if idr, first.set([UInt8](d)) { got.fulfill() }
            }
            let frame = try XCTUnwrap(SyntheticFrame.make(width: 1280, height: 720, index: 1))
            for i in 0..<3 { enc.encode(frame, pts: CMTime(value: Int64(i), timescale: 60), forceIDR: i == 0) }
            wait(for: [got], timeout: 5)
            let au = try XCTUnwrap(first.value)
            let nals = H264.split(au).map { Array(au[$0.0..<$0.1]) }
            if codec == .h264 {
                let sps = try XCTUnwrap(nals.first { $0.first.map { $0 & 0x1f == 7 } ?? false })
                let s = try XCTUnwrap(H264.readSPS(sps))
                XCTAssertEqual(s.restriction, .init(0, s.maxNumRefFrames + 1))
            } else {
                let vps = try XCTUnwrap(nals.first { ($0.first ?? 0) >> 1 & 0x3f == 32 })
                let sps = try XCTUnwrap(nals.first { ($0.first ?? 0) >> 1 & 0x3f == 33 })
                XCTAssertEqual(Self.hevcOrdering(vps, vps: true)?.1, 0)
                XCTAssertEqual(Self.hevcOrdering(sps, vps: false)?.1, 0)
            }
        }
    }
}

/// The first access unit the encoder hands out, from its thread.
private final class FirstUnit: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [UInt8]?
    var value: [UInt8]? { lock.withLock { v } }
    /// True the first time.
    func set(_ b: [UInt8]) -> Bool {
        lock.withLock {
            guard v == nil else { return false }
            v = b
            return true
        }
    }
}
