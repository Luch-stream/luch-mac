// The encoders a show may use, in order, and what it does when the one in use refuses at the start or breaks in the
// middle (luchd's ladder.rs, the same lines in the log): the codec picked first, the other codec this Mac encodes in
// hardware that the receiver shows, and H.264 in software last. A step to another codec is a new `start` on the same
// connection (PROTOCOL.md 4, "A start again"); to another encoder of the same codec, a keyframe. A rung that failed
// is not tried again in the session; when none is left the show ends with words naming each failure.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchMedia

/// One rung: a codec and the VideoToolbox encoder asked for it.
public struct EncoderRung: Hashable, CustomStringConvertible {
    public let codec: VideoCodec
    public let mode: EncoderMode

    public init(codec: VideoCodec, mode: EncoderMode) {
        self.codec = codec
        self.mode = mode
    }

    /// hevc_videotoolbox, h264_videotoolbox, h264_videotoolbox_sw.
    public var name: String { VideoEncoder.name(codec, mode) }
    public var description: String { "\(codec.rawValue) \(name)" }
}

public enum EncoderLadder {
    /// `first` (the plan's codec) in hardware, then the other codecs the receiver `shows` that this Mac has in
    /// `hardware`, then H.264 in software (Apple has no software HEVC encoder). With no hardware for anything the
    /// receiver shows: what VideoToolbox picks for `first`, as before there was a ladder. A codec the person
    /// `chose` has no other codec in hardware after it, only H.264 in software as the last way to go on.
    public static func build(first: VideoCodec, chosen: Bool = false, shows: (VideoCodec) -> Bool,
                             hardware: (VideoCodec) -> Bool) -> [EncoderRung] {
        var out = [first] + (chosen ? [] : VideoCodec.allCases.filter { $0 != first })
        out = out.filter { shows($0) && hardware($0) }
        var rungs = out.map { EncoderRung(codec: $0, mode: .hardware) }
        if shows(.h264) {
            rungs.append(EncoderRung(codec: .h264, mode: .software))
        } else if rungs.isEmpty {
            rungs.append(EncoderRung(codec: first, mode: .any))
        }
        return rungs
    }
}

/// A show going down its ladder: the rung in use, and every failure so far.
public struct EncoderClimb {
    public private(set) var rungs: [EncoderRung]
    private var at = 0
    public private(set) var failures: [(rung: EncoderRung, why: String)] = []

    /// `ladder` without the rungs that failed earlier in the session (`skipping`).
    public init(_ ladder: [EncoderRung], skipping: Set<EncoderRung> = []) {
        rungs = ladder.filter { !skipping.contains($0) }
    }

    /// The rung in use; nil once every one failed.
    public var rung: EncoderRung? { at < rungs.count ? rungs[at] : nil }

    public enum Step: Equatable {
        /// Goes on with this rung.
        case next(EncoderRung)
        /// None is left: the show ends with these words.
        case end(String)
    }

    /// The rung in use failed (`why`): the next one, or the end.
    public mutating func failed(_ why: String) -> Step {
        guard let r = rung else { return .end(endWords) }
        failures.append((r, why))
        at += 1
        return rung.map { .next($0) } ?? .end(endWords)
    }

    /// The words that end a show: every failure, in order.
    public var endWords: String {
        "no encoder of this Mac would go on with the picture: "
            + failures.map { "\($0.rung): \($0.why)" }.joined(separator: "; ")
    }

    /// `encoder video/hevc hevc_videotoolbox broke mid-show: …; next video/avc h264_videotoolbox`.
    public static func failureLine(_ r: EncoderRung, _ why: String, midShow: Bool, next: EncoderRung?) -> String {
        "encoder \(r) \(midShow ? "broke mid-show" : "refused at start"): \(why); "
            + (next.map { "next \($0)" } ?? "no other encoder")
    }

    /// `start again with video/avc 1920x1080: hevc_videotoolbox broke mid-show`.
    public static func startAgainLine(_ next: EncoderRung, width: Int, height: Int, after r: EncoderRung,
                                      midShow: Bool) -> String {
        "start again with \(next.codec.rawValue) \(width)x\(height): \(r.name) "
            + (midShow ? "broke mid-show" : "refused at start")
    }

    /// `video/avc goes on with h264_videotoolbox_sw: no new start, a keyframe first`.
    public static func goesOnLine(_ next: EncoderRung) -> String {
        "\(next.codec.rawValue) goes on with \(next.name): no new start, a keyframe first"
    }
}
