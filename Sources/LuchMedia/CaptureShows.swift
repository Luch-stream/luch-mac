// What the sender's capture shows now, for sender_stats `capture` (PROTOCOL.md 4, "When sound comes and no picture"):
// the screen drawn, the one shared window off the screen, or the display asleep / the screen locked. A receiver that
// gets sound and no picture says which; the first-frame deadline (FirstFrame) does not count it against the encoder.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics
import Foundation

public enum CaptureShows: String, Sendable {
    case screen
    case appHidden = "app_hidden"
    case screenOff = "screen_off"

    /// Something new is drawn: the encoder can be expected to make frames.
    public var drawn: Bool { self == .screen }

    /// How long a shared window off the screen must have given no frame before it counts as hidden; it is shown again
    /// at its next frame or when it is on the screen. A moment's (switching Spaces, the share's own start) is not
    /// said; ScreenCaptureKit keeps capturing a window on another Space, which is off the screen as CGWindowList sees
    /// it but still gives frames when it changes.
    public static let hiddenAfter: TimeInterval = 3

    /// `asleep`: the display is asleep; `locked`: the screen is locked; `window`: one window is shared, `onScreen`
    /// whether it is on the screen now (not minimized, its app not hidden), `quiet` seconds since its last frame.
    public static func decide(asleep: Bool, locked: Bool, window: Bool, onScreen: Bool, quiet: TimeInterval)
        -> CaptureShows
    {
        if window && !onScreen && quiet >= hiddenAfter { return .appHidden }
        if asleep || locked { return .screenOff }
        return .screen
    }

    /// This Mac now, sharing `window` (nil: a whole screen) whose last frame came `quiet` seconds ago; `display` is the
    /// screen captured (ScreenCapture.displayID; the main one when nil or a window is shared).
    public static func now(window: CGWindowID?, display: CGDirectDisplayID? = nil, quiet: TimeInterval) -> CaptureShows {
        decide(asleep: CGDisplayIsAsleep(window == nil ? display ?? CGMainDisplayID() : CGMainDisplayID()) != 0, locked: screenLocked(), window: window != nil,
               onScreen: window.map(isOnScreen) ?? true, quiet: quiet)
    }

    /// The login window is over the screen (locked, or the session switched away).
    public static func screenLocked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return d["CGSSessionScreenIsLocked"] as? Bool == true || d[kCGSessionOnConsoleKey as String] as? Bool == false
    }

    /// Whether window `id` is on the screen: a minimized window, or one of a hidden app, is not; a gone one is not.
    public static func isOnScreen(_ id: CGWindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = list.first else { return false }
        return info[kCGWindowIsOnscreen as String] as? Bool ?? false
    }
}
