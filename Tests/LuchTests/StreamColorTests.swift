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
    private static let rows = #"[{"id":"sdr-screen-hdr-tv","codec":"video/hevc","sender":{"hdr":[],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10","hlg"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":false},{"id":"sdr-screen-sdr-tv","codec":"video/hevc","sender":{"hdr":[],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":[]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":false},{"id":"pq-screen-hdr10-tv","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"horizon-20-pro-like","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10","hlg","hdr10plus","dolby_vision"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"pq-screen-tv-without-hdr","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":[]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"pq-screen-hlg-only-tv","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hlg"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"pq-and-hlg-screen-hlg-tv","codec":"video/hevc","sender":{"hdr":["pq","hlg"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hlg"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"hlg","tone_map":false},{"id":"sender-order-wins-pq","codec":"video/hevc","sender":{"hdr":["pq","hlg"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hlg","hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"sender-order-wins-hlg","codec":"video/hevc","sender":{"hdr":["hlg","pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10","hlg"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"hlg","tone_map":false},{"id":"hdr10plus-alone-takes-pq","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10plus"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"dolby-vision-alone-no-pq","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["dolby_vision"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"android-number-only","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["5"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"old-receiver-true-is-hdr10","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":true},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"old-receiver-false","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":false},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"no-hdr-key","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60"},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"hdr-not-a-list","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":"hdr10"},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"decoder-not-10bit","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":false}}}},"want":"sdr","tone_map":true},{"id":"decoder-says-nothing-of-10bit","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true}}}},"want":"sdr","tone_map":true},{"id":"decoder-10bit-as-a-string","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":"true"}}}},"want":"sdr","tone_map":true},{"id":"no-decoder-for-the-codec","codec":"video/av01","sender":{"hdr":["pq"],"ten_bit":["video/hevc","video/av01"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"avc-stays-sdr","codec":"video/avc","sender":{"hdr":["pq"],"ten_bit":["video/hevc","video/avc"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/avc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"encoder-without-10bit","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":[]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"encoder-10bit-other-codec","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/av01"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/hevc":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"sdr","tone_map":true},{"id":"av1-10bit-pq","codec":"video/av01","sender":{"hdr":["pq"],"ten_bit":["video/av01"]},"welcome":{"hw":{"display":{"type":"tv","current":"1920x1080@60","hdr":["hdr10"]},"video":{"video/av01":{"max":"4096x2304","1080p60":true,"2160p60":true,"10bit":true}}}},"want":"pq","tone_map":false},{"id":"no-hw-at-all","codec":"video/hevc","sender":{"hdr":["pq"],"ten_bit":["video/hevc"]},"welcome":{},"want":"sdr","tone_map":true}]"#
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
        XCTAssertEqual(rows.count, 25)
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
    }

    func testTheStartsVideoBlockCarriesTheColour() throws {
        var video = StartVideoPayload(codec: "video/hevc", width: 1920, height: 1080, fps: 60)
        StreamColor.pq.put(in: &video)
        let data = try JSONEncoder().encode(video)
        let back = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(back["color"] as? NSDictionary,
                       ["primaries": "bt2020", "transfer": "pq", "matrix": "bt2020nc", "range": "limited", "bits": 10])
    }

    // MARK: - the bitstream says the same (VUI), read back by CoreMedia from the parameter sets

    private func parameterSets(_ codec: VideoCodec, _ color: StreamColor) throws -> CMFormatDescription {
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
        let au = try XCTUnwrap(unit)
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

    func testHDRCaptureIsTenBitBT2100PQ() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("HDR capture needs macOS 15") }
        let c = ScreenCapture.configuration(width: 3840, height: 2160, fps: 60, audio: false, color: .pq)
        XCTAssertEqual(c.captureDynamicRange, .hdrCanonicalDisplay)
        XCTAssertEqual(c.pixelFormat, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        XCTAssertEqual(c.colorSpaceName as String, CGColorSpace.itur_2100_PQ as String)
        XCTAssertEqual(c.colorMatrix as String, kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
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
