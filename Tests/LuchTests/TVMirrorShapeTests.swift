// The picture offered to a Chromecast: 16:9 with the screen whole inside it, since the TV fills its screen with what
// it gets and would cut a 16:10 Mac's top and bottom.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchApp
@testable import LuchTV

final class TVMirrorShapeTests: XCTestCase {
    func testA16By10ScreenGetsBarsBesideIt() {
        // MacBook Air/Pro: as tall as the screen, wider.
        XCTAssertEqual(TVMirror.widened((1512, 982)).0, 1746)
        XCTAssertEqual(TVMirror.widened((1512, 982)).1, 982)
        XCTAssertEqual(TVMirror.widened((2560, 1600)).0, 2845)
    }

    func testAWideScreenGetsBarsAboveAndBelow() {
        let (w, h) = TVMirror.widened((3440, 1440))
        XCTAssertEqual(w, 3440)
        XCTAssertEqual(h, 1935)
    }

    func testA16By9ScreenStaysAsItIs() {
        XCTAssertTrue(TVMirror.widened((1920, 1080)) == (1920, 1080))
        XCTAssertTrue(TVMirror.widened((3840, 2160)) == (3840, 2160))
    }

    func testTheWidenedScreenFitsInto1080pAs16By9() {
        let (sw, sh) = TVMirror.widened((1512, 982))
        let (w, h) = fitPicture(sw, sh, into: (1920, 1080))
        XCTAssertLessThanOrEqual(abs(Double(w) / Double(h) - 16.0 / 9.0), 0.01)
        XCTAssertLessThanOrEqual(w, 1920)
        XCTAssertLessThanOrEqual(h, 1080)
    }
}

/// The still screen's repeat for a sink (Miracast): the mode's rate when nothing moves, nothing extra when the capture
/// keeps up. luchd's luch-kms tests (a_still_screen_gets_the_full_rate_however_long_a_picture_takes) ask the same.
final class StillRepeatTests: XCTestCase {
    /// Repeats in the second second, with a tick every frame's time slightly late (a timer's jitter) and a captured
    /// frame every `captureEvery` µs (0: still).
    private func repeats(fps: Int, captureEvery: UInt64) -> (repeats: Int, captures: Int) {
        var r = TVMirror.StillRepeat(fps: fps)
        let every = 1_000_000 / UInt64(fps)
        var (reps, caps) = (0, 0)
        var nextCapture: UInt64 = 0
        var nextTick: UInt64 = 0
        r.captured(at: 0)
        while nextTick < 2_000_000 || nextCapture < 2_000_000 {
            if captureEvery > 0 && nextCapture <= nextTick {
                r.captured(at: nextCapture)
                if nextCapture >= 1_000_000 && nextCapture < 2_000_000 { caps += 1 }
                nextCapture += captureEvery
            } else {
                if r.tick(now: nextTick), nextTick >= 1_000_000, nextTick < 2_000_000 { reps += 1 }
                nextTick += every + 150
                if captureEvery == 0 { nextCapture = .max }
            }
            if nextTick >= 2_000_000 && (captureEvery == 0 || nextCapture >= 2_000_000) { break }
        }
        return (reps, caps)
    }

    func testAStillScreenIsRepeatedAtTheModesRate() {
        for fps in [60, 50, 30] {
            let n = repeats(fps: fps, captureEvery: 0).repeats
            XCTAssertTrue((fps - 2...fps).contains(n), "\(fps) fps: \(n) repeats")
        }
    }

    func testAMovingScreenIsNotRepeated() {
        let (reps, caps) = repeats(fps: 60, captureEvery: 16_667)
        XCTAssertEqual(caps, 60)
        XCTAssertLessThanOrEqual(reps, 1, "\(reps) repeats beside 60 captured frames")
    }
}
