// This screen on a TV without Luch (luch-linux docs/other-tvs.md, "Mirroring"): Cast Streaming to a Chromecast or a
// Google TV, Miracast over MS-MICE to a sink on the network. Each way agrees with the TV on a picture and a sound,
// then takes the encoder's access units and the capture's sound; the TV asks back for key frames and ends the show.
// The Mac's capture and encoders (LuchEngine's TVMirror) feed any of them the same way.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// The picture agreed on with the TV.
public struct MirrorPicture: Equatable, Sendable {
    /// Luch's name of the codec: "video/avc" or "video/hevc".
    public var codec: String
    public var width: Int
    public var height: Int
    public var fps: Int
    public var kbps: Int
    /// The H.264 profile the TV wants ("baseline", "main", "high"); nil for the encoder's own.
    public var profile: String?

    public init(codec: String, width: Int, height: Int, fps: Int, kbps: Int, profile: String? = nil) {
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
        self.kbps = kbps
        self.profile = profile
    }
}

/// The sound a link takes from the capture: Opus packets, or 16-bit little-endian stereo PCM at 48 kHz that the link
/// encodes or frames itself (AAC for a Chromecast without Opus, LPCM for a Miracast sink). Frames of `frameMs`.
public enum MirrorSound: Equatable, Sendable {
    case opus(frameMs: Int)
    case pcm(frameMs: Int)

    public var frameMs: Int {
        switch self {
        case .opus(let ms), .pcm(let ms): return ms
        }
    }
}

/// Where a show to a TV without Luch is before its first picture, as luchd's `MirrorProgress` steps say it.
public enum MirrorStep: String, Sendable {
    /// The TV's app for it is being started (Cast's mirroring receiver).
    case launching
    /// The picture and sound are being agreed on (Cast's OFFER, Miracast's RTSP).
    case offering
    /// The TV is being invited (Miracast's SOURCE_READY) or connected to.
    case connecting
    /// This Mac and the TV are proving who they are (AirPlay's pairing).
    case pairing

    /// The words, with the TV's name.
    public func say(_ tv: String) -> String {
        switch self {
        case .launching: return "Starting mirroring on \(tv)…"
        case .offering: return "Agreeing on the picture with \(tv)…"
        case .connecting: return "Connecting to \(tv)…"
        case .pairing: return "Pairing with \(tv)…"
        }
    }
}

/// What this Mac could send, offered to the TV.
public struct MirrorWant: Equatable, Sendable {
    /// The picture's codecs this Mac encodes, best first; empty for sound only.
    public var codecs: [String]
    public var width: Int
    public var height: Int
    public var fps: Int
    public var kbps: Int
    public var audio: Bool

    public init(codecs: [String], width: Int, height: Int, fps: Int, kbps: Int, audio: Bool) {
        self.codecs = codecs
        self.width = width
        self.height = height
        self.fps = fps
        self.kbps = kbps
        self.audio = audio
    }
}

/// Luch's codec names, as the receivers' welcome and the TVs' offers use them.
public enum MirrorCodec {
    public static let avc = "video/avc"
    public static let hevc = "video/hevc"
}

/// A TV showing this screen. Its methods may be called from any thread; `onKeyframe` and `onEnd` are called on the
/// link's own threads.
public protocol MirrorLink: AnyObject {
    /// The picture to encode; nil for sound only.
    var picture: MirrorPicture? { get }
    /// The sound it takes; nil for none (the TV took none, or none was asked for).
    var sound: MirrorSound? { get }
    /// One access unit in Annex B, captured at `ptsUS` on the host clock (`hostMicros`).
    func video(_ annexB: Data, key: Bool, ptsUS: UInt64)
    /// One frame of sound as `sound` says, its first sample captured at `ptsUS`.
    func audio(_ frame: Data, ptsUS: UInt64)
    /// The TV wants a key frame (a lost picture, its own request).
    var onKeyframe: (() -> Void)? { get set }
    /// The show ended on the TV's side or the link broke: why, in words ("receiver", "replaced", "gone" or a sentence).
    var onEnd: ((String) -> Void)? { get set }
    /// The link's numbers, as `Stats` gives them for this way.
    func stats() -> [String: Any]
    /// Ends the show from this side; returns once the TV was told.
    func stop()
    /// Whether the TV wants pictures at a steady rate even when the screen stands still (a Miracast sink does).
    var wantsConstantRate: Bool { get }
}

extension MirrorLink {
    public var wantsConstantRate: Bool { false }
}

/// The host clock in µs: the one ScreenCaptureKit's and VideoToolbox's presentation times are on
/// (CMClockGetHostTimeClock, mach_absolute_time).
public func hostMicros() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000
}

/// The biggest even size inside `max` with the shape of `w`x`h` (a TV's limit on the picture).
public func fitPicture(_ w: Int, _ h: Int, into max: (Int, Int)?) -> (Int, Int) {
    guard let (mw, mh) = max, mw > 0, mh > 0, w > mw || h > mh else { return (w, h) }
    let s = min(Double(mw) / Double(w), Double(mh) / Double(h))
    let even = { (x: Double) in Swift.max(2, Int(x) & ~1) }
    return (even(Double(w) * s), even(Double(h) * s))
}
