// In which form a photo or a video goes to a receiver: the original file whenever the receiver can show it (a 4K HEVC
// video plays as 4K on a 4K TV, whatever the phone's screen), something it can show only when it cannot. All of it
// from the receiver's welcome (PROTOCOL.md 3, 4b, 5): its modes, decoders, `hw.video`, `max` and the types it lists.
// SPDX-License-Identifier: GPL-3.0-or-later
import LuchProto

/// What a receiver said it can show, from its welcome.
public struct ReceiverAbilities: Equatable, Sendable {
    public var modes: Set<String>
    /// Video MIME types decoded in hardware (`decoders`, and the keys of `hw.video`).
    public var decoders: Set<String>
    /// `hw.video`: per MIME type `max` ("WxH"), `2160p30`, `2160p60`, `10bit`.
    public var video: [String: [String: JSONValue]]
    /// The welcome's `max` ("WxH"), for every codec without its own.
    public var max: (Int, Int)?
    /// `media_types`: what `media` plays; nil from a receiver that does not list them (it plays MP4).
    public var mediaTypes: Set<String>?
    /// `image_types` (PROTOCOL.md 4a): the picture formats its photo screen decodes, each checked with a sample;
    /// `image/heic` counted as `image/heif`. nil from a receiver that does not say.
    public var imageTypes: Set<String>?
    /// `hw.display.hdr` names a format: the screen shows HDR.
    public var hdrScreen: Bool

    public static func == (a: Self, b: Self) -> Bool {
        a.modes == b.modes && a.decoders == b.decoders && a.video == b.video && a.max?.0 == b.max?.0
            && a.max?.1 == b.max?.1 && a.mediaTypes == b.mediaTypes && a.imageTypes == b.imageTypes
            && a.hdrScreen == b.hdrScreen
    }

    public init(_ w: WelcomePayload) {
        modes = Set(w.modes ?? [])
        video = (w.hw?.video ?? [:]).mapValues(\.dictionary)
        decoders = Set(w.decoders ?? []).union(video.keys)
        max = w.max.flatMap(Self.size)
        mediaTypes = w.media_types.map { Set($0.map { $0.lowercased() }) }
        imageTypes = w.image_types.map { list in
            Set(list.map { $0.lowercased() == "image/heic" ? "image/heif" : $0.lowercased() })
        }
        // The HDR formats the screen shows; an older Mac or Windows receiver's `false` reads as none.
        hdrScreen = !(w.hw?.display?.hdr ?? []).isEmpty
    }

    /// "3840x2160" as (3840, 2160).
    static func size(_ s: String) -> (Int, Int)? {
        let p = s.lowercased().split(separator: "x").compactMap { Int($0) }
        return p.count == 2 && p[0] > 0 && p[1] > 0 ? (p[0], p[1]) : nil
    }

    public var showsPhotos: Bool { modes.contains("photo") }
    public var playsMedia: Bool { modes.contains("media") }

    /// The biggest picture `mime` is decoded at; nil when the receiver did not say.
    func max(for mime: String) -> (Int, Int)? {
        video[mime]?["max"]?.string.flatMap(Self.size) ?? max
    }

    func flag(_ mime: String, _ key: String) -> Bool? { video[mime]?[key]?.bool }
}

// MARK: - photos

public enum PhotoFormat: Equatable, Sendable {
    /// The file as it is, with its MIME type.
    case original(mime: String)
    /// Turned into a JPEG at full resolution (the receiver scales it to its screen), orientation kept.
    case jpeg
}

public enum Formats {
    /// What every receiver's photo screen reads (Android's BitmapFactory, ImageIO on a Mac or an iPad).
    static let everyReceiverReads: Set<String> = ["image/jpeg", "image/png", "image/gif", "image/webp", "image/bmp"]

    /// The MIME type of a photo by its uniform type identifier (PHAssetResource's), "" when unknown.
    public static func imageMime(uti: String) -> String {
        switch uti.lowercased() {
        case "public.jpeg", "public.jpg": return "image/jpeg"
        case "public.png": return "image/png"
        case "com.compuserve.gif": return "image/gif"
        case "org.webmproject.webp", "public.webp": return "image/webp"
        case "com.microsoft.bmp": return "image/bmp"
        case "public.heic", "public.heif", "public.heics": return "image/heif"
        case "public.avif", "public.avci": return "image/avif"
        default: return ""
        }
    }

    /// A photo of type `uti` for this receiver: the original when its photo screen reads it, a full-size JPEG
    /// otherwise (RAW and ProRAW, anything unknown, HEIC or AVIF the receiver does not list). A receiver without
    /// `image_types` gets HEIC as JPEG too: Android's own sender sends it originals, but nearly every photo an iPhone
    /// takes is HEIC and the receivers too old to say what they decode mostly cannot read it.
    public static func photo(uti: String, for r: ReceiverAbilities) -> PhotoFormat {
        let mime = imageMime(uti: uti)
        if mime.isEmpty { return .jpeg }
        if everyReceiverReads.contains(mime) || r.imageTypes?.contains(mime) == true { return .original(mime: mime) }
        return .jpeg
    }
}

// MARK: - videos

/// What a video file holds, read from its first video track.
public struct VideoInfo: Equatable, Sendable {
    /// "hevc", "avc", "av01", "vp9", or another four-character code as it is.
    public var codec: String
    public var width: Int
    public var height: Int
    public var fps: Double
    /// 10 bits per sample or more (every HDR video an iPhone makes: HLG, Dolby Vision 8.4, HDR10).
    public var tenBit: Bool
    public var hdr: Bool
    /// The file's container: "video/quicktime" for .mov, "video/mp4".
    public var container: String

    public init(codec: String, width: Int, height: Int, fps: Double = 30, tenBit: Bool = false, hdr: Bool = false,
                container: String = "video/quicktime") {
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
        self.tenBit = tenBit
        self.hdr = hdr
        self.container = container
    }

    /// The decoder's MIME type (PROTOCOL.md 3, `decoders`).
    public var decoderMime: String {
        switch codec {
        case "hevc", "hvc1", "hev1", "dvh1", "dvhe": return "video/hevc"
        case "avc", "avc1", "avc3": return "video/avc"
        case "av01": return "video/av01"
        case "vp9", "vp09": return "video/x-vnd.on2.vp9"
        default: return "video/" + codec
        }
    }

    var is4K: Bool { Swift.max(width, height) > 1920 || Swift.min(width, height) > 1088 }
}

/// How a video that the receiver cannot decode as it is gets re-encoded on the phone.
public struct ExportPlan: Equatable, Sendable {
    /// "hevc" or "avc".
    public var codec: String
    /// The longer side at most this (3840 or 1920).
    public var longSide: Int
    /// Kept 10-bit HDR (HEVC to a receiver that decodes 10-bit), else tone-mapped to SDR.
    public var hdr: Bool

    public init(codec: String, longSide: Int, hdr: Bool) {
        self.codec = codec
        self.longSide = longSide
        self.hdr = hdr
    }
}

public enum VideoFormat: Equatable, Sendable {
    /// The file as it is, served with Range, under this MIME type.
    case original(mime: String)
    case export(ExportPlan, why: String)
    /// The receiver plays no media at all.
    case unplayable
}

extension Formats {
    /// The MIME type `media` names the original by: QuickTime when the receiver lists it, else MP4 (a .mov is the same
    /// ISO box structure, and every player that reads one reads the other).
    static func containerMime(_ v: VideoInfo, _ r: ReceiverAbilities) -> String? {
        guard let types = r.mediaTypes else { return "video/mp4" }
        if types.contains(v.container) { return v.container }
        if v.container == "video/quicktime" || v.container == "video/mp4" {
            return types.contains("video/mp4") ? "video/mp4" : nil
        }
        return nil
    }

    /// Why the receiver cannot decode `v` as it is; nil when it can.
    static func refusal(_ v: VideoInfo, _ r: ReceiverAbilities) -> String? {
        let mime = v.decoderMime
        // An old receiver lists no decoders at all: it takes H.264 (PROTOCOL.md 3).
        let decoders = r.decoders.isEmpty ? ["video/avc"] : r.decoders
        guard decoders.contains(mime) else { return "no \(mime) decoder" }
        if let (mw, mh) = r.max(for: mime) {
            let fits = (v.width <= mw && v.height <= mh) || (v.width <= mh && v.height <= mw)
            if !fits { return "\(v.width)x\(v.height) is over its \(mw)x\(mh)" }
        }
        if v.tenBit, r.flag(mime, "10bit") == false { return "no 10-bit \(mime)" }
        if v.is4K {
            if r.flag(mime, "2160p30") == false { return "no 4K \(mime)" }
            if v.fps > 31, r.flag(mime, "2160p60") == false { return "no 4K at \(Int(v.fps.rounded())) fps" }
        }
        return nil
    }

    /// The video as it is when the receiver decodes it; else what to re-encode it to: HEVC when that decodes (keeping
    /// HDR where 10-bit does), H.264 otherwise, no bigger than the receiver takes.
    public static func video(_ v: VideoInfo, for r: ReceiverAbilities) -> VideoFormat {
        guard r.playsMedia else { return .unplayable }
        let container = containerMime(v, r)
        let why = container == nil ? "the receiver plays no \(v.container)" : refusal(v, r)
        guard let why else { return .original(mime: container!) }

        let decoders = r.decoders.isEmpty ? ["video/avc"] : r.decoders
        let hevc = decoders.contains("video/hevc")
        let codec = hevc ? "hevc" : "avc"
        let mime = hevc ? "video/hevc" : "video/avc"
        var long = 1920
        if v.is4K, r.flag(mime, "2160p30") != false, let (mw, mh) = r.max(for: mime), Swift.max(mw, mh) >= 3840,
           v.fps <= 31 || r.flag(mime, "2160p60") != false {
            long = 3840
        }
        long = Swift.min(long, Swift.max(v.width, v.height))
        let hdr = v.tenBit && hevc && r.flag(mime, "10bit") == true
        return .export(ExportPlan(codec: codec, longSide: long, hdr: hdr), why: why)
    }
}
