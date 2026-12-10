// The session's setup on `urn:x-cast:com.google.cast.webrtc` (Open Screen's `offer_messages.h`,
// `answer_messages.h`): the sender OFFERs every stream it could send, each with its own SSRC, AES key and IV mask,
// codec, timebase and target playout delay; the receiver ANSWERs with the UDP port to send to, the streams it takes
// (`sendIndexes`), their SSRCs on its side, and limits it wants kept (`constraints`). As luchd's cast_stream/offer.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum CastOffer {
    public static let namespace = "urn:x-cast:com.google.cast.webrtc"
    /// What Chrome sends whatever the codec, and what some Android TV receivers insist on (Open Screen's
    /// `kVideoHackForAndroidTV`/`kAudioHackForAndroidTV`, crbug.com/631828).
    public static let videoPayloadType: UInt8 = 96
    public static let audioPayloadType: UInt8 = 127
    public static let videoClock: UInt32 = 90_000
    public static let audioClock: UInt32 = 48_000
    /// Open Screen reads a targetDelay outside this as its default of 400 ms.
    public static let maxDelayMs = 5000
    public static let opus = "audio/opus"
    public static let aac = "audio/aac"
    /// The sound's bit rates offered: Opus as Luch sends it, AAC-LC as luchd's encoder makes it.
    public static let opusBps = 128_000
    public static let aacBps = 128_000

    /// One stream we offer.
    public struct Stream: Equatable {
        public var index: Int
        /// Luch's name of the codec ("video/avc", ...) or "audio/opus", "audio/aac".
        public var mime: String
        public var ssrc: UInt32
        public var key: [UInt8]
        public var mask: [UInt8]

        public init(index: Int, mime: String, ssrc: UInt32, key: [UInt8], mask: [UInt8]) {
            self.index = index
            self.mime = mime
            self.ssrc = ssrc
            self.key = key
            self.mask = mask
        }

        public var video: Bool { mime.hasPrefix("video/") }
        public var payloadType: UInt8 { video ? videoPayloadType : audioPayloadType }
        public var clock: UInt32 { video ? videoClock : audioClock }
    }

    /// Cast's name of a codec.
    public static func codecName(_ mime: String) -> String? {
        switch mime {
        case MirrorCodec.avc: return "h264"
        case MirrorCodec.hevc: return "hevc"
        case "video/av1": return "av1"
        case "video/vp9": return "vp9"
        case opus: return "opus"
        case aac: return "aac"
        default: return nil
        }
    }

    static func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

    /// The OFFER: `streams` (video ones described by `picture`), each to be played `delayMs` after it is captured.
    public static func offer(seq: Int, streams: [Stream], picture: MirrorPicture, delayMs: Int) -> [String: Any] {
        let supported: [[String: Any]] = streams.map { s in
            var v: [String: Any] = [
                "index": s.index, "rtpProfile": "cast", "rtpPayloadType": Int(s.payloadType), "ssrc": Int(s.ssrc),
                "targetDelay": min(delayMs, maxDelayMs), "aesKey": hex(s.key), "aesIvMask": hex(s.mask),
                "timeBase": "1/\(s.clock)", "codecName": codecName(s.mime) ?? "",
                "receiverRtcpEventLog": false, "rtpExtensions": ["adaptive_playout_delay"],
            ]
            if s.video {
                v["type"] = "video_source"
                v["maxFrameRate"] = "\(picture.fps)000/1000"
                v["maxBitRate"] = picture.kbps * 1000
                v["resolutions"] = [["width": picture.width, "height": picture.height]]
            } else {
                v["type"] = "audio_source"
                v["bitRate"] = s.mime == aac ? aacBps : opusBps
                v["sampleRate"] = Int(audioClock)
                v["channels"] = 2
            }
            return v
        }
        return ["type": "OFFER", "seqNum": seq,
                "offer": ["castMode": "mirroring", "receiverGetStatus": false, "supportedStreams": supported]]
    }

    /// What the receiver took.
    public struct Answer: Equatable {
        public var udpPort: UInt16
        /// Our stream indexes it takes, with its own SSRC for each (0 when it gives none).
        public var taken: [(index: Int, ssrc: UInt32)]
        /// The most it wants of the picture: bits per second, width and height; and of the delay.
        public var maxBps: Int?
        public var maxSize: (Int, Int)?
        public var maxDelayMs: Int?

        public static func == (a: Answer, b: Answer) -> Bool {
            a.udpPort == b.udpPort && a.taken.map(\.index) == b.taken.map(\.index)
                && a.taken.map(\.ssrc) == b.taken.map(\.ssrc) && a.maxBps == b.maxBps
                && a.maxSize?.0 == b.maxSize?.0 && a.maxSize?.1 == b.maxSize?.1 && a.maxDelayMs == b.maxDelayMs
        }
    }

    static func int(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue }

    /// The ANSWER to OFFER `seq`: nil for any other message, a failure with the receiver's reason when it refused.
    public static func answer(_ v: [String: Any], seq: Int) -> Result<Answer, TVError>? {
        guard v["type"] as? String == "ANSWER", int(v["seqNum"]) == seq else { return nil }
        guard v["result"] as? String == "ok" else {
            let e = v["error"]
            let why = (e as? [String: Any])?["description"] as? String ?? e as? String ?? "no reason given"
            // "No supported streams": it takes none of what was offered (for sound alone: the fallback's code).
            return .failure(TVError("the TV refused the stream: \(why)",
                                    code: why.lowercased().contains("no supported stream") ? "NO_SOUND" : "REFUSED"))
        }
        let a = v["answer"] as? [String: Any] ?? [:]
        guard let port = int(a["udpPort"]), (1..<65536).contains(port) else {
            return .failure(TVError("an ANSWER without a UDP port"))
        }
        let ssrcs = (a["ssrcs"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.uint32Value }
        let taken = (a["sendIndexes"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue }.enumerated()
            .map { (index: $0.element, ssrc: $0.offset < ssrcs.count ? ssrcs[$0.offset] : 0) }
        let constraints = a["constraints"] as? [String: Any] ?? [:]
        let video = constraints["video"] as? [String: Any] ?? [:]
        let audio = constraints["audio"] as? [String: Any] ?? [:]
        let dims = video["maxDimensions"] as? [String: Any] ?? [:]
        let size = int(dims["width"]).flatMap { w in int(dims["height"]).map { (w, $0) } }
        return .success(Answer(udpPort: UInt16(port), taken: taken, maxBps: int(video["maxBitRate"]).flatMap { $0 > 0 ? $0 : nil },
                               maxSize: size,
                               maxDelayMs: (int(video["maxDelay"]) ?? int(audio["maxDelay"])).map { min(max($0, 1), maxDelayMs) }))
    }
}
