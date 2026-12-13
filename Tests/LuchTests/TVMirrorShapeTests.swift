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
    /// Repeats in the second second: a tick every `tickEvery` µs, a captured frame every `captureEvery` µs (0: still),
    /// each delivered up to `jitter` µs late (a fixed pseudo-random sequence).
    private func repeats(fps: Int, tickEvery: UInt64, captureEvery: UInt64, jitter: UInt64 = 0)
        -> (repeats: Int, captures: Int) {
        var r = TVMirror.StillRepeat(fps: fps)
        var events: [(at: UInt64, capture: Bool)] = []
        var seed: UInt64 = 7
        if captureEvery > 0 {
            var t: UInt64 = 0
            while t < 2_000_000 {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                events.append((t + (jitter > 0 ? (seed >> 33) % jitter : 0), true))
                t += captureEvery
            }
        } else {
            events.append((0, true))
        }
        var t: UInt64 = 0
        while t < 2_000_000 {
            events.append((t, false))
            t += tickEvery
        }
        events.sort { $0.at < $1.at }
        var (reps, caps) = (0, 0)
        for e in events {
            let counted = e.at >= 1_000_000 && e.at < 2_000_000
            if e.capture {
                r.captured(at: e.at)
                if counted { caps += 1 }
            } else if r.tick(now: e.at), counted {
                reps += 1
            }
        }
        return (reps, caps)
    }

    func testAStillScreenIsRepeatedAtTheModesRate() {
        for fps in [60, 50, 30] {
            let every = UInt64(1_000_000 / fps)
            let n = repeats(fps: fps, tickEvery: every + 150, captureEvery: 0).repeats
            XCTAssertTrue((fps - 2...fps).contains(n), "\(fps) fps: \(n) repeats")
        }
    }

    /// A capture at the mode's rate against a timer a little slower or faster, its frames delivered late by up to
    /// 3 ms: as good as no repeats.
    func testAMovingScreenIsNotRepeated() {
        for tick: UInt64 in [16_817, 16_517, 16_667] {
            let (reps, caps) = repeats(fps: 60, tickEvery: tick, captureEvery: 16_667, jitter: 3_000)
            XCTAssertEqual(caps, 60)
            XCTAssertLessThanOrEqual(reps, 1, "a tick every \(tick) µs: \(reps) repeats beside 60 captured frames")
        }
    }
}
