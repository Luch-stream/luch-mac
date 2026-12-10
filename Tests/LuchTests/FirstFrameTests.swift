// SPDX-License-Identifier: GPL-3.0-or-later
import LuchMedia
import XCTest

/// An encoder that makes no first frame (PROTOCOL.md 4, "When sound comes and no picture"; luch-android's
/// EncoderStallTest): nudged after 3 s with the screen on and the shared window shown, broken when 3 nudges 2 s apart
/// bring nothing, so the ladder's next rung goes. Time with nothing drawn does not count against it.
final class FirstFrameTests: XCTestCase {
    func testNoFirstFrameIsNudgedThenBroken() {
        var f = FirstFrame(at: 0)
        XCTAssertEqual(f.check(at: 2.999, drawn: true), .fine)
        XCTAssertEqual(f.check(at: 3.001, drawn: true), .nudge)
        XCTAssertEqual(f.check(at: 4.0, drawn: true), .fine)
        XCTAssertEqual(f.check(at: 5.002, drawn: true), .nudge)
        XCTAssertEqual(f.check(at: 7.003, drawn: true), .nudge)
        XCTAssertEqual(f.check(at: 9.004, drawn: true), .broken)
    }

    func testNoFirstFrameWithNothingDrawnIsNothing() {
        // the display asleep, the screen locked, or the one shared window hidden: no first frame is no encoder's fault
        var f = FirstFrame(at: 0)
        for t in stride(from: 0.0, to: 60, by: 0.1) { XCTAssertEqual(f.check(at: t, drawn: false), .fine) }
        XCTAssertEqual(f.check(at: 62, drawn: true), .fine)
        XCTAssertEqual(f.check(at: 63.001, drawn: true), .nudge)
    }

    func testAFirstFrameAfterANudgeIsFine() {
        var f = FirstFrame(at: 0)
        XCTAssertEqual(f.check(at: 3.001, drawn: true), .nudge)
        f.frame()
        XCTAssertEqual(f.check(at: 60, drawn: true), .fine, "once a frame came, a stall is EncoderHealth's")
        XCTAssertTrue(f.seen)
    }

    func testHidingBetweenNudgesStartsOver() {
        var f = FirstFrame(at: 0)
        XCTAssertEqual(f.check(at: 3.5, drawn: true), .nudge)
        XCTAssertEqual(f.check(at: 5.6, drawn: true), .nudge)
        XCTAssertEqual(f.check(at: 6, drawn: false), .fine)
        XCTAssertEqual(f.check(at: 8.9, drawn: true), .fine, "the wait starts again from the screen's coming back")
        XCTAssertEqual(f.check(at: 9.1, drawn: true), .nudge)
    }

    /// What the capture shows (sender_stats `capture`): a shared window off the screen and quiet for a second is
    /// app_hidden, before all; the display asleep or the screen locked is screen_off.
    func testWhatTheCaptureShows() {
        XCTAssertEqual(CaptureShows.decide(asleep: false, locked: false, window: false, onScreen: false, quiet: 9),
                       .screen, "the whole screen: no window to hide")
        XCTAssertEqual(CaptureShows.decide(asleep: true, locked: false, window: false, onScreen: true, quiet: 0),
                       .screenOff)
        XCTAssertEqual(CaptureShows.decide(asleep: false, locked: true, window: false, onScreen: true, quiet: 0),
                       .screenOff)
        XCTAssertEqual(CaptureShows.decide(asleep: false, locked: false, window: true, onScreen: false, quiet: 1.2),
                       .appHidden)
        XCTAssertEqual(CaptureShows.decide(asleep: true, locked: true, window: true, onScreen: false, quiet: 5),
                       .appHidden)
        XCTAssertEqual(CaptureShows.decide(asleep: false, locked: false, window: true, onScreen: false, quiet: 0.5),
                       .screen, "a moment's hiding (switching Spaces) is not said")
        XCTAssertEqual(CaptureShows.decide(asleep: false, locked: false, window: true, onScreen: true, quiet: 30),
                       .screen, "a still window on the screen is shown")
        XCTAssertEqual(CaptureShows.appHidden.rawValue, "app_hidden")
        XCTAssertEqual(CaptureShows.screenOff.rawValue, "screen_off")
        XCTAssertTrue(CaptureShows.screen.drawn)
        XCTAssertFalse(CaptureShows.screenOff.drawn)
    }
}
