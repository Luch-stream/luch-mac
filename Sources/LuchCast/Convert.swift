// What a sender does with a file the TV cannot play as it is (luch-android PROTOCOL.md 4b, "What the TV cannot
// play"): the plan from what is in the file (`Probe`, read by the demuxer) and the receiver's welcome. The cheapest way
// that plays: the file as it is, its streams in another container, its sound converted, or its picture re-encoded at a
// size and rate the TV's decoders play. A port of luch-linux's luch-proto/src/convert.rs: the same rule on every
// sender (luch-parity spec/convert.json).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum Convert {
    /// The container every conversion goes out in: an HLS playlist of fMP4 pieces made as they are asked for.
    public static let hls = "application/vnd.apple.mpegurl"
    public static let aac = "audio/mp4a-latm"
    public static let ac3 = "audio/ac3"
    static let avc = "video/avc", hevc = "video/hevc", av1 = "video/av01"
    /// Sizes by their short side, as hw.play rates them, largest first.
    static let ladder: [(Int, Int, String)] = [(3840, 2160, "2160"), (2560, 1440, "1440"), (1920, 1080, "1080"),
                                               (1280, 720, "720"), (854, 480, "480")]
    /// Sound an fMP4 piece carries as it is; any other is converted when the container changes.
    static let mp4Sound: Set<String> = [aac, ac3, "audio/eac3", "audio/mpeg", "audio/opus", "audio/flac", "audio/alac",
                                        "audio/eac3-joc"]
    /// Video an fMP4 piece carries as it is.
    static let mp4Video: Set<String> = [avc, hevc, av1, "video/x-vnd.on2.vp9"]
    /// The order a re-encoded picture's codec is chosen in: less data for the same picture first.
    static let encodeOrder = [av1, hevc, avc]
    /// Subtitle tracks of text (SubRip, ASS/SSA, MP4's timed text, WebVTT): offered beside a conversion as HLS subtitle
    /// renditions of WebVTT. luch-proto's convert::TEXT_SUBS.
    public static let textSubs: Set<String> = ["application/x-subrip", "text/x-ssa", "application/x-quicktime-tx3g",
                                               "text/vtt"]
    /// Subtitle tracks of pictures (PGS, DVD's VobSub, DVB): sent beside the film to a receiver that shows them
    /// (sub_types), else the one shown first is burnt into the picture when the file marks it forced.
    public static let imageSubs: Set<String> = ["application/pgs", "application/vobsub", "application/dvbsubs"]

    /// What is in a file, as the demuxer reads it.
    public struct Probe: Codable, Equatable, Sendable {
        /// The container's MIME type: video/mp4, video/x-matroska, video/webm, video/mp2t, video/x-msvideo...
        public var container = ""
        /// Seconds; 0 when unknown.
        public var dur = 0.0
        public var v: VideoTrack?
        /// The sound tracks; the first plays unless the person chose another.
        public var a: [SoundTrack] = []
        /// The subtitle tracks, in the file's order.
        public var s: [SubTrack] = []
        public init(container: String = "", dur: Double = 0, v: VideoTrack? = nil, a: [SoundTrack] = [],
                    s: [SubTrack] = []) {
            (self.container, self.dur, self.v, self.a, self.s) = (container, dur, v, a, s)
        }
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            container = try c.decodeIfPresent(String.self, forKey: .container) ?? ""
            dur = try c.decodeIfPresent(Double.self, forKey: .dur) ?? 0
            v = try c.decodeIfPresent(VideoTrack.self, forKey: .v)
            a = try c.decodeIfPresent([SoundTrack].self, forKey: .a) ?? []
            s = try c.decodeIfPresent([SubTrack].self, forKey: .s) ?? []
        }
    }

    /// A subtitle track, as the demuxer reads it. luch-proto's convert::SubTrack.
    public struct SubTrack: Codable, Equatable, Sendable {
        /// Its format as Media3 names it: one of textSubs or imageSubs, or any other (left out).
        public var codec = ""
        /// Its language as the file tags it; empty when none.
        public var lang = ""
        public var title = ""
        /// The file marks it default, forced.
        public var isDefault = false
        public var forced = false
        enum CodingKeys: String, CodingKey { case codec, lang, title, isDefault = "default", forced }
        public init(codec: String, lang: String = "", title: String = "", isDefault: Bool = false,
                    forced: Bool = false) {
            (self.codec, self.lang, self.title, self.isDefault, self.forced) = (codec, lang, title, isDefault, forced)
        }
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            codec = try c.decodeIfPresent(String.self, forKey: .codec) ?? ""
            lang = try c.decodeIfPresent(String.self, forKey: .lang) ?? ""
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
            forced = try c.decodeIfPresent(Bool.self, forKey: .forced) ?? false
        }
    }

    public struct VideoTrack: Codable, Equatable, Sendable {
        /// As hw.play names it (video/avc, video/hevc, video/av01, video/x-vnd.on2.vp9) or any other.
        public var codec = ""
        /// As hw.play names profiles (baseline, main, high, high10, main10, 0..3); empty when unknown.
        public var profile = ""
        public var bits = 8
        public var w = 0
        public var h = 0
        public var fps = 0.0
        /// hdr10, hlg, dv5, dv8 or empty for SDR.
        public var hdr = ""
        public init(codec: String, profile: String = "", bits: Int = 8, w: Int, h: Int, fps: Double, hdr: String = "") {
            (self.codec, self.profile, self.bits, self.w, self.h, self.fps, self.hdr) = (codec, profile, bits, w, h, fps, hdr)
        }
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            codec = try c.decodeIfPresent(String.self, forKey: .codec) ?? ""
            profile = try c.decodeIfPresent(String.self, forKey: .profile) ?? ""
            bits = try c.decodeIfPresent(Int.self, forKey: .bits) ?? 8
            w = try c.decodeIfPresent(Int.self, forKey: .w) ?? 0
            h = try c.decodeIfPresent(Int.self, forKey: .h) ?? 0
            fps = try c.decodeIfPresent(Double.self, forKey: .fps) ?? 0
            hdr = try c.decodeIfPresent(String.self, forKey: .hdr) ?? ""
        }
    }

    public struct SoundTrack: Codable, Equatable, Sendable {
        /// As Media3 names it: audio/mp4a-latm, audio/ac3, audio/eac3, audio/vnd.dts, audio/true-hd...
        public var codec = ""
        public var ch = 2
        public init(codec: String, ch: Int = 2) { (self.codec, self.ch) = (codec, ch) }
    }

    /// What this sender encodes a picture in, in hardware (MIME types), and which of those in 10 bits.
    public struct Encoders: Sendable {
        public var hw: [String]
        public var tenBit: [String]
        public init(hw: [String], tenBit: [String]) { (self.hw, self.tenBit) = (hw, tenBit) }
    }

    public enum Way: String, Codable, Sendable {
        /// The file as it is; its streams copied into HLS; the picture copied, the sound converted; the picture
        /// re-encoded.
        case direct, remux, sound, video
    }

    public struct VideoOut: Codable, Equatable, Sendable {
        public var codec: String
        public var w: Int
        public var h: Int
        public var fps: Double
        /// 10 keeps HDR (the TV's screen shows it); 8 is SDR BT.709, tone-mapped from an HDR source.
        public var bits: Int
        public var tone_map: Bool
        public var kbps: Int
    }

    public struct SoundOut: Codable, Equatable, Sendable {
        public var codec: String
        public var ch: Int
        public var kbps: Int
    }

    public struct Plan: Codable, Equatable, Sendable {
        public var way: Way
        /// Re-encoded picture; nil copies it (or there is none).
        public var video: VideoOut?
        /// Converted sound; nil copies it (or there is none).
        public var sound: SoundOut?
        /// Why it is not direct, in words for logs.
        public var why: [String]
        /// The text subtitle tracks offered beside a conversion (places in `Probe.s`); none for a file sent as it is.
        public var subs: [Int] = []
        /// The picture subtitle track burnt into the re-encoded picture (its place in `Probe.s`): the one shown first,
        /// when it is of pictures and the file marks it forced (one marked default alone is left out), and the
        /// receiver does not show its format beside the film.
        public var burn: Int?
        /// The picture subtitle tracks served beside a conversion, each a Matroska file of that track alone (places in
        /// `Probe.s`): those of a format the receiver's welcome lists in `sub_types` (PROTOCOL.md 4b); none for a file
        /// sent as it is. luch-proto's Plan::pics.
        public var pics: [Int] = []

        public init(way: Way, video: VideoOut?, sound: SoundOut?, why: [String], subs: [Int] = [], burn: Int? = nil,
                    pics: [Int] = []) {
            (self.way, self.video, self.sound, self.why, self.subs, self.burn, self.pics) =
                (way, video, sound, why, subs, burn, pics)
        }

        /// As JSON, `video` and `sound` null where copied, `burn` null when none (the parity drivers' shape).
        public var dictionary: [String: Any] {
            var d: [String: Any] = ["way": way.rawValue, "why": why, "subs": subs, "pics": pics]
            d["burn"] = burn.map { $0 as Any } ?? NSNull()
            d["video"] = video.map { ["codec": $0.codec, "w": $0.w, "h": $0.h, "fps": $0.fps, "bits": $0.bits,
                                      "tone_map": $0.tone_map, "kbps": $0.kbps] as [String: Any] } ?? NSNull()
            d["sound"] = sound.map { ["codec": $0.codec, "ch": $0.ch, "kbps": $0.kbps] as [String: Any] } ?? NSNull()
            return d
        }
    }

    /// The plan for `probe` on the receiver of `welcome`, playing sound track `track` (0 the first); after the
    /// receiver said it cannot decode `failed` (its `format.codec`), the picture re-encoded in another codec where one
    /// fits.
    public static func plan(welcome: [String: JSONValue], probe: Probe, track: Int = 0, encoders: Encoders,
                            failed: String? = nil) -> Plan {
        let w = JSONValue.object(welcome)
        var why: [String] = []
        let containerOK = containerPlays(w, probe.container)
        if !containerOK { why.append("container \(probe.container)") }
        var videoOK = true
        if let v = probe.v {
            if let failed {
                why.append("cannot decode \(failed)")
                videoOK = false
            } else if let e = videoPlays(w, v) {
                why.append(e)
                videoOK = false
            }
        }
        let a = probe.a.indices.contains(track) ? probe.a[track] : probe.a.first
        var soundOK = a.map { soundPlays(w, $0.codec) } ?? true
        if !soundOK, let a { why.append("sound \(a.codec)") }
        // A conversion goes out as HLS: a receiver whose player does not list it (or that lists nothing, as before
        // media_types) gets the file as it is, as it did before conversions.
        if containerOK, videoOK, soundOK { return Plan(way: .direct, video: nil, sound: nil, why: why) }
        if !lists(w["media_types"], hls) {
            return Plan(way: .direct, video: nil, sound: nil, why: why + ["no HLS to convert to"])
        }
        // Leaving the container: what fMP4 does not carry is converted too.
        videoOK = videoOK && probe.v.map { mp4Video.contains($0.codec) } ?? true
        soundOK = soundOK && a.map { mp4Sound.contains($0.codec) } ?? true
        let sound = soundOK ? nil : a.map { soundOut(w, $0) }
        // Picture subtitle tracks of a format the receiver shows (its welcome's sub_types) go beside the film as they
        // are, nothing burnt in.
        let beside = { (k: Int) in
            probe.v != nil && imageSubs.contains(probe.s[k].codec) && lists(w["sub_types"], probe.s[k].codec)
        }
        let pics = probe.s.indices.filter(beside)
        // Else the subtitle track shown first, when it is of pictures and the file marks it forced, is burnt into the
        // picture: re-encoded even where it could have been copied. One marked default alone is left out, the picture
        // untouched.
        let burn = shownSub(probe).flatMap {
            probe.v != nil && probe.s[$0].forced && imageSubs.contains(probe.s[$0].codec) && !beside($0) ? $0 : nil
        }
        if let burn { why.append("subtitles \(probe.s[burn].codec) burnt in (the picture re-encoded)") }
        let video = videoOK && burn == nil ? nil : probe.v.map { videoOut(w, $0, encoders, avoid: failed) }
        let way: Way = video != nil ? .video : sound != nil ? .sound : .remux
        let subs = probe.s.indices.filter { textSubs.contains(probe.s[$0].codec) }
        return Plan(way: way, video: video, sound: sound, why: why, subs: subs, burn: burn, pics: pics)
    }

    /// The subtitle track shown first (its place in `probe.s`): the first the file marks forced, else the first it
    /// marks default, else none. luch-proto's convert::shown_sub.
    public static func shownSub(_ probe: Probe) -> Int? {
        probe.s.indices.first { probe.s[$0].forced } ?? probe.s.indices.first { probe.s[$0].isDefault }
    }

    /// The sound format plays here: hw.play.audio lists it, or (an older receiver) hw.audio does; a receiver with
    /// neither plays AAC and MP3, as every Android does.
    public static func soundPlays(_ w: JSONValue, _ codec: String) -> Bool {
        // As the typed welcome reads it (PlaySound): an entry whose way is not one of the protocol's is none.
        if let m = w["hw"]["play"]["audio"].object {
            return ["decoder", "ext", "passthrough"].contains(m[codec]?["by"].string ?? "")
        }
        if let l = w["hw"]["audio"].array { return l.contains(.string(codec)) }
        return codec == aac || codec == "audio/mpeg"
    }

    static func lists(_ v: JSONValue, _ s: String) -> Bool {
        v.array?.contains(.string(s)) ?? false
    }

    static func containerPlays(_ w: JSONValue, _ container: String) -> Bool {
        if w["media_types"].array != nil { return lists(w["media_types"], container) }
        return container == "video/mp4"
    }

    /// The size class of a picture: the ladder's short side at or above its own (a 1920x800 film is a 1080 one).
    static func sizeClass(_ w: Int, _ h: Int) -> String? {
        let (long, short) = (max(w, h), min(w, h))
        return ladder.last { short <= $0.1 && long <= $0.0 }?.2
    }

    /// The step a source's rate needs: 23.976 is 24, 29.97 is 30, 59.94 is 60.
    static func step(_ fps: Double) -> Int {
        let f = fps > 0 ? fps : 30
        return [24, 25, 30, 50, 60].first { f <= Double($0) + 0.5 } ?? 60
    }

    static func size(_ s: String?) -> (Int, Int)? {
        guard let s, let part = s.split(separator: "@").first else { return nil }
        let wh = part.split(separator: "x")
        guard wh.count == 2, let w = Int(wh[0]), let h = Int(wh[1]) else { return nil }
        return (w, h)
    }

    /// The receiver's decoder for `codec` plays `w`x`h` at `fps`: by hw.play's rate for the size class; without
    /// hw.play, `decoders` lists it (H.264 by default) and the size is within the welcome's `max`.
    static func playsSize(_ welcome: JSONValue, _ codec: String, _ w: Int, _ h: Int, _ fps: Double) -> Bool {
        if let play = welcome["hw"]["play"]["video"].object {
            guard let c = play[codec], let cl = sizeClass(w, h) else { return false }
            return (c["fps"][cl].int ?? 0) >= step(fps)
        }
        let listed = welcome["decoders"].array.map { $0.contains(.string(codec)) } ?? (codec == avc)
        let (mw, mh) = size(welcome["max"].string) ?? (1920, 1080)
        return listed && max(w, h) <= max(mw, mh) && min(w, h) <= min(mw, mh)
    }

    /// Why the video as it is does not play; nil when it does.
    static func videoPlays(_ welcome: JSONValue, _ v: VideoTrack) -> String? {
        if !playsSize(welcome, v.codec, v.w, v.h, v.fps) { return "video \(v.codec) \(v.w)x\(v.h)@\(step(v.fps))" }
        let c = welcome["hw"]["play"]["video"][v.codec]
        if !v.profile.isEmpty, let p = c["profiles"].array, !p.isEmpty, !p.contains(.string(v.profile)) {
            return "profile \(v.profile) of \(v.codec)"
        }
        if v.bits > 8, c.object != nil, c["10bit"] != .bool(true) { return "\(v.bits) bits of \(v.codec)" }
        if v.bits > 10 { return "\(v.bits) bits" }
        if v.hdr == "dv5", !lists(welcome["decoders"], "video/dolby-vision") { return "Dolby Vision 5" }
        return nil
    }

    /// The screen a re-encoded picture is sized for: `hw.display.output`, else `current`, else 1920x1080.
    static func screen(_ w: JSONValue) -> (Int, Int) {
        let d = w["hw"]["display"]
        guard let (a, b) = size(d["output"].string) ?? size(d["current"].string) else { return (1920, 1080) }
        return (max(a, b), min(a, b))
    }

    /// `w`x`h` scaled down (never up) to fit `long`x`short` in its own shape, even sides.
    static func fit(_ w: Int, _ h: Int, _ long: Int, _ short: Int) -> (Int, Int) {
        let (sl, ss) = (max(w, h), min(w, h))
        let (nl, ns): (Int, Int)
        if sl <= long, ss <= short {
            (nl, ns) = (sl, ss)
        } else if sl * short >= ss * long {
            (nl, ns) = (long, ss * long / sl)
        } else {
            (nl, ns) = (sl * short / ss, short)
        }
        let even = { (x: Int) in max(x, 2) & ~1 }
        return w >= h ? (even(nl), even(ns)) : (even(ns), even(nl))
    }

    /// Bit rate for a re-encoded picture: H.264 at 1080p30 takes 8 Mbit/s, more pixels more, over 30 fps half as
    /// much again; HEVC 0.6 of that, AV1 0.5.
    static func kbps(_ codec: String, _ w: Int, _ h: Int, _ fps: Double) -> Int {
        let px = Double(w) * Double(h) / (1920 * 1080)
        let k = codec == av1 ? 0.5 : codec == hevc ? 0.6 : 1.0
        let x = UInt32(min(max(8000 * px * (fps > 30.5 ? 1.5 : 1) * k, 0), Double(UInt32.max)))
        return Int(min(max(x, 1500), 40000)) / 100 * 100
    }

    static func hdrShown(_ hdr: String) -> String { hdr == "dv8" ? "hdr10" : hdr }

    /// The re-encoded picture, as convert.rs `video_out`: per codec this sender encodes (in hardware, or H.264 on the
    /// processor at most 1920x1080), the biggest size the TV's decoder plays at the source's rate, down the ladder, a
    /// rate over 30 halved last; a hardware encoder first, then the biggest picture, then the codec order. 10 bits
    /// only where the source, the decoder, the screen's HDR and the encoder all have them; else SDR, tone-mapped.
    static func videoOut(_ welcome: JSONValue, _ v: VideoTrack, _ enc: Encoders, avoid: String?) -> VideoOut {
        let (sl, ss) = screen(welcome)
        let start = fit(max(v.w, 2), max(v.h, 2), sl, ss)
        let srcFps = v.fps > 0 ? v.fps : 30
        var best: ((Bool, Int, Int), VideoOut)?
        for (rank, codec) in encodeOrder.enumerated() {
            let hw = enc.hw.contains(codec)
            if !(hw || codec == avc) || avoid == codec { continue }
            var sizes = [start]
            for (lw, lh, _) in ladder {
                let f = fit(start.0, start.1, lw, lh)
                if f.0 * f.1 < start.0 * start.1, !sizes.contains(where: { $0 == f }) { sizes.append(f) }
            }
            var found: (Int, Int, Double)?
            search: for fps in [srcFps, srcFps > 30.5 ? srcFps / 2 : 0] where fps > 0 {
                for (w, h) in sizes where playsSize(welcome, codec, w, h, fps) {
                    found = (w, h, fps)
                    break search
                }
            }
            if !hw, let f = found {
                let (w, h) = fit(f.0, f.1, 1920, 1080)
                found = (w, h, f.2)
            }
            guard let (w, h, fps) = found else { continue }
            let c = welcome["hw"]["play"]["video"][codec]
            let shows = !v.hdr.isEmpty && v.hdr != "dv5" && lists(welcome["hw"]["display"]["hdr"], hdrShown(v.hdr))
            let ten = v.bits > 8 && c["10bit"] == .bool(true) && enc.tenBit.contains(codec) && hw
            let bits = ten && (shows || v.hdr.isEmpty) ? 10 : 8
            let out = VideoOut(codec: codec, w: w, h: h, fps: (fps * 1000).rounded() / 1000, bits: bits,
                               tone_map: !v.hdr.isEmpty && bits == 8, kbps: kbps(codec, w, h, fps))
            let key = (hw, w * h, encodeOrder.count - rank)
            if best.map({ key > $0.0 }) ?? true { best = (key, out) }
        }
        if let best { return best.1 }
        let (w, h) = fit(start.0, start.1, 1280, 720)
        return VideoOut(codec: avc, w: w, h: h, fps: min(srcFps, 30), bits: 8, tone_map: !v.hdr.isEmpty,
                        kbps: kbps(avc, w, h, 30))
    }

    /// AC-3 5.1 for a TV that plays AC-3 and a source of more than two channels, else AAC stereo.
    static func soundOut(_ welcome: JSONValue, _ a: SoundTrack) -> SoundOut {
        if a.ch > 2, soundPlays(welcome, ac3) { return SoundOut(codec: ac3, ch: 6, kbps: 640) }
        return SoundOut(codec: aac, ch: 2, kbps: 192)
    }

    /// A hardware decoder to `w`x`h` at 60 frames a second, in every size class up to it, as hw.play says it; `ten`:
    /// it decodes 10 bits too.
    static func decoder(_ w: Int, _ h: Int, ten: Bool) -> [String: Any] {
        var fps: [String: Any] = [:]
        for (lw, lh, name) in ladder where lw <= w && lh <= h { fps[name] = 60 }
        var d: [String: Any] = ["decoder": "", "hw": true, "max": "\(w)x\(h)", "max_fps": 60, "fps": fps]
        if ten { d["10bit"] = true }
        return d
    }

    /// A DLNA sink's MIME type as the protocol names it: the other names renderers use for HLS, Matroska, AVI, AC-3,
    /// FLAC and WAV.
    static func sinkMime(_ m: String) -> String {
        let m = m.lowercased()
        switch m {
        case "application/x-mpegurl", "audio/x-mpegurl", "audio/mpegurl": return hls
        case "video/x-mkv", "video/mkv": return "video/x-matroska"
        case "video/avi", "video/x-avi": return "video/x-msvideo"
        case "audio/x-ac3", "audio/vnd.dolby.dd-raw": return ac3
        case "audio/x-flac": return "audio/flac"
        case "audio/x-wav": return "audio/wav"
        default: return m
        }
    }

    /// The word `w` stands alone in `s` (an "HD" model, not "UHD" or "HDR").
    static func hasWord(_ s: String, _ w: String) -> Bool {
        s.split(omittingEmptySubsequences: true) { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.contains { $0 == w }
    }

    /// The RFC 6381 names of the tracks in an fMP4 init piece, in its order (`avc1.64001F`, `hvc1.2.4.L153.B0`,
    /// `av01.0.08M.10`, `vp09.00.31.08`, `mp4a.40.2`, `ac-3`, `ec-3`, `Opus`, `fLaC`, `alac`): a master playlist's
    /// CODECS, which a Cast receiver reads (PROTOCOL.md 4b). None at all when a track cannot be named (an entry of
    /// another kind, a box that does not parse): a CODECS without one of its tracks would tell the receiver the variant
    /// has no picture, or no sound. luch-proto's convert::init_codecs.
    public static func initCodecs(_ initPiece: Data) -> [String] {
        var out: [String] = []
        return walk([UInt8](initPiece)[...], &out) ? out : []
    }

    /// The boxes in `d`, as (type, body).
    private static func boxes(_ d: ArraySlice<UInt8>) -> [(String, ArraySlice<UInt8>)] {
        var out: [(String, ArraySlice<UInt8>)] = []
        var i = d.startIndex
        while d.endIndex - i >= 8 {
            var size = Int(d[i]) << 24 | Int(d[i + 1]) << 16 | Int(d[i + 2]) << 8 | Int(d[i + 3])
            let kind = String(decoding: d[(i + 4)..<(i + 8)], as: UTF8.self)
            var head = 8
            if size == 0 {
                size = d.endIndex - i
            } else if size == 1 {
                guard i + 16 <= d.endIndex else { break }
                let big = d[(i + 8)..<(i + 16)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard big <= UInt64(d.endIndex - i) else { break }
                size = Int(big)
                head = 16
            }
            guard size >= head, size <= d.endIndex - i else { break }
            out.append((kind, d[(i + head)..<(i + size)]))
            i += size
        }
        return out
    }

    /// The tracks' names into `out`; false when one cannot be named.
    private static func walk(_ d: ArraySlice<UInt8>, _ out: inout [String]) -> Bool {
        for (kind, body) in boxes(d) {
            switch kind {
            case "moov", "trak", "mdia", "minf", "stbl":
                if !walk(body, &out) { return false }
            // Its version and flags, its count, then the sample entries.
            case "stsd":
                guard body.count >= 8 else { return false }
                for (entry, e) in boxes(body.dropFirst(8)) {
                    guard let c = entryCodec(entry, e) else { return false }
                    out.append(c)
                }
            default: break
            }
        }
        return true
    }

    /// A sample entry's name, from its configuration box where the name carries the profile and level.
    private static func entryCodec(_ kind: String, _ e: ArraySlice<UInt8>) -> String? {
        // A visual sample entry's fields take 78 bytes before its boxes; a sound one's 28.
        func child(_ skip: Int, _ want: String) -> [UInt8]? {
            guard e.count >= skip else { return nil }
            return boxes(e.dropFirst(skip)).first { $0.0 == want }.map { [UInt8]($0.1) }
        }
        func hex2(_ b: UInt8) -> String { String(format: "%02X", b) }
        switch kind {
        case "avc1", "avc3":
            guard let c = child(78, "avcC"), c.count > 3 else { return nil }
            return "\(kind).\(hex2(c[1]))\(hex2(c[2]))\(hex2(c[3]))"
        case "hvc1", "hev1":
            guard let c = child(78, "hvcC"), c.count > 12 else { return nil }
            let b1 = c[1]
            let space = ["", "A", "B", "C"][Int(b1 >> 6)]
            let flags = UInt32(c[2]) << 24 | UInt32(c[3]) << 16 | UInt32(c[4]) << 8 | UInt32(c[5])
            var compat: UInt32 = 0
            for bit in 0..<32 where flags & (1 << UInt32(bit)) != 0 { compat |= 1 << UInt32(31 - bit) }
            let tier = b1 & 0x20 != 0 ? "H" : "L"
            var s = "\(kind).\(space)\(b1 & 0x1f).\(String(compat, radix: 16, uppercase: true)).\(tier)\(c[12])"
            var cons = Array(c[6..<12])
            while cons.last == 0 { cons.removeLast() }
            for b in cons { s += "." + String(b, radix: 16, uppercase: true) }
            return s
        case "av01":
            guard let c = child(78, "av1C"), c.count > 2 else { return nil }
            let (b1, b2) = (c[1], c[2])
            let depth = b2 & 0x40 != 0 ? (b2 & 0x20 != 0 ? 12 : 10) : 8
            let tier = b2 & 0x80 != 0 ? "H" : "M"
            return String(format: "av01.%d.%02d%@.%02d", Int(b1 >> 5), Int(b1 & 0x1f), tier, depth)
        case "vp09":
            // A FullBox: version and flags, then profile, level, and the bit depth in the next byte's top 4 bits.
            guard let c = child(78, "vpcC"), c.count > 6 else { return nil }
            return String(format: "vp09.%02d.%02d.%02d", Int(c[4]), Int(c[5]), Int(c[6] >> 4))
        case "mp4a":
            // Version and flags, then the descriptors: the decoder config (4) has the object type, its specific info
            // (5) the audio object type in its first 5 bits.
            guard let esds = child(28, "esds"), esds.count > 4, let (oti, aot) = esdsTypes(esds[4...]) else { return nil }
            let o = String(oti, radix: 16, uppercase: true)
            // The audio object type is said for MPEG-4 audio (0x40) only.
            if let a = aot, oti == 0x40 { return "mp4a.\(o).\(a)" }
            return "mp4a.\(o)"
        // By their sample entries' codes, as RFC 6381 and HLS name them.
        case "ac-3", "ec-3", "Opus", "fLaC", "alac":
            return kind
        default:
            return nil
        }
    }

    /// The object type and the audio object type in an ES descriptor's decoder config.
    private static func esdsTypes(_ d: ArraySlice<UInt8>) -> (UInt8, UInt8?)? {
        // A descriptor: its tag, its length in up to 4 bytes of 7 bits, its body.
        func desc(_ d: ArraySlice<UInt8>) -> (UInt8, ArraySlice<UInt8>)? {
            guard let tag = d.first else { return nil }
            var len = 0
            var i = d.startIndex + 1
            while true {
                guard i < d.endIndex else { return nil }
                let b = d[i]
                len = len << 7 | Int(b & 0x7f)
                i += 1
                if b & 0x80 == 0 || i - d.startIndex > 4 { break }
            }
            guard i + len <= d.endIndex else { return nil }
            return (tag, d[i..<(i + len)])
        }
        guard let (tag, es) = desc(d), tag == 3, es.count > 2 else { return nil }
        // ES_ID, then its flags and what they say follows.
        let flags = es[es.startIndex + 2]
        var i = es.startIndex + 3
        if flags & 0x80 != 0 { i += 2 }
        if flags & 0x40 != 0 {
            guard i < es.endIndex else { return nil }
            i += 1 + Int(es[i])
        }
        if flags & 0x20 != 0 { i += 2 }
        guard i < es.endIndex, let (t, dc) = desc(es[i...]), t == 4, let oti = dc.first else { return nil }
        // The object type, stream type, buffer size, max and average rates: 13 bytes, then the specific info.
        var aot: UInt8?
        if dc.count > 13, let (t5, dsi) = desc(dc.dropFirst(13)), t5 == 5, let b = dsi.first {
            // 5 bits; 31 says 32 more than the 6 bits after them (xHE-AAC: 42).
            if b >> 3 == 31 {
                guard dsi.count > 1 else { return nil }
                aot = 32 + ((b & 0x07) << 3 | dsi[dsi.startIndex + 1] >> 5)
            } else {
                aot = b >> 3
            }
        }
        return (oti, aot)
    }

    /// A moved show's `start` (where the old TV was when it was asked) moved on by `took` seconds, the time its
    /// conversion took to open: the old TV played on meanwhile. Not when it was paused, nor when it starts from the
    /// beginning; to the millisecond (PROTOCOL.md 4p). Only for a moved show (CastOptions.moved). luchd's
    /// started_later.
    public static func startedLater(_ m: inout MediaPayload, took: Double) {
        guard m.paused != true, let at = m.start, at > 0 else { return }
        m.start = ((at + took * (m.rate ?? 1)) * 1000).rounded() / 1000
    }

    /// A master playlist of one variant, `media` (the media playlist's name, relative), with its CODECS, its
    /// BANDWIDTH in bits a second and its RESOLUTION when it has a picture. luch-proto's convert::master_playlist.
    /// A sound track of a converted file offered as an HLS audio rendition (EXT-X-MEDIA) beside the picture.
    /// luch-proto's convert::AudioAlt.
    public struct AudioAlt: Equatable, Sendable {
        /// Its title, else its language, else "Sound N" (altName).
        public var name: String
        /// Its language as the file tags it; empty when none.
        public var lang: String
        public var channels: Int
        /// Its media playlist, relative to the master playlist.
        public var uri: String
        /// The one played unless another is chosen.
        public var isDefault: Bool
        public init(name: String, lang: String, channels: Int, uri: String, isDefault: Bool) {
            (self.name, self.lang, self.channels, self.uri, self.isDefault) = (name, lang, channels, uri, isDefault)
        }
    }

    /// The name a rendition is listed under: `title`, else `lang`, else "Sound `n`"; no double quote or line break in
    /// it. luch-proto's convert::alt_name.
    public static func altName(title: String, lang: String, n: Int) -> String {
        renditionName(title: title, lang: lang, none: "Sound \(n)")
    }

    /// The name a subtitle rendition is listed under: `title`, else `lang`, else "Subtitles `n`". luch-proto's
    /// convert::sub_name.
    public static func subName(title: String, lang: String, n: Int) -> String {
        renditionName(title: title, lang: lang, none: "Subtitles \(n)")
    }

    static func renditionName(title: String, lang: String, none: String) -> String {
        let name = [title, lang].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            ?? none
        return String(name.unicodeScalars.map { c -> Character in
            switch c {
            case "\"": return "'"
            case "\r", "\n": return " "
            default: return Character(c)
            }
        })
    }

    /// Each sound track's rendition of a converted film (`plan` with that track chosen): nil copies it. A track the TV
    /// plays as it is but an fMP4 piece does not carry goes as AAC; and when the renditions would not all be of one
    /// codec, every one not AAC goes as AAC stereo. luch-proto's convert::rendition_sounds.
    public static func renditionSounds(welcome: [String: JSONValue], probe: Probe, encoders: Encoders) -> [SoundOut?] {
        let aacOut = SoundOut(codec: aac, ch: 2, kbps: 192)
        var out: [SoundOut?] = probe.a.indices.map { k in
            let p = plan(welcome: welcome, probe: probe, track: k, encoders: encoders)
            return p.way == .direct && !mp4Sound.contains(probe.a[k].codec) ? aacOut : p.sound
        }
        let codec = { (k: Int, s: SoundOut?) in s?.codec ?? probe.a[k].codec }
        if Set(out.enumerated().map { codec($0.offset, $0.element) }).count > 1 {
            for k in out.indices where codec(k, out[k]) != aac { out[k] = aacOut }
        }
        return out
    }

    /// A master playlist whose one variant, `video` (the picture alone), takes its sound from `alts`, each its own
    /// media playlist (EXT-X-MEDIA, TYPE=AUDIO, GROUP-ID "a"). With no `alts`, masterPlaylist. luch-proto's
    /// convert::master_playlist_alts.
    public static func masterPlaylistAlts(video: String, codecs: [String], bandwidth: Int, size: (Int, Int)?,
                                          alts: [AudioAlt]) -> String {
        masterPlaylistSubs(video: video, codecs: codecs, bandwidth: bandwidth, size: size, alts: alts, subs: [])
    }

    /// A text subtitle track of a converted film offered as an HLS subtitle rendition (EXT-X-MEDIA, TYPE=SUBTITLES):
    /// one WebVTT piece of the whole film. luch-proto's convert::SubAlt.
    public struct SubAlt: Equatable, Sendable {
        /// Its title, else its language, else "Subtitles N" (subName).
        public var name: String
        public var lang: String
        /// Its media playlist, relative to the master playlist.
        public var uri: String
        /// The one shown first (shownSub); the file marks it forced.
        public var isDefault: Bool
        public var forced: Bool
        public init(name: String, lang: String, uri: String, isDefault: Bool, forced: Bool) {
            (self.name, self.lang, self.uri, self.isDefault, self.forced) = (name, lang, uri, isDefault, forced)
        }
    }

    /// A language tag is letters, digits and hyphens: any other is left out of a rendition.
    static func langAttr(_ lang: String) -> String {
        let tag = !lang.isEmpty && lang.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-")
        }
        return tag ? "LANGUAGE=\"\(lang)\"," : ""
    }

    /// Every name in a group its own (RFC 8216 4.3.4.1.1): a repeated one gets its place, "eng (2)".
    static func uniqueNames(_ names: [String]) -> [String] {
        var out: [String] = []
        for (k, n) in names.enumerated() { out.append(out.contains(n) ? "\(n) (\(k + 1))" : n) }
        return out
    }

    /// masterPlaylistAlts with the text subtitle tracks too, each a rendition of group "s" the variant names. With no
    /// `alts` the variant is `video` with its sound; with neither, masterPlaylist. luch-proto's
    /// convert::master_playlist_subs.
    public static func masterPlaylistSubs(video: String, codecs: [String], bandwidth: Int, size: (Int, Int)?,
                                          alts: [AudioAlt], subs: [SubAlt]) -> String {
        if alts.isEmpty && subs.isEmpty {
            return masterPlaylist(media: video, codecs: codecs, bandwidth: bandwidth, size: size)
        }
        let yes = { (b: Bool) in b ? "YES" : "NO" }
        var out = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
        for (a, name) in zip(alts, uniqueNames(alts.map(\.name))) {
            out += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"\(name)\",\(langAttr(a.lang))"
                + "DEFAULT=\(yes(a.isDefault)),AUTOSELECT=YES,CHANNELS=\"\(a.channels)\",URI=\"\(a.uri)\"\n"
        }
        for (s, name) in zip(subs, uniqueNames(subs.map(\.name))) {
            // FORCED only where it is YES (RFC 8216 4.3.4.1: absent is NO).
            out += "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",NAME=\"\(name)\",\(langAttr(s.lang))"
                + "DEFAULT=\(yes(s.isDefault)),AUTOSELECT=YES,\(s.forced ? "FORCED=YES," : "")URI=\"\(s.uri)\"\n"
        }
        var inf = "BANDWIDTH=\(bandwidth)"
        if !codecs.isEmpty { inf += ",CODECS=\"\(codecs.joined(separator: ","))\"" }
        if let (w, h) = size { inf += ",RESOLUTION=\(w)x\(h)" }
        if !alts.isEmpty { inf += ",AUDIO=\"a\"" }
        if !subs.isEmpty { inf += ",SUBTITLES=\"s\"" }
        return out + "#EXT-X-STREAM-INF:\(inf)\n\(video)\n"
    }

    /// A subtitle rendition's media playlist: one WebVTT piece, `0.vtt`, of the whole film (`dur` seconds).
    /// luch-proto's convert::subs_playlist.
    public static func subsPlaylist(dur: Double) -> String {
        let d = max(dur, 0.1)
        return "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(Int(d.rounded(.up)))\n#EXT-X-PLAYLIST-TYPE:VOD\n"
            + "#EXTINF:\(String(format: "%.3f", d)),\n0.vtt\n#EXT-X-ENDLIST\n"
    }

    public static func masterPlaylist(media: String, codecs: [String], bandwidth: Int, size: (Int, Int)?) -> String {
        var inf = "BANDWIDTH=\(bandwidth)"
        if !codecs.isEmpty { inf += ",CODECS=\"\(codecs.joined(separator: ","))\"" }
        if let (w, h) = size { inf += ",RESOLUTION=\(w)x\(h)" }
        return "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-STREAM-INF:\(inf)\n\(media)\n"
    }

    /// What a Google Cast, AirPlay or DLNA TV plays, as a Luch receiver's welcome would say it (PROTOCOL.md 4b, "Cast,
    /// AirPlay and DLNA TVs"), for `plan`: `way` is "cast", "airplay" or "dlna", `model` the model it announces, `sink`
    /// a DLNA renderer's GetProtocolInfo sink. Only what such a TV surely does not play is converted: a model not
    /// known to stop short is taken to play HEVC to 4K in 10 bits, as it would have been sent before. luch-proto's
    /// convert::tv_welcome.
    public static func tvWelcome(way: String, model: String, sink: [String] = []) -> [String: JSONValue] {
        let hd = decoder(1920, 1080, ten: false), hd10 = decoder(1920, 1080, ten: true)
        let uhd10 = decoder(3840, 2160, ten: true)
        var types: [String], video: [String: Any], sound: [String], pass: [String] = []
        switch way {
        case "cast":
            // H.264 stops at 1080p on every Cast device (level 4.2); an "HD" one decodes nothing past 1080p.
            let big = hasWord(model, "HD") ? hd10 : uhd10
            types = ["video/mp4", "video/webm", "video/ogg", "audio/mpeg", "audio/mp4", "audio/aac", "audio/flac",
                     "audio/ogg", "audio/wav", hls]
            video = [avc: hd, "video/x-vnd.on2.vp8": hd, hevc: big, "video/x-vnd.on2.vp9": big]
            sound = [aac, "audio/mpeg", "audio/opus", "audio/vorbis", "audio/flac", "audio/raw"]
            pass = [ac3, "audio/eac3"]
        case "airplay":
            let gen: Int? = model.hasPrefix("AppleTV")
                ? model.dropFirst("AppleTV".count).split(separator: ",", omittingEmptySubsequences: false).first
                    .flatMap { Int($0) }
                : nil
            // An Apple TV before the 4K (AppleTV5,3 and older): H.264 to 1080p only.
            video = (gen.map { $0 < 6 } ?? false) ? [avc: hd] : [avc: uhd10, hevc: uhd10]
            types = ["video/mp4", "video/quicktime", "audio/mpeg", "audio/mp4", "audio/aac", "audio/wav", hls]
            sound = [aac, "audio/alac", "audio/mpeg", "audio/raw"]
            pass = [ac3, "audio/eac3"]
        default:
            types = []
            for p in sink {
                let f = p.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard f.count >= 3, f[0] == "http-get", !f[2].isEmpty, f[2] != "*" else { continue }
                let m = sinkMime(f[2])
                if !types.contains(m) { types.append(m) }
            }
            video = [avc: uhd10, hevc: uhd10]
            sound = [aac, "audio/mpeg"] + [ac3, "audio/eac3"].filter { types.contains($0) }
        }
        var audio: [String: Any] = [:]
        for c in sound { audio[c] = ["by": "decoder"] }
        for c in pass { audio[c] = ["by": "passthrough"] }
        // Its screen: the biggest its decoders play (none says more), HDR where they decode 10 bits at 4K.
        let uhd = video.values.contains { ($0 as? [String: Any])?["max"] as? String == "3840x2160" }
        let display: [String: Any] = uhd ? ["output": "3840x2160@60", "hdr": ["hdr10", "hlg"]] : ["output": "1920x1080@60"]
        return JSONValue.values(["media_types": types,
                                 "hw": ["display": display, "play": ["v": 1, "video": video, "audio": audio]]])
    }
}

private extension JSONValue {
    subscript(_ key: String) -> JSONValue {
        object?[key] ?? .null
    }
}

private func > (a: (Bool, Int, Int), b: (Bool, Int, Int)) -> Bool {
    if a.0 != b.0 { return a.0 }
    if a.1 != b.1 { return a.1 > b.1 }
    return a.2 > b.2
}
