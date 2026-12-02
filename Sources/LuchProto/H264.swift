// H.264 sequence parameter sets, rewritten so that a decoder shows each picture as soon as it is decoded: luch-proto's
// h264.rs (luch-linux) in Swift, the same bits out for the same SPS in.
//
// A Luch stream has no B-frames and one reference frame (PROTOCOL.md 5): output order is decoding order. An SPS says so
// in its VUI (`bitstream_restriction`: `max_num_reorder_frames` 0), but VideoToolbox writes no VUI at all, and a decoder
// that is not told (Android's MediaCodec, GStreamer) may wait for its picture buffer to fill, up to four pictures,
// before it shows anything. Even when told, GStreamer's H.264 decoders before 1.30 keep a picture back while their
// buffer is full, and with `max_dec_frame_buffering` equal to the reference frames it is full after every picture.
//
// `lowDelaySPS` writes `max_num_reorder_frames` 0 and one picture more than the reference frames in
// `max_dec_frame_buffering`, leaving everything else of the SPS as it was. HEVC needs nothing: VideoToolbox's VPS and
// SPS already say `sps_max_num_reorder_pics` 0, and its picture buffer is larger than its references.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum H264 {
    /// The SPS fields read back, for the tests and for logs.
    public struct SPS: Equatable {
        public var profileIDC: UInt8
        public var levelIDC: UInt8
        public var picOrderCntType: UInt32
        public var maxNumRefFrames: UInt32
        public var widthMbs: UInt32
        public var heightMapUnits: UInt32
        public var vui: Bool
        /// `max_num_reorder_frames` and `max_dec_frame_buffering`, when the VUI has a bitstream restriction.
        public var restriction: Restriction?

        public struct Restriction: Equatable {
            public var reorder: UInt32
            public var buffering: UInt32
            public init(_ reorder: UInt32, _ buffering: UInt32) {
                self.reorder = reorder
                self.buffering = buffering
            }
        }
    }

    /// An SPS NAL unit (its header byte first, emulation prevention bytes in) rewritten for output without delay; nil
    /// when it needs nothing or is not one this reads (another NAL type, a damaged SPS, or one that says its pictures
    /// are reordered, which a Luch sender never does: it is left as it is).
    public static func lowDelaySPS(_ nal: [UInt8]) -> [UInt8]? {
        guard let h = nal.first, h & 0x1f == 7 else { return nil }
        let rbsp = unescape(nal[1...])
        guard let (sps, at) = parse(rbsp) else { return nil }
        let want = min(sps.maxNumRefFrames + 1, 16)
        if let r = sps.restriction {
            if r.reorder > 0 { return nil }
            if r.buffering >= want { return nil }
        }
        var w = BitWriter()
        w.copy(rbsp, 0, at.vuiFlag)
        w.put(1, 1)  // vui_parameters_present_flag
        if let r = at.restrictionFlag {
            // The VUI as it was up to its bitstream restriction.
            w.copy(rbsp, at.vuiFlag + 1, r)
        } else {
            // A VUI of its own: aspect ratio, overscan, video signal, chroma location, timing, NAL HRD, VCL HRD and
            // pic_struct all absent.
            w.put(0, 8)
        }
        let kept = at.restrictionKept ?? (1, 2, 1, 15, 15)
        w.put(1, 1)  // bitstream_restriction_flag
        w.put(kept.0, 1)  // motion_vectors_over_pic_boundaries_flag
        w.ue(kept.1)  // max_bytes_per_pic_denom
        w.ue(kept.2)  // max_bits_per_mb_denom
        w.ue(kept.3)  // log2_max_mv_length_horizontal
        w.ue(kept.4)  // log2_max_mv_length_vertical
        w.ue(0)  // max_num_reorder_frames
        w.ue(max(want, sps.restriction?.buffering ?? 0))  // max_dec_frame_buffering
        w.trailing()
        return [h] + escape(w.bytes)
    }

    /// An Annex-B access unit with each SPS in it made `lowDelaySPS`; nil when nothing in it changes, which is every
    /// access unit but the IDRs.
    public static func lowDelayAccessUnit(_ au: [UInt8]) -> [UInt8]? {
        let nals = split(au)
        guard nals.contains(where: { $0.0 < $0.1 && au[$0.0] & 0x1f == 7 }) else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(au.count + 8)
        var changed = false
        var last = 0
        for (s, e) in nals {
            if let new = lowDelaySPS(Array(au[s..<e])) {
                out += au[last..<s]
                out += new
                last = e
                changed = true
            }
        }
        out += au[last...]
        return changed ? out : nil
    }

    /// Reads an SPS NAL unit (header byte first).
    public static func readSPS(_ nal: [UInt8]) -> SPS? {
        guard let h = nal.first, h & 0x1f == 7 else { return nil }
        return parse(unescape(nal[1...]))?.0
    }

    /// The NAL units of an Annex-B access unit up to its first slice: where each starts (its header byte) and ends
    /// (before the next start code, trailing zero bytes left out). The first slice runs to the end.
    static func split(_ b: [UInt8]) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var i = 0
        while i + 3 <= b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if !out.isEmpty { out[out.count - 1].1 = i }
                let s = i + 3
                out.append((s, b.count))
                if s < b.count, (1...5).contains(b[s] & 0x1f) { break }
                i = s
            } else {
                i += 1
            }
        }
        for k in out.indices {
            while out[k].1 > out[k].0, b[out[k].1 - 1] == 0 { out[k].1 -= 1 }
        }
        return out
    }

    /// The RBSP of a NAL unit's payload: each 00 00 03 is 00 00.
    static func unescape(_ b: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var zeros = 0
        for x in b {
            if zeros >= 2, x == 3 {
                zeros = 0
                continue
            }
            zeros = x == 0 ? zeros + 1 : 0
            out.append(x)
        }
        return out
    }

    /// The payload of an RBSP: 00 00 before any byte up to 03 gets an 03 in between.
    static func escape(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count + 4)
        var zeros = 0
        for x in b {
            if zeros >= 2, x <= 3 {
                out.append(3)
                zeros = 0
            }
            zeros = x == 0 ? zeros + 1 : 0
            out.append(x)
        }
        return out
    }

    /// Where the parts rewritten start, in bits into the RBSP, and the restriction's other fields as they were.
    struct At {
        var vuiFlag: Int
        var restrictionFlag: Int?
        var restrictionKept: (UInt32, UInt32, UInt32, UInt32, UInt32)?
    }

    static func parse(_ rbsp: [UInt8]) -> (SPS, At)? {
        var r = BitReader(rbsp)
        guard let profile = r.bits(8), r.bits(8) != nil, let level = r.bits(8), r.ue() != nil else { return nil }
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            guard let chroma = r.ue() else { return nil }
            if chroma == 3 { guard r.bits(1) != nil else { return nil } }
            guard r.ue() != nil, r.ue() != nil, r.bits(1) != nil, let scaling = r.bits(1) else { return nil }
            if scaling == 1 {
                for i in 0..<(chroma == 3 ? 12 : 8) {
                    guard let present = r.bits(1) else { return nil }
                    if present == 1 { guard scalingList(&r, i < 6 ? 16 : 64) else { return nil } }
                }
            }
        }
        guard r.ue() != nil, let pocType = r.ue() else { return nil }  // log2_max_frame_num_minus4
        switch pocType {
        case 0:
            guard r.ue() != nil else { return nil }
        case 1:
            guard r.bits(1) != nil, r.se() != nil, r.se() != nil, let n = r.ue() else { return nil }
            for _ in 0..<min(n, 255) { guard r.se() != nil else { return nil } }
        case 2:
            break
        default:
            return nil
        }
        guard let refs = r.ue(), r.bits(1) != nil, let wm = r.ue(), let hm = r.ue(), let frameOnly = r.bits(1)
        else { return nil }
        if frameOnly == 0 { guard r.bits(1) != nil else { return nil } }
        guard r.bits(1) != nil, let crop = r.bits(1) else { return nil }
        if crop == 1 { for _ in 0..<4 { guard r.ue() != nil else { return nil } } }
        let vuiFlag = r.pos
        guard let vui = r.bits(1) else { return nil }
        var at = At(vuiFlag: vuiFlag)
        var restriction: SPS.Restriction?
        if vui == 1 {
            guard let aspect = r.bits(1) else { return nil }
            if aspect == 1 {
                guard let idc = r.bits(8) else { return nil }
                if idc == 255 { guard r.bits(32) != nil else { return nil } }
            }
            guard let overscan = r.bits(1) else { return nil }
            if overscan == 1 { guard r.bits(1) != nil else { return nil } }
            guard let signal = r.bits(1) else { return nil }
            if signal == 1 {
                guard r.bits(4) != nil, let colour = r.bits(1) else { return nil }
                if colour == 1 { guard r.bits(24) != nil else { return nil } }
            }
            guard let chromaLoc = r.bits(1) else { return nil }
            if chromaLoc == 1 { guard r.ue() != nil, r.ue() != nil else { return nil } }
            guard let timing = r.bits(1) else { return nil }
            if timing == 1 { guard r.bits(32) != nil, r.bits(32) != nil, r.bits(1) != nil else { return nil } }
            guard let nalHRD = r.bits(1) else { return nil }
            if nalHRD == 1 { guard hrd(&r) else { return nil } }
            guard let vclHRD = r.bits(1) else { return nil }
            if vclHRD == 1 { guard hrd(&r) else { return nil } }
            if nalHRD == 1 || vclHRD == 1 { guard r.bits(1) != nil else { return nil } }
            guard r.bits(1) != nil else { return nil }  // pic_struct_present_flag
            at.restrictionFlag = r.pos
            guard let flag = r.bits(1) else { return nil }
            if flag == 1 {
                guard let a = r.bits(1), let b = r.ue(), let c = r.ue(), let d = r.ue(), let e = r.ue(),
                      let reorder = r.ue(), let buffering = r.ue() else { return nil }
                at.restrictionKept = (a, b, c, d, e)
                restriction = SPS.Restriction(reorder, buffering)
            }
        }
        // What follows is rbsp_trailing_bits: a 1, then zeros to the byte's end.
        guard r.bits(1) == 1 else { return nil }
        return (SPS(profileIDC: UInt8(profile), levelIDC: UInt8(level), picOrderCntType: pocType,
                    maxNumRefFrames: refs, widthMbs: wm + 1, heightMapUnits: hm + 1, vui: vui == 1,
                    restriction: restriction), at)
    }

    private static func scalingList(_ r: inout BitReader, _ size: Int) -> Bool {
        var (last, next): (Int32, Int32) = (8, 8)
        for _ in 0..<size {
            if next != 0 {
                guard let d = r.se() else { return false }
                next = (last + d + 256) % 256
            }
            if next != 0 { last = next }
        }
        return true
    }

    private static func hrd(_ r: inout BitReader) -> Bool {
        guard let n = r.ue(), r.bits(8) != nil else { return false }
        for _ in 0..<(min(n, 31) + 1) {
            guard r.ue() != nil, r.ue() != nil, r.bits(1) != nil else { return false }
        }
        return r.bits(20) != nil  // four delay and offset lengths, 5 bits each
    }

    struct BitReader {
        let b: [UInt8]
        var pos = 0
        init(_ b: [UInt8]) { self.b = b }

        mutating func bit() -> UInt32? {
            guard pos / 8 < b.count else { return nil }
            let v = (b[pos / 8] >> (7 - UInt8(pos % 8))) & 1
            pos += 1
            return UInt32(v)
        }

        mutating func bits(_ n: Int) -> UInt32? {
            var v: UInt32 = 0
            for _ in 0..<n {
                guard let x = bit() else { return nil }
                v = v << 1 | x
            }
            return v
        }

        mutating func ue() -> UInt32? {
            var zeros = 0
            while true {
                guard let x = bit() else { return nil }
                if x == 1 { break }
                zeros += 1
                if zeros > 31 { return nil }
            }
            guard let rest = bits(zeros) else { return nil }
            return UInt32((UInt64(1) << zeros) - 1 + UInt64(rest))
        }

        mutating func se() -> Int32? {
            guard let k = ue().map(Int64.init) else { return nil }
            return Int32(k % 2 == 1 ? (k + 1) / 2 : -(k / 2))
        }
    }

    struct BitWriter {
        var bytes: [UInt8] = []
        var count = 0

        mutating func put(_ v: UInt32, _ n: Int) {
            for i in stride(from: n - 1, through: 0, by: -1) {
                if count % 8 == 0 { bytes.append(0) }
                if (v >> UInt32(i)) & 1 == 1 { bytes[bytes.count - 1] |= 0x80 >> UInt8(count % 8) }
                count += 1
            }
        }

        mutating func ue(_ v: UInt32) {
            let x = UInt64(v) + 1
            let len = 64 - x.leadingZeroBitCount
            put(0, len - 1)
            for i in stride(from: len - 1, through: 0, by: -1) { put(UInt32((x >> UInt64(i)) & 1), 1) }
        }

        /// Bits `from..<to` of `b`.
        mutating func copy(_ b: [UInt8], _ from: Int, _ to: Int) {
            for p in from..<to { put(UInt32((b[p / 8] >> (7 - UInt8(p % 8))) & 1), 1) }
        }

        mutating func trailing() {
            put(1, 1)
            while count % 8 != 0 { put(0, 1) }
        }
    }
}
