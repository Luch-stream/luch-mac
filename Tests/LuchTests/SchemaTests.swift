// What the Mac and the iPad send is protocol/schema's, and what every receiver sent, older ones included, reads
// (protocol/README.md). The model in ControlProtocol.swift is generated from the same schemas (Tools/gen-protocol.py).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchEngine
import LuchGallery
import LuchMedia
import LuchProto
import LuchReceive
import XCTest

final class SchemaTests: XCTestCase {
    private static let messages = ["welcome", "hello", "display", "start", "error"]

    private func files(_ kind: String, _ message: String) throws -> [(String, JSONValue)] {
        let dir = SchemaValidator.protocolDir.appendingPathComponent(kind).appendingPathComponent(message)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return try names.filter { $0.hasSuffix(".json") }.sorted().map {
            ($0, try SchemaValidator.read(dir.appendingPathComponent($0)))
        }
    }

    private func json(_ object: [String: Any]) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// The validator here and protocol/check.py read the schemas the same way: every example in, every wrong one and
    /// every older version's message out.
    func testTheValidatorAgreesWithCheckPy() throws {
        let v = try SchemaValidator()
        var seen = 0
        for m in Self.messages {
            for (name, example) in try files("examples", m) {
                XCTAssertEqual(v.errors(m, example), [], "examples/\(m)/\(name)")
                seen += 1
            }
            for kind in ["invalid", "legacy"] {
                for (name, wrong) in try files(kind, m) {
                    XCTAssertFalse(v.errors(m, wrong).isEmpty, "\(kind)/\(m)/\(name) should not validate")
                    seen += 1
                }
            }
        }
        XCTAssertGreaterThan(seen, 30, "the examples are at \(SchemaValidator.protocolDir.path)")
    }

    /// The welcome this Mac sends as a receiver, as it is on this Mac, with and without a session allowed and with a
    /// codec chosen.
    func testTheWelcomeThisMacSendsIsTheSchemas() throws {
        let v = try SchemaValidator()
        for (accepting, preference) in [(true, nil), (false, nil), (true, "video/hevc")] as [(Bool, String?)] {
            let w = try json(ReceiveCaps.welcome(name: "MacBook", id: "8F0E6A1C-2B3D-4E5F-8A9B-0C1D2E3F4A5B",
                                                 accepting: accepting, audioCodecs: ["audio/opus", "audio/pcm"],
                                                 videoPreference: preference))
            XCTAssertEqual(v.errors("welcome", w), [], "\(w)")
        }
    }

    /// Every field of every example has its place in the model: nothing is left over in `extra`, at any level.
    func testEveryExampleReadsIntoTheModelWithNothingLeftOver() throws {
        for m in Self.messages where m != "start" {
            for (name, example) in try files("examples", m) {
                let msg = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(example))
                let left: [String]
                switch msg {
                case let .welcome(w): left = Self.leftOver(w)
                case let .hello(h): left = h.extra.keys.sorted()
                case let .display(d): left = d.extra.keys.sorted()
                case let .error(e): left = e.extra.keys.sorted()
                default: left = ["not read as \(m)"]
                }
                XCTAssertEqual(left, [], "examples/\(m)/\(name)")
            }
        }
    }

    private static func leftOver(_ w: WelcomePayload) -> [String] {
        var keys = w.extra.keys.map { "welcome.\($0)" }
        keys += w.hw?.extra.keys.map { "hw.\($0)" } ?? []
        keys += w.hw?.display?.extra.keys.map { "hw.display.\($0)" } ?? []
        keys += w.hw?.device?.extra.keys.map { "hw.device.\($0)" } ?? []
        for (mime, d) in w.hw?.video ?? [:] { keys += d.extra.keys.map { "hw.video.\(mime).\($0)" } }
        keys += w.bench?.extra.keys.map { "bench.\($0)" } ?? []
        for (mime, r) in w.bench?.results ?? [:] { keys += r.extra.keys.map { "bench.\(mime).\($0)" } }
        keys += w.limits?.extra.keys.map { "limits.\($0)" } ?? []
        keys += w.sync?.extra.keys.map { "sync.\($0)" } ?? []
        keys += w.volume?.extra.keys.map { "volume.\($0)" } ?? []
        return keys.sorted()
    }

    /// What Mac and Windows receivers before 0.7 sent (`hdr: false`) and Android before 0.7 (`volume: null`) reads as
    /// protocol/legacy/welcome/README.md says.
    func testOlderReceiversWelcomesReadAsLegacySays() throws {
        let all = try files("legacy", "welcome")
        XCTAssertGreaterThanOrEqual(all.count, 3)
        for (name, old) in all {
            guard case let .welcome(w) = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(old)) else {
                return XCTFail(name)
            }
            let raw = old.object?["hw"]?.object?["display"]?.object?["hdr"]
            if raw == .bool(false) {
                XCTAssertEqual(w.hw?.display?.hdr, [], "\(name): false is none")
                XCTAssertFalse(ReceiverAbilities(w).hdrScreen, "\(name): no HDR")
            }
            if old.object?["volume"] == .null { XCTAssertNil(w.volume, "\(name): null is left out") }
            XCTAssertEqual(w.hw?.display?.current, old.object?["hw"]?.object?["display"]?.object?["current"]?.string)
            XCTAssertNotNil(ReceiverCaps(welcome: .welcome(w)), name)
        }
        let tv = try XCTUnwrap(try files("examples", "welcome").first { $0.0 == "android-tv-4k.json" })
        guard case let .welcome(w) = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(tv.1)) else {
            return XCTFail("android-tv-4k")
        }
        XCTAssertTrue(ReceiverAbilities(w).hdrScreen, "a TV that lists HDR formats shows HDR")
        XCTAssertEqual(ReceiverCaps(welcome: .welcome(w))?.cap(.hevc)?.uhd60, true)
        XCTAssertEqual(ReceiverCaps(welcome: .welcome(w))?.cap(.hevc)?.benchMs, 5.2)
        XCTAssertEqual(ReceiverCaps(welcome: .welcome(w))?.outputWidth, 3840)
    }
}
