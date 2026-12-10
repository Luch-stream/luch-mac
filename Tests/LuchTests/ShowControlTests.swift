// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchEngine
@testable import LuchNet
import LuchProto
import XCTest

/// Every paired device sees and controls the show (PROTOCOL.md 4o): the short query of a paired TV over TLS with its
/// pin, of an unpaired one on the plain port, and a button sent on a connection of its own.
final class ShowControlTests: XCTestCase {
    private let film: [String: Any] = ["kind": "media", "from": ["id": "5f0c", "name": "Linux Laptop"], "title": "Film",
                                       "state": "playing", "can": ["pause", "skip", "stop"]]

    /// A TLS receiver this Mac is paired with, both ways.
    private func pairedTV() throws -> (FakeTLSReceiver, Connector, Receiver) {
        let dir = try tempDir()
        let tv = try FakeTLSReceiver(dir: try tempDir())
        let mine = try SenderCertificate.load(dir: dir)
        tv.trust(mine.fp)
        try Pins.pin("tv-1", fp: tv.certificate.fp, name: "Living room TV", dir: dir)
        let r = Receiver(id: "tv-1", name: "Living room TV", model: "", address: "127.0.0.1", interfaceName: "lo0",
                         interfaceIndex: 0, port: 1, service: "", tlsPort: tv.port)
        return (tv, Connector(dir: dir, certificate: { mine }), r)
    }

    func testAPairedTVIsAskedOverTLSWithAProbeAndTellsItsShow() throws {
        let (tv, connector, r) = try pairedTV()
        tv.show = film
        let w = try XCTUnwrap(try runBlocking { await connector.queryWelcome(r, timeout: 3) })
        XCTAssertEqual(tv.messages.first?["probe"] as? Bool, true)
        XCTAssertEqual(tv.messages.first?["v"] as? Int, 1)
        XCTAssertNil(tv.messages.first?["pair"], "paired: the hello does not ask to pair")
        var show = TVShowing()
        show.apply(welcome: w)
        XCTAssertEqual(show.text(ownID: "me"), "▶ showing Film from Linux Laptop")
        XCTAssertEqual(show.buttons.map(\.label), ["Pause", "Back 10 s", "Forward 10 s", "Stop the show"])
    }

    /// Not paired: the plain port, never the TLS one (where the TV would ask for pairing).
    func testAnUnpairedTVIsAskedOnThePlainPort() throws {
        let tls = try FakeTLSReceiver(dir: try tempDir())
        // A receiver that tells all on its plain port is not taken at its word: busy, no title, sender or buttons.
        let plain = try FakeLevelsTV(welcome: ["t": "welcome", "v": 0, "id": "tv-1", "show": film,
                                               "volume": ["level": 35, "muted": false]])
        defer { plain.close() }
        let connector = Connector(dir: try tempDir(), certificate: { try SenderCertificate.load(dir: tempDir()) })
        let r = Receiver(id: "tv-1", name: "Living room TV", model: "", address: "127.0.0.1", interfaceName: "lo0",
                         interfaceIndex: 0, port: plain.port, service: "", tlsPort: tls.port)
        let w = try XCTUnwrap(try runBlocking { await connector.queryWelcome(r, timeout: 1.5) })
        XCTAssertEqual(w["show"] as? NSDictionary, ["kind": "busy"] as NSDictionary)
        XCTAssertEqual((w["volume"] as? [String: Any])?["level"] as? Int, 35)
        var show = TVShowing()
        show.apply(welcome: w)
        XCTAssertEqual(show.text(ownID: "me"), "▶ busy")
        XCTAssertTrue(show.buttons.isEmpty)
        XCTAssertEqual(plain.heard.first?["probe"] as? Bool, true)
        XCTAssertTrue(tls.messages.isEmpty)
        XCTAssertEqual(Connector.plainShow(["t": "welcome"]) as NSDictionary, ["t": "welcome"] as NSDictionary)
        XCTAssertEqual(Connector.plainShow(["show": ["kind": "none"]])["show"] as? NSDictionary,
                       ["kind": "none"] as NSDictionary)
    }

    /// TLS failing (here nothing listens on its port) falls back to the plain probe in the time left.
    func testAPairedTVWhoseTLSFailsIsAskedOnThePlainPort() throws {
        let (tv, connector, paired) = try pairedTV()
        let plain = try FakeLevelsTV(welcome: ["t": "welcome", "v": 0, "id": "tv-1", "show": ["kind": "busy"]])
        defer { plain.close() }
        let closed = try FakeLevelsTV(welcome: nil)
        let closedPort = closed.port
        closed.close()
        var r = paired
        r.port = plain.port
        r.tlsPort = closedPort
        let w = try XCTUnwrap(try runBlocking { await connector.queryWelcome(r, timeout: 1.5) })
        XCTAssertEqual((w["show"] as? [String: Any])?["kind"] as? String, "busy")
        XCTAssertTrue(tv.messages.isEmpty)
    }

    /// A TLS port that takes the connection and never finishes the handshake: given up in time for the plain probe,
    /// the whole query within its 1.5 s.
    func testAHangingTLSPortKeepsTheQueryInItsTime() throws {
        let (_, connector, paired) = try pairedTV()
        let plain = try FakeLevelsTV(welcome: ["t": "welcome", "v": 0, "id": "tv-1", "show": ["kind": "busy"]])
        defer { plain.close() }
        let silent = try FakeLevelsTV(welcome: nil) // TCP, but no TLS: the handshake never ends
        defer { silent.close() }
        var r = paired
        r.port = plain.port
        r.tlsPort = silent.port
        let start = Date()
        let w = try runBlocking { await connector.queryWelcome(r, timeout: 1.5) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.7)
        XCTAssertEqual((w?["show"] as? [String: Any])?["kind"] as? String, "busy")
    }

    func testAButtonIsSentOnAQuietControlConnectionOfItsOwn() throws {
        let (tv, connector, r) = try pairedTV()
        tv.show = film
        let button = TVShowing.Button("skip", by: 10, "Forward 10 s")
        let out = try runBlocking { await ShowControl.send(button.command, to: r, connector: connector, wait: 0.5) }
        XCTAssertNil(out.refused)
        let until = Date().addingTimeInterval(2)
        while !tv.messages.contains(where: { $0["t"] as? String == "bye" }), Date() < until { usleep(20_000) }
        let said = tv.messages
        XCTAssertEqual(said.map { $0["t"] as? String }, ["hello", "media_cmd", "bye"])
        XCTAssertEqual(said[0]["want"] as? [String], ["control"])
        XCTAssertNil(said[0]["probe"], "a real hello, not a probe")
        XCTAssertEqual(said[1]["do"] as? String, "skip")
        XCTAssertEqual((said[1]["by"] as? NSNumber)?.doubleValue, 10)
    }

    func testARefusalIsToldInWords() throws {
        let (tv, connector, r) = try pairedTV()
        tv.commandAnswer = ["t": "error", "code": "cannot", "for": "media_cmd"]
        let out = try runBlocking {
            await ShowControl.send(MediaCmdPayload(do: "next"), to: r, connector: connector, wait: 1.5)
        }
        XCTAssertEqual(out.refused, "Living room TV cannot do that with this show now")
        XCTAssertEqual(ShowControl.refusal("nothing_shown", tv: "TV"), "Nothing is shown on TV now")
        XCTAssertEqual(ShowControl.refusal("odd\ncode\u{202E}", tv: "TV"), "TV refused: odd code")
    }

    /// Over TLS without a pin the TV would put up a pairing code: a button never connects then.
    func testAnUnpairedTLSTVIsNotSentAButton() throws {
        let tv = try FakeTLSReceiver(dir: try tempDir())
        let connector = Connector(dir: try tempDir(), certificate: { try SenderCertificate.load(dir: tempDir()) })
        let r = Receiver(id: "tv-1", name: "Living room TV", model: "", address: "127.0.0.1", interfaceName: "lo0",
                         interfaceIndex: 0, port: 1, service: "", tlsPort: tv.port)
        let out = try runBlocking { await ShowControl.send(MediaCmdPayload(do: "stop"), to: r, connector: connector) }
        XCTAssertEqual(out.refused, "Living room TV is not paired with this Mac")
        XCTAssertTrue(tv.messages.isEmpty)
    }

    /// A plain-port TV (an older one, the parity's fake): the same hello, command and bye.
    func testAPlainTVGetsTheSameCommand() throws {
        let plain = try FakeLevelsTV(welcome: ["t": "welcome", "v": 0, "id": "tv-1"])
        defer { plain.close() }
        let r = Receiver(id: "tv-plain", name: "Living room TV", model: "", address: "127.0.0.1", interfaceName: "lo0",
                         interfaceIndex: 0, port: plain.port, service: "")
        let connector = Connector(dir: try tempDir(), certificate: { try SenderCertificate.load(dir: tempDir()) })
        let out = try runBlocking { await ShowControl.send(MediaCmdPayload(do: "pause"), to: r, connector: connector, wait: 0.3) }
        XCTAssertNil(out.refused)
        let until = Date().addingTimeInterval(2)
        while plain.heard.count < 3, Date() < until { usleep(20_000) }
        XCTAssertEqual(plain.heard.map { $0["t"] as? String }, ["hello", "media_cmd", "bye"])
        XCTAssertEqual(plain.heard.first?["want"] as? [String], ["control"])
    }

    /// The show's sender is told who stopped it, where other stop reasons are told.
    func testWhoStoppedTheShowIsTold() {
        XCTAssertEqual(Plain.stopped(TVShowing.stoppedElsewhere + "Phone"), "Phone stopped the show")
        XCTAssertEqual(Plain.stopped(TVShowing.stoppedElsewhere), "Another device stopped the show")
    }
}
