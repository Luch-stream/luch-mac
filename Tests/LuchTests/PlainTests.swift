// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchEngine
import LuchMedia
import ScreenCaptureKit

/// The menu's plain words: the same kinds of trouble as GNOME's plain.js (gnome-extension/tests/problems.json),
/// why a session ended, and the line about a running session.
final class PlainTests: XCTestCase {
    func testEachRefusalIsToldAsTheKindItIsAsOnGNOME() throws {
        let data = try Data(contentsOf: LuchLinux.file("gnome-extension/tests/problems.json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String]])
        XCTAssertGreaterThan(vectors.count, 20)
        for v in vectors { XCTAssertEqual(Plain.kind(v[0]), v[1], v[0]) }
    }

    /// An AirPlay TV's pairing that failed at a step: told in plain words with the step, in English, Russian and
    /// Ukrainian; the wrong code and the lockout keep their own words, with their step.
    func testAPairingStepsFailureIsToldWithItsStep() {
        let tv = "Living room TV: "
        XCTAssertEqual(Plain.problem(tv + "the TV did not confirm itself at the last step: its answer did not open (M6)",
                                     language: "ru"),
                       "ТВ не подтвердил себя на последнем шаге (M6). Попробуйте снова: он покажет новый код.")
        XCTAssertEqual(Plain.problem(tv + "the TV did not confirm itself at the last step: it sent no key (M6)",
                                     language: "en"),
                       "The TV did not confirm itself at the last step (M6). Try again: it will show a new code.")
        XCTAssertEqual(Plain.problem(tv + "it no longer knows this Mac: the TV refused this Mac's key (V4); pair again",
                                     language: "uk"),
                       "ТБ більше не впізнає цей Mac (V4). Підключіться знову: він покаже новий код.")
        XCTAssertEqual(Plain.problem(tv + "it is busy pairing with another device (M2)", language: "en"),
                       "The TV is connecting another device now (M2). Wait a moment and try again.")
        XCTAssertTrue(Plain.theirs(tv + "it is busy pairing with another device (M2)"))
        XCTAssertFalse(Plain.theirs(tv + "the TV did not confirm itself at the last step: it sent no key (M6)"),
                       "a TV that pairs wrong is reported")
        let locked = tv + "it refuses new tries for a while after wrong codes (M2): try again in 4 min"
        XCTAssertEqual(Plain.problem(locked, language: "ru"),
                       "ТВ не принимает новые попытки после неверных кодов (M2): попробуйте снова через 4 мин.")
        XCTAssertEqual(Plain.problem(tv + "it refuses new tries for a while after wrong codes: try again in 45 s",
                                     language: "en"),
                       "The TV takes no new tries after wrong codes: try again in 45 s.")
        XCTAssertEqual(Plain.problem(tv + "the code or password is wrong (M4)", language: "uk"),
                       "Код або пароль не підійшов (M4). Спробуйте знову.")
        // A refusal at pin-start keeps its own words; a step failure no kind knows, surely AirPlay's, is told generically.
        XCTAssertEqual(Plain.kind(tv + "it refused this Mac: allow AirPlay from everyone in its AirPlay settings (pin-start)"),
                       "other")
        let odd = tv + "the TV answered out of turn (not M6) (M6)"
        XCTAssertEqual(Plain.problem(odd, language: "en"), odd)
        XCTAssertEqual(Plain.problem(odd, language: "ru", airPlay: true),
                       "ТВ прервал подключение на шаге M6. Попробуйте снова: он покажет новый код.")
        // What to do, or what the TV said, stays as written at any step, never the generic words.
        let refused = "on a Mac, set System Settings > General > AirDrop & Handoff > AirPlay Receiver > \"Allow AirPlay "
            + "for\" to \"Anyone on the Same Network\" or \"Everyone\"; on a TV or speaker, allow AirPlay from everyone"
        for words in [tv + "it refused this Mac: " + refused + " (pin-start)",
                      tv + "it refused this Mac: " + refused + " (M2)",
                      tv + "it refused this Mac: it lets only the people of its Apple Home use it (M2)",
                      tv + "it refused this Mac: it asks for a code first (M2)",
                      tv + "it refused this Mac: it does not take the fixed code of a pairing for one session (M4)",
                      tv + "it cannot take more paired devices (M2)",
                      tv + "it is busy playing for another device (M2)"] {
            XCTAssertEqual(Plain.problem(words, language: "ru", airPlay: true), words)
        }
        XCTAssertEqual(Plain.problem(tv + "the code or password is wrong (M4)", language: "en", airPlay: true),
                       "The code or password did not fit (M4). Try again.")
        XCTAssertEqual(Plain.problem(tv + "it is busy playing for another device", language: "en", airPlay: true),
                       "The TV is showing another device. Stop that there, or wait.", "no step: the busy words")
        XCTAssertEqual(Plain.problem("TV (M2) office: it does not pair now (M4)", language: "en"),
                       "The TV does not take new connections now (M4). Try again later.", "the last step named")
    }

    func testAKnownRefusalSaysWhatToDoAnUnknownOneIsShownAsItIs() {
        XCTAssertEqual(Plain.problem("receiver did not answer hello"),
                       "The TV does not answer. Check that it is on and Luch is open on it, then try again.")
        XCTAssertNil(Plain.problem("portal: Portal request didn't succeed: Cancelled"))
        XCTAssertEqual(Plain.problem("no document on that receiver"), "no document on that receiver")
        for kind in Plain.allKinds where kind != "cancelled" {
            XCTAssertNotEqual(Plain.problem(sample(kind)), sample(kind), kind)
        }
    }

    /// LUCH-2V: macOS refused the connection because Luch may not use the local network ("NWError error 50 -
    /// Network is down"): the person is told where to allow it, and it is not an error report.
    func testNoLocalNetworkPermissionSaysWhereToAllowIt() {
        for text in ["start failed: The operation couldn’t be completed. (Network.NWError error 50 - Network is down)",
                     "connect: POSIXErrorCode(rawValue: 50): Network is down"] {
            XCTAssertEqual(Plain.kind(text), "localNetwork", text)
            XCTAssertTrue(Plain.problem(text)?.contains("Privacy & Security › Local Network") == true, text)
            XCTAssertTrue(Plain.theirs(text), text)
        }
        XCTAssertFalse(Plain.theirs("receiver went away"), "a TV gone is still told to the developers")
    }

    /// A TV that is off takes no connection at all: that is the TV's doing, told in plain words and not reported (as
    /// luch-win's `persons_answer` and the phone's CastService decide; parity `error/tv-off`). One that answered
    /// and then went away mid-show is still reported.
    func testATVThatTakesNoConnectionIsTheirs() {
        for text in ["Living room TV: it does not answer (switched off, or on another network): Connection refused",
                     "connect: Connection refused", "connect: No route to host", "connect: Host is down",
                     "connect: Network is unreachable"] {
            XCTAssertEqual(Plain.kind(text), "unreachable", text)
            XCTAssertTrue(Plain.theirs(text), text)
        }
        // A connection that never came up in time: the same, as a TV off says nothing at all (luch-win: os error
        // 10060). Timeouts on a connection that was up are not.
        for text in ["start failed: connect 192.168.1.20:4810 timed out",
                     "TLS to 192.168.1.20:4811: timed out"] {
            XCTAssertTrue(Plain.theirs(text), text)
        }
        for text in ["receiver went away", "channel closed", "connection reset by peer", "broken pipe",
                     "the receiver timed out", "start timed out", "TLS to 192.168.1.20:4811: no certificate"] {
            XCTAssertFalse(Plain.theirs(text), text)
        }
    }


    /// LUCH-N: two situations said "no displays to capture". This Mac's screen locked or asleep is the person's
    /// situation, not reported; the TV's screen that never came up is told apart, with what to do.
    func testNoScreenToCaptureIsToldApartFromTheTVsScreenNotComingUp() {
        let none = "start failed: \(CaptureError.noDisplays.localizedDescription)"
        let tv = "start failed: \(CaptureError.tvScreenNotUp.localizedDescription)"
        XCTAssertNotEqual(none, tv)
        XCTAssertEqual(Plain.kind(none), "screenOff")
        XCTAssertTrue(Plain.theirs(none))
        XCTAssertEqual(Plain.kind(tv), "tvScreen")
        XCTAssertTrue(Plain.problem(tv)?.contains("Extend") == true)
        XCTAssertFalse(Plain.theirs(tv), "reported: the virtual screen itself may have failed")
    }
    /// macOS refusing the capture (Screen Recording off, turned off during the show, or its periodic question not
    /// answered with Allow) says where to turn it on and that Luch needs a restart, at the start and mid-show; the
    /// person's own Stop in macOS's menu bar is told as theirs. Neither is an error report.
    func testScreenRecordingRefusedSaysWhereToAllowItAtTheStartAndMidShow() {
        let declined = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue,
                               userInfo: [NSLocalizedDescriptionKey: "Der Benutzer hat TCCs abgelehnt"])
        let stopped = NSError(domain: SCStreamErrorDomain, code: -3817)
        XCTAssertEqual(CaptureError.said(declined) as? CaptureError, .notAllowed, "whatever the system's language")
        XCTAssertEqual(CaptureError.said(stopped) as? CaptureError, .stoppedInMenuBar)
        let other = NSError(domain: SCStreamErrorDomain, code: -3805)
        XCTAssertEqual((CaptureError.said(other) as NSError).code, -3805, "anything else as it is")

        let start = "start failed: \(CaptureError.said(declined).localizedDescription)"
        XCTAssertEqual(Plain.kind(start), "screenRecording")
        XCTAssertTrue(Plain.theirs(start))
        let words = Plain.problem(start) ?? ""
        XCTAssertTrue(words.contains("Screen & System Audio Recording") && words.contains("restart Luch"), words)

        let midShow = Plain.stopped("capture: \(CaptureError.said(declined).localizedDescription)") ?? ""
        XCTAssertTrue(midShow.hasPrefix("Stopped: macOS does not let Luch record the screen"), midShow)
        XCTAssertEqual(Plain.stopped("capture: \(CaptureError.said(stopped).localizedDescription)"),
                       "Stopped: The show was stopped from macOS's screen sharing item in the menu bar.")
        XCTAssertTrue(Plain.theirs(CaptureError.stoppedInMenuBar.localizedDescription))
    }

    func testWhySessionEnded() {
        XCTAssertNil(Plain.stopped("menu"))
        XCTAssertNil(Plain.stopped("switch"))
        XCTAssertEqual(Plain.stopped("receiver stopped"), "Stopped on the TV")
        XCTAssertEqual(Plain.stopped("capture: the display went away"),
                       "Stopped: macOS ended the screen recording (the display went away)")
        XCTAssertEqual(Plain.stopped("channel closed"),
                       "Stopped: The TV does not answer. Check that it is on and Luch is open on it, then try again.")
    }

    func testTheSessionLineIsForEveryoneTheNumbersAreInTheTooltip() {
        var s = SessionStats(fps: 59.6, mbps: 18.2, hostMs: 3.1, rttMs: 2.04, decodeMs: 4.0, audioPackets: 0, estMs: 71.4)
        XCTAssertEqual(Plain.session(s).line, "Delay ≈ 71 ms · 60 fps")
        XCTAssertEqual(Plain.session(s).details,
                       "≈ 71 ms: this Mac 3.1 ms, network round trip 2.0 ms, TV decoding 4.0 ms · 60 fps · 18.2 Mbit/s")
        s.battery = 80
        s.charging = true
        s.thermalHeadroom = 0.2
        // A cool TV (headroom rises toward 1 as it heats): its battery only, and only while it is watched.
        XCTAssertEqual(Plain.session(s, watch: true).line, "Delay ≈ 71 ms · 60 fps · TV battery 80%, charging")
        s.thermalHeadroom = 0.8
        XCTAssertEqual(Plain.session(s, watch: true).line,
                       "Delay ≈ 71 ms · 60 fps · TV battery 80%, charging · the TV is hot: lower the quality")
        s.thermalHeadroom = nil
        s.thermal = "severe"
        XCTAssertTrue(Plain.session(s, watch: true).line.hasSuffix(" · the TV is hot: lower the quality"))
    }

    /// Off by default: nothing about the TV's battery or heat in the line, the numbers stay in the tooltip.
    func testAnUnwatchedTvIsNotTalkedAbout() {
        var s = SessionStats(fps: 59.6, mbps: 18.2, hostMs: 3.1, rttMs: 2.04, decodeMs: 4.0, audioPackets: 0, estMs: 71.4)
        s.battery = 40
        s.charging = false
        s.thermal = "severe"
        s.thermalHeadroom = 0.9
        XCTAssertEqual(Plain.session(s).line, "Delay ≈ 71 ms · 60 fps")
        XCTAssertEqual(Plain.session(s).details,
                       "≈ 71 ms: this Mac 3.1 ms, network round trip 2.0 ms, TV decoding 4.0 ms · 60 fps · 18.2 Mbit/s"
                       + " · TV battery 40% · TV thermal: severe · headroom 0.90")
    }

    func testEveryPictureFitHasWords() {
        XCTAssertEqual(Set(SizeMode.allCases.map(\.label)).count, SizeMode.allCases.count)
        XCTAssertTrue(SizeMode.fit.label.contains("Recommended"))
    }

    /// A refusal of each kind, as the receivers and luchd word it.
    private func sample(_ kind: String) -> String {
        [
            "firewall": "the device did not answer SETUP: a firewall here may block it",
            "castStall": "TV stopped taking the picture over Google Cast",
            "noService": "(is luchd running?)", "sleepOff": "sleep is off on the receiver",
            "sleepOld": "too old to be put to sleep", "wrongCode": "wrong code: try again",
            "codeDigits": "the code is 6 digits", "codeLate": "no code was entered for TV in time",
            "refused": "TV refused the connection", "busy": "TV is busy", "already": "already mirroring to x",
            "playingHere": "TV is playing already: stop it first", "codec": "TV cannot decode HEVC, the picture of this group",
            "update": "this receiver version cannot sleep yet: update it", "unreachable": "receiver went away",
            "localNetwork": "NWError error 50 - Network is down", "screenOff": "no displays to capture",
            "tvScreen": "the TV's screen did not come up", "screenNotShown": "screen_not_shown",
            "p2pNotReady": "org.freedesktop.NetworkManager.Device.NotActive: WPA Supplicant management interface is currently unavailable.",
            "screenRecording": CaptureError.notAllowed.localizedDescription,
            "stoppedInMenuBar": CaptureError.stoppedInMenuBar.localizedDescription,
            "pairPinStart": "the TV did not show a code: it answered the request to show a code with 500 (pin-start)",
            "pairLocked": "it refuses new tries for a while after wrong codes (M2): try again in 4 min",
            "pairWrongCode": "the code or password is wrong (M4)",
            "pairBusy": "it is busy pairing with another device (M2)", "pairUnavailable": "it does not pair now (M2)",
            "pairStart": "the TV did not start the pairing: it sent no salt (M2)",
            "pairProof": "the TV could not prove it knows the code (M4)",
            "pairLastStep": "the TV did not confirm itself at the last step: it sent no identifier (M6)",
            "pairVerify": "it no longer knows this Mac: the TV is not the one paired with (V2); pair again",
        ][kind] ?? kind
    }
}
