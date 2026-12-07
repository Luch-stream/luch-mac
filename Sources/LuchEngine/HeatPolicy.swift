// "When the TV Is Hot": what to do once a watched receiver runs hot (Heat.isHot, PROTOCOL.md 5). Only say so is the
// default, and nothing changes behind the person's back: lowering the bitrate, the quality or the frame rate is a
// choice made in the menu, and so is going back once the TV has cooled down. One episode restarts the session once
// on the way in and, when asked, once on the way out.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum HotAction: String, CaseIterable {
    /// Say so in the menu (as without a policy), change nothing.
    case warn
    /// 60% of the bitrate.
    case bitrate
    /// One quality preset lower (1080p to 720p, 4K to 2K…).
    case quality
    /// 30 frames a second.
    case fps
    /// Both the lower bitrate and 30 frames a second.
    case both

    public var label: String {
        switch self {
        case .warn: return "Only Say So"
        case .bitrate: return "Lower the Bitrate"
        case .quality: return "Lower the Quality"
        case .fps: return "30 Frames a Second"
        case .both: return "Lower the Bitrate and 30 fps"
        }
    }
}

public struct HeatPolicy {
    public var action: HotAction
    public var restoreWhenCool: Bool
    /// The lower settings are in use.
    public private(set) var applied = false

    public init(action: HotAction = .warn, restoreWhenCool: Bool = false) {
        self.action = action
        self.restoreWhenCool = restoreWhenCool
    }

    /// Cooled down: well under the hot line, so the session does not swing back and forth at its edge.
    public static func isCool(headroom: Double?, thermal: String?) -> Bool {
        (headroom ?? -1) < Proto.hotHeadroom - 0.15 && Heat.rank(thermal) < 2
    }

    /// The receiver's state from its stats; true when the session should start again with `adjust`.
    public mutating func update(headroom: Double?, thermal: String?) -> Bool {
        if !applied, action != .warn, Heat.isHot(headroom: headroom, thermal: thermal) {
            applied = true
            return true
        }
        if applied, restoreWhenCool, Self.isCool(headroom: headroom, thermal: thermal) {
            applied = false
            return true
        }
        return false
    }

    /// A new receiver or a session the person started again: back to their own settings.
    public mutating func reset() { applied = false }

    /// The person's options, lowered while `applied`.
    public func adjust(_ o: inout MirrorOptions) {
        guard applied else { return }
        if action == .bitrate || action == .both {
            let now = o.bitrate > 0 ? o.bitrate : Proto.videoKbps
            o.bitrate = max(3_000, Int(Double(now) * 0.6 / 1000) * 1000)
        }
        if action == .fps || action == .both {
            // The size stays judged at the person's own rate: 30 frames must not aim a hot TV at 4K30 (PROTOCOL.md 5).
            o.chosenFps = o.chosenFps ?? o.fps
            o.fps = min(o.fps, 30)
        }
        if action == .quality { o.preset = Self.stepDown(o.preset) }
    }

    static func stepDown(_ p: QualityPreset) -> QualityPreset {
        switch p {
        case .auto, .low, .balanced: return .low
        case .high: return .balanced
        case .max: return .high
        }
    }
}
