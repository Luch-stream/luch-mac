// MPEG-2 transport stream as a Wi-Fi Display sink wants it (WFD Technical Specification v2.1, Appendix D; H.222.0),
// and its RTP packets (RFC 2250, payload type 33). The same as luchd/src/tv/wfd/ts.rs.
//
// The layout is AOSP's (frameworks/av/media/libstagefright/wifi-display, TSPacketizer), which every sink is tested
// against: PMT on 0x0100, the PCR on a PID of its own (0x1000), video on 0x1011, audio on 0x1100, and the PSI at
// version 1 (sinks built on AOSP's player keep a black screen on a version 0 they think they have already seen). One
// PES per access unit, each with an access unit delimiter in front (H.222.0 2.14).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum TS {
    public static let size = 188
    static let sync: UInt8 = 0x47
    public static let patPID: UInt16 = 0x0000
    public static let pmtPID: UInt16 = 0x0100
    public static let pcrPID: UInt16 = 0x1000
    public static let videoPID: UInt16 = 0x1011
    public static let audioPID: UInt16 = 0x1100
    public static let nullPID: UInt16 = 0x1fff
    /// The PSI's version_number: 1, as AOSP sends it.
    public static let psiVersion: UInt8 = 1
    /// MPEG-TS stream types: H.264, H.265, and LPCM as WFD has it (0x83, not Blu-ray's 0x80).
    public static let stH264: UInt8 = 0x1b
    public static let stH265: UInt8 = 0x24
    public static let stLPCM: UInt8 = 0x83
    /// 10 ms of LPCM, the unit of one audio PES: 480 stereo frames of 16 bits.
    public static let lpcmSamples = 480
    public static let lpcmBytes = lpcmSamples * 4
    /// TS packets per RTP packet: 7 x 188 = 1316 bytes, under any Wi-Fi MTU.
    public static let perRTP = 7
    /// RTP payload type of MPEG-2 TS (RFC 3551).
    public static let ptMP2T: UInt8 = 33

    static let pusi: UInt8 = 0x40
    static let afcPayload: UInt8 = 0x10
    static let afcAdapt: UInt8 = 0x20
    static let afcBoth: UInt8 = 0x30

    /// MPEG-2's CRC-32 (polynomial 0x04C11DB7, not reflected, no final XOR) of a PSI section.
    public static func crc32<C: Collection>(_ data: C) -> UInt32 where C.Element == UInt8 {
        var crc: UInt32 = 0xffff_ffff
        for b in data {
            crc ^= UInt32(b) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04c1_1db7 : crc << 1 }
        }
        return crc
    }

    /// A PTS in the 5 bytes of a PES header ('0010' prefix, marker bits).
    public static func ptsBytes(_ pts: UInt64) -> [UInt8] {
        let p = pts & ((1 << 33) - 1)
        return [0x21 | UInt8((p >> 29) & 0x0e), UInt8((p >> 22) & 0xff), 0x01 | UInt8((p >> 14) & 0xfe),
                UInt8((p >> 7) & 0xff), 0x01 | UInt8((p << 1) & 0xfe)]
    }

    /// A PCR (27 MHz) in the 6 bytes of an adaptation field: 33-bit base at 90 kHz, 6 reserved bits, 9-bit extension.
    public static func pcrBytes(_ pcr27: UInt64) -> [UInt8] {
        let base = (pcr27 / 300) & ((1 << 33) - 1)
        let ext = pcr27 % 300
        return [UInt8((base >> 25) & 0xff), UInt8((base >> 17) & 0xff), UInt8((base >> 9) & 0xff),
                UInt8((base >> 1) & 0xff), UInt8((base & 1) << 7) | 0x7e | UInt8(ext >> 8), UInt8(ext & 0xff)]
    }

    /// An access unit delimiter, when the encoder put none in front: H.264 type 9 (any slice type) or H.265 type 35.
    static func aud(_ codec: WFD.Codec, _ au: [UInt8]) -> [UInt8] {
        var first: UInt8?
        if let i = au.firstIndex(where: { $0 != 0 }), i >= 2, au[i] == 1, i + 1 < au.count { first = au[i + 1] }
        switch codec {
        case .h264: return first.map { $0 & 0x1f == 9 } == true ? [] : [0, 0, 0, 1, 0x09, 0xf0]
        case .h265: return first.map { ($0 >> 1) & 0x3f == 35 } == true ? [] : [0, 0, 0, 1, 0x46, 0x01, 0x50]
        }
    }

    /// The video stream's description for the PMT.
    public struct VideoInfo: Equatable, Sendable {
        public var codec: WFD.Codec
        /// The WFD profile bit (CBP or CHP) and the level number (42 is 4.2), for the AVC video descriptor.
        public var profile: UInt8
        public var level: Int

        public init(codec: WFD.Codec, profile: UInt8, level: Int) {
            self.codec = codec
            self.profile = profile
            self.level = level
        }
    }

    /// Continuity counters and the stream description; one per session, so the counters never start over.
    public struct Mux {
        let video: VideoInfo
        let audio: Bool
        var ccPAT: UInt8 = 0
        var ccPMT: UInt8 = 0
        var ccVideo: UInt8 = 0
        var ccAudio: UInt8 = 0

        public init(video: VideoInfo, audio: Bool) {
            self.video = video
            self.audio = audio
        }

        static func next(_ cc: inout UInt8) -> UInt8 {
            let c = cc
            cc = (c + 1) & 0x0f
            return c
        }

        /// A new packet of 0xff at the end of `out`; its offset.
        static func packet(_ out: inout [UInt8]) -> Int {
            let at = out.count
            out += [UInt8](repeating: 0xff, count: size)
            out[at] = sync
            return at
        }

        static func section(_ cc: inout UInt8, _ pid: UInt16, _ section: [UInt8], _ out: inout [UInt8]) {
            let p = packet(&out)
            out[p + 1] = pusi | UInt8(pid >> 8)
            out[p + 2] = UInt8(pid & 0xff)
            out[p + 3] = afcPayload | next(&cc)
            out[p + 4] = 0 // pointer_field
            out.replaceSubrange(p + 5..<p + 5 + section.count, with: section)
        }

        /// `table_id`, the syntax bits and length, `id`, the version, then `body`, then the CRC.
        static func psi(_ tableID: UInt8, _ id: UInt16, _ body: [UInt8]) -> [UInt8] {
            let len = 5 + body.count + 4
            var s: [UInt8] = [tableID, 0xb0 | UInt8(len >> 8), UInt8(len & 0xff), UInt8(id >> 8), UInt8(id & 0xff),
                              0xc1 | (psiVersion << 1), 0, 0]
            s += body
            let crc = crc32(s)
            s += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xff), UInt8((crc >> 8) & 0xff), UInt8(crc & 0xff)]
            return s
        }

        /// PAT and PMT, the first thing a sink looks for and then at least every 100 ms (D.4.2).
        public mutating func tables(_ out: inout [UInt8]) {
            let pat = Self.psi(0x00, 1, [0x00, 0x01, 0xe0 | UInt8(pmtPID >> 8), UInt8(pmtPID & 0xff)])
            Self.section(&ccPAT, patPID, pat, &out)
            var body: [UInt8] = [0xe0 | UInt8(pcrPID >> 8), UInt8(pcrPID & 0xff), 0xf0, 0x00]
            func es(_ type: UInt8, _ pid: UInt16, _ desc: [UInt8]) {
                body += [type, 0xe0 | UInt8(pid >> 8), UInt8(pid & 0xff), 0xf0 | UInt8(desc.count >> 8),
                         UInt8(desc.count & 0xff)]
                body += desc
            }
            switch video.codec {
            case .h264:
                // AVC video descriptor (profile, constraint flags, level) and the AVC timing and HRD descriptor that
                // D.4.3 makes mandatory: no HRD management, no picture timing, no fixed frame rate.
                let (profileIDC, constraints): (UInt8, UInt8) = video.profile == WFD.cbp ? (66, 0xc0) : (100, 0x0c)
                es(stH264, videoPID, [0x28, 4, profileIDC, constraints, UInt8(video.level), 0x3f, 0x2a, 2, 0x7e, 0x1f])
            case .h265:
                es(stH265, videoPID, [])
            }
            if audio {
                // The LPCM audio descriptor: 48 kHz, 16 bits, no emphasis; stereo.
                es(stLPCM, audioPID, [0x83, 2, (2 << 5) | (3 << 1), (1 << 5) | 0x0f])
            }
            Self.section(&ccPMT, pmtPID, Self.psi(0x02, 1, body), &out)
        }

        /// A PCR alone on its PID: an adaptation field that fills the packet. Without payload its continuity counter
        /// stays as it is (H.222.0 2.4.3.3).
        public mutating func pcr(_ pcr27: UInt64, _ out: inout [UInt8]) {
            let p = Self.packet(&out)
            out[p + 1] = UInt8(pcrPID >> 8)
            out[p + 2] = UInt8(pcrPID & 0xff)
            out[p + 3] = afcAdapt
            out[p + 4] = UInt8(size - 5)
            out[p + 5] = 0x10 // PCR_flag
            out.replaceSubrange(p + 6..<p + 12, with: pcrBytes(pcr27))
        }

        /// One access unit as one PES (D.4.1), PTS only (no B-frames, so no DTS).
        public mutating func video(_ au: [UInt8], pts90: UInt64, _ out: inout [UInt8]) {
            // PES_packet_length 0: unbounded, as video in a transport stream may be.
            var pes: [UInt8] = [0, 0, 1, 0xe0, 0, 0, 0x84, 0x80, 5]
            pes.reserveCapacity(au.count + 30)
            pes += ptsBytes(pts90)
            pes += TS.aud(video.codec, au)
            pes += au
            Self.packetize(&ccVideo, videoPID, pes, &out)
        }

        /// 10 ms of 48 kHz stereo LPCM (`lpcmBytes`, 16-bit big-endian) as one PES on private_stream_1, with WFD's
        /// 4-byte LPCM header (Table 106: sub_stream_id 0xA0, 6 frame headers, 16 bit / 48 kHz / stereo).
        public mutating func lpcm(_ pcmBE: ArraySlice<UInt8>, pts90: UInt64, _ out: inout [UInt8]) {
            let len = 3 + 5 + 2 + 4 + pcmBE.count
            var pes: [UInt8] = [0, 0, 1, 0xbd, UInt8(len >> 8), UInt8(len & 0xff), 0x81, 0x80, 7]
            pes += ptsBytes(pts90)
            pes += [0xff, 0xff] // stuffing, as AOSP sends it
            pes += [0xa0, 0x06, 0x00, (2 << 3) | 1]
            pes += pcmBE
            Self.packetize(&ccAudio, audioPID, pes, &out)
        }

        /// `n` null packets, to keep the stream's rate up on a still screen.
        public static func nulls(_ n: Int, _ out: inout [UInt8]) {
            for _ in 0..<n {
                let p = packet(&out)
                out[p + 1] = UInt8(nullPID >> 8)
                out[p + 2] = UInt8(nullPID & 0xff)
                out[p + 3] = afcPayload
            }
        }

        /// A PES over TS packets: the first with payload_unit_start, the last filled up with adaptation-field
        /// stuffing.
        static func packetize(_ cc: inout UInt8, _ pid: UInt16, _ pes: [UInt8], _ out: inout [UInt8]) {
            var at = 0
            var first = true
            let room = size - 4
            while at < pes.count {
                let p = packet(&out)
                out[p + 1] = (first ? pusi : 0) | UInt8(pid >> 8)
                out[p + 2] = UInt8(pid & 0xff)
                first = false
                let take = min(pes.count - at, room)
                var start = p + 4
                if take < room {
                    // Stuffing: an adaptation field of the missing bytes (its length byte included).
                    let af = room - take - 1
                    out[p + 3] = afcBoth | next(&cc)
                    out[p + 4] = UInt8(af)
                    if af > 0 { out[p + 5] = 0 } // no flags; the rest is already 0xff
                    start = p + 5 + af
                } else {
                    out[p + 3] = afcPayload | next(&cc)
                }
                out.replaceSubrange(start..<start + take, with: pes[at..<at + take])
                at += take
            }
        }
    }

    /// The RTP header of one session: its SSRC and sequence live as long as the session, so that a restarted capture
    /// is no new stream to the sink.
    public struct RTP {
        public var ssrc: UInt32
        public var seq: UInt16

        public init(ssrc: UInt32, seq: UInt16) {
            self.ssrc = ssrc
            self.seq = seq
        }

        /// The RTP packets of `ts` (whole TS packets), each up to 7 of them, stamped with `ts90`.
        public mutating func packets(_ ts: [UInt8], ts90: UInt32) -> [[UInt8]] {
            stride(from: 0, to: ts.count, by: size * perRTP).map { at in
                var p: [UInt8] = [0x80, ptMP2T, UInt8(seq >> 8), UInt8(seq & 0xff)]
                p += withUnsafeBytes(of: ts90.bigEndian, Array.init)
                p += withUnsafeBytes(of: ssrc.bigEndian, Array.init)
                p += ts[at..<min(ts.count, at + size * perRTP)]
                seq &+= 1
                return p
            }
        }
    }
}
