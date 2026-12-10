// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import XCTest

/// What the TV shows, next to its name, and the controls for it (PROTOCOL.md 4o): the same text and buttons as every
/// other sender, from luch-parity's spec/show.json (Tests/Fixtures/show.json is a copy).
final class TVShowTests: XCTestCase {
    private func table() throws -> (own: String, rows: [[String: Any]]) {
        let data = try Data(contentsOf: fixture("show.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (try XCTUnwrap(root["own_id"] as? String), try XCTUnwrap(root["rows"] as? [[String: Any]]))
    }

    private func run(_ row: [String: Any]) throws -> TVShowing {
        var show = TVShowing()
        for input in row["in"] as? [[String: Any]] ?? [] {
            if let w = input["welcome"] as? [String: Any] { show.apply(welcome: w) }
            if let m = input["msg"] as? [String: Any] { show.apply(message: m) }
            if let f = input["failed"] as? [String: Any] {
                show.queryFailed(heardAgo: try XCTUnwrap((f["heard_s_ago"] as? NSNumber)?.doubleValue))
            }
        }
        return show
    }

    private func buttons(_ show: TVShowing) -> [[String: Any]] {
        show.buttons.map { b in
            var d: [String: Any] = ["do": b.do, "label": b.label]
            if let by = b.by { d["by"] = by }
            return d
        }
    }

    func testEveryRowOfTheSharedTable() throws {
        let (own, rows) = try table()
        XCTAssertGreaterThan(rows.count, 25)
        for row in rows {
            let name = row["name"] as? String ?? "?"
            let show = try run(row)
            XCTAssertEqual(show.text(ownID: own), row["text"] as? String, name)
            XCTAssertEqual(buttons(show) as NSArray, (row["buttons"] as? [[String: Any]] ?? []) as NSArray, name)
        }
    }

    func testPausedMediaOffersPlayAndTheSkips() {
        var show = TVShowing()
        show.apply(welcome: ["t": "welcome", "show": ["kind": "media", "from": ["id": "a", "name": "Linux Laptop"],
                                                      "title": "Film", "state": "paused",
                                                      "can": ["play", "pause", "skip", "stop"]]])
        XCTAssertEqual(show.text(ownID: "b"), "⏸ paused Film from Linux Laptop")
        XCTAssertEqual(show.buttons.map(\.label), ["Play", "Back 10 s", "Forward 10 s", "Stop the show"])
        XCTAssertEqual(show.buttons[1].command, MediaCmdPayload(by: -10, do: "skip"))
    }

    func testMyOwnShowAndANameCut() {
        var show = TVShowing()
        show.apply(message: ["t": "show_state", "show": ["kind": "photo", "from": ["id": "me"], "at": 1, "of": 3]])
        XCTAssertEqual(show.text(ownID: "me"), "▶ showing photos 2/3 from this device")
        show.apply(message: ["t": "show_state", "show": ["kind": "doc", "title": String(repeating: "é", count: 61)]])
        XCTAssertEqual(show.text(ownID: "me"), "▶ showing " + String(repeating: "é", count: 60) + "… from another device")
    }

    func testAFailedQueryKeepsAYoungShowAndClearsAnOldOne() {
        var show = TVShowing()
        show.apply(welcome: ["t": "welcome", "show": ["kind": "busy"]])
        show.queryFailed(heardAgo: 119.9)
        XCTAssertEqual(show.text(ownID: ""), "▶ busy")
        show.queryFailed(heardAgo: 120)
        XCTAssertEqual(show, TVShowing())
        XCTAssertEqual(show.text(ownID: ""), "")
    }

    /// The nav's text rule is the one shared with EpisodeNav: one line, invisible characters out.
    func testTheTextRule() {
        XCTAssertEqual(OneLine.text(" a\u{202E}\tb\n\nc\u{200B}d ", limit: 100), "a b c d")
        XCTAssertEqual(OneLine.text("abc def", limit: 4), "abc")
    }
}
