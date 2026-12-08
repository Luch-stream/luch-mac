// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import LuchApp
import LuchNet
import LuchProto
import LuchTV
import XCTest

/// The menu's side of the TV's levels (PROTOCOL.md 4e): how each row is asked, and the row's title as answers come.
@MainActor
final class LevelsMenuTests: XCTestCase {
    private func receiver(_ id: String, service: String = "", address: String = "192.168.1.20", port: UInt16 = 47800,
                          index: UInt32 = 4) -> Receiver {
        Receiver(id: id, name: "Living room TV", model: "", address: address, interfaceName: "en0",
                 interfaceIndex: index, port: port, service: service)
    }

    func testALuchReceiverIsAskedWithAProbeOnTheInterfaceItWasFoundOn() {
        let r = receiver("3f2a")
        XCTAssertEqual(LevelsAsk.of(r, group: nil, receivers: [r], playing: false),
                       .luch(host: "192.168.1.20", port: 47800, interfaceIndex: 4))
    }

    /// One TV with Luch and DLNA: Luch's way is asked, it tells the battery too.
    func testLuchIsAskedBeforeTheTVsOwnWay() {
        let r = receiver("3f2a")
        let group = [Entry(kind: .dlna, id: "dlna:uuid:1", name: "TV", model: "", address: "192.168.1.20", port: 9197),
                     Entry(kind: .luch, id: "3f2a", name: "TV", model: "", address: "192.168.1.20", port: 47800)]
        XCTAssertEqual(LevelsAsk.of(r, group: group, receivers: [r], playing: false),
                       .luch(host: "192.168.1.20", port: 47800, interfaceIndex: 4))
    }

    func testATVWithoutLuchIsAskedItsOwnWayCastFirst() {
        let row = receiver("dlna:uuid:1", service: "dlna", port: 9197)
        let group = [Entry(kind: .dlna, id: "dlna:uuid:1", name: "TV", model: "", address: "192.168.1.20", port: 9197),
                     Entry(kind: .cast, id: "cast:1c4f", name: "TV", model: "", address: "192.168.1.20", port: 8009)]
        XCTAssertEqual(LevelsAsk.of(row, group: group, receivers: [], playing: false), .tv("cast:1c4f"))
        // While it plays for us, the session's own word is used, nothing is asked.
        XCTAssertEqual(LevelsAsk.of(row, group: group, receivers: [], playing: true), .session)
    }

    func testABrowserAndAnAirPlayTVAreNotAsked() {
        XCTAssertNil(LevelsAsk.of(receiver("web-1", service: "web"), group: nil, receivers: [], playing: false))
        let group = [Entry(kind: .airplay, id: "airplay:AA", name: "TV", model: "", address: "192.168.1.30", port: 7000)]
        XCTAssertNil(LevelsAsk.of(receiver("airplay:AA", service: "airplay"), group: group, receivers: [], playing: false))
    }

    func testTheRowShowsTheLevelsAfterItsName() {
        let base = NSAttributedString(string: "Living room TV")
        XCTAssertEqual(LevelsBoard.title(base, nil).string, "Living room TV")
        XCTAssertEqual(LevelsBoard.title(base, TVLevels()).string, "Living room TV")
        XCTAssertEqual(LevelsBoard.title(base, TVLevels(volume: 35, battery: 80)).string,
                       "Living room TV   🔊 35% · 🔋 80%")
    }

    /// An answer changes the row in place: the menu may be open.
    func testAnAnswerChangesTheRowInPlace() {
        let board = LevelsBoard()
        let item = NSMenuItem(title: "Living room TV", action: nil, keyEquivalent: "")
        board.show(item, row: "3f2a")
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV")
        board.set("3f2a", TVLevels(volume: 35, muted: true))
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV   🔇 35%")
        board.set("3f2a", TVLevels(volume: 40))
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV   🔊 40%")
        // Built again, the row starts with what is known.
        let again = NSMenuItem(title: "Living room TV", action: nil, keyEquivalent: "")
        board.forgetRows()
        board.show(again, row: "3f2a")
        XCTAssertEqual(again.attributedTitle?.string, "Living room TV   🔊 40%")
    }

    /// The menu opens, the TV answers later: the row fills in by itself.
    func testTheQueryFillsTheRowWhenTheTVAnswers() throws {
        let tv = try FakeLevelsTV(welcome: ["t": "welcome", "v": 0, "id": "3f2a",
                                            "volume": ["level": 35, "muted": false],
                                            "hw": ["device": ["battery": 80, "charging": false]]])
        defer { tv.close() }
        let board = LevelsBoard()
        let item = NSMenuItem(title: "Living room TV", action: nil, keyEquivalent: "")
        board.show(item, row: "3f2a")
        board.ask([("3f2a", .luch(host: "127.0.0.1", port: tv.port, interfaceIndex: 0))], tvs: TVs(), timeout: 1.5)
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV", "the menu does not wait")
        let until = Date().addingTimeInterval(3)
        while item.attributedTitle?.string == "Living room TV", Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV   🔊 35% · 🔋 80%")
    }
}
