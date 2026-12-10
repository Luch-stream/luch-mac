// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchNet
import LuchProto
import XCTest

/// Moving the show to another TV (PROTOCOL.md 4p): the TVs offered, the new TV's start, its tracks and the order of
/// the move, as every other sender does it, from luch-parity's spec/move.json (Tests/Fixtures/move.json is a copy).
final class HandoverTests: XCTestCase {
    private func table(_ name: String) throws -> [[String: Any]] {
        let data = try Data(contentsOf: fixture("move.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(root[name] as? [[String: Any]])
        XCTAssertFalse(rows.isEmpty)
        return rows
    }

    /// Equal as JSON: the same object made by JSONSerialization on both sides.
    private func same(_ a: Any, _ b: Any) -> Bool {
        (try? JSONSerialization.data(withJSONObject: ["v": a], options: .sortedKeys))
            == (try? JSONSerialization.data(withJSONObject: ["v": b], options: .sortedKeys))
    }

    private func normal(_ v: Any) -> Any {
        let data = try! JSONSerialization.data(withJSONObject: ["v": v], options: .fragmentsAllowed)
        return (try! JSONSerialization.jsonObject(with: data) as! [String: Any])["v"]!
    }

    func testTargetsAsTheSpecSays() throws {
        for r in try table("targets") {
            let tvs = (r["tvs"] as? [[String: Any]] ?? []).map {
                Handover.TV(id: $0["id"] as! String, name: $0["name"] as! String, ways: $0["ways"] as! [String],
                            modes: $0["modes"] as? [String])
            }
            let got = Handover.targets(kind: (r["show"] as! [String: Any])["kind"] as! String, on: r["on"] as! String,
                                       tvs: tvs, mirrors: r["mirrors"] as! [String])
            XCTAssertTrue(same(normal(got.map(\.json)), r["items"]!), "\(r["name"]!): \(got)")
        }
    }

    func testPlansAsTheSpecSays() throws {
        for r in try table("plan") {
            let got = Handover.plan(r["state"] as! [String: Any], way: r["way"] as! String,
                                    elapsed: (r["elapsed_s"] as! NSNumber).doubleValue)
            XCTAssertTrue(same(normal(got.json), r["want"]!), "\(r["name"]!): \(got)")
        }
    }

    static func wanted(_ v: [String: Any]) -> Handover.Plan {
        let track = { (t: Any?) -> Handover.Track? in
            (t as? [String: Any]).map { Handover.Track(lang: $0["lang"] as? String, label: $0["label"] as? String) }
        }
        let sub: Handover.Sub = v["sub"] as? String == "off" ? .off : track(v["sub"]).map { .track($0) } ?? .unknown
        return Handover.Plan(audio: track(v["audio"]), sub: sub)
    }

    static func words(_ cmds: [MediaCmdPayload]) -> [[String: Any]] {
        cmds.map { ["do": $0.do ?? "", "id": $0.id.map { $0 as Any } ?? NSNull()] }
    }

    func testTracksAsTheSpecSays() throws {
        for r in try table("tracks") {
            let got = Handover.tracks(Self.wanted(r["want"] as! [String: Any]), state: r["state"] as! [String: Any])
            XCTAssertTrue(same(Self.words(got), r["cmds"]!), "\(r["name"]!): \(got)")
        }
    }

    static func steps(_ r: [String: Any]) -> [[String]] {
        var h = Handover(from: r["from"] as! String, to: r["to"] as! String)
        return (r["events"] as! [[String: Any]]).map { e in
            let detail = e["detail"] as? String
            let did: [Handover.Did]
            switch e["ev"] as! String {
            case "start": did = h.start()
            case "new": did = h.newState(e["state"] as! String, detail: detail)
            case "failed": did = h.failed(detail)
            case "timeout": did = h.timedOut()
            case "old_gone": did = h.oldGone()
            default: did = []
            }
            return did.map(\.word)
        }
    }

    func testStepsAsTheSpecSays() throws {
        for r in try table("steps") {
            let got = Self.steps(r)
            XCTAssertEqual(got, r["did"] as? [[String]], "\(r["name"]!)")
        }
    }

    /// Subtitles off goes as `"id": null` on the wire, not as no id.
    func testSubtitlesOffIsAnIdOfNull() throws {
        let cmds = Handover.tracks(Handover.Plan(sub: .off), state: ["sel": ["sub": "s1"]])
        let line = try XCTUnwrap(String(data: XCTUnwrap(ControlLine.encode(.mediaCmd(cmds[0]))), encoding: .utf8))
        XCTAssertTrue(line.contains("\"id\":null"), line)
    }

    /// A typed media_state keeps "no subtitles" (its `sel` drops the null).
    func testATypedStateWithoutSubtitlesAsksForNone() {
        let s = MediaStatePayload(pos: 5, sel: MediaSel(audio: "a0"), state: "paused")
        XCTAssertEqual(Handover.plan(s, way: "luch", elapsed: 0).sub, .off)
    }
}
