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

    /// What is in a file, as the demuxer reads it.
    public struct Probe: Codable, Equatable, Sendable {
        /// The container's MIME type: video/mp4, video/x-matroska, video/webm, video/mp2t, video/x-msvideo...
        public var container = ""
        /// Seconds; 0 when unknown.
        public var dur = 0.0
        public var v: VideoTrack?
        /// The sound tracks; the first plays unless the person chose another.
        public var a: [SoundTrack] = []
        public init(container: String = "", dur: Double = 0, v: VideoTrack? = nil, a: [SoundTrack] = []) {
            (self.container, self.dur, self.v, self.a) = (container, dur, v, a)
        }
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            container = try c.decodeIfPresent(String.self, forKey: .container) ?? ""
            dur = try c.decodeIfPresent(Double.self, forKey: .dur) ?? 0
            v = try c.decodeIfPresent(VideoTrack.self, forKey: .v)
            a = try c.decodeIfPresent([SoundTrack].self, forKey: .a) ?? []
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

        /// As JSON, `video` and `sound` null where copied (the parity drivers' shape).
        public var dictionary: [String: Any] {
            var d: [String: Any] = ["way": way.rawValue, "why": why]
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
        let video = videoOK ? nil : probe.v.map { videoOut(w, $0, encoders, avoid: failed) }
        let way: Way = video != nil ? .video : sound != nil ? .sound : .remux
        return Plan(way: way, video: video, sound: sound, why: why)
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

    /// A hardware decoder to `w`x`h` at 60 frames a second, in every size class up to it, as hw.play says it.
    static func decoder(_ w: Int, _ h: Int) -> [String: Any] {
        var fps: [String: Any] = [:]
        for (lw, lh, name) in ladder where lw <= w && lh <= h { fps[name] = 60 }
        return ["decoder": "", "hw": true, "max": "\(w)x\(h)", "max_fps": 60, "fps": fps]
    }

    /// What a Google Cast, AirPlay or DLNA TV plays, as a Luch receiver's welcome would say it (PROTOCOL.md 4b, "Cast,
    /// AirPlay and DLNA TVs"), for `plan`: `way` is "cast", "airplay" or "dlna", `model` the model it announces, `sink`
    /// a DLNA renderer's GetProtocolInfo sink. luch-proto's convert::tv_welcome.
    public static func tvWelcome(way: String, model: String, sink: [String] = []) -> [String: JSONValue] {
        let hd = decoder(1920, 1080), uhd = decoder(3840, 2160)
        var types: [String], video: [String: Any], sound: [String], pass: [String] = []
        switch way {
        case "cast":
            let big = ["Ultra", "Google TV", "Streamer"].contains { model.contains($0) }
            let size = model.contains("HD") ? hd : uhd
            video = [avc: hd, "video/x-vnd.on2.vp8": hd]
            if big { (video[avc], video[hevc], video["video/x-vnd.on2.vp9"]) = (size, size, size) }
            types = ["video/mp4", "video/webm", "audio/mpeg", hls]
            sound = [aac, "audio/mpeg", "audio/opus", "audio/vorbis", "audio/flac"]
            pass = [ac3, "audio/eac3"]
        case "airplay":
            let gen = model.hasPrefix("AppleTV")
                ? Int(model.dropFirst("AppleTV".count).split(separator: ",").first ?? "") ?? 0 : 0
            video = gen >= 6 ? [avc: uhd, hevc: uhd] : [avc: hd]
            types = ["video/mp4", "video/quicktime", hls]
            sound = [aac, "audio/alac", "audio/mpeg"]
            pass = [ac3, "audio/eac3"]
        default:
            types = []
            for p in sink {
                let parts = p.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count > 2 else { continue }
                let m = parts[2].lowercased()
                if !m.isEmpty, m != "*", types.last != m { types.append(m) }
            }
            video = [avc: hd]
            sound = [aac, "audio/mpeg"]
            if types.contains(where: { $0 == "audio/ac3" || $0 == "audio/vnd.dolby.dd-raw" }) { sound.append(ac3) }
        }
        var audio: [String: Any] = [:]
        for c in sound { audio[c] = ["by": "decoder"] }
        for c in pass { audio[c] = ["by": "passthrough"] }
        // Its screen: the biggest its decoders play (none says more).
        let screen = video.values.contains { ($0 as? [String: Any])?["max"] as? String == "3840x2160" }
            ? "3840x2160@60" : "1920x1080@60"
        return JSONValue.values(["media_types": types,
                                 "hw": ["display": ["output": screen], "play": ["v": 1, "video": video, "audio": audio]]])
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
