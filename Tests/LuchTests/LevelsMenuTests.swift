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
                          index: UInt32 = 4, tls: UInt16 = 47802) -> Receiver {
        Receiver(id: id, name: "Living room TV", model: "", address: address, interfaceName: "en0",
                 interfaceIndex: index, port: port, service: service, tlsPort: tls)
    }

    func testALuchReceiverIsAskedWithAProbeOnTheInterfaceItWasFoundOn() {
        let r = receiver("3f2a")
        XCTAssertEqual(LevelsAsk.of(r, group: nil, receivers: [r], connected: false, askedAgo: nil),
                       .luch(host: "192.168.1.20", port: 47800, interfaceIndex: 4, id: "3f2a", tlsPort: 47802))
    }

    /// One TV with Luch and DLNA: Luch's way is asked, it tells the battery too.
    func testLuchIsAskedBeforeTheTVsOwnWay() {
        let r = receiver("3f2a")
        let group = [Entry(kind: .dlna, id: "dlna:uuid:1", name: "TV", model: "", address: "192.168.1.20", port: 9197),
                     Entry(kind: .luch, id: "3f2a", name: "TV", model: "", address: "192.168.1.20", port: 47800)]
        XCTAssertEqual(LevelsAsk.of(r, group: group, receivers: [r], connected: false, askedAgo: nil),
                       .luch(host: "192.168.1.20", port: 47800, interfaceIndex: 4, id: "3f2a", tlsPort: 47802))
    }

    func testATVWithoutLuchIsAskedItsOwnWayCastFirst() {
        let row = receiver("dlna:uuid:1", service: "dlna", port: 9197)
        let group = [Entry(kind: .dlna, id: "dlna:uuid:1", name: "TV", model: "", address: "192.168.1.20", port: 9197),
                     Entry(kind: .cast, id: "cast:1c4f", name: "TV", model: "", address: "192.168.1.20", port: 8009)]
        XCTAssertEqual(LevelsAsk.of(row, group: group, receivers: [], connected: false, askedAgo: nil), .tv("cast:1c4f"))
        // While it plays for us, the session's own word is used, nothing is asked.
        XCTAssertEqual(LevelsAsk.of(row, group: group, receivers: [], connected: true, askedAgo: nil), .session)
    }

    func testABrowserAndAnAirPlayTVAreNotAsked() {
        XCTAssertNil(LevelsAsk.of(receiver("web-1", service: "web"), group: nil, receivers: [], connected: false, askedAgo: nil))
        let group = [Entry(kind: .airplay, id: "airplay:AA", name: "TV", model: "", address: "192.168.1.30", port: 7000)]
        XCTAssertNil(LevelsAsk.of(receiver("airplay:AA", service: "airplay"), group: group, receivers: [], connected: false, askedAgo: nil))
    }

    /// A TV this Mac is connected or sending to is not asked: its session's own messages keep it current.
    func testATVThisMacIsConnectedToIsNotAsked() {
        let r = receiver("3f2a")
        XCTAssertEqual(LevelsAsk.of(r, group: nil, receivers: [r], connected: true, askedAgo: nil), .session)
    }

    /// A receiver older than 0.5 (no `tls_port` in its welcome, no `tls` in its TXT) takes a probe for a real hello:
    /// its Luch way is never asked; its own Cast or DLNA way still is.
    func testAReceiverWithoutTLSIsNotProbed() {
        let old = receiver("3f2a", tls: 0)
        XCTAssertNil(LevelsAsk.of(old, group: nil, receivers: [old], connected: false, askedAgo: nil))
        let group = [Entry(kind: .luch, id: "3f2a", name: "TV", model: "", address: "192.168.1.20", port: 47800),
                     Entry(kind: .cast, id: "cast:1c4f", name: "TV", model: "", address: "192.168.1.20", port: 8009)]
        XCTAssertEqual(LevelsAsk.of(old, group: group, receivers: [old], connected: false, askedAgo: nil),
                       .tv("cast:1c4f"))
    }

    /// Not asked again within 5 s, answered or not; after them it is.
    func testATVIsNotAskedTwiceInFiveSeconds() {
        let r = receiver("3f2a")
        XCTAssertNil(LevelsAsk.of(r, group: nil, receivers: [r], connected: false, askedAgo: 0))
        XCTAssertNil(LevelsAsk.of(r, group: nil, receivers: [r], connected: false, askedAgo: 4.9))
        XCTAssertEqual(LevelsAsk.of(r, group: nil, receivers: [r], connected: false, askedAgo: 5),
                       .luch(host: "192.168.1.20", port: 47800, interfaceIndex: 4, id: "3f2a", tlsPort: 47802))
        let cast = receiver("cast:1c4f", service: "cast", port: 8009, tls: 0)
        XCTAssertNil(LevelsAsk.of(cast, group: nil, receivers: [], connected: false, askedAgo: 1))
        XCTAssertEqual(LevelsAsk.of(cast, group: nil, receivers: [], connected: false, askedAgo: 60), .tv("cast:1c4f"))
    }

    /// A failed query keeps values heard less than 2 minutes ago and clears older ones.
    func testAFailedQueryKeepsYoungValuesAndClearsOldOnes() {
        let board = LevelsBoard()
        let item = NSMenuItem(title: "Living room TV", action: nil, keyEquivalent: "")
        board.show(item, row: "3f2a")
        let heard = Date()
        board.set("3f2a", TVLevels(volume: 35, battery: 80), now: heard)
        board.failed("3f2a", now: heard.addingTimeInterval(119))
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV   🔊 35% · 🔋 80%")
        board.failed("3f2a", now: heard.addingTimeInterval(121))
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV")
        XCTAssertEqual(board.known["3f2a"]?.isEmpty, true)
    }

    /// The menu never waits: asking a silent TV returns at once; it is marked asked, and asked no more for 5 s; once
    /// given up, what it had (heard just now) stays.
    func testAskingNeverWaitsAndASilentTVKeepsYoungValues() throws {
        let tv = try FakeLevelsTV(welcome: nil)
        defer { tv.close() }
        let board = LevelsBoard()
        board.set("3f2a", TVLevels(volume: 35))
        let start = Date()
        board.ask([("3f2a", .luch(host: "127.0.0.1", port: tv.port, interfaceIndex: 0))], tvs: TVs(), timeout: 0.5)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        XCTAssertLessThan(try XCTUnwrap(board.askedAgo("3f2a")), 1)
        let until = Date().addingTimeInterval(3)
        while tv.heard.isEmpty || Date().timeIntervalSince(start) < 1, Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(tv.heard.first?["probe"] as? Bool, true)
        XCTAssertEqual(board.known["3f2a"]?.text, "🔊 35%")
    }

    /// An answer is read onto what was known: a welcome without the battery keeps it.
    func testAnAnswerKeepsWhatItLeavesOut() throws {
        let tv = try FakeLevelsTV(welcome: ["t": "welcome", "v": 0, "id": "3f2a", "volume": ["level": 20]])
        defer { tv.close() }
        let board = LevelsBoard()
        board.set("3f2a", TVLevels(volume: 35, muted: true, battery: 80))
        board.ask([("3f2a", .luch(host: "127.0.0.1", port: tv.port, interfaceIndex: 0))], tvs: TVs(), timeout: 1.5)
        let until = Date().addingTimeInterval(3)
        while board.known["3f2a"]?.volume == 35, Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(board.known["3f2a"]?.text, "🔇 20% · 🔋 80%")
    }

    /// What the TV shows goes on a line under its name (PROTOCOL.md 4o), from the query's welcome.
    func testTheQueryFillsWhatTheTVShowsUnderItsName() throws {
        let tv = try FakeLevelsTV(welcome: ["t": "welcome", "v": 0, "id": "3f2a", "volume": ["level": 35],
                                            "show": ["kind": "busy"]])
        defer { tv.close() }
        let board = LevelsBoard()
        let item = NSMenuItem(title: "Living room TV", action: nil, keyEquivalent: "")
        board.show(item, row: "3f2a")
        board.ask([("3f2a", .luch(host: "127.0.0.1", port: tv.port, interfaceIndex: 0))], tvs: TVs(), timeout: 1.5)
        let until = Date().addingTimeInterval(3)
        while item.attributedTitle?.string == "Living room TV", Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV   🔊 35%\n▶ busy")
        XCTAssertEqual(board.shows["3f2a"]?.buttons, [])
    }

    /// A session's pushes change it in place; a failed query keeps it 2 minutes, then clears it.
    func testAPushedShowAndAFailedQuery() {
        let board = LevelsBoard()
        board.ownID = "me"
        let item = NSMenuItem(title: "Living room TV", action: nil, keyEquivalent: "")
        board.show(item, row: "3f2a")
        let at = Date()
        board.heardShow("3f2a", .showState(ShowStatePayload(show: Show(kind: "media", from: ShowFrom(id: "me"),
                                                                      title: "Film", state: "paused"))))
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV\n⏸ paused Film from this device")
        board.failed("3f2a", now: at.addingTimeInterval(60))
        XCTAssertEqual(board.showText("3f2a"), "⏸ paused Film from this device")
        board.failed("3f2a", now: at.addingTimeInterval(121))
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV")
    }

    /// This Mac's own session ended: what it heard of the show goes; the next query tells what is shown now.
    func testTheShowIsForgottenWhenThisMacsSessionEnds() {
        let board = LevelsBoard()
        let item = NSMenuItem(title: "Living room TV", action: nil, keyEquivalent: "")
        board.show(item, row: "3f2a")
        board.heardShow("3f2a", .showState(ShowStatePayload(show: Show(kind: "busy"))))
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV\n▶ busy")
        board.forgetShow("3f2a")
        XCTAssertEqual(item.attributedTitle?.string, "Living room TV")
        XCTAssertNil(board.shows["3f2a"])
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

/// The Volume submenu is filled again each time it opens: levels asked for as the menu opened come after it was built.
@MainActor
final class VolumeSubmenuTests: XCTestCase {
    func testTheSubmenuIsFilledEachTimeItOpens() {
        var level: Int? = nil
        let parent = NSMenuItem(title: "Volume", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        let filler = MenuFiller { [weak parent] menu in
            menu.removeAllItems()
            parent?.title = LevelsBoard.volumeTitle(level: level, muted: false)
            menu.addItem(withTitle: "\(level ?? -1)", action: nil, keyEquivalent: "")
        }
        menu.delegate = filler
        parent.representedObject = filler
        parent.submenu = menu
        XCTAssertEqual(parent.title, "Volume")

        level = 35  // the TV answered after the menu was built
        menu.delegate?.menuNeedsUpdate?(menu)
        XCTAssertEqual(parent.title, "Volume · 35%")
        XCTAssertEqual(menu.items.map(\.title), ["35"])
        level = 40
        menu.delegate?.menuNeedsUpdate?(menu)
        XCTAssertEqual(menu.items.map(\.title), ["40"], "filled again, not added to")
    }

    func testTheFillerLivesAsLongAsItsItem() {
        let parent = NSMenuItem(title: "Volume", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        weak var held: MenuFiller?
        autoreleasepool {
            let filler = MenuFiller { _ in }
            menu.delegate = filler
            parent.representedObject = filler
            held = filler
        }
        XCTAssertNotNil(held)
        XCTAssertNotNil(menu.delegate)
    }

    func testTheTitleSaysTheLevelMutedOrNothing() {
        XCTAssertEqual(LevelsBoard.volumeTitle(level: nil, muted: false), "Volume")
        XCTAssertEqual(LevelsBoard.volumeTitle(level: 35, muted: false), "Volume · 35%")
        XCTAssertEqual(LevelsBoard.volumeTitle(level: 35, muted: true), "Volume · muted")
    }
}
