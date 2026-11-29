// AV1 for VideoToolbox: a frame comes as one temporal unit of OBUs in the low-overhead format (what MediaCodec,
// VA-API and NVENC put out, and what an IVF file holds), the sequence header in every key frame. VideoToolbox
// wants what an MP4 holds instead: an `av1C` record built from the sequence header in the format description,
// and samples of size-delimited OBUs without temporal delimiters.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import VideoToolbox

public enum AV1 {
    public static let sequenceHeader: UInt8 = 1
    public static let temporalDelimiter: UInt8 = 2
    public static let padding: UInt8 = 15

    /// One OBU of a temporal unit: its type and its bytes, header included.
    public struct OBU: Equatable {
        public var type: UInt8
        public var bytes: [UInt8]
        /// Where the payload starts within `bytes` (after the header, its extension and the size).
        public var payloadOffset: Int
        public var hasSizeField: Bool

        public var payload: ArraySlice<UInt8> { bytes[payloadOffset...] }
    }

    /// What the sequence header says, as far as `av1C` and the picture size need it.
    public struct SequenceHeader: Equatable {
        public var profile: UInt8 = 0
        public var level: UInt8 = 0
        public var tier: UInt8 = 0
        public var highBitDepth = false
        public var twelveBit = false
        public var monochrome = false
        public var subsamplingX = true
        public var subsamplingY = true
        public var chromaSamplePosition: UInt8 = 0
        public var fullRange = false
        public var colorPrimaries: UInt8 = 2
        public var transfer: UInt8 = 2
        public var matrix: UInt8 = 2
        public var width = 0
        public var height = 0
    }

    // MARK: - OBUs

    /// Reads a leb128 number at `offset`; nil past the end or longer than eight bytes.
    static func leb128(_ data: [UInt8], at offset: Int) -> (value: Int, length: Int)? {
        var value = 0
        for i in 0..<8 {
            guard offset + i < data.count else { return nil }
            let byte = data[offset + i]
            value |= Int(byte & 0x7F) << (7 * i)
            if byte & 0x80 == 0 { return (value, i + 1) }
        }
        return nil
    }

    static func leb128(_ value: Int) -> [UInt8] {
        var out: [UInt8] = []
        var rest = value
        repeat {
            var byte = UInt8(rest & 0x7F)
            rest >>= 7
            if rest > 0 { byte |= 0x80 }
            out.append(byte)
        } while rest > 0
        return out
    }

    /// Splits a temporal unit into its OBUs. An OBU without a size field runs to the end, as the format allows
    /// for the last one; a truncated unit gives the OBUs before the break.
    public static func obus(_ data: [UInt8]) -> [OBU] {
        var out: [OBU] = []
        var i = 0
        while i < data.count {
            let header = data[i]
            guard header & 0x80 == 0 else { break }  // the forbidden bit
            let type = (header >> 3) & 0x0F
            let hasExtension = header & 0x04 != 0
            let hasSize = header & 0x02 != 0
            var at = i + 1 + (hasExtension ? 1 : 0)
            guard at <= data.count else { break }
            let end: Int
            if hasSize {
                guard let size = leb128(data, at: at) else { break }
                at += size.length
                end = at + size.value
                guard end <= data.count else { break }
            } else {
                end = data.count
            }
            out.append(
                OBU(
                    type: type, bytes: Array(data[i..<end]), payloadOffset: at - i, hasSizeField: hasSize))
            i = end
        }
        return out
    }

    /// The temporal unit as a VideoToolbox sample: temporal delimiters and padding out, every OBU with a size
    /// field (ISO/IEC 14496-12 AV1 binding, section 2.4). Also gives the sequence header OBU when there is one.
    public static func sample(_ data: [UInt8]) -> (sample: [UInt8], sequenceHeader: [UInt8]?) {
        var sample: [UInt8] = []
        sample.reserveCapacity(data.count + 8)
        var header: [UInt8]?
        for obu in obus(data) {
            if obu.type == temporalDelimiter || obu.type == padding { continue }
            let sized = withSizeField(obu)
            if obu.type == sequenceHeader, header == nil { header = sized }
            sample.append(contentsOf: sized)
        }
        return (sample, header)
    }

    static func withSizeField(_ obu: OBU) -> [UInt8] {
        if obu.hasSizeField { return obu.bytes }
        let headerLength = obu.payloadOffset
        var out = Array(obu.bytes[0..<headerLength])
        out[0] |= 0x02
        out.append(contentsOf: leb128(obu.bytes.count - headerLength))
        out.append(contentsOf: obu.payload)
        return out
    }

    // MARK: - the sequence header

    private struct Bits {
        let data: ArraySlice<UInt8>
        var position = 0
        var overrun = false

        init(_ data: ArraySlice<UInt8>) { self.data = data }

        mutating func bit() -> Int {
            let index = data.startIndex + position / 8
            guard index < data.endIndex else {
                overrun = true
                return 0
            }
            let value = Int((data[index] >> (7 - UInt8(position % 8))) & 1)
            position += 1
            return value
        }

        mutating func read(_ count: Int) -> Int {
            var value = 0
            for _ in 0..<count { value = (value << 1) | bit() }
            return value
        }

        mutating func flag() -> Bool { bit() == 1 }

        mutating func uvlc() -> Int {
            var zeros = 0
            while bit() == 0, !overrun {
                zeros += 1
                if zeros >= 32 { return Int(UInt32.max) }
            }
            return read(zeros) + (1 << zeros) - 1
        }
    }

    /// Parses the sequence header OBU's payload (AV1 spec 5.5); nil when it is cut short.
    public static func parseSequenceHeader(_ payload: ArraySlice<UInt8>) -> SequenceHeader? {
        var b = Bits(payload)
        var s = SequenceHeader()
        s.profile = UInt8(b.read(3))
        _ = b.flag()  // still_picture
        let reduced = b.flag()
        if reduced {
            s.level = UInt8(b.read(5))
        } else {
            var decoderModel = false
            var bufferDelayLength = 0
            if b.flag() {  // timing_info_present_flag
                _ = b.read(32)
                _ = b.read(32)
                if b.flag() { _ = b.uvlc() }  // equal_picture_interval
                decoderModel = b.flag()
                if decoderModel {
                    bufferDelayLength = b.read(5) + 1
                    _ = b.read(32)
                    _ = b.read(5)
                    _ = b.read(5)
                }
            }
            let displayDelay = b.flag()
            let operatingPoints = b.read(5) + 1
            for i in 0..<operatingPoints {
                _ = b.read(12)  // operating_point_idc
                let level = b.read(5)
                let tier = level > 7 ? b.read(1) : 0
                if i == 0 {
                    s.level = UInt8(level)
                    s.tier = UInt8(tier)
                }
                if decoderModel, b.flag() {
                    _ = b.read(bufferDelayLength)
                    _ = b.read(bufferDelayLength)
                    _ = b.flag()
                }
                if displayDelay, b.flag() { _ = b.read(4) }
            }
        }
        let widthBits = b.read(4) + 1
        let heightBits = b.read(4) + 1
        s.width = b.read(widthBits) + 1
        s.height = b.read(heightBits) + 1
        if !reduced, b.flag() {  // frame_id_numbers_present_flag
            _ = b.read(4)
            _ = b.read(3)
        }
        _ = b.read(3)  // 128x128 superblocks, filter intra, intra edge filter
        if !reduced {
            _ = b.read(4)  // interintra compound, masked compound, warped motion, dual filter
            let orderHint = b.flag()
            if orderHint { _ = b.read(2) }  // jnt_comp, ref_frame_mvs
            let forceScreenContent = b.flag() ? 2 : b.read(1)
            if forceScreenContent > 0, !b.flag() { _ = b.read(1) }  // seq_choose_integer_mv, else force it
            if orderHint { _ = b.read(3) }
        }
        _ = b.read(3)  // superres, cdef, restoration
        colorConfig(&b, &s)
        return b.overrun ? nil : s
    }

    private static func colorConfig(_ b: inout Bits, _ s: inout SequenceHeader) {
        s.highBitDepth = b.flag()
        if s.profile == 2, s.highBitDepth { s.twelveBit = b.flag() }
        s.monochrome = s.profile == 1 ? false : b.flag()
        if b.flag() {  // color_description_present_flag
            s.colorPrimaries = UInt8(b.read(8))
            s.transfer = UInt8(b.read(8))
            s.matrix = UInt8(b.read(8))
        }
        if s.monochrome {
            s.fullRange = b.flag()
            s.subsamplingX = true
            s.subsamplingY = true
            return
        }
        if s.colorPrimaries == 1, s.transfer == 13, s.matrix == 0 {  // sRGB: 4:4:4, full range
            s.fullRange = true
            s.subsamplingX = false
            s.subsamplingY = false
            return
        }
        s.fullRange = b.flag()
        switch s.profile {
        case 0:
            s.subsamplingX = true
            s.subsamplingY = true
        case 1:
            s.subsamplingX = false
            s.subsamplingY = false
        default:
            if s.twelveBit {
                s.subsamplingX = b.flag()
                s.subsamplingY = s.subsamplingX ? b.flag() : false
            } else {
                s.subsamplingX = true
                s.subsamplingY = false
            }
        }
        if s.subsamplingX, s.subsamplingY { s.chromaSamplePosition = UInt8(b.read(2)) }
    }

    // MARK: - av1C and the format description

    /// The `av1C` record (AV1 ISOBMFF binding, section 2.3): four bytes from the sequence header, then the
    /// sequence header OBU itself as the one config OBU.
    public static func av1C(_ s: SequenceHeader, sequenceHeaderOBU: [UInt8]) -> [UInt8] {
        let flags: [Bool] = [
            s.tier != 0, s.highBitDepth, s.twelveBit, s.monochrome, s.subsamplingX, s.subsamplingY,
        ]
        var third: UInt8 = 0
        for (index, on) in flags.enumerated() where on { third |= 0x80 >> UInt8(index) }
        third |= s.chromaSamplePosition & 0x03
        return [0x81, (s.profile << 5) | (s.level & 0x1F), third, 0] + sequenceHeaderOBU
    }

    /// The format description for a stream whose sequence header OBU (with its size field) is `obu`.
    public static func formatDescription(sequenceHeaderOBU obu: [UInt8]) -> CMVideoFormatDescription? {
        guard let parsed = obus(obu).first, parsed.type == sequenceHeader,
            let header = parseSequenceHeader(parsed.payload)
        else { return nil }
        var extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [
                "av1C": Data(av1C(header, sequenceHeaderOBU: obu))
            ],
            kCMFormatDescriptionExtension_FullRangeVideo: header.fullRange,
        ]
        if header.colorPrimaries == 1 {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] =
                kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        }
        if header.transfer == 1 {
            extensions[kCMFormatDescriptionExtension_TransferFunction] =
                kCMFormatDescriptionTransferFunction_ITU_R_709_2
        }
        if header.matrix == 1 {
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] =
                kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        }
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_AV1,
            width: Int32(header.width), height: Int32(header.height),
            extensions: extensions as CFDictionary, formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    /// Hardware AV1 decoding on this device (Apple silicon from M3 and A17 Pro on).
    public static var hardwareDecode: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) }
}
