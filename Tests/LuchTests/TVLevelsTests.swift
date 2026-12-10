// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchNet
import LuchProto
@testable import LuchTV
import XCTest

/// The TV's levels next to its name (PROTOCOL.md 4e): the same text as every other sender, from luch-parity's
/// spec/levels.json (Tests/Fixtures/levels.json is a copy).
final class TVLevelsTests: XCTestCase {
    func testEveryRowOfTheSharedTable() throws {
        let data = try Data(contentsOf: fixture("levels.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(root["rows"] as? [[String: Any]])
        XCTAssertGreaterThan(rows.count, 20)
        for row in rows {
            var levels = TVLevels()
            for input in row["in"] as? [[String: Any]] ?? [] {
                if let w = input["welcome"] as? [String: Any] { levels.apply(welcome: w) }
                if let m = input["msg"] as? [String: Any] { levels.apply(message: m) }
                if let c = input["cast"] as? [String: Any] { levels.apply(castStatus: c) }
                if let d = input["dlna"] as? [String: Any] {
                    levels.apply(dlnaVolume: d["CurrentVolume"] as? String, mute: d["CurrentMute"] as? String)
                }
                if let f = input["failed"] as? [String: Any] {
                    levels.queryFailed(heardAgo: try XCTUnwrap((f["heard_s_ago"] as? NSNumber)?.doubleValue))
                }
            }
            let name = row["name"] as? String ?? "?"
            let text = try XCTUnwrap(row["text"] as? String)
            // The Mac always has 🪫: its text is the table's `text`; `text(lowGlyph: false)` is the other systems'.
            XCTAssertEqual(levels.text, text, name)
            XCTAssertEqual(levels.text(lowGlyph: true), text, name)
            XCTAssertEqual(levels.text(lowGlyph: false), row["text_no_low"] as? String ?? text, name)
        }
    }

    /// Whom the short query asks: luch-parity's `ask` table.
    func testWhomTheQueryAsks() throws {
        let data = try Data(contentsOf: fixture("levels.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(root["ask"] as? [[String: Any]])
        XCTAssertGreaterThan(rows.count, 5)
        for row in rows {
            let ask = TVLevels.shouldAsk(tls: try XCTUnwrap(row["tls"] as? Bool),
                                         connected: try XCTUnwrap(row["connected"] as? Bool),
                                         askedAgo: (row["asked_s_ago"] as? NSNumber)?.doubleValue)
            XCTAssertEqual(ask, row["ask"] as? Bool, row["name"] as? String ?? "?")
        }
    }

    /// A failed query keeps what was heard less than 2 minutes before, and clears what is older.
    func testAFailedQueryKeepsYoungValuesAndClearsOldOnes() {
        var levels = TVLevels(volume: 35, muted: true, battery: 80, charging: true)
        levels.queryFailed(heardAgo: 119.9)
        XCTAssertEqual(levels, TVLevels(volume: 35, muted: true, battery: 80, charging: true))
        levels.queryFailed(heardAgo: 120)
        XCTAssertEqual(levels, TVLevels())
        XCTAssertEqual(levels.text, "")
    }

    func testATypedMessageReadsAsItsFields() {
        var levels = TVLevels()
        levels.apply(message: .volume(VolumePayload(level: 40, muted: true)))
        XCTAssertEqual(levels.text, "🔇 40%")
        levels.apply(message: .unknown(UnknownMessage(fields: ["t": .string("device"), "battery": .int(55),
                                                             "charging": .bool(false)])))
        XCTAssertEqual(levels.text, "🔇 40% · 🔋 55%")
    }

    func testTheFieldsForTheBrowserPopup() {
        var levels = TVLevels()
        levels.apply(welcome: ["volume": ["level": 35, "muted": false], "hw": ["device": ["battery": 80, "charging": false]]])
        let d = levels.dictionary
        XCTAssertEqual(d["text"] as? String, "🔊 35% · 🔋 80%")
        XCTAssertEqual(d["volume"] as? Int, 35)
        XCTAssertEqual(d["muted"] as? Bool, false)
        XCTAssertEqual(d["battery"] as? Int, 80)
        XCTAssertEqual(d["charging"] as? Bool, false)
        XCTAssertTrue(TVLevels().dictionary.isEmpty)
        // Nothing known reads as an empty object, not null or a missing field.
        let empty = try? JSONSerialization.data(withJSONObject: TVLevels().dictionary)
        XCTAssertEqual(empty.map { String(decoding: $0, as: UTF8.self) }, "{}")
        // Only a mute heard: nothing to show, so nothing told.
        var muted = TVLevels()
        muted.apply(message: ["t": "volume", "muted": true])
        XCTAssertTrue(muted.dictionary.isEmpty)
    }

    /// The short query: a probe hello on the plain port, the welcome read, bye.
    func testTheQueryAsksWithAProbeAndReadsTheWelcome() async throws {
        let tv = try FakeLevelsTV(welcome: ["t": "welcome", "v": 0, "id": "tv-1", "name": "Living room TV",
                                            "volume": ["level": 35, "muted": false],
                                            "hw": ["device": ["battery": 80, "charging": false]]])
        defer { tv.close() }
        let levels = await TVLevels.query(host: "127.0.0.1", port: tv.port, timeout: 1.5)
        XCTAssertEqual(levels?.text, "🔊 35% · 🔋 80%")
        let hello = try XCTUnwrap(tv.heard.first)
        XCTAssertEqual(hello["t"] as? String, "hello")
        XCTAssertEqual(hello["probe"] as? Bool, true)
    }

    /// A TV that does not answer in time is given up quietly, without waiting for the usual 2 s.
    func testASilentTVIsGivenUpInTime() async throws {
        let tv = try FakeLevelsTV(welcome: nil)
        defer { tv.close() }
        let start = Date()
        let levels = await TVLevels.query(host: "127.0.0.1", port: tv.port, timeout: 0.5)
        XCTAssertNil(levels)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.4)
    }

    /// A Chromecast's volume: a GET_STATUS on a connection of its own, its RECEIVER_STATUS read.
    func testACastTVSaysItsVolumeInItsStatus() throws {
        let tv = try FakeCast(dur: 60)
        let d = try XCTUnwrap(CastDNS.device(address: "127.0.0.1", port: tv.port,
                                             txt: ["id": "1c4f3a2b9d8e7f60a1b2c3d4e5f60718", "md": "Chromecast",
                                                   "fn": "Living room TV", "ca": "4101"]))
        XCTAssertEqual(TVLevels.of(d, timeout: 3)?.text, "🔊 30%")
    }

    /// A DLNA renderer's volume: GetVolume and GetMute of its RenderingControl.
    func testADLNARendererSaysItsVolume() throws {
        let tv = FakeRenderer(dur: 60)
        tv.with { $0.volume = 35; $0.muted = true }
        let d = try XCTUnwrap(try SSDP.describe(tv.location).get())
        XCTAssertEqual(TVLevels.of(d, timeout: 3)?.text, "🔇 35%")
    }

    /// Several TVs asked together: each answer comes as it is ready, the slow one does not hold up the quick one.
    func testAnswersComeAsTheyArrive() async throws {
        let quick = try FakeLevelsTV(welcome: ["t": "welcome", "v": 0, "id": "a", "volume": ["level": 10, "muted": false]])
        let silent = try FakeLevelsTV(welcome: nil)
        defer { quick.close(); silent.close() }
        let order = Order()
        let start = Date()
        await TVLevels.query([("a", "127.0.0.1", quick.port), ("b", "127.0.0.1", silent.port)], timeout: 1) { id, levels in
            order.add(id, levels.text, Date().timeIntervalSince(start))
        }
        let got = order.all
        XCTAssertEqual(got.map(\.0), ["a"])
        XCTAssertEqual(got.first?.1, "🔊 10%")
        XCTAssertLessThan(got.first?.2 ?? 9, 0.5)
    }
}

private final class Order: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(String, String?, TimeInterval)] = []
    func add(_ id: String, _ text: String?, _ t: TimeInterval) { lock.withLock { items.append((id, text, t)) } }
    var all: [(String, String?, TimeInterval)] { lock.withLock { items } }
}

/// A Luch receiver's plain port that answers a hello with `welcome` (or never, when nil) and writes down what it heard.
final class FakeLevelsTV: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var lines: [[String: Any]] = []
    private var clients: [Int32] = []
    var heard: [[String: Any]] { lock.withLock { lines } }

    /// Sent back on a media_cmd (an error); nil: nothing, as when the command was done.
    private let commandAnswer: [String: Any]?

    init(welcome: [String: Any]?, commandAnswer: [String: Any]? = nil) throws {
        self.commandAnswer = commandAnswer
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else { throw NSError(domain: "fake", code: 1) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: addr.sin_port)
        acceptAll(welcome: welcome)
    }

    private func acceptAll(welcome: [String: Any]?) {
        let fd = self.fd
        nonisolated(unsafe) let welcome = welcome
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                guard c >= 0 else { return }
                self?.lock.withLock { self?.clients.append(c) }
                Thread.detachNewThread { self?.serve(c, welcome: welcome) }
            }
        }
    }

    private func serve(_ c: Int32, welcome: [String: Any]?) {
        var buf = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while true {
            let n = recv(c, &buf, buf.count, 0)
            guard n > 0 else { return }
            data.append(contentsOf: buf[0..<n])
            while let nl = data.firstIndex(of: 0x0a) {
                let line = data[data.startIndex..<nl]
                data = Data(data[(nl + 1)...])
                guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                lock.withLock { lines.append(obj) }
                let answer = obj["t"] as? String == "hello" ? welcome
                    : obj["t"] as? String == "media_cmd" ? commandAnswer : nil
                if let answer, var out = try? JSONSerialization.data(withJSONObject: answer) {
                    out.append(0x0a)
                    _ = out.withUnsafeBytes { send(c, $0.baseAddress, $0.count, 0) }
                }
            }
        }
    }

    func close() {
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        for c in lock.withLock({ clients }) {
            shutdown(c, SHUT_RDWR)
            Darwin.close(c)
        }
    }
}

/// The Volume submenu's slider and mute: the open session's volume when there is one, else the level the row shows.
final class VolumeMenuLevelTests: XCTestCase {
    func testWithoutASessionTheRowsLevelIsUsed() {
        let shown = TVLevels.menuVolume(session: nil, known: TVLevels(volume: 19))
        XCTAssertEqual(shown.level, 19)
        XCTAssertFalse(shown.muted)
    }

    func testAMutedRowStaysMuted() {
        let shown = TVLevels.menuVolume(session: nil, known: TVLevels(volume: 19, muted: true))
        XCTAssertEqual(shown.level, 19)
        XCTAssertTrue(shown.muted)
    }

    func testTheSessionsLevelComesFirst() {
        let shown = TVLevels.menuVolume(session: VolumePayload(level: 42.4, muted: false), known: TVLevels(volume: 19, muted: true))
        XCTAssertEqual(shown.level, 42)
        XCTAssertFalse(shown.muted)
    }

    func testASessionWithoutALevelFallsBackToTheRow() {
        let shown = TVLevels.menuVolume(session: VolumePayload(), known: TVLevels(volume: 7))
        XCTAssertEqual(shown.level, 7)
    }

    func testNothingKnown() {
        let shown = TVLevels.menuVolume(session: nil, known: nil)
        XCTAssertNil(shown.level)
        XCTAssertFalse(shown.muted)
    }
}
