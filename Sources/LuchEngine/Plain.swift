// What the menu bar says, in plain words: a refusal with what to do now, why a session ended, and the line about
// a running session. The receivers, the network and the engine answer in short technical English ("receiver went
// away", "receiver did not answer hello"), which says nothing to most people. The kinds are GNOME's
// (gnome-extension/luch@toxblh.github.io/plain.js): PlainTests checks both against gnome-extension/tests/problems.json.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum Plain {
    /// The TV could not bring its screen up for a show, which waits there a minute (PROTOCOL.md 4, "When the screen
    /// does not come up"): told instead of the receiver's `screen_not_shown`.
    public static let screenNotShown = "The TV did not open the player. Open Luch on the TV and the show opens "
        + "(it waits a minute). To have it open by itself: Luch's settings on the TV, \"Open shows by itself\"."
    /// Nobody opened Luch on the TV within that minute: the TV's `stop` with reason `screen_not_shown`.
    public static let nobodyOpened = "Nobody opened the show on the TV"
    /// The same by hand, for the details: the package of the build on the TV.
    public static let screenAdb = "adb shell appops set ru.toxblh.luch SYSTEM_ALERT_WINDOW allow "
        + "(ru.toxblh.luch.dev for a development build)"

    /// The reason a session ends with when another device stopped its show, the stopper's name after it.
    public static let stoppedElsewhere = TVShowing.stoppedElsewhere

    /// In order: the first that matches wins.
    private static let kinds: [(String, NSRegularExpression)] = [
        // The person closed a picker or a dialog: nothing to tell them.
        ("cancelled", "portal.*cancel|cancelled by the user"),
        ("noService", "is luchd running|ServiceUnknown|NameHasNoOwner|was not provided by any \\.service"),
        // A Linux computer's Wi-Fi Direct not ready (wpa_supplicant restarting): GNOME's kind, kept the same here so
        // both tell problems.json alike (this Mac has no NetworkManager).
        ("p2pNotReady", "Wi-Fi Direct on this computer isn.t ready|because device is not available"
            + "|management interface is currently unavailable"),
        ("sleepOff", "sleep is off on the receiver"),
        ("sleepOld", "too old to be put to sleep"),
        ("wrongCode", "wrong code"),
        ("codeDigits", "the code is \\d+ digits"),
        ("codeLate", "no code was entered .* in time"),
        ("refused", "refused the (direct )?connection"),
        ("busy", " is busy\\b"),
        // A group: the receiver plays something of this Mac's already, or cannot decode the group's picture.
        ("playingHere", " is playing already\\b"),
        ("codec", "cannot decode (HEVC|AV1)"),
        ("already", "already (mirroring|connected)"),
        ("update", ": update it\\b|cannot \\w+ yet: update"),
        // macOS refused the capture (CaptureError.notAllowed): Screen Recording off for Luch, turned off during the
        // show, or macOS's periodic question not answered with Allow.
        ("screenRecording", "does not allow Luch to record the screen"),
        // The person stopped it from macOS's own screen-sharing item in the menu bar (CaptureError.stoppedInMenuBar).
        ("stoppedInMenuBar", "screen sharing was stopped from macOS's menu bar"),
        // ScreenCaptureKit lists no screen: this Mac is locked or asleep (Capture.swift).
        ("screenOff", "no displays to capture"),
        // The TV's virtual screen did not come up: Extend/Mirror not answered, or Mirror chosen (Capture.swift).
        ("tvScreen", "the TV's screen did not come up"),
        // The receiver's own screen did not come up for a show, which waits there (PROTOCOL.md 4).
        ("screenNotShown", "screen_not_shown"),
        // macOS lets an app reach the TVs on the network only once the person allowed it (Privacy & Security ›
        // Local Network); until then Network.framework says "Network is down" (NWError 50, ENETDOWN).
        ("localNetwork", "NWError error 50\\b|network is down"),
        ("unreachable", "went away|did not answer| is not connected|channel closed|timed out|connection refused|no route to host"
            + "|network is unreachable|host is down|connection reset|broken pipe"),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1, options: [.caseInsensitive])) }

    private static let words: [String: String] = [
        "noService": "Luch's service is not running on this computer.",
        "p2pNotReady": "Wi-Fi Direct on this computer isn't ready (its Wi-Fi is reconnecting). Try again in a moment.",
        "sleepOff": "This TV cannot be turned off from here yet. On the TV, open Luch › Settings › Turn off from a computer.",
        "sleepOld": "This TV cannot be turned off from here: it needs Android 9 or newer.",
        "wrongCode": "Wrong code. The TV shows a new one: do it again and type that.",
        "codeDigits": "The code is the 6 digits on the TV.",
        "codeLate": "The code was not typed in time. Do it again: the TV shows a new code.",
        "refused": "The TV said no. Try again and press Allow on the TV.",
        "busy": "The TV is showing another device. Stop that there, or wait.",
        "playingHere": "This TV is already showing something from this Mac. Stop that first.",
        "codec": "This TV cannot show the picture the way the others already get it. Stop, then start again with it ticked too: a way for all is chosen then.",
        "already": "Already mirroring to this TV.",
        "update": "Luch on the TV is too old for this: update it.",
        "screenRecording": "macOS does not let Luch record the screen. Open System Settings › Privacy & Security › "
            + "Screen & System Audio Recording, turn Luch on (off and on again if it is on), then restart Luch.",
        "stoppedInMenuBar": "The show was stopped from macOS's screen sharing item in the menu bar.",
        "screenOff": "This Mac's screen is locked or asleep. Unlock it, then try again.",
        "tvScreen": "The TV's screen did not come up on this Mac. When macOS asks, choose Extend (not Mirror), then try again.",
        "screenNotShown": screenNotShown,
        "localNetwork": "This Mac does not let Luch reach the TV. Open System Settings › Privacy & Security › Local Network, turn Luch on, then try again.",
        "unreachable": "The TV does not answer. Check that it is on and Luch is open on it, then try again.",
    ]

    /// The kinds that are the person's own doing, a TV's answer to them, or this Mac's situation (a cancel, a
    /// refusal, a wrong code, a busy TV): told in the menu, never sent as error reports.
    public static let theirKinds: Set<String> = ["cancelled", "refused", "busy", "wrongCode", "codeDigits", "codeLate",
                                                 "already", "playingHere", "sleepOff", "sleepOld", "localNetwork",
                                                 "screenOff", "screenNotShown", "screenRecording", "stoppedInMenuBar",
                                                 "p2pNotReady"]

    /// A TV that takes no connection at all: off, or not on this network; refused, or a connection that never came up
    /// in time (AsyncControlChannel's and TLSLink's connect). The TV's doing, as luch-win and the phone decide too; a
    /// TV that answered and then went away or went quiet mid-show stays an "unreachable" that is reported.
    private static let off = try! NSRegularExpression(
        pattern: "does not answer \\(switched off|connection refused|no route to host|host is down|network is unreachable"
            + "|connect \\S+ timed out|TLS to \\S+: timed out",
        options: [.caseInsensitive])

    /// Whether a failure's text is of one of those kinds, or a TV that is off.
    public static func theirs(_ text: String) -> Bool {
        theirKinds.contains(kind(text))
            || off.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// The kind of trouble a refusal is, or "other" for one told as it is.
    public static func kind(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return kinds.first { $0.1.firstMatch(in: text, range: range) != nil }?.0 ?? "other"
    }

    /// Every kind there is, for the tests.
    public static var allKinds: [String] { kinds.map(\.0) }

    /// The refusal for a person: plain words and what to do, the text itself when it is not a known kind, nil when
    /// there is nothing to tell (they cancelled it themselves).
    public static func problem(_ text: String) -> String? {
        let k = kind(text)
        if k == "cancelled" { return nil }
        return words[k] ?? text
    }

    /// Why a session ended, for the menu; nil when the person ended it here (Stop, switching, quitting).
    public static func stopped(_ reason: String) -> String? {
        switch reason {
        case "menu", "switch", "quit", "SIGINT": return nil
        case "receiver stopped": return "Stopped on the TV"
        case "screen_not_shown": return nobodyOpened
        case _ where reason.hasPrefix(stoppedElsewhere):
            // Another paired device stopped the show (PROTOCOL.md 4o): its name, or none when it gave none.
            let who = OneLine.text(String(reason.dropFirst(stoppedElsewhere.count)), limit: 60)
            return (who.isEmpty ? "Another device" : who) + " stopped the show"
        default:
            if reason.hasPrefix("capture: ") {
                let why = String(reason.dropFirst("capture: ".count))
                if ["screenRecording", "stoppedInMenuBar"].contains(kind(why)), let words = problem(why) {
                    return "Stopped: " + words
                }
                return "Stopped: macOS ended the screen recording (\(why))"
            }
            return "Stopped: " + (problem(reason) ?? reason)
        }
    }

    /// A running session in two lines: `line` for everyone (the delay, the picture's rate, and while `watch` is on
    /// the TV's battery and a hot TV), `details` the numbers behind it for the tooltip.
    public static func session(_ s: SessionStats, watch: Bool = false) -> (line: String, details: String) {
        var line = String(format: "Delay ≈ %.0f ms · %.0f fps", s.estMs, s.fps)
        if watch {
            if let battery = s.battery { line += " · TV battery \(battery)%" + (s.charging == true ? ", charging" : "") }
            // Warn, never throttle on its own: the person decides whether to lower the quality.
            if Heat.isHot(headroom: s.thermalHeadroom, thermal: s.thermal) { line += " · the TV is hot: lower the quality" }
        }
        var details = String(format: "≈ %.0f ms: this Mac %.1f ms, network round trip %.1f ms", s.estMs, s.hostMs, s.rttMs)
        if let decode = s.decodeMs { details += String(format: ", TV decoding %.1f ms", decode) }
        details += String(format: " · %.0f fps · %.1f Mbit/s", s.fps, s.mbps)
        if !watch, let battery = s.battery { details += " · TV battery \(battery)%" }
        if let thermal = s.thermal, thermal != "none" { details += " · TV thermal: \(thermal)" }
        if let headroom = s.thermalHeadroom { details += String(format: " · headroom %.2f", headroom) }
        return (line, details)
    }
}

extension SizeMode {
    /// The menu's words for it: what the person sees on the TV.
    public var label: String {
        switch self {
        case .fit: return "Fit: No Bars, Nothing Cut (Recommended)"
        case .source: return "This Mac's Shape: Bars on the TV"
        case .client: return "Fill the TV: the Edges Cut Off"
        case .average: return "In Between: Thin Bars, Less Cut"
        }
    }
}
