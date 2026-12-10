// Whether a VideoToolbox session that is encoding still works: what tells a session that broke in the middle of a
// show (the GPU or the media server reset under it, the encoder failing every frame, or no frame coming out) from a
// frame that failed once. The show then goes on with the next encoder of its ladder (EncoderLadder in LuchEngine).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import VideoToolbox

public struct EncoderHealth {
    /// Failed frames in a row that make a broken encoder; one or two may be the moment's (a frame refused under load).
    public static let failuresInARow = 3
    /// No frame out for this long, while frames went in, is a stuck encoder...
    public static let quiet: TimeInterval = 2
    /// ...or this long for the software encoder: on the CPU it is slowed by a busy Mac, not stuck as a hardware
    /// session whose GPU or media server reset under it.
    public static let softwareQuiet: TimeInterval = 6
    /// ...once at least this many went in unanswered: a still screen feeds about a frame a second.
    public static let unanswered = 5

    private var failures = 0
    private var fedSince = 0
    private var firstUnanswered: TimeInterval?
    /// What broke it, once it broke; it stays broken.
    public private(set) var broken: String?
    /// How long no frame out is a stuck encoder (`quiet`, `softwareQuiet`).
    private let quietFor: TimeInterval

    public init(software: Bool = false) {
        quietFor = software ? Self.softwareQuiet : Self.quiet
    }

    /// A frame went in at `t`; returns why the encoder is broken when this frame shows it (nothing came out for long).
    public mutating func fed(at t: TimeInterval) -> String? {
        guard broken == nil else { return nil }
        fedSince += 1
        let since = firstUnanswered ?? t
        firstUnanswered = since
        if fedSince >= Self.unanswered, t - since >= quietFor {
            return breaks(String(format: "no frame out for %.1f s while %d went in", t - since, fedSince))
        }
        return nil
    }

    /// The encoder answered a frame (a frame out, or one it dropped on purpose): it works.
    public mutating func answered() {
        failures = 0
        fedSince = 0
        firstUnanswered = nil
    }

    /// A frame failed with `status` (at its encode call or in its output); returns why the encoder is broken when this
    /// failure makes it so: a session that is gone at once, others after `failuresInARow` in a row.
    public mutating func failed(_ status: OSStatus) -> String? {
        guard broken == nil else { return nil }
        failures += 1
        let gone = Self.gone.contains(status)
        guard gone || failures >= Self.failuresInARow else { return nil }
        let what = Self.names[status].map { " (\($0))" } ?? ""
        return breaks(gone ? "encode failed: \(status)\(what)"
                           : "encode failed \(failures) times in a row, last \(status)\(what)")
    }

    private mutating func breaks(_ why: String) -> String {
        broken = why
        return why
    }

    /// The session itself is no more: another frame cannot help.
    static let gone: Set<OSStatus> = [kVTInvalidSessionErr, kVTVideoEncoderMalfunctionErr, kVTVideoEncoderNotAvailableNowErr]
    static let names: [OSStatus: String] = [
        kVTInvalidSessionErr: "the session is no longer valid",
        kVTVideoEncoderMalfunctionErr: "the encoder malfunctioned",
        kVTVideoEncoderNotAvailableNowErr: "the encoder is not available now",
    ]
}

/// A test switch (`LUCH_ENCODER`), for trying the ladder without a GPU that fails: `fail-after:N` breaks every encoder
/// after N frames out, as a session invalidated under it would; `fail-after:N:<codec or encoder>` only that one
/// (`fail-after:30:video/hevc`, `fail-after:30:h264_videotoolbox`); `refuse:<codec or encoder>` makes it refuse to open.
/// Several are joined with commas.
public struct EncoderFault: Equatable, Sendable {
    public var failAfter: [(frames: Int, which: String?)] = []
    public var refuse: [String] = []

    public init?(_ spec: String?) {
        guard let spec, !spec.isEmpty else { return nil }
        for part in spec.split(separator: ",") {
            let bits = part.split(separator: ":", maxSplits: 2).map(String.init)
            switch (bits.first, bits.count) {
            case ("fail-after", 2...):
                guard let n = Int(bits[1]), n >= 0 else { return nil }
                failAfter.append((n, bits.count > 2 ? bits[2] : nil))
            case ("refuse", 2):
                refuse.append(bits[1])
            default:
                return nil
            }
        }
    }

    /// The switch this process was started with.
    public static var fromEnvironment: EncoderFault? { EncoderFault(ProcessInfo.processInfo.environment["LUCH_ENCODER"]) }

    /// After how many frames out the encoder of `codec` named `name` breaks, if it does.
    public func breaks(_ codec: VideoCodec, _ name: String) -> Int? {
        failAfter.first { $0.which == nil || $0.which == codec.rawValue || $0.which == name }?.frames
    }

    public func refuses(_ codec: VideoCodec, _ name: String) -> Bool {
        refuse.contains { $0 == codec.rawValue || $0 == name }
    }

    public static func == (a: EncoderFault, b: EncoderFault) -> Bool {
        a.refuse == b.refuse && a.failAfter.map(\.frames) == b.failAfter.map(\.frames)
            && a.failAfter.map(\.which) == b.failAfter.map(\.which)
    }
}
