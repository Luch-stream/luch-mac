// The colour of a mirror's picture (PROTOCOL.md 4, start.video.color): SDR BT.709 unless the screen here is HDR, the
// codec is HEVC or AV1 in 10 bits on both ends and the TV's screen shows the transfer. The rows are luch-parity's
// spec/hdr.json, which luchd and luch-win answer with the same rule.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import CoreGraphics
import ScreenCaptureKit
import CoreVideo
import XCTest
import LuchEngine
import LuchMedia
import LuchProto
import LuchReceive

final class StreamColorTests: XCTestCase {
    /// luch-parity spec/hdr.json `cases` and `colors`.
    private static let rows = #"[{"id":"sdr-screen-hdr-tv","codec":"video/hevc","sender":{"hdr":[],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10","hlg"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":false},{"id":"sdr-screen-sdr-tv","codec":"video/hevc","sender":{"hdr":[],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":[]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":false},{"id":"pq-screen-hdr10-tv","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"horizon-20-pro-like","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10","hlg","hdr10plus","dolby_vision"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"pq-screen-tv-without-hdr","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":[]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"pq-screen-hlg-only-tv","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hlg"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"pq-and-hlg-screen-hlg-tv","codec":"video/hevc","sender":{"hdr":["pq","hlg"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hlg"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"hlg","tone_map":false},{"id":"sender-order-wins-pq","codec":"video/hevc","sender":{"hdr":["pq","hlg"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hlg","hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"sender-order-wins-hlg","codec":"video/hevc","sender":{"hdr":["hlg","pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10","hlg"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"hlg","tone_map":false},{"id":"hdr10plus-alone-takes-pq","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10plus"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"dolby-vision-alone-no-pq","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["dolby_vision"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"android-number-only","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["5"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"old-receiver-true-is-hdr10","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":true},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"mixed-list-keeps-the-strings","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10",5]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"old-receiver-false","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":false},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"no-hdr-key","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60"},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"hdr-not-a-list","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":"hdr10"},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"decoder-not-10bit","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":false}}}},"want":"sdr","tone_map":true},{"id":"decoder-says-nothing-of-10bit","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true}}}},"want":"sdr","tone_map":true},{"id":"decoder-10bit-as-a-string","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":"true"}}}},"want":"sdr","tone_map":true},{"id":"no-decoder-for-the-codec","codec":"video/av01","sender":{"hdr":["pq"],"ten_bit":["video/hevc","video/av01"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"avc-stays-sdr","codec":"video/avc","sender":{"hdr":["pq"],"ten_bit":["video/hevc","video/avc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/avc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"encoder-without-10bit","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":[]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"encoder-10bit-other-codec","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/av01"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"av1-10bit-pq","codec":"video/av01","sender":{"hdr":["pq"],"ten_bit":["video/av01"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/av01":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"no-hw-at-all","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{},"want":"sdr","tone_map":true},{"id":"hlg-via-av1","codec":"video/av01","sender":{"hdr":["hlg"],"ten_bit":["video/av01"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hlg"]},"video":{"video/av01":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"hlg","tone_map":false}]"#
    private static let colors = #"{"sdr":{"primaries":"bt709","transfer":"bt709","matrix":"bt709","range":"limited","bits":8},"pq":{"primaries":"bt2020","transfer":"pq","matrix":"bt2020nc","range":"limited","bits":10},"hlg":{"primaries":"bt2020","transfer":"hlg","matrix":"bt2020nc","range":"limited","bits":10}}"#

    private func caps(_ welcome: [String: Any]) -> ReceiverCaps? {
        var w = welcome
        w["t"] = "welcome"
        w["name"] = "tv"
        return ReceiverCaps(welcome: message(w))
    }

    func testEveryRowOfTheParityTable() throws {
        let rows = try JSONSerialization.jsonObject(with: Data(Self.rows.utf8)) as! [[String: Any]]
        let colors = try JSONSerialization.jsonObject(with: Data(Self.colors.utf8)) as! [String: [String: Any]]
        XCTAssertEqual(rows.count, 27)
        for row in rows {
            let id = row["id"] as! String
            let sender = row["sender"] as! [String: [String]]
            let choice = StreamColor.choose(caps: caps(row["welcome"] as! [String: Any]), codec: row["codec"] as! String,
                                            screen: sender["hdr"]!, tenBit: sender["ten_bit"]!)
            let want = colors[row["want"] as! String]!
            XCTAssertEqual(choice.color.dictionary as NSDictionary, want as NSDictionary, id)
            XCTAssertEqual(choice.toneMap, row["tone_map"] as! Bool, id)
            XCTAssertFalse(choice.why.isEmpty, id)
        }
    }

    func testTheWelcomesTenBitFlagIsRead() {
        let c = caps(["hw": ["video": ["video/hevc": ["max": "3840x2160", "10bit": true]]]])
        XCTAssertEqual(c?.video["video/hevc"]?.tenBit, true)
    }

    func testTheWelcomesHDRListAndAnOldBoolean() {
        XCTAssertEqual(caps(["hw": ["display": ["hdr": ["hdr10", "hlg"]]]])?.hdrTypes, ["hdr10", "hlg"])
        XCTAssertEqual(caps(["hw": ["display": ["hdr": true]]])?.hdrTypes, ["hdr10"])
        XCTAssertEqual(caps(["hw": ["display": ["hdr": false]]])?.hdrTypes, [])
        XCTAssertEqual(caps(["hw": [:]])?.hdrTypes, [])
        // A number among the names (an Android type not named yet sent as a number): the names still read.
        XCTAssertEqual(caps(["hw": ["display": ["hdr": ["hdr10", 5, "hlg"]]]])?.hdrTypes, ["hdr10", "hlg"])
    }

    func testTheStartsVideoBlockCarriesTheColour() throws {
        var video = StartVideoPayload(codec: "video/hevc", width: 1920, height: 1080, fps: 60)
        StreamColor.hlg.put(in: &video)
        let data = try JSONEncoder().encode(video)
        let back = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(back["color"] as? NSDictionary,
                       ["primaries": "bt2020", "transfer": "hlg", "matrix": "bt2020nc", "range": "limited", "bits": 10])
    }

    // MARK: - the bitstream says the same (VUI), read back by CoreMedia from the parameter sets

    /// The payload types of an SEI NAL's messages (ISO/IEC 23008-2 7.3.5), emulation prevention bytes taken out.
    private static func seiTypes(_ nal: [UInt8]) -> [Int] {
        var raw: [UInt8] = []
        for b in nal.dropFirst(2) {
            if b == 3, raw.count >= 2, raw[raw.count - 1] == 0, raw[raw.count - 2] == 0 { continue }
            raw.append(b)
        }
        var at = 0, out: [Int] = []
        func value() -> Int? {
            var v = 0
            while at < raw.count, raw[at] == 0xff { v += 255; at += 1 }
            guard at < raw.count else { return nil }
            v += Int(raw[at]); at += 1
            return v
        }
        while at < raw.count, raw[at] != 0x80, let type = value(), let size = value() {
            out.append(type)
            at += size
        }
        return out
    }

    private func keyFrame(_ codec: VideoCodec, _ color: StreamColor) throws -> Data {
        let encoder = try XCTUnwrap(VideoEncoder(codec: codec, width: 640, height: 360, fps: 30, kbps: 2000,
                                                 color: color))
        let done = expectation(description: "a key frame")
        var unit: Data?
        encoder.onPacket = { data, key, _ in
            if key, unit == nil { unit = data; done.fulfill() }
        }
        for i in 0..<3 {
            let frame = try XCTUnwrap(SyntheticFrame.make(width: 640, height: 360, index: i))
            encoder.encode(frame, pts: CMTime(value: CMTimeValue(i), timescale: 30), forceIDR: i == 0)
        }
        wait(for: [done], timeout: 10)
        return try XCTUnwrap(unit)
    }

    private func parameterSets(_ codec: VideoCodec, _ color: StreamColor) throws -> CMFormatDescription {
        let au = try keyFrame(codec, color)
        // The receiver's own reading: the parameter sets leading the key frame, made into a format description.
        let sets = AnnexB.avcc([UInt8](au), codec: codec == .h264 ? .avc : .hevc).parameterSets
        return try XCTUnwrap(AnnexB.formatDescription(codec: codec == .h264 ? .avc : .hevc, parameterSets: sets))
    }

    private func said(_ f: CMFormatDescription, _ key: CFString) -> String? {
        CMFormatDescriptionGetExtension(f, extensionKey: key) as? String
    }

    func testH264SaysBT709LimitedInItsVUI() throws {
        let f = try parameterSets(.h264, .sdr)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_ColorPrimaries), kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_TransferFunction), kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_YCbCrMatrix), kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)
        XCTAssertNotEqual(CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool, true)
    }

    func testHEVCSaysBT709LimitedInItsVUI() throws {
        let f = try parameterSets(.hevc, .sdr)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_ColorPrimaries), kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_TransferFunction), kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_YCbCrMatrix), kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)
    }

    func testHDRGoesAsHEVCMain10WithPQAndBT2020() throws {
        guard VideoEncoder.supportsTenBit(.hevc) else { throw XCTSkip("no 10-bit HEVC encoder on this Mac") }
        let f = try parameterSets(.hevc, .pq)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_ColorPrimaries), kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_TransferFunction), kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_YCbCrMatrix), kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String)
        XCTAssertEqual((CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber)?.intValue, 10)
    }

    func testHLGToo() throws {
        guard VideoEncoder.supportsTenBit(.hevc) else { throw XCTSkip("no 10-bit HEVC encoder on this Mac") }
        let f = try parameterSets(.hevc, .hlg)
        XCTAssertEqual(said(f, kCMFormatDescriptionExtension_TransferFunction), kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
    }

    // MARK: - what ScreenCaptureKit is asked for

    func testSDRCaptureIsSRGBConvertedWithBT709() {
        let c = ScreenCapture.configuration(width: 1920, height: 1080, fps: 60, audio: false, color: .sdr)
        XCTAssertEqual(c.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(c.colorSpaceName as String, CGColorSpace.sRGB as String)
        XCTAssertEqual(c.colorMatrix as String, CGDisplayStream.yCbCrMatrix_ITU_R_709_2 as String)
        if #available(macOS 15.0, *) { XCTAssertEqual(c.captureDynamicRange, .SDR) }
    }

    /// HDR capture is Apple's own HDR10 recording preset (macOS 26), not a matrix ScreenCaptureKit might not take:
    /// 10-bit 4:2:0, BT.2100 PQ, the BT.2020 matrix, as the preset itself sets them.
    func testHDRCaptureIsApplesHDR10Preset() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("the HDR10 recording preset needs macOS 26") }
        let preset = SCStreamConfiguration(preset: .captureHDRRecordingPreservedSDRHDR10)
        let c = ScreenCapture.configuration(width: 3840, height: 2160, fps: 60, audio: false, color: .pq)
        XCTAssertEqual(c.captureDynamicRange, preset.captureDynamicRange)
        XCTAssertEqual(c.pixelFormat, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        XCTAssertEqual(c.pixelFormat, preset.pixelFormat)
        XCTAssertEqual(c.colorSpaceName as String, CGColorSpace.itur_2100_PQ as String)
        XCTAssertEqual(c.colorMatrix as String, kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
        XCTAssertEqual(c.colorMatrix as String, preset.colorMatrix as String)
        XCTAssertEqual([c.width, c.height], [3840, 2160])
    }

    /// Only a screen that really shows HDR offers it: an XDR or HDR display (EDR headroom of 4 or more, or reference
    /// rendering), not an SDR panel whose brightness leaves a little headroom.
    func testOnlyARealHDRDisplayOffersHDR() {
        XCTAssertTrue(ScreenCapture.showsHDR(potential: 16, reference: 0))      // a MacBook Pro's XDR display
        XCTAssertTrue(ScreenCapture.showsHDR(potential: 1.5, reference: 16))   // reference rendering on
        XCTAssertFalse(ScreenCapture.showsHDR(potential: 2, reference: 0))     // an SDR panel's brightness headroom
        XCTAssertFalse(ScreenCapture.showsHDR(potential: 1, reference: 0))
    }

    /// HDR10's static metadata: the start's hdr_meta and the SEI in the stream say the same mastering display.
    func testTheMasteringDisplaySEIIsAPrefixSEIWithPayload137() throws {
        let sei = try XCTUnwrap(VideoEncoder.masteringSEI(StreamColor.pq))
        XCTAssertEqual(Array(sei.prefix(4)), [0x4E, 0x01, 137, 24])
        XCTAssertEqual(sei.last, 0x80)
        XCTAssertEqual(Self.seiTypes([UInt8](sei)), [137])
        XCTAssertNil(VideoEncoder.masteringSEI(.sdr))
    }

    func testHDR10SaysItsMasteringDisplayInStartAndStream() throws {
        var video = StartVideoPayload(codec: "video/hevc", width: 3840, height: 2160, fps: 60)
        StreamColor.pq.put(in: &video)
        let back = try JSONSerialization.jsonObject(with: JSONEncoder().encode(video)) as! [String: Any]
        let meta = try XCTUnwrap((back["color"] as? [String: Any])?["hdr_meta"] as? [String: Any])
        let mastering = try XCTUnwrap(meta["mastering"] as? [String: Any])
        XCTAssertEqual(mastering["max_nits"] as? Int, 1000)
        XCTAssertEqual(mastering["g"] as? [Double], [0.265, 0.69])
        XCTAssertNil(StreamColor.sdr.hdrMeta)
        XCTAssertNil(StreamColor.hlg.hdrMeta)
        // ISO/IEC 23008-2 D.2.28: G, B, R, white point in 0.00002, max and min luminance in 0.0001 cd/m², big-endian.
        let mdcv = try XCTUnwrap(StreamColor.pq.masteringDisplay)
        XCTAssertEqual(mdcv.count, 24)
        XCTAssertEqual(mdcv.prefix(2), Data([0x33, 0xC2]))   // G x 0.265 = 13250
        XCTAssertEqual(mdcv.subdata(in: 16..<20), Data([0x00, 0x98, 0x96, 0x80]))  // 1000 cd/m²
        guard VideoEncoder.supportsTenBit(.hevc) else { throw XCTSkip("no 10-bit HEVC encoder on this Mac") }
        let au = try keyFrame(.hevc, .pq)
        // A prefix SEI (NAL 39) carrying mastering_display_colour_volume (payload 137).
        // A prefix SEI (NAL 39) carrying mastering_display_colour_volume (payload 137) among its messages.
        let types = AnnexB.nalUnits([UInt8](au)).filter { ($0[0] >> 1) & 0x3f == 39 }.flatMap(Self.seiTypes)
        XCTAssertTrue(types.contains(137), "no mastering display SEI, only \(types)")
    }

    /// The night-warmth pass works on 8-bit chroma: a 10-bit HDR frame is left as it is, not scrambled.
    func testWarmthLeavesATenBitFrameAlone() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nil, &buffer),
                       kCVReturnSuccess)
        let b = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(b, [])
        let chroma = CVPixelBufferGetBaseAddressOfPlane(b, 1)!.assumingMemoryBound(to: UInt16.self)
        for i in 0..<(CVPixelBufferGetBytesPerRowOfPlane(b, 1) / 2 * CVPixelBufferGetHeightOfPlane(b, 1)) {
            chroma[i] = 512 << 6
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        WarmFilter.apply(b, strength: 1)
        CVPixelBufferLockBaseAddress(b, [])
        XCTAssertEqual(chroma[0], 512 << 6)
        XCTAssertEqual(chroma[1], 512 << 6)
        CVPixelBufferUnlockBaseAddress(b, [])
    }
}
