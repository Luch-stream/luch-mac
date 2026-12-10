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
        // The copies icons.copies lists, nothing else the folder may hold (a .DS_Store).
        let text = try String(contentsOf: repo.appendingPathComponent("icons.copies"), encoding: .utf8)
        // In steps: as one chain the compiler took a second to type-check it.
        let rows = text.split(separator: "\n").filter { !$0.hasPrefix("#") && !$0.hasPrefix("source ") }
        let paths: [String] = rows.compactMap { $0.split(separator: " ").last.map(String.init) }
        let prefix = "Tools/icons/"
        let listed: [String] = paths.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        XCTAssertFalse(listed.isEmpty)
        var lines = ""
        for f in listed.sorted() {
            let digest = SHA256.hash(data: try Data(contentsOf: dir.appendingPathComponent(f)))
            let hex: String = digest.map { String(format: "%02x", $0) }.joined()
            lines += "\(f) \(hex)\n"
        }
        let inputs = SHA256.hash(data: Data(lines.utf8)).map { String(format: "%02x", $0) }.joined()
        let swift = try String(contentsOf: repo.appendingPathComponent("Sources/LuchWays/WaysData.swift"), encoding: .utf8)
        XCTAssertTrue(swift.contains("// inputs sha256 \(inputs)"), "run Tools/gen-ways.py")
    }

    /// The menu bar's state from what Luch.app knows, as flags (never its status line's words).
    func testTheMenuBarReadsTheAppsState() {
        func now(_ f: TrayFacts) -> String { Icons.tray(AppDelegate.trayNow(f)).icon }
        XCTAssertEqual(now(TrayFacts()), "tray-idle")
        XCTAssertEqual(now(TrayFacts(mirroring: true)), "tray-showing")
        XCTAssertEqual(now(TrayFacts(tvShowing: true)), "tray-showing", "a file, a link or a TV mirror on a TV")
        XCTAssertEqual(now(TrayFacts(systemMirroring: true)), "tray-showing", "macOS's own AirPlay mirror")
        XCTAssertEqual(now(TrayFacts(receiving: true)), "tray-receiving")
        XCTAssertEqual(now(TrayFacts(starting: true)), "tray-busy")
        XCTAssertEqual(now(TrayFacts(mirroring: true, starting: true)), "tray-busy", "a switch while one shows")
        XCTAssertEqual(now(TrayFacts(pairingPrompt: true)), "tray-attention")
        XCTAssertEqual(now(TrayFacts(starting: true, allowPrompt: true)), "tray-attention", "Allow on the TV")
        XCTAssertEqual(now(TrayFacts(screenQuestion: true)), "tray-attention", "a TV asks for the screen")
        XCTAssertEqual(now(TrayFacts(failed: true)), "tray-attention", "a start that failed")
        XCTAssertEqual(now(TrayFacts(needsScreenRecording: true)), "tray-attention")
        XCTAssertEqual(now(TrayFacts(tvShowing: true, paused: true)), "tray-paused")
    }

    /// A row draws a state only while it shows: a start still connecting keeps the row's way icon.
    func testARowShowsOnlyOnceItShows() {
        func row(_ f: RowFacts) -> String {
            let (showing, paused) = AppDelegate.rowShows(f)
            return Icons.row(way: .cast, showing: showing, paused: paused)
        }
        XCTAssertEqual(row(RowFacts()), "way-cast")
        XCTAssertEqual(row(RowFacts(mirror: true, mirrorStarting: true)), "way-cast", "connecting")
        XCTAssertEqual(row(RowFacts(mirror: true)), "state-showing")
        XCTAssertEqual(row(RowFacts(luchShowing: true)), "state-showing", "a file on a Luch TV")
        XCTAssertEqual(row(RowFacts(luchShowing: true, luchState: "paused")), "state-paused")
        XCTAssertEqual(row(RowFacts(media: true)), "way-cast", "a cast to a TV not yet heard from")
        XCTAssertEqual(row(RowFacts(media: true, mediaState: "playing")), "state-showing")
        XCTAssertEqual(row(RowFacts(media: true, mediaState: "paused")), "state-paused")
        XCTAssertEqual(row(RowFacts(media: true, mediaState: "ended")), "way-cast")
        XCTAssertEqual(row(RowFacts(tvMirror: true)), "way-cast", "a TV mirror connecting")
        XCTAssertEqual(row(RowFacts(tvMirror: true, tvMirrorStarted: true)), "state-showing")
    }

    /// Paused on a TV without Luch is heard as a media_state: the menu is told when it changes, not at every tick.
    func testTheMenuHearsAPauseFromTheTV() {
        let caster = Caster()
        var told = 0
        caster.onChange = { told += 1 }
        caster.heardForTest("cast:1", ["state": "playing", "pos": 1.0])
        caster.heardForTest("cast:1", ["state": "playing", "pos": 2.0])
        XCTAssertEqual(told, 1)
        caster.heardForTest("cast:1", ["state": "paused", "pos": 2.0])
        XCTAssertEqual(told, 2)
        XCTAssertEqual(caster.lastState("cast:1")?.state["state"] as? String, "paused")
    }

    /// A switch: the old session's end does not clear the new start's flags, only the session that owns them does;
    /// tokens are counted, never an address a freed engine may give back.
    func testOnlyTheStartingSessionClearsTheStart() {
        var f = StartFlags()
        f.switching(1)
        XCTAssertTrue(f.starting)
        XCTAssertTrue(f.owns(1), "the queued start after the switch may begin")
        XCTAssertEqual(f.stopped(0), .notLive, "the old engine stopping mid-switch")
        XCTAssertTrue(f.starting)
        f.began(2)
        XCTAssertFalse(f.owns(1), "the switch's own token is spent")
        f.allow(2)
        f.allow(1)
        XCTAssertTrue(f.allowPrompt)
        XCTAssertEqual(f.stopped(0), .notLive)
        XCTAssertTrue(f.starting)
        XCTAssertTrue(f.started(2), "the live start shows")
        XCTAssertFalse(f.starting)
        XCTAssertFalse(f.allowPrompt)
        XCTAssertTrue(f.isLive(2))
        XCTAssertEqual(f.stopped(2), .ended, "its own end")
        XCTAssertFalse(f.isLive(2))
    }

    /// A start that finishes after it was replaced or stopped is not the live one: it neither fails nor shows.
    func testAStaleStartTouchesNothing() {
        var f = StartFlags()
        f.began(1)
        f.began(2)  // replaced
        XCTAssertFalse(f.failed(1))
        XCTAssertFalse(f.started(1))
        XCTAssertTrue(f.starting, "2 still connects")
        XCTAssertTrue(f.isLive(2))
        f.clear()  // Stop while 2 connects or waits for Allow
        XCTAssertFalse(f.starting)
        XCTAssertFalse(f.started(2), "Allow pressed after Stop: that engine is stopped, not shown")
        XCTAssertFalse(f.failed(2))
        f.switching(3)
        f.clear()  // Stop during the switch's pause
        XCTAssertFalse(f.owns(3), "the queued start does not begin")
    }

    /// An engine that ends by itself before its start returns: its start failed, told once (the start's own answer
    /// then finds it no longer live and says nothing).
    func testAnEngineEndingWhileItStartsIsAFailedStart() {
        var f = StartFlags()
        f.began(1)
        XCTAssertEqual(f.stopped(1), .endedStarting)
        XCTAssertFalse(f.starting)
        XCTAssertFalse(f.failed(1))
        XCTAssertFalse(f.started(1))
    }

    /// The start queued after a switch: it begins, a Stop cancelled it (the menu says Idle, a move waiting is told),
    /// or another start took its place (that one says what happens).
    func testAQueuedStartKnowsWhyItDoesNotBegin() {
        var f = StartFlags()
        f.switching(1)
        XCTAssertEqual(f.queued(1), .begin)
        f.clear()
        XCTAssertEqual(f.queued(1), .stopped)
        f.switching(2)
        f.began(3)
        XCTAssertEqual(f.queued(2), .replaced)
    }

    /// This Mac's own mirror to a receiver gone from the list still shows and has no pause.
    func testAMirrorToAReceiverNotListedIsNoPause() {
        XCTAssertTrue(AppDelegate.unlistedMirror(engine: true, starting: false, row: "tv-1", listed: ["tv-2"]))
        XCTAssertFalse(AppDelegate.unlistedMirror(engine: true, starting: false, row: "tv-1", listed: ["tv-1"]))
        XCTAssertFalse(AppDelegate.unlistedMirror(engine: true, starting: true, row: "tv-1", listed: []))
        XCTAssertFalse(AppDelegate.unlistedMirror(engine: false, starting: false, row: nil, listed: []))
    }

    /// macOS takes a moment to mirror: a few looks before it counts as stopped, then the first miss ends it; until it
    /// is seen, the row and the mark are busy, not showing.
    func testTheSystemMirrorHasAGraceBeforeItShows() {
        var w = SystemMirrorWatch(grace: 3)
        XCTAssertFalse(w.seen)
        XCTAssertTrue(w.keep(mirroring: false))
        XCTAssertTrue(w.keep(mirroring: false))
        XCTAssertTrue(w.keep(mirroring: true))
        XCTAssertTrue(w.seen)
        XCTAssertFalse(w.keep(mirroring: false), "seen once, its end is the first miss")
        var never = SystemMirrorWatch(grace: 2)
        XCTAssertTrue(never.keep(mirroring: false))
        XCTAssertFalse(never.keep(mirroring: false))
        XCTAssertTrue(AppDelegate.rowShows(RowFacts(systemMirror: true, systemMirrorSeen: true)).showing)
        XCTAssertFalse(AppDelegate.rowShows(RowFacts(systemMirror: true)).showing, "asked, not yet seen")
        let asked = TrayFacts(systemMirroring: false, starting: true)
        XCTAssertEqual(Icons.tray(AppDelegate.trayNow(asked)).icon, "tray-busy")
    }

    /// Paused only when every row that shows is paused (as Linux and Android say it).
    func testPausedWhenEveryShowingRowIsPaused() {
        let playing = (showing: true, paused: false), paused = (showing: true, paused: true)
        let idle = (showing: false, paused: false)
        XCTAssertTrue(AppDelegate.allPaused([paused, idle]))
        XCTAssertFalse(AppDelegate.allPaused([paused, playing]))
        XCTAssertFalse(AppDelegate.allPaused([idle]))
        XCTAssertFalse(AppDelegate.allPaused([]))
        XCTAssertFalse(AppDelegate.allPaused([paused], othersShowing: true),
                       "a TV mirror, a group or macOS's mirror shows too and has no pause")
        XCTAssertTrue(AppDelegate.allPaused([paused], othersShowing: false))
    }
}
