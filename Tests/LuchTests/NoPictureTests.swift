// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import XCTest

/// Every case of luch-parity's spec/no_picture.json (PROTOCOL.md 4, "When sound comes and no picture"; copied into
/// Tests/Fixtures/no_picture.json) through NoPicture, as luch-android's NoPictureTest runs it.
final class NoPictureTests: XCTestCase {
    private func ms(_ v: Any?) -> Int64 { (v as? NSNumber)?.int64Value ?? 0 }

    func testEveryParityCase() throws {
        let data = try Data(contentsOf: fixture("no_picture.json"))
        let spec = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(ms(spec["after_ms"]), NoPicture.afterMs)
        let cases = try XCTUnwrap(spec["cases"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 14, "luch-parity spec/no_picture.json has 14 cases")
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let start: Int64 = 1_000_000  // any clock: the judge counts from its start
            let judge = NoPicture(start: start)
            let events = c["events"] as? [[String: Any]] ?? []
            var e = 0
            var late: Int64 = -1
            for check in c["checks"] as? [[String: Any]] ?? [] {
                let at = ms(check["at_ms"])
                while e < events.count, ms(events[e]["at_ms"]) <= at {
                    let ev = events[e]
                    e += 1
                    let t = start + ms(ev["at_ms"])
                    if ev["audio"] as? Bool == true { judge.audio(t) }
                    if ev["video"] as? Bool == true, let l = judge.video(t) { late = l }
                    if let s = ev["stats"] as? [String: Any] {
                        judge.senderStats(fps: (s["fps"] as? NSNumber)?.doubleValue, capture: s["capture"] as? String)
                    }
                }
                let want = check["want"] as? String
                XCTAssertEqual(judge.check(start + at)?.wire, want, "\(id) at \(at)")
            }
            XCTAssertEqual(late, (c["late_ms"] as? NSNumber)?.int64Value ?? -1, "\(id): the picture's delay logged")
        }
    }

    func testSayOnceAWhyThenQuiet() {
        let j = NoPicture(start: 0)
        j.audio(100)
        XCTAssertEqual(j.changed(5000), .unknown)
        XCTAssertNil(j.changed(6000), "the same verdict again is not said again")
        j.senderStats(fps: 0, capture: nil)
        XCTAssertEqual(j.changed(7000), .notMade)
        XCTAssertEqual(j.told, .notMade)
        XCTAssertEqual(j.video(8000), 8000)
        XCTAssertTrue(j.gotVideo)
        XCTAssertNil(j.changed(9000))
        XCTAssertTrue(j.cleared(), "the picture came: what was said goes")
        XCTAssertFalse(j.cleared(), "once")
    }

    func testAPictureInTimeSaysNothingAndIsNoLateOne() {
        let j = NoPicture(start: 0)
        j.audio(10)
        XCTAssertNil(j.video(30), "nothing was said: no delay to log as late")
        XCTAssertNil(j.changed(6000))
        XCTAssertFalse(j.cleared())
    }

    func testAnUnknownCaptureReadsAsAbsentAndStatsWithoutFpsKeepTheLast() {
        let j = NoPicture(start: 0)
        j.senderStats(fps: 30, capture: "window")
        XCTAssertEqual(j.check(5000), .notArriving)
        j.senderStats(fps: nil, capture: "screen_off")
        XCTAssertEqual(j.check(6000), .screenOff)
        j.senderStats(fps: nil, capture: nil)
        XCTAssertEqual(j.check(7000), .notArriving, "the last fps it gave")
    }
}
