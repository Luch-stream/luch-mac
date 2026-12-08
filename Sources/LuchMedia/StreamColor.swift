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

    /// Puts the block into a start's `video` (kept among its extra keys, which the typed model carries as they are).
    public func put(in video: inout StartVideoPayload) {
        video.extra["color"] = json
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
