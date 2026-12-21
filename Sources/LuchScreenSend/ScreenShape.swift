// How a phone's screen goes to the TV when the phone turns. The sender alone turns (PROTOCOL.md 4, "A later start in
// the same session"): no `display` from the sender, nothing turned on the receiver. There are two shapes, portrait and
// landscape. ReplayKit hands the screen in its natural (portrait) buffer with the way it stands as an EXIF
// orientation: up or down is portrait and goes as it is; left or right is landscape and is turned upright here before
// the encoder, which is made again at the new size with an IDR and announced with a new `start`.
// SPDX-License-Identifier: GPL-3.0-or-later

public enum ScreenShape: Sendable, Equatable {
    case portrait
    case landscape

    /// The quarter turn that stands the natural buffer upright.
    public enum Turn: Sendable, Equatable {
        case none
        /// 90° clockwise.
        case clockwise
        /// 90° counterclockwise (270° clockwise).
        case counterclockwise
    }

    /// The turn for an EXIF orientation (CGImagePropertyOrientation's raw value, as RPVideoSampleOrientationKey
    /// carries it). 1 up and 3 down are portrait, left as they are: a 180° turn is not a new shape. 6 (right: the
    /// buffer is 90° counterclockwise from upright) turns clockwise, 8 (left) counterclockwise; their mirrored
    /// forms 5 and 7 the same way.
    public static func turn(exif: UInt32) -> Turn {
        switch exif {
        case 6, 5: return .clockwise
        case 8, 7: return .counterclockwise
        default: return .none
        }
    }

    public static func shape(_ turn: Turn) -> ScreenShape {
        turn == .none ? .portrait : .landscape
    }

    /// The picture's size on the wire: the capture's natural size, capped to `cap` on its shorter side (the
    /// broadcast extension's memory: 1280), even, and swapped for landscape. The same pixels either way.
    public static func wireSize(naturalWidth: Int, naturalHeight: Int, shape: ScreenShape,
                                cap: Int = 1280) -> (width: Int, height: Int) {
        let short = max(1, min(naturalWidth, naturalHeight))
        let scale = min(1.0, Double(cap) / Double(short))
        let w = max(2, Int(Double(naturalWidth) * scale) / 2 * 2)
        let h = max(2, Int(Double(naturalHeight) * scale) / 2 * 2)
        // The natural buffer is portrait on a phone; whatever it is, landscape is the wider of the two.
        let (portraitW, portraitH) = w <= h ? (w, h) : (h, w)
        return shape == .portrait ? (portraitW, portraitH) : (portraitH, portraitW)
    }
}

/// Settles the shape from frame to frame: a new shape is taken only after it held for `settle` frames, so a phone
/// passing through on its way does not make the encoder again twice.
public struct ShapeTracker: Sendable {
    public private(set) var shape: ScreenShape?
    private var candidate: ScreenShape?
    private var held = 0
    public let settle: Int

    public init(settle: Int = 3) {
        self.settle = max(1, settle)
    }

    /// The shape of this frame; returns the new settled shape when it changed (also the first one), else nil.
    public mutating func see(_ next: ScreenShape) -> ScreenShape? {
        if shape == nil {
            shape = next
            return next
        }
        guard next != shape else {
            candidate = nil
            held = 0
            return nil
        }
        if candidate != next {
            candidate = next
            held = 0
        }
        held += 1
        guard held >= settle else { return nil }
        shape = next
        candidate = nil
        held = 0
        return next
    }
}

/// Which captured frames are encoded: by time, at `fps` (a ProMotion screen may hand 120 a second, a still one far
/// fewer). Auto mode starts at the full rate and steps down to a half or a quarter while the extension's memory is
/// near its cap, and back up once it has stayed low a while.
public struct FramePacer: Sendable {
    /// The full rate this sender sends at.
    public static let baseFPS = 60
    /// 0: auto; 1, 2, 4: a fixed share of `baseFPS`.
    public let setting: Int
    public private(set) var divisor: Int
    private var lastUS: Int64?
    private var lowSince: Int64?

    public init(setting: Int) {
        let s = [0, 1, 2, 4].contains(setting) ? setting : 1
        self.setting = s
        divisor = s == 0 ? 1 : s
    }

    public var fps: Int { max(1, Self.baseFPS / divisor) }

    /// Whether the frame at `ptsUS` is encoded.
    public mutating func take(ptsUS: Int64) -> Bool {
        let interval = 1_000_000 / Int64(fps)
        // A little slack: frames come on the display's vsync, not exactly on the interval.
        if let last = lastUS, ptsUS - last < interval - 4_000, ptsUS >= last { return false }
        lastUS = ptsUS
        return true
    }

    /// Auto mode's look at the memory footprint (bytes) at `nowUS`; returns the new divisor when it changed.
    public mutating func memory(_ footprint: UInt64, nowUS: Int64) -> Int? {
        guard setting == 0, footprint > 0 else { return nil }
        let mb = footprint / (1024 * 1024)
        var next = divisor
        if mb >= 44 {
            next = min(4, divisor * 2)
            lowSince = nil
        } else if mb < 32 {
            if let since = lowSince {
                if nowUS - since >= 5_000_000, divisor > 1 {
                    next = divisor / 2
                    lowSince = nowUS
                }
            } else {
                lowSince = nowUS
            }
        } else {
            lowSince = nil
        }
        guard next != divisor else { return nil }
        divisor = next
        return next
    }
}
