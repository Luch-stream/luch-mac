// The colour of a mirror's picture (PROTOCOL.md 4, start.video.color): what the encoder writes into the stream (VUI)
// and the start says, the same three ways on every sender: SDR BT.709, HDR10 (PQ) and HLG.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreVideo
import Foundation
import LuchProto
import VideoToolbox

public struct StreamColor: Equatable, Sendable, CustomStringConvertible {
    public var primaries: String
    public var transfer: String
    public var matrix: String
    public var range: String
    public var bits: Int

    /// SDR BT.709, limited range, 8 bits: every picture that is not HDR.
    public static let sdr = StreamColor(primaries: "bt709", transfer: "bt709", matrix: "bt709", range: "limited", bits: 8)
    /// HDR10: BT.2020, PQ (SMPTE ST 2084), 10 bits.
    public static let pq = StreamColor(primaries: "bt2020", transfer: "pq", matrix: "bt2020nc", range: "limited", bits: 10)
    /// HLG (ARIB STD-B67), BT.2020, 10 bits.
    public static let hlg = StreamColor(primaries: "bt2020", transfer: "hlg", matrix: "bt2020nc", range: "limited", bits: 10)

    public var isHDR: Bool { transfer == "pq" || transfer == "hlg" }

    public var description: String { "\(primaries)/\(transfer)/\(matrix) \(range) \(bits)-bit" }

    /// The `color` block of `start.video`.
    public var dictionary: [String: Any] {
        ["primaries": primaries, "transfer": transfer, "matrix": matrix, "range": range, "bits": bits]
    }

    public var json: JSONValue {
        .object(["primaries": .string(primaries), "transfer": .string(transfer), "matrix": .string(matrix),
                 "range": .string(range), "bits": .int(bits)])
    }

    /// HDR10's static metadata as the start says it (`hdr_meta`, PROTOCOL.md 4): the mastering display, taken to be
    /// the Mac's own XDR panel (Display P3, D65, 1000 cd/m² sustained). MaxCLL and MaxFALL are not known for a live
    /// screen and are left out. nil for SDR and HLG.
    public var hdrMeta: [String: JSONValue]? {
        guard transfer == "pq" else { return nil }
        let m = Self.mastering
        func xy(_ p: (Double, Double)) -> JSONValue { .array([.double(p.0), .double(p.1)]) }
        return ["mastering": .object(["r": xy(m.r), "g": xy(m.g), "b": xy(m.b), "white": xy(m.white),
                                      "max_nits": .int(m.maxNits), "min_nits": .double(m.minNits)])]
    }

    /// The same as `hdrMeta` for VideoToolbox's mastering display SEI (ISO/IEC 23008-2 D.2.28): G, B, R and the
    /// white point in units of 0.00002, the luminance range in 0.0001 cd/m², big-endian. nil but for PQ.
    public var masteringDisplay: Data? {
        guard transfer == "pq" else { return nil }
        let m = Self.mastering
        var d = Data()
        func u16(_ v: Double) { let n = UInt16((v / 0.00002).rounded()); d.append(UInt8(n >> 8)); d.append(UInt8(n & 0xff)) }
        func u32(_ v: UInt32) { d.append(contentsOf: [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]) }
        for p in [m.g, m.b, m.r, m.white] { u16(p.0); u16(p.1) }
        u32(UInt32(m.maxNits) * 10_000)
        u32(UInt32((m.minNits * 10_000).rounded()))
        return d
    }

    private static let mastering = (r: (0.68, 0.32), g: (0.265, 0.69), b: (0.15, 0.06), white: (0.3127, 0.329),
                                    maxNits: 1000, minNits: 0.0005)

    /// Puts the block into a start's `video` (kept among its extra keys, which the typed model carries as they are),
    /// with `hdr_meta` for HDR10.
    public func put(in video: inout StartVideoPayload) {
        guard case var .object(block) = json else { return }
        if let meta = hdrMeta { block["hdr_meta"] = .object(meta) }
        video.extra["color"] = .object(block)
    }

    // MARK: - VideoToolbox

    var vtPrimaries: CFString {
        primaries == "bt2020" ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2
    }

    var vtTransfer: CFString {
        switch transfer {
        case "pq": return kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case "hlg": return kCVImageBufferTransferFunction_ITU_R_2100_HLG
        default: return kCVImageBufferTransferFunction_ITU_R_709_2
        }
    }

    var vtMatrix: CFString {
        matrix == "bt2020nc" ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2
    }

    /// The pixel format the encoder takes and the capture gives: 4:2:0 video range, 8 or 10 bits.
    public var pixelFormat: OSType {
        bits == 10 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    // MARK: - ScreenCaptureKit

    /// The colour space ScreenCaptureKit renders into: sRGB for SDR (the Mac's own look, in BT.709's primaries),
    /// BT.2100 for HDR.
    public var captureColorSpace: CFString {
        switch transfer {
        case "pq": return CGColorSpace.itur_2100_PQ
        case "hlg": return CGColorSpace.itur_2100_HLG
        default: return CGColorSpace.sRGB
        }
    }

    /// The YCbCr matrix ScreenCaptureKit converts with.
    public var captureMatrix: CFString {
        matrix == "bt2020nc" ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : CGDisplayStream.yCbCrMatrix_ITU_R_709_2
    }
}
