// The app's side of showing this screen on a TV without Luch: which way a row's Mirror Screen takes, the menu's line
// of numbers, the words for how a show ended, the AirPlay device the system's mirroring is given, and a Miracast or
// AirPlay pick kept out of a file cast.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import LuchApp
import LuchNet
import LuchTV
import LuchWays
import LuchMedia
import LuchEngine

final class TVMirroringTests: XCTestCase {
    let groups = group([
        Entry(kind: .cast, id: "cast:a", name: "Living room TV", model: "", address: "192.168.1.20", port: 8009),
        Entry(kind: .dlna, id: "dlna:a", name: "Living room TV", model: "", address: "192.168.1.20", port: 1400),
        Entry(kind: .miracast, id: "miracast:a", name: "Living room TV", model: "", address: "192.168.1.20", port: 7250),
    ])

    func testMirrorScreenTakesThePickedWayIfItMirrorsElseTheBest() {
        XCTAssertEqual(TVMirroring.way(groups, row: "cast:a", picked: nil)?.kind, .cast)
        XCTAssertEqual(TVMirroring.way(groups, row: "cast:a", picked: "miracast")?.kind, .miracast)
        XCTAssertEqual(TVMirroring.way(groups, row: "cast:a", picked: "dlna")?.kind, .cast, "DLNA picked for files")
    }

    func testTheMenuLineSaysTheDelayRoundTripAndLosses() {
        XCTAssertEqual(TVMirroring.line(["delay_ms": 100, "receiver_delay_ms": 120, "rtt_ms": 4.4, "retransmits": 0,
                                         "dropped": 2]),
                       "delay 100 ms (TV 120 ms) · rtt 4 ms · dropped 2")
        XCTAssertEqual(TVMirroring.line(["delay_ms": 60, "receiver_delay_ms": 60, "retransmits": 3]),
                       "delay 60 ms · resent 3")
        XCTAssertEqual(TVMirroring.line(["mode": "1920x1080p60", "mbps": 7.95]), "1920x1080p60 · 8.0 Mbit/s")
    }

    func testHowAShowEndedInWords() {
        XCTAssertEqual(AppDelegate.tvEnded("receiver", name: "Living room TV"), "Stopped on Living room TV")
        XCTAssertEqual(AppDelegate.tvEnded("replaced", name: "Living room TV"), "Living room TV shows something else now")
        XCTAssertEqual(AppDelegate.tvEnded("the TV stopped answering", name: "Living room TV"),
                       "Living room TV: the TV stopped answering")
    }

    func testTheSystemsAirPlayDeviceIsFoundByItsIDElseByItsOnlyName() {
        let listed = [(id: "", name: "Kitchen"), (id: "A2:8C:C9:00:40:60", name: "Bedroom TV"), (id: "x", name: "Twin"),
                      (id: "y", name: "Twin")]
        XCTAssertEqual(SystemAirPlay.match(listed, deviceID: "a2:8c:c9:00:40:60", name: "anything"), 1)
        XCTAssertEqual(SystemAirPlay.match([(id: "AirPlay:A28CC9004060", name: "TV")], deviceID: "A2:8C:C9:00:40:60",
                                           name: "Bedroom TV"), 0)
        XCTAssertEqual(SystemAirPlay.match(listed, deviceID: "ff:ff:ff:ff:ff:ff", name: "Kitchen"), 0)
        XCTAssertNil(SystemAirPlay.match(listed, deviceID: "ff:ff:ff:ff:ff:ff", name: "Twin"), "two named so: neither")
        XCTAssertNil(SystemAirPlay.match(listed, deviceID: "", name: "Garden"))
    }

    func testTheRowShowsMiracastAsMICEAndAPickOfItIsKeptAsTheKind() {
        let tv = Receiver(id: "cast:a", name: "Living room TV", model: "", address: "192.168.1.20", interfaceName: "",
                          interfaceIndex: 0, port: 8009, service: "cast")
        let group = groups.first { $0[0].id == "cast:a" }
        let row = WayRow.of(tv, group: group, picked: "miracast")
        XCTAssertEqual(row.way, .mice)
        XCTAssertEqual(row.choices.map(\.way), [.cast, .dlna, .mice])
        XCTAssertEqual(WayRow.of(tv, group: group, picked: nil).way, .cast)
        XCTAssertTrue(WayRow.of(tv, group: group, picked: nil).badges.contains(.mirror), "Cast mirrors now")
        XCTAssertEqual(TVKind(way: Way.mice.rawValue), .miracast)

        let picks = WayPicks()
        picks["cast:a"] = "miracast"
        XCTAssertNil(picks.apply(["cmd": "cast", "items": ["/tmp/film.mp4"]], row: "cast:a")["options"],
                     "Miracast plays no files: the cast takes the best way")
    }

    func testThePinWindowSaysWhatToType() {
        XCTAssertEqual(MicePIN.words("Living room TV", typed: nil), "Type the 8-digit PIN Living room TV shows.")
        XCTAssertEqual(MicePIN.words("Living room TV", typed: "1234"), "The PIN is 8 digits, as Living room TV shows it.")
        XCTAssertEqual(Mice.cleanPin("1234-5678"), "12345678")
        XCTAssertNil(Mice.cleanPin("1234 567"))
    }

    /// A TV without Luch whose show macOS's capture ended: told in Plain's words, not "capture: …" as it came.
    func testACaptureRefusedMidShowIsToldInPlainWords() {
        let why = "capture: \(CaptureError.notAllowed.localizedDescription)"
        XCTAssertEqual(AppDelegate.tvEnded(why, name: "Kitchen"), "Kitchen: " + (Plain.stopped(why) ?? ""))
        XCTAssertTrue(AppDelegate.tvEnded(why, name: "Kitchen").contains("Screen & System Audio Recording"))
        XCTAssertEqual(AppDelegate.tvEnded("gone", name: "Kitchen"), "Kitchen went away")
    }
}
