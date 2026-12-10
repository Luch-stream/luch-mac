// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import XCTest
@testable import LuchWays
@testable import LuchApp

/// Which symbolic icon the Mac draws for the tray's states, a device's kind and a row, as every other platform does it:
/// luch-parity's spec/icons.json (Tests/Fixtures/icons_cases.json is a copy). The drawings are luch-linux's
/// assets/transports, copied into Tools/icons (icons.copies) and made into WaysData.swift by Tools/gen-ways.py.
final class IconsTests: XCTestCase {
    struct Spec: Decodable {
        struct Tray: Decodable {
            let id: String
            let now: [String: Bool]
            let want: String
        }
        struct Kind: Decodable {
            let id: String
            let row: Row
            let role: String
            let want: String
        }
        struct Row: Decodable {
            var name: String?
            var model: String?
            var screen: Bool?
            var group: Bool?
            var way: String?
            var showing: Bool?
            var paused: Bool?
            var asleep: Bool?
        }
        struct RowCase: Decodable {
            let id: String
            let row: Row
            let want: String
        }
        let ids: [String: [String]]
        let words: [String: [String]]
        let tray: [Tray]
        let kind: [Kind]
        let row: [RowCase]
    }

    func spec() throws -> Spec {
        try JSONDecoder().decode(Spec.self, from: Data(contentsOf: fixture("icons_cases.json")))
    }

    func testTheTrayFollowsWhatIsGoingOn() throws {
        for c in try spec().tray {
            let now = TrayNow(showing: c.now["showing"] ?? false, receiving: c.now["receiving"] ?? false,
                              busy: c.now["busy"] ?? false, attention: c.now["attention"] ?? false,
                              paused: c.now["paused"] ?? false)
            XCTAssertEqual(Icons.tray(now).icon, c.want, c.id)
        }
    }

    func testADevicesKindFromItsRow() throws {
        for c in try spec().kind {
            let role: DeviceRole = c.role == "sender" ? .sender : .receiver
            XCTAssertEqual(Icons.kind(name: c.row.name ?? "", model: c.row.model ?? "", screen: c.row.screen,
                                      group: c.row.group ?? false, role: role), c.want, c.id)
        }
    }

    func testTheWordsAreTheSpecs() throws {
        let w = try spec().words
        XCTAssertEqual(Icons.words.map(\.0), w["order"])
        for (kind, list) in Icons.words { XCTAssertEqual(list, w[kind], kind) }
        XCTAssertEqual(Icons.wholeWords, Set(w["whole_words"]!))
    }

    func testTheIconAtTheStartOfARow() throws {
        for c in try spec().row {
            let r = c.row
            XCTAssertEqual(Icons.row(way: r.way.flatMap(Way.init(rawValue:)), showing: r.showing ?? false,
                                     paused: r.paused ?? false, asleep: r.asleep ?? false, group: r.group ?? false,
                                     name: r.name ?? "", model: r.model ?? "", screen: r.screen),
                           c.want, c.id)
        }
    }

    func testEveryIdIsDrawn() throws {
        let ids = try spec().ids.values.flatMap { $0 }
        for id in ids {
            XCTAssertNotNil(Ways.shapes(id), id)
        }
        XCTAssertEqual(Set(TrayState.allCases.map(\.icon)), Set(try spec().ids["tray"]!))
    }

    func testTheTrayAtRestIsTheMenuBarMarkAsItWas() {
        let idle = Ways.shapes("tray-idle")!, luch = Ways.shapes(Way.luch.icon)!
        XCTAssertEqual(idle.count, luch.count)
        for (a, b) in zip(idle, luch) {
            XCTAssertEqual(a.path, b.path)
            XCTAssertEqual(a.alpha, b.alpha)
        }
        XCTAssertNotNil(Ways.image(TrayState.showing.icon, size: 18))
        XCTAssertTrue(Ways.image(TrayState.idle.icon, size: 18)!.isTemplate)
    }

    /// WaysData.swift is what Tools/gen-ways.py makes of the copies in Tools/icons now.
    func testWaysDataIsMadeOfTheCopies() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let dir = repo.appendingPathComponent("Tools/icons")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        var lines = ""
        for f in files {
            let digest = SHA256.hash(data: try Data(contentsOf: dir.appendingPathComponent(f)))
            lines += f + " " + digest.map { String(format: "%02x", $0) }.joined() + "\n"
        }
        let inputs = SHA256.hash(data: Data(lines.utf8)).map { String(format: "%02x", $0) }.joined()
        let swift = try String(contentsOf: repo.appendingPathComponent("Sources/LuchWays/WaysData.swift"), encoding: .utf8)
        XCTAssertTrue(swift.contains("// inputs sha256 \(inputs)"), "run Tools/gen-ways.py")
    }

    /// The menu bar's state from what Luch.app knows: its status line, a mirror, a show, a receiver, a paused video.
    func testTheMenuBarReadsTheAppsState() {
        func now(_ line: String, mirroring: Bool = false, showing: Bool = false, receiving: Bool = false,
                 paused: Bool = false, screenRecording: Bool = false) -> String {
            Icons.tray(AppDelegate.trayNow(line: line, mirroring: mirroring, showing: showing, receiving: receiving,
                                           paused: paused, needsScreenRecording: screenRecording)).icon
        }
        XCTAssertEqual(now("Idle"), "tray-idle")
        XCTAssertEqual(now("Mirroring to TV · HEVC", mirroring: true), "tray-showing")
        XCTAssertEqual(now("Idle", showing: true), "tray-showing", "a file or a link on a TV")
        XCTAssertEqual(now("Idle", receiving: true), "tray-receiving")
        XCTAssertEqual(now("Connecting to TV… the first time, choose Extend in the macOS dialog"), "tray-busy")
        XCTAssertEqual(now("Switching TV to fast…", mirroring: true), "tray-busy")
        XCTAssertEqual(now("Pairing with TV: type the code the TV shows"), "tray-attention")
        XCTAssertEqual(now("Press Allow on TV: left, then OK on its remote"), "tray-attention")
        XCTAssertEqual(now("TV: the TV did not answer"), "tray-attention", "a problem left in the status line")
        XCTAssertEqual(now("Idle", screenRecording: true), "tray-attention")
        XCTAssertEqual(now("Idle", showing: true, paused: true), "tray-paused")
        XCTAssertEqual(now("Playing sound on TV", mirroring: true), "tray-showing")
    }
}
