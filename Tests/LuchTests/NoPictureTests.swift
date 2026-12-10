// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
@testable import LuchReport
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

    /// The log's lines as PROTOCOL.md 4 writes them (luch-android's).
    func testTheLogLines() {
        XCTAssertEqual(
            NoPicture.line(.notMade, seconds: 5, sound: 250, datagrams: 0, stats: ("0", nil)),
            "no picture 5 s after the start: not_made; sound packets 250, video datagrams 0, sender says fps 0")
        XCTAssertEqual(
            NoPicture.line(.appHidden, seconds: 6, sound: 3, datagrams: 0,
                           stats: (NoPicture.wireText(NSNumber(value: 0.0)), "app_hidden")),
            "no picture 6 s after the start: app_hidden; sound packets 3, video datagrams 0, sender says fps 0, capture app_hidden")
        XCTAssertEqual(
            NoPicture.line(.unknown, seconds: 5, sound: 9, datagrams: 0, stats: nil),
            "no picture 5 s after the start: unknown; sound packets 9, video datagrams 0, no sender_stats")
        XCTAssertEqual(NoPicture.wireText(NSNumber(value: 59.8)), "59.8")
        XCTAssertEqual(NoPicture.wireText(nil), "null")
        XCTAssertEqual(NoPicture.wireText(NSNumber(value: true)), "true", "a boolean is not 1")
        XCTAssertEqual(NoPicture.wireText(NSNumber(value: 60)), "60")
        XCTAssertEqual(
            NoPicture.videoLine(address: "192.168.1.5", port: 50000, ms: 7210, late: true),
            "video from 192.168.1.5:50000, 7210 ms after the start: the picture came late, after the TV said it had none")
        XCTAssertEqual(NoPicture.videoLine(address: "10.0.0.2", port: 4000, ms: 40, late: false),
                       "video from 10.0.0.2:4000, 40 ms after the start")
    }

    /// Every reason has words in every language, the sender named in them; the language is the person's first known.
    func testWordsInEveryLanguage() {
        let whys: [NoPicture.Why] = [.appHidden, .screenOff, .notMade, .notArriving, .unknown]
        for lang in NoPictureWords.languages {
            let texts = whys.map { NoPictureWords.text($0, sender: "Pixel 9", language: lang) }
            XCTAssertEqual(Set(texts).count, whys.count, lang)
            for t in texts { XCTAssertTrue(t.contains("Pixel 9"), "\(lang): \(t)") }
            XCTAssertTrue(NoPictureWords.appHidden(tv: "Living room", language: lang).contains("Living room"))
        }
        XCTAssertNotEqual(NoPictureWords.text(.screenOff, sender: "A", language: "ru"),
                          NoPictureWords.text(.screenOff, sender: "A", language: "en"))
        XCTAssertEqual(NoPictureWords.language(["de-DE", "uk-UA", "en"]), "uk")
        XCTAssertEqual(NoPictureWords.language(["it_IT"]), "it")
        XCTAssertEqual(NoPictureWords.language(["fr"]), "en")
        for lang in NoPictureWords.languages {
            let t = NoPictureWords.text(.notArriving, sender: "A", language: lang)
            XCTAssertFalse(t.contains("TV") || t.contains("ТВ") || t.contains("ТБ"), "a Mac's window is no TV: \(t)")
        }
    }

    /// A problem report carries the last session shown here: its start, the missing picture said, its end; an earlier
    /// session's words are not this one's.
    func testTheReportTakesTheLastReceivedSession() {
        let log = """
            2026-12-10 10:00:00 [  1.000] viewer: start 1920x1080@60 video/avc
            2026-12-10 10:00:05 [  6.000] viewer: no picture 5 s after the start: screen_off; sound packets 9, video datagrams 0, no sender_stats
            2026-12-10 10:00:09 [  9.000] viewer: mirror ended: in=0 decoder=VideoToolbox datagrams=0 sound=90
            2026-12-10 10:01:00 [ 60.000] stats: 60 fps, 8.0 Mbit/s
            2026-12-10 10:02:00 [120.000] viewer: start 1280x720@60 video/hevc
            2026-12-10 10:02:00 [120.001] viewer: start again in this session: video/avc 1280x720 -> video/hevc 1280x720; decoder reopened
            2026-12-10 10:02:06 [126.000] viewer: no picture 6 s after the start: not_arriving; sound packets 300, video datagrams 0, sender says fps 60
            2026-12-10 10:02:07 [127.000] viewer: video from 10.0.0.2:4000, 7012 ms after the start: the picture came late, after the TV said it had none
            """
        XCTAssertEqual(ProblemReport.lastReceived(log), [
            "viewer: start 1280x720@60 video/hevc",
            "viewer: no picture 6 s after the start: not_arriving; sound packets 300, video datagrams 0, sender says fps 60",
            "viewer: video from 10.0.0.2:4000, 7012 ms after the start: the picture came late, after the TV said it had none",
        ])
        XCTAssertEqual(ProblemReport.lastReceived("[1.0] plan: x"), [])
    }
}
