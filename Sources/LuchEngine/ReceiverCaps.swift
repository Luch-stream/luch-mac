// Typed view of the receiver's `welcome`: what it can decode, how fast, and at which size.
// Selection is always the intersection of what the client reports and what this Mac can encode —
// there is no M4-specific hardcoding.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchMedia
import LuchProto

public struct VideoCapability {
    public var mime: String
    public var decoder: String
    public var maxWidth: Int
    public var maxHeight: Int
    public var fullHD60: Bool
    public var uhd60: Bool
    /// `2160p30`: 4K at up to 30 frames.
    public var uhd30: Bool = false
    public var tenBit: Bool
    public var lowLatency: Bool
    public var benchMs: Double?

    /// Whether the decoder says it takes `width`x`height` at `fps` (PROTOCOL.md 5): its `max` given and the size within
    /// it either way round; above 1080p its `2160p60` at more than 30 frames, `2160p30` up to 30; at 1080p or less its
    /// `1080p60` at more than 30 frames, the max alone up to 30. More than 60 frames: nothing says so. A decoder that
    /// does not say is not taken to.
    public func decodes(width: Int, height: Int, fps: Int) -> Bool {
        let (long, short) = (max(width, height), min(width, height))
        guard fps <= 60, maxWidth > 0, maxHeight > 0,
              max(maxWidth, maxHeight) >= long, min(maxWidth, maxHeight) >= short else { return false }
        if long * short > 1920 * 1088 { return fps > 30 ? uhd60 : uhd30 }
        return fps > 30 ? fullHD60 : true
    }
}

public struct ReceiverCaps {
    public var name: String
    public var model: String
    public var maxSize: String
    public var modes: [String]
    public var decoders: [String]
    public var audio: [String]
    /// It reads copies of earlier frames in each sound packet (`hw.audio_red`, PROTOCOL.md 4).
    public var audioRed = false
    public var video: [String: VideoCapability]
    public var benchRes: String?
    public var prefer: String?
    /// tv, phone or tablet; plus the mode it would render into right now.
    public var deviceType: String
    public var renderWidth: Int
    public var renderHeight: Int
    /// The mode the panel really shows (`hw.display.output`, PROTOCOL.md 5), turned as `current`; 0 when not said.
    /// A TV that draws its menus at 1920x1080 on a 3840x2160 panel shows a video plane in 4K.
    public var outputWidth = 0
    public var outputHeight = 0
    /// Pixels per Android dp at the render size (2.4375 on a Pixel at 1080x2404); 0 from an older receiver.
    public var density: Double = 0
    public var refreshRate: Int
    /// Fastest rate the panel supports: the current one drops to 24 Hz or lower when the screen idles.
    public var maxRefreshRate: Int
    /// The panel's own modes, as the receiver lists them ("3840x2160@60").
    public var displayModes: [DisplayMode] = []
    /// Device state from `welcome.hw.device`: a snapshot taken when the sender said hello.
    public var battery: Int = -1
    public var charging = true
    public var thermal = "none"
    public var powerSave = false
    /// What works worse on its Android (welcome `limits.limits`, PROTOCOL.md 5), e.g. "audio_lag".
    public var limits: [String] = []
    /// It plays in a group: its welcome has `sync` and a clock (PROTOCOL.md 4k).
    public var canSync = false
    /// The HDR formats its screen shows (`hw.display.hdr`: "hdr10", "hlg", "hdr10plus", "dolby_vision", or Android's
    /// number); an older receiver's true reads as ["hdr10"], false as none.
    public var hdrTypes: [String] = []

    /// A phone, tablet or projector running off its own battery. A TV on mains power sends no `battery`, and
    /// `charging` means on power (PROTOCOL.md 5).
    public var onBattery: Bool { battery >= 0 && !charging }
    /// none=0, light=1, moderate=2, severe=3, critical=4, and worse.
    public var thermalRank: Int { Heat.rank(thermal) }

    /// The `welcome` as a typed message (PROTOCOL.md 3): a receiver that can decode, how fast, and at which size.
    public init?(welcome: Message) {
        guard case let .welcome(w) = welcome else { return nil }
        name = w.name ?? "?"
        model = w.model ?? ""
        maxSize = w.max ?? ""
        modes = w.modes ?? []
        decoders = w.decoders ?? []
        let hw = w.hw
        audio = hw?.audio ?? []
        audioRed = hw?.extra["audio_red"]?.decode(Bool.self) ?? false
        benchRes = w.bench?.res
        prefer = w.bench?.prefer
        let display = hw?.display
        deviceType = display?.type ?? "unknown"
        // One reading of a size for `current`, `output` and a decoder's `max` (Self.size).
        let current = Self.size(display?.current)
        renderWidth = current?.width ?? 0
        renderHeight = current?.height ?? 0
        if let output = Self.size(display?.output) {
            (outputWidth, outputHeight) = output
        }
        refreshRate = display?.refresh ?? 0
        density = display?.density ?? 0
        var fastest = 0
        for entry in display?.modes ?? [] {
            if let hz = entry.split(separator: "@").last.flatMap({ Int($0) }) { fastest = max(fastest, hz) }
            if let m = DisplayMode(entry), !displayModes.contains(m) { displayModes.append(m) }
        }
        maxRefreshRate = max(fastest, refreshRate)
        hdrTypes = display?.hdr ?? []
        // The device's state as the hello found it (PROTOCOL.md 5).
        battery = hw?.device?.battery ?? -1
        charging = hw?.device?.charging ?? true
        thermal = hw?.device?.thermal ?? "none"
        powerSave = hw?.device?.power_save ?? false
        limits = w.limits?.limits ?? []
        // The receiver plays in a group only when it says its clock works (`sync`, PROTOCOL.md 4k).
        canSync = (w.sync?.v ?? 0) >= 1 && (w.sync?.clock ?? false)

        // `hw.video` is a map from mime to its decoder: JSON keeps maps with keys we do not know as they are.
        var parsed: [String: VideoCapability] = [:]
        for (mime, raw) in hw?.extra["video"]?.object ?? [:] {
            guard let entry = raw.decode(VideoEntry.self) else { continue }
            let size = Self.size(entry.max)
            let benchEntry = w.bench?.extra[mime]?.decode(BenchEntry.self)
            parsed[mime] = VideoCapability(
                mime: mime,
                decoder: entry.decoder ?? "",
                maxWidth: size?.width ?? 0,
                maxHeight: size?.height ?? 0,
                fullHD60: Self.flag(entry.p1080_60),
                uhd60: Self.flag(entry.p2160_60),
                uhd30: Self.flag(entry.p2160_30),
                tenBit: Self.flag(entry.tenbit),
                lowLatency: Self.flag(entry.low_latency),
                benchMs: benchEntry?.ms)
        }
        video = parsed
    }

    /// One mime's entry of `hw.video` and of `bench`: maps keyed by mime type, which the model keeps as JSON.
    private struct VideoEntry: Decodable {
        var decoder: String?
        var max: String?
        var p1080_60: Bool?
        var p2160_60: Bool?
        var p2160_30: Bool?
        var tenbit: Bool?
        var low_latency: Bool?

        enum CodingKeys: String, CodingKey {
            case decoder, max, low_latency
            case tenbit = "10bit"
            case p1080_60 = "1080p60", p2160_60 = "2160p60", p2160_30 = "2160p30"
        }
    }

    /// Android's MIME type for AV1 (PROTOCOL.md 5). The Mac decodes it but cannot encode it, so it is no VideoCodec.
    public static let av1 = "video/av01"

    private struct BenchEntry: Decodable {
        var ms: Double?
    }

    private static func flag(_ value: Bool?) -> Bool { value ?? false }

    public func canDecode(_ codec: VideoCodec) -> Bool {
        decoders.contains(codec.rawValue) || video[codec.rawValue] != nil
    }

    public func cap(_ codec: VideoCodec) -> VideoCapability? { video[codec.rawValue] }

    /// A size as the welcome gives one: "WxH" or "WxH@Hz" (the rate ignored), `x` or `X`, both sides above 0; nil for
    /// anything else. The same reading in luchd and luch-win (PROTOCOL.md 5).
    public static func size(_ text: String?) -> (width: Int, height: Int)? {
        guard let text else { return nil }
        let mode = text.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let sides = mode.split(omittingEmptySubsequences: false) { $0 == "x" || $0 == "X" }
        guard sides.count == 2, sides.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let w = Int(sides[0]), let h = Int(sides[1]), w > 0, h > 0 else { return nil }
        return (w, h)
    }

    /// The biggest picture `output` is aimed at: what `2160p60` and `2160p30` vouch for (Android asks its decoder
    /// about 3840x2160 exactly); a bigger panel gets UHD in its own shape.
    public static let uhd = (long: 3840, short: 2160)

    /// The size to aim a picture for `mime` at `fps` at (PROTOCOL.md 5): the panel's `output` when it is bigger than
    /// `current` on both sides (long side against long side) in the same shape within a percent, fitted into UHD and
    /// into this Mac's own screen (`own`, pixels: never more pixels than the Mac has, as luchd), at 60 frames or
    /// fewer, and the decoder says it takes that size at that rate; else `current`, as for a receiver that does not
    /// send `output`. Turned the way `current` stands. No `current`: no `output` either (0x0, as before).
    public func screenSize(mime: String, fps: Int, own: (width: Int, height: Int)? = nil) -> (width: Int, height: Int) {
        let current = (width: renderWidth, height: renderHeight)
        guard renderWidth > 0, renderHeight > 0, outputWidth > 0, outputHeight > 0 else { return current }
        let (cL, cS) = (max(renderWidth, renderHeight), min(renderWidth, renderHeight))
        let (oL, oS) = (max(outputWidth, outputHeight), min(outputWidth, outputHeight))
        // The same shape within a percent: a mode of another shape would put bars into the picture.
        guard abs(oL * cS - oS * cL) * 100 <= oL * cS else { return current }
        var box = Self.uhd
        if let own, own.width > 0, own.height > 0 {
            box = (min(box.long, max(own.width, own.height)), min(box.short, min(own.width, own.height)))
        }
        var (tL, tS) = (oL, oS)
        if oL > box.long || oS > box.short {
            (tL, tS) = oL * box.short >= oS * box.long ? (box.long, oS * box.long / oL) : (oL * box.short / oS, box.short)
        }
        (tL, tS) = (tL & ~1, tS & ~1)
        guard tL > cL, tS > cS, let cap = video[mime], cap.decodes(width: tL, height: tS, fps: fps) else { return current }
        return renderWidth < renderHeight ? (tS, tL) : (tL, tS)
    }

    public var canDoMirror: Bool { modes.isEmpty || modes.contains("mirror") }
    public var hasOpus: Bool { audio.contains("audio/opus") }
    public var hasPCM: Bool { audio.contains("audio/pcm") }
    /// The sound this receiver gets: the first of its own list (best first) the Mac can send, Opus or raw PCM (a
    /// receiver with no Opus decoder, as the iOS app); nil for none.
    public var audioCodec: String? { audioCodec(.auto) }
    /// The sound this receiver gets with the person's choice: the chosen format when it plays it, else its own best.
    public func audioCodec(_ choice: SoundFormat) -> String? { choice.pick(audio) }

    /// Short human-readable table for logs and `luch caps`.
    public func describe() -> String {
        var lines = ["receiver: \(name) (\(model)) type=\(deviceType)",
                     "modes: \(modes.joined(separator: ","))  max: \(maxSize)  opus: \(hasOpus ? "yes" : "no")  " +
                     "render: \(renderWidth)x\(renderHeight)@\(refreshRate)Hz (max \(maxRefreshRate))" +
                     (outputWidth > 0 ? "  output: \(outputWidth)x\(outputHeight)" : "")]
        for codec in VideoCodec.allCases {
            guard let cap = cap(codec) else { continue }
            let bench = cap.benchMs.map { String(format: "%.1f ms", $0) } ?? "-"
            lines.append("  \(codec.rawValue): decoder=\(cap.decoder) max=\(cap.maxWidth)x\(cap.maxHeight) " +
                         "1080p60=\(cap.fullHD60 ? "y" : "n") 2160p60=\(cap.uhd60 ? "y" : "n") " +
                         "10bit=\(cap.tenBit ? "y" : "n") low_latency=\(cap.lowLatency ? "y" : "n") bench=\(bench)")
        }
        if let cap = video[Self.av1] {
            let bench = cap.benchMs.map { String(format: "%.1f ms", $0) } ?? "-"
            lines.append("  \(Self.av1): decoder=\(cap.decoder) max=\(cap.maxWidth)x\(cap.maxHeight) bench=\(bench) " +
                         "(not sent: no AV1 encoder on this Mac)")
        }
        if let prefer { lines.append("  prefer: \(prefer)  (bench at \(benchRes ?? "?"))") }
        return lines.joined(separator: "\n")
    }
}

/// When the TV counts as hot (PROTOCOL.md 5), the rule of the receiver's own badge: its thermal headroom at
/// `Proto.hotHeadroom` or more, or a thermal status of moderate or worse.
public enum Heat {
    /// none=0, light=1, moderate=2, severe=3, critical=4, and worse.
    public static func rank(_ thermal: String?) -> Int {
        switch thermal {
        case "light": return 1
        case "moderate": return 2
        case "severe": return 3
        case "critical": return 4
        case "emergency": return 5
        case "shutdown": return 6
        default: return 0
        }
    }

    public static func isHot(headroom: Double?, thermal: String?) -> Bool {
        (headroom ?? -1) >= Proto.hotHeadroom || rank(thermal) >= 2
    }
}

/// One mode of a screen: pixels and refresh rate.
public struct DisplayMode: Equatable, CustomStringConvertible {
    public var width: Int
    public var height: Int
    public var hz: Int

    public init(width: Int, height: Int, hz: Int) {
        self.width = width
        self.height = height
        self.hz = hz
    }

    /// "3840x2160@60"; nil for anything else.
    public init?(_ text: String) {
        let at = text.split(separator: "@")
        let size = (at.first ?? "").split(separator: "x")
        guard at.count == 2, size.count == 2, let w = Int(size[0]), let h = Int(size[1]), let hz = Int(at[1]),
              w > 0, h > 0, hz > 0 else { return nil }
        self.init(width: w, height: h, hz: hz)
    }

    public var description: String { "\(width)x\(height)@\(hz)" }
}
