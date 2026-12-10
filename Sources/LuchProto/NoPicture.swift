// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A mirror whose picture does not come (PROTOCOL.md 4, "When sound comes and no picture"): from what reached the
/// receiver since the session's start, whether to say so and why. Sound or the sender's stats arrive, and for
/// `afterMs` not one video datagram: the sender's stats tell a picture it does not make (0 fps, a shared app hidden,
/// its screen off) from one it sends that never arrives. Times in ms from the caller; luch-parity's
/// spec/no_picture.json is its test. Safe from any thread, as luch-android's synchronized NoPicture.
public final class NoPicture: @unchecked Sendable {
    public static let afterMs: Int64 = 5000

    public enum Why: String, Sendable {
        case appHidden = "app_hidden", screenOff = "screen_off", notMade = "not_made", notArriving = "not_arriving",
            unknown

        /// The name in the parity spec and the log.
        public var wire: String { rawValue }
    }

    private let lock = NSLock()
    private let start: Int64
    private var heard = false, video = false, said = false, clear = false
    /// The sender's latest fps, nil before any stats said one; its latest capture, nil when it says none.
    private var fps: Double?
    private var capture: String?
    private var stats = false
    private var lastTold: Why?

    public init(start: Int64) {
        self.start = start
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// A sound packet arrived.
    public func audio(_ now: Int64) {
        locked { heard = true }
    }

    /// A video datagram arrived. The first after the receiver said the picture was missing returns its delay, ms from
    /// the start, for the log; otherwise nil.
    public func video(_ now: Int64) -> Int64? {
        locked {
            if video { return nil }
            video = true
            if !said { return nil }
            clear = true
            return now - start
        }
    }

    /// A sender_stats: `fps` (nil when it has none: the last one stays), `capture` (nil when it has none).
    public func senderStats(fps: Double?, capture: String?) {
        locked {
            stats = true
            if let fps, fps >= 0 { self.fps = fps }
            // a capture this receiver does not know reads as absent (protocol/README.md: lenient field by field)
            self.capture = capture == "app_hidden" || capture == "screen_off" ? capture : nil
        }
    }

    /// What to say now, nil for nothing: too early, nothing heard, or the picture came.
    public func check(_ now: Int64) -> Why? {
        locked { checkLocked(now) }
    }

    private func checkLocked(_ now: Int64) -> Why? {
        if video || now - start < Self.afterMs || (!heard && !stats) { return nil }
        let w: Why
        if capture == "app_hidden" {
            w = .appHidden
        } else if capture == "screen_off" {
            w = .screenOff
        } else if let fps {
            w = fps == 0 ? .notMade : .notArriving
        } else {
            w = .unknown
        }
        said = true
        return w
    }

    /// As `check`, but only a verdict other than the last one returned here: what is new to say.
    public func changed(_ now: Int64) -> Why? {
        locked {
            guard let w = checkLocked(now), w != lastTold else { return nil }
            lastTold = w
            return w
        }
    }

    /// True once after the picture came following something said: the words can go.
    public func cleared() -> Bool {
        locked {
            let c = clear
            clear = false
            return c
        }
    }

    /// Whether a video datagram arrived.
    public var gotVideo: Bool { locked { video } }

    /// The verdict last returned by `changed`, nil for none: for a problem report.
    public var told: Why? { locked { lastTold } }

    // MARK: - the log's lines (PROTOCOL.md 4), as luch-android writes them

    /// `no picture 5 s after the start: <why>; sound packets N, video datagrams M, sender says fps F[, capture C]`, or
    /// `, no sender_stats` when the sender sent none. `stats`: its latest fps and capture as it sent them.
    public static func line(_ why: Why, seconds: Int64, sound: Int, datagrams: Int,
                            stats: (fps: String, capture: String?)?) -> String {
        var s = "no picture \(seconds) s after the start: \(why.wire); sound packets \(sound), video datagrams \(datagrams)"
        if let stats {
            s += ", sender says fps \(stats.fps)" + (stats.capture.map { ", capture \($0)" } ?? "")
        } else {
            s += ", no sender_stats"
        }
        return s
    }

    /// `video from <addr>:<port>, <ms> ms after the start[: the picture came late, after the TV said it had none]`.
    public static func videoLine(address: String, port: Int, ms: Int64, late: Bool) -> String {
        "video from \(hostPort(address, UInt16(clamping: port))), \(ms) ms after the start"
            + (late ? ": the picture came late, after the TV said it had none" : "")
    }

    /// A JSON value from a message as the log shows it: a whole number without its point, absent as null.
    public static func wireText(_ v: Any?) -> String {
        switch v {
        case nil, is NSNull: return "null"
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID():
            return n.boolValue ? "true" : "false"
        case let n as NSNumber:
            let d = n.doubleValue
            return d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : "\(d)"
        case let s as String: return s
        default: return "\(v!)"
        }
    }
}
