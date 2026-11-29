// SPDX-License-Identifier: GPL-3.0-or-later
import LuchEngine
import XCTest

/// "When the TV Is Hot": nothing changes unless chosen, one restart into an episode and, when asked, one out of it.
final class HeatPolicyTests: XCTestCase {
    func testOnlySaySoChangesNothing() {
        var p = HeatPolicy()
        XCTAssertFalse(p.update(headroom: 0.9, thermal: "severe"))
        var o = MirrorOptions()
        o.bitrate = 20_000
        p.adjust(&o)
        XCTAssertEqual(o.bitrate, 20_000)
    }

    func testAHotTVLowersOnceAndComesBackOnlyWhenAsked() {
        var p = HeatPolicy(action: .both)
        XCTAssertFalse(p.update(headroom: 0.5, thermal: "none"), "warm is not hot")
        XCTAssertTrue(p.update(headroom: 0.75, thermal: "none"), "hot: start again lower")
        XCTAssertFalse(p.update(headroom: 0.8, thermal: "none"), "once per episode")
        var o = MirrorOptions()
        o.bitrate = 20_000
        o.fps = 60
        p.adjust(&o)
        XCTAssertEqual(o.bitrate, 12_000)
        XCTAssertEqual(o.fps, 30)
        XCTAssertFalse(p.update(headroom: 0.2, thermal: "none"), "stays lower unless Back When It Cools")
        p.restoreWhenCool = true
        XCTAssertFalse(p.update(headroom: 0.6, thermal: "none"), "just under the line is not cool yet")
        XCTAssertTrue(p.update(headroom: 0.3, thermal: "none"))
        XCTAssertFalse(p.applied)
    }

    func testAThermalStatusCountsAndQualityStepsDown() {
        var p = HeatPolicy(action: .quality)
        XCTAssertTrue(p.update(headroom: nil, thermal: "moderate"))
        var o = MirrorOptions()
        o.preset = .max
        p.adjust(&o)
        XCTAssertEqual(o.preset, .high)
        o.preset = .balanced
        p.adjust(&o)
        XCTAssertEqual(o.preset, .low)
    }
}
