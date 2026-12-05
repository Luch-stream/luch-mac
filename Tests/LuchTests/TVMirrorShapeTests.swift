// The picture offered to a Chromecast: 16:9 with the screen whole inside it, since the TV fills its screen with what
// it gets and would cut a 16:10 Mac's top and bottom.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchEngine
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
