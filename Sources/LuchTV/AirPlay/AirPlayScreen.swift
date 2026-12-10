// What AirPlay screen mirroring puts on the wire, as luchd's airplay/screen.rs following tvpipe's sender spec
// (`docs/airplay-mirroring.md`, Apache-2.0): the latency profile, the device's canvas, the 128-byte headers of the
// picture's TCP stream, the picture key from the pairing, the codec packet (an avcC record, or an hvc1 sample entry),
// the access units in AVCC form, the sound's formats and the volume at the start. The session itself is
// AirPlayMirror.swift.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum AirPlayScreen {
    // MARK: - the latency profile

    /// How far ahead of its capture each picture and sound is played: the leads Apple's senders use (tvpipe §2.7).
    struct Latency: Equatable {
        var name: String
        var videoMs: Int
        var audioMs: Int
        /// The sound's buffer is `latencyMin` too (LG TVs, which ignore the syncs' lead).
        var fixedAudio: Bool

        /// `asked` "low", "normal", "wireless", a number of ms, or "" / "auto": "normal" on a wire, "wireless" over
        /// Wi-Fi (Apple's own choice; "normal" sound glitched once a second over Wi-Fi in tvpipe's measurements); an LG
        /// TV with sound takes 300 ms for both, or its sound crackles.
        static func pick(_ asked: String, wireless: Bool, lg: Bool, audio: Bool) -> Latency {
            func p(_ n: String, _ v: Int, _ a: Int) -> Latency { Latency(name: n, videoMs: v, audioMs: a, fixedAudio: lg) }
            let a = asked.trimmingCharacters(in: .whitespaces)
            switch a {
            case "low": return p("low", 40, 50)
            case "normal": return p("normal", 75, 85)
            case "wireless": return p("wireless", 100, 170)
            default:
                if let ms = Int(a) {
                    let c = min(max(ms, 5), 2000)
                    return p("fixed", c, c)
                }
                if lg && audio { return p("lg", 300, 300) }
                return wireless ? p("wireless", 100, 170) : p("normal", 75, 85)
            }
        }

        /// The sound's lead in samples (truncated, as Apple's senders do).
        var audioSamples: UInt32 { UInt32(UInt64(audioMs) * UInt64(AirPlayRTP.rate) / 1000) }
    }

    // MARK: - the picture's size

    /// The device's screen as its `/info` `displays` says (tvpipe §2.6).
    struct Canvas: Equatable {
        var width: Int
        var height: Int
        var maxWidth: Int
        var maxHeight: Int
        var maxFPS: Int

        /// From an `/info` dictionary; without `displays`, 1920x1080 or 1280x720 by feature 28.
        static func of(_ info: [String: Any], features: UInt64) -> Canvas {
            let d = PL.dict(PL.array(info["displays"])?.first)
            func int(_ k: String) -> Int? { PL.int(d?[k]).flatMap { $0 > 0 ? $0 : nil } }
            var (w, h) = (1280, 720)
            if let a = int("widthPixels"), let b = int("heightPixels") {
                (w, h) = (a, b)
            } else if let a = int("width"), let b = int("height") {
                (w, h) = (a, b)
            } else if AirPlayDNS.has(features, 28) {
                (w, h) = (1920, 1080)
            }
            let (mw, mh) = int("widthPixelsMax").flatMap { a in int("heightPixelsMax").map { (a, $0) } } ?? (w, h)
            return Canvas(width: w, height: h, maxWidth: mw, maxHeight: mh, maxFPS: int("maxFPS") ?? 30)
        }

        /// Whether `/info` said anything of the screen.
        static func known(_ info: [String: Any]?) -> Bool { !(PL.array(info?["displays"])?.isEmpty ?? true) }

        /// The size to encode at: the screen's, or the larger of it and the decoder's maximum when that is no more
        /// than 1080p; `asked` when it fits, else scaled into it. Even sides.
        func size(asked: (Int, Int)? = nil) -> (Int, Int) {
            var (w, h) = (width, height)
            if maxWidth <= 1920 && maxHeight <= 1080 {
                w = max(w, maxWidth)
                h = max(h, maxHeight)
            }
            if let (aw, ah) = asked, aw > 0, ah > 0 {
                if aw <= w && ah <= h {
                    (w, h) = (aw, ah)
                } else {
                    let k = min(Double(w) / Double(aw), Double(h) / Double(ah))
                    (w, h) = (Int((Double(aw) * k).rounded()), Int((Double(ah) * k).rounded()))
                }
            }
            return (w & ~1, h & ~1)
        }
    }

    // MARK: - the picture's packets

    static let header = 128

    enum Codec: Equatable {
        case h264, hevc
        var mime: String { self == .h264 ? MirrorCodec.avc : MirrorCodec.hevc }
    }

    /// NTP seconds from 1900 to 1970, in 32.32: the picture's times are our clock without them (tvpipe §7.3).
    static let ntpUnix: UInt64 = 2_208_988_800 << 32

    /// The time a picture captured at host time `us` is shown at: our clock less the NTP era, plus `leadMs`.
    static func pictureTime(_ clock: AirPlayRTP.Clock, us: UInt64, leadMs: Int) -> UInt64 {
        clock.at(us: us) &- ntpUnix &+ clock.ntp(micros: UInt64(leadMs) * 1000)
    }

    static func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
    static func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
    static func lef(_ v: Float) -> [UInt8] { le32(v.bitPattern) }

    /// The codec packet's header (type 1): the encoded size in three places, no rectangle origin.
    static func codecHeader(payload: Int, time: UInt64, size: (Int, Int), codec: Codec) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: header)
        b.replaceSubrange(0..<4, with: le32(UInt32(payload)))
        b[4] = 0x01
        b[6] = codec == .h264 ? 0x16 : 0x1e
        b[7] = 0x01
        b.replaceSubrange(8..<16, with: le64(time))
        for at in [16, 40, 56] {
            b.replaceSubrange(at..<(at + 4), with: lef(Float(size.0)))
            b.replaceSubrange((at + 4)..<(at + 8), with: lef(Float(size.1)))
        }
        return b
    }

    /// A frame's header (type 0): its sealed length, whether it holds an IDR, its time. The timeline field stays 0
    /// with NTP timing.
    static func frameHeader(sealedLength: Int, idr: Bool, time: UInt64) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: header)
        b.replaceSubrange(0..<4, with: le32(UInt32(sealedLength)))
        b[5] = idr ? 0x10 : 0
        b.replaceSubrange(8..<16, with: le64(time))
        return b
    }

    /// The heartbeat sent each second (type 2).
    static func heartbeat() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: header)
        b[4] = 0x02
        b[6] = 0x1e
        return b
    }

    /// The picture's key: HKDF-SHA512 of the pairing's secret with "DataStream-Salt" and the stream's id.
    static func pictureKey(_ secret: [UInt8], streamID: UInt64) -> [UInt8] {
        HAP.derive(salt: "DataStream-Salt\(streamID)", info: "DataStream-Output-Encryption-Key", secret)
    }

    /// Seals frames: ChaCha20-Poly1305, the nonce a counter of frames from 0, the header (with the sealed length) as
    /// AAD.
    struct FrameSeal {
        let key: [UInt8]
        var n: UInt64 = 0

        /// The header and the sealed access unit, ready to write.
        mutating func frame(idr: Bool, time: UInt64, _ plain: [UInt8]) -> [UInt8] {
            let h = frameHeader(sealedLength: plain.count + 16, idr: idr, time: time)
            let sealed = HAP.seal(key, HAP.le(n), aad: h, plain)
            n += 1
            return h + sealed
        }
    }

    /// How a session's frames are keyed: from the pairing (ChaCha20-Poly1305), or the old way (one AES-CTR keystream
    /// of FairPlay's key: the header says the plain length, nothing is added).
    enum Sealer {
        case pairing(FrameSeal)
        case fairPlay(FairPlay.Ctr)

        mutating func frame(idr: Bool, time: UInt64, _ plain: [UInt8]) -> [UInt8] {
            switch self {
            case .pairing(var s):
                let out = s.frame(idr: idr, time: time, plain)
                self = .pairing(s)
                return out
            case .fairPlay(var c):
                var body = plain
                c.apply(&body)
                self = .fairPlay(c)
                return frameHeader(sealedLength: plain.count, idr: idr, time: time) + body
            }
        }
    }

    /// The NAL units of an Annex-B access unit, without their start codes.
    static func nalUnits(_ b: [UInt8]) -> [ArraySlice<UInt8>] {
        var starts: [Int] = []
        var i = 0
        while i + 3 <= b.count {
            if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
                starts.append(i + 3)
                i += 3
            } else {
                i += 1
            }
        }
        var out: [ArraySlice<UInt8>] = []
        for (k, s) in starts.enumerated() {
            var e = k + 1 < starts.count ? starts[k + 1] - 3 : b.count
            // A four-byte start code leaves a zero at the end of the unit before it; trailing zeros are no data.
            while e > s && b[e - 1] == 0 { e -= 1 }
            if e > s { out.append(b[s..<e]) }
        }
        return out
    }

    /// The `AVCDecoderConfigurationRecord` of one SPS and one PPS, 4-byte lengths, with the 4-byte trailer Apple's
    /// senders add (tvpipe §6.2).
    static func avcc(sps: [UInt8], pps: [UInt8]) -> [UInt8] {
        [1, sps[1], sps[2], sps[3], 0xff, 0xe1] + AirPlayRTP.be16(UInt16(sps.count)) + sps
            + [1] + AirPlayRTP.be16(UInt16(pps.count)) + pps + [2, 0, 0, 0]
    }

    /// A NAL unit's payload without its emulation-prevention bytes (00 00 03).
    static func rbsp(_ nal: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var zeros = 0
        for x in nal {
            if zeros >= 2 && x == 3 {
                zeros = 0
                continue
            }
            zeros = x == 0 ? zeros + 1 : 0
            out.append(x)
        }
        return out
    }

    /// The `HEVCDecoderConfigurationRecord` (ISO/IEC 14496-15, 8.3.3) of one VPS, SPS and PPS.
    static func hvcc(vps: [UInt8], sps: [UInt8], pps: [UInt8]) -> [UInt8]? {
        let r = rbsp(sps)
        // Two bytes of NAL header, one of ids and sub-layers, then general_profile_tier_level: 12 bytes.
        guard r.count >= 15 else { return nil }
        let subLayers = (r[2] >> 1 & 7) + 1
        let nesting = r[2] & 1
        let depth: UInt8 = (r[3] & 0x1f) == 2 ? 2 : 0 // Main10 is 10 bits
        var b: [UInt8] = [1] + r[3..<15] + [0xf0, 0x00, 0xfc, 0xfd, 0xf8 | depth, 0xf8 | depth, 0, 0]
        b += [subLayers << 3 | nesting << 2 | 3, 3]
        for (ty, nal) in [(UInt8(32), vps), (33, sps), (34, pps)] {
            b += [0x80 | ty] + AirPlayRTP.be16(1) + AirPlayRTP.be16(UInt16(nal.count)) + nal
        }
        return b
    }

    /// HEVC's codec packet: an `hvc1` visual sample entry (ISO/IEC 14496-12) whose only child is the `hvcC` box.
    static func hvc1(_ record: [UInt8], size: (Int, Int)) -> [UInt8] {
        var e = [UInt8](repeating: 0, count: 6) + AirPlayRTP.be16(1) + [UInt8](repeating: 0, count: 16)
        e += AirPlayRTP.be16(UInt16(size.0)) + AirPlayRTP.be16(UInt16(size.1))
        e += AirPlayRTP.be32(0x0048_0000) + AirPlayRTP.be32(0x0048_0000) + [0, 0, 0, 0] + AirPlayRTP.be16(1)
        e += [UInt8](repeating: 0, count: 32) + AirPlayRTP.be16(0x0018) + AirPlayRTP.be16(0xffff)
        e += AirPlayRTP.be32(UInt32(record.count + 8)) + Array("hvcC".utf8) + record
        return AirPlayRTP.be32(UInt32(e.count + 8)) + Array("hvc1".utf8) + e
    }

    /// An encoded picture as the device takes it: a codec packet's payload when its parameter sets are new, then
    /// the access unit with 4-byte lengths and without parameter sets or delimiters.
    struct Packed {
        var config: [UInt8]?
        var unit: [UInt8]
        var idr: Bool
    }

    /// Turns the encoder's Annex-B access units into what the device takes, remembering the parameter sets sent.
    struct Packer {
        let codec: Codec
        let size: (Int, Int)
        private var sent: [UInt8]?

        init(codec: Codec, size: (Int, Int)) {
            self.codec = codec
            self.size = size
        }

        /// Nil while no codec packet could be made yet (the encoder's first frames came without parameter sets).
        mutating func pack(_ annexB: [UInt8]) -> Packed? {
            var vps: [UInt8]?, sps: [UInt8]?, pps: [UInt8]?
            var unit: [UInt8] = []
            unit.reserveCapacity(annexB.count)
            var idr = false
            for n in nalUnits(annexB) {
                let first = n[n.startIndex]
                var keep = true
                switch codec {
                case .h264:
                    switch first & 0x1f {
                    case 7: sps = Array(n); keep = false
                    case 8: pps = Array(n); keep = false
                    // Access unit delimiters, and SEI: XGIMI's receiver takes a picture as a key frame only when its
                    // first unit is the IDR's (luch-win b47add2).
                    case 9, 6: keep = false
                    case let t: idr = idr || t == 5
                    }
                case .hevc:
                    switch first >> 1 & 0x3f {
                    case 32: vps = Array(n); keep = false
                    case 33: sps = Array(n); keep = false
                    case 34: pps = Array(n); keep = false
                    case 35: keep = false
                    case let t: idr = idr || (16...21).contains(t)
                    }
                }
                if keep { unit += AirPlayRTP.be32(UInt32(n.count)) + n }
            }
            var config: [UInt8]?
            switch codec {
            case .h264:
                if let s = sps, let p = pps, s.count >= 4 { config = avcc(sps: s, pps: p) }
            case .hevc:
                if let v = vps, let s = sps, let p = pps { config = hvcc(vps: v, sps: s, pps: p).map { hvc1($0, size: size) } }
            }
            if config == sent { config = nil }
            if let c = config { sent = c }
            guard sent != nil, !unit.isEmpty else { return nil }
            return Packed(config: config, unit: unit, idr: idr)
        }
    }

    // MARK: - the sound

    /// The sound formats of `/info` `supportedFormats.screenStream` (else feature bits 18-21).
    static let fmtPCM: UInt64 = 0x800
    static let fmtALAC: UInt64 = 0x40000

    enum Sound: String, Equatable {
        /// Verbatim ALAC, `ct` 2.
        case alac
        /// 16-bit big-endian PCM, `ct` 1 (a device without ALAC).
        case pcm

        /// What the device takes; nil when only AAC (AirServer-like receivers): the picture goes without sound then.
        static func of(_ info: [String: Any], features: UInt64) -> Sound? {
            let mask = PL.u64(PL.dict(info["supportedFormats"])?["screenStream"])
                ?? [(18, fmtPCM), (19, fmtALAC), (20, 0x400000), (21, 0x1000000)]
                    .filter { AirPlayDNS.has(features, $0.0) }.reduce(0) { $0 | $1.1 }
            if mask == 0 || mask & fmtALAC != 0 { return .alac }
            if mask & fmtPCM != 0 { return .pcm }
            return nil
        }

        var ct: Int { self == .alac ? 2 : 1 }
        var format: UInt64 { self == .alac ? fmtALAC : fmtPCM }
        func payload(_ pcm: [UInt8]) -> [UInt8] { self == .alac ? AirPlayRTP.alacVerbatim(pcm) : pcm }
    }

    /// A sound packet of a mirroring session: payload type 96, no marker, SSRC 0, the payload sealed with the stream's
    /// key and the counter `n` as nonce (appended), the time and SSRC as AAD (tvpipe §8.2, §8.3).
    static func audioPacket(seq: UInt16, time: UInt32, _ payload: [UInt8], key: [UInt8], n: UInt64) -> [UInt8] {
        AirPlayRTP.sealed([0x80, 0x60] + AirPlayRTP.be16(seq) + AirPlayRTP.be32(time) + [0, 0, 0, 0], payload, key: key,
                          n: n)
    }

    // MARK: - the volume at the start

    /// The volume to set at the start, in AirPlay's dB, if any (tvpipe §8.9, the reference sender's policy): a device
    /// that does not say its own gets -20 dB; a TV of another maker that says it keeps it; one that is not Apple's at
    /// all and says full or nothing is turned down to -20, one at the bottom up to -27.
    static func startVolume(model: String, maker: String, features: UInt64, initial: Double?) -> Double? {
        let m = model.lowercased()
        let apple = maker.lowercased().hasPrefix("apple")
        let (quiet, loud, resend): (Bool, Bool, Bool)
        if m.hasPrefix("audioaccessory") {
            (quiet, loud, resend) = (false, false, false)
        } else if m.hasPrefix("appletv") || m.hasPrefix("airport") {
            (quiet, loud, resend) = (true, false, false)
        } else if apple || (AirPlayDNS.thirdParty(features) && AirPlayDNS.has(features, 49)) {
            (quiet, loud, resend) = (false, false, false)
        } else {
            (quiet, loud, resend) = (true, true, true)
        }
        guard let v = initial, v.isFinite else { return -20 }
        if v.rounded(.towardZero) >= 0 && loud { return -20 }
        if v.rounded(.towardZero) <= -30 && quiet { return -27 }
        if resend || v == -144 { return v }
        return nil
    }

    /// AirPlay's volume: dB from -30 (quietest) to 0, -144 for silence; 0-100 here as OwnTone maps it.
    static func db(level: Double, muted: Bool) -> Double {
        muted || level <= 0 ? -144 : -30 + 30 * level / 100
    }

    static func level(db: Double) -> Double {
        db <= -144 ? 0 : min(100, max(0, (db + 30) / 30 * 100))
    }
}
