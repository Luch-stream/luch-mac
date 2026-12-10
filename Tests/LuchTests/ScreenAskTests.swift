// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import LuchNet

/// What a TV's screen_request is answered (PROTOCOL.md 4n; luch-parity spec/screen_request.json, luchd's
/// luch_proto::screen_ask): the rule, what the person's answer leaves behind, the per-TV setting and the history.
final class ScreenAskTests: XCTestCase {
    private func facts(paired: Bool = true, setting: ScreenAsk.Setting = .first, always: Bool = false,
                       showing: Bool = false, askingOther: Bool = false, asked: [Int] = [],
                       denied: [Int] = []) -> ScreenAsk.Facts {
        ScreenAsk.Facts(paired: paired, setting: setting, always: always, showing: showing, askingOther: askingOther,
                        asked: asked, denied: denied)
    }

    func testAPairedTVsFirstRequestIsAskedWithAllowAlways() {
        XCTAssertEqual(ScreenAsk.decide(facts()), .ask(always: true))
        XCTAssertEqual(ScreenAsk.decide(facts()).buttons, ["allow", "allow_always", "deny"])
    }

    func testAnUnpairedTVIsRefusedWhateverElseHolds() {
        XCTAssertEqual(ScreenAsk.decide(facts(paired: false, always: true, showing: true)),
                       .no(reason: "not_paired", retryS: nil))
    }

    func testTheSettings() {
        XCTAssertEqual(ScreenAsk.decide(facts(always: true)), .yes(remembered: true))
        XCTAssertEqual(ScreenAsk.decide(facts(setting: .ask, always: true)), .ask(always: false))
        XCTAssertEqual(ScreenAsk.decide(facts(setting: .ask)).buttons, ["allow", "deny"])
        XCTAssertEqual(ScreenAsk.decide(facts(setting: .never, always: true)), .no(reason: "never", retryS: nil))
        XCTAssertEqual(ScreenAsk.decide(facts(setting: .never, asked: [1, 2, 3, 4, 5, 6])),
                       .no(reason: "never", retryS: nil))
        XCTAssertEqual(ScreenAsk.decide(facts(showing: true)), .yes(remembered: false))
        XCTAssertEqual(ScreenAsk.decide(facts(setting: .ask, showing: true)), .yes(remembered: false))
    }

    func testTheLimits() {
        XCTAssertEqual(ScreenAsk.decide(facts(askingOther: true)), .no(reason: "busy", retryS: 30))
        XCTAssertEqual(ScreenAsk.decide(facts(always: true, askingOther: true)), .yes(remembered: true))
        XCTAssertEqual(ScreenAsk.decide(facts(asked: [10, 100, 200, 300])), .ask(always: true))
        XCTAssertEqual(ScreenAsk.decide(facts(asked: [10, 100, 200, 300, 500])), .no(reason: "busy", retryS: 100))
        XCTAssertEqual(ScreenAsk.decide(facts(asked: [5, 10, 100, 200, 400, 590])), .no(reason: "busy", retryS: 200))
        XCTAssertEqual(ScreenAsk.decide(facts(asked: [600, 700, 800, 900, 1000])), .ask(always: true))
        XCTAssertEqual(ScreenAsk.decide(facts(always: true, asked: [1, 2, 3, 4, 5])), .yes(remembered: true))
        XCTAssertEqual(ScreenAsk.decide(facts(denied: [10, 20])), .ask(always: true))
        XCTAssertEqual(ScreenAsk.decide(facts(denied: [10, 20, 30])), .no(reason: "denied", retryS: 3570))
        XCTAssertEqual(ScreenAsk.decide(facts(denied: [3000, 10, 30, 20])), .no(reason: "denied", retryS: 3570))
        XCTAssertEqual(ScreenAsk.decide(facts(denied: [3600, 4000, 5000])), .ask(always: true))
        XCTAssertEqual(ScreenAsk.decide(facts(asked: [1, 2, 3, 4, 5], denied: [50, 60, 100])),
                       .no(reason: "denied", retryS: 3500))
        XCTAssertEqual(ScreenAsk.decide(facts(askingOther: true, asked: [1, 2, 3, 4, 5])),
                       .no(reason: "busy", retryS: 30))
    }

    func testThePersonsAnswer() {
        let allow = ScreenAsk.answered(setting: .first, always: false, person: .allow)
        XCTAssertEqual(allow, .init(decision: .yes(remembered: false), setting: .first, always: false, strike: false))
        let always = ScreenAsk.answered(setting: .first, always: false, person: .allowAlways)
        XCTAssertEqual(always, .init(decision: .yes(remembered: false), setting: .first, always: true, strike: false))
        XCTAssertEqual(ScreenAsk.answered(setting: .ask, always: false, person: .allowAlways),
                       .init(decision: .yes(remembered: false), setting: .ask, always: false, strike: false),
                       "under ask every time it is an Allow")
        XCTAssertEqual(ScreenAsk.answered(setting: .first, always: false, person: .deny),
                       .init(decision: .no(reason: "denied", retryS: nil), setting: .first, always: false, strike: true))
        XCTAssertEqual(ScreenAsk.answered(setting: .first, always: false, person: .timeout).decision,
                       .no(reason: "timeout", retryS: nil))
        XCTAssertEqual(ScreenAsk.answered(setting: .first, always: false, person: .dismissed).decision,
                       .no(reason: "dismissed", retryS: nil))
        XCTAssertFalse(ScreenAsk.answered(setting: .first, always: false, person: .timeout).strike)
    }

    func testTheAnswerLines() {
        XCTAssertEqual(ScreenAsk.answerLine(.yes(remembered: true), detail: nil) as NSDictionary,
                       ["t": "screen_answer", "answer": "yes", "remembered": true])
        XCTAssertEqual(ScreenAsk.answerLine(.yes(remembered: false), detail: "ignored") as NSDictionary,
                       ["t": "screen_answer", "answer": "yes"])
        XCTAssertEqual(ScreenAsk.answerLine(.no(reason: "busy", retryS: 30), detail: "Busy") as NSDictionary,
                       ["t": "screen_answer", "answer": "no", "reason": "busy", "retry_s": 30, "detail": "Busy"])
        XCTAssertEqual(ScreenAsk.answerLine(.ask(always: true), detail: nil) as NSDictionary,
                       ["t": "screen_answer", "answer": "asking"])
    }

    func testTheHistoryForgetsWhatLeftItsWindow() {
        let h = ScreenAskHistory()
        h.asked("tv", now: 0)
        h.asked("tv", now: 500)
        h.denied("tv", now: 0)
        XCTAssertEqual(h.ages("tv", now: 600).asked, [100])
        XCTAssertEqual(h.ages("tv", now: 600).denied, [600])
        XCTAssertEqual(h.ages("tv", now: 3600).asked, [])
        XCTAssertEqual(h.ages("tv", now: 3600).denied, [])
        XCTAssertTrue(h.isEmpty, "nothing kept for the empty")
    }

    /// The setting per TV, as luchd keeps it (screen-asks.json: id -> setting, always, fp): Allow always holds only
    /// under the certificate it was given with; forgetting the pairing forgets it.
    func testTheSettingIsKeptPerTVUnderItsCertificate() throws {
        let dir = try tempDir()
        let a = Fingerprint(repeating: 1, count: 32), b = Fingerprint(repeating: 2, count: 32)
        XCTAssertEqual(ScreenAskSettings.get("tv-1", dir: dir).setting, .first)
        XCTAssertFalse(ScreenAskSettings.get("tv-1", dir: dir).always)
        try Pins.pin("tv-1", fp: a, name: "Living room TV", dir: dir)
        try ScreenAskSettings.set("tv-1", .first, always: true, dir: dir)
        XCTAssertTrue(ScreenAskSettings.get("tv-1", dir: dir).always)
        try Pins.pin("tv-1", fp: b, name: "Living room TV", dir: dir)
        XCTAssertFalse(ScreenAskSettings.get("tv-1", dir: dir).always, "paired again with another key: asked again")
        try ScreenAskSettings.set("tv-1", .never, always: false, dir: dir)
        XCTAssertEqual(ScreenAskSettings.get("tv-1", dir: dir).setting, .never)
        // The same file luchd writes.
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("screen-asks.json")))
        XCTAssertEqual((file as? [String: [String: Any]])?["tv-1"]?["setting"] as? String, "never")
        XCTAssertEqual((file as? [String: [String: Any]])?["tv-1"]?["fp"] as? String, hex(b))
        try Pins.forget("tv-1", dir: dir)
        XCTAssertEqual(ScreenAskSettings.get("tv-1", dir: dir).setting, .first, "forgetting the pairing forgets it")
    }

    /// Choosing a setting in the menu: another one than before also forgets Allow always (as luchd's D-Bus).
    func testChoosingAnotherSettingForgetsAllowAlways() throws {
        let dir = try tempDir()
        try Pins.pin("tv-1", fp: Fingerprint(repeating: 1, count: 32), name: "TV", dir: dir)
        try ScreenAskSettings.set("tv-1", .first, always: true, dir: dir)
        try ScreenAskSettings.choose("tv-1", .first, dir: dir)
        XCTAssertTrue(ScreenAskSettings.get("tv-1", dir: dir).always, "the same setting keeps it")
        try ScreenAskSettings.choose("tv-1", .ask, dir: dir)
        try ScreenAskSettings.choose("tv-1", .first, dir: dir)
        XCTAssertFalse(ScreenAskSettings.get("tv-1", dir: dir).always)
    }
}
