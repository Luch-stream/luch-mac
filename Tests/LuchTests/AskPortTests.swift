// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Network
import XCTest
@testable import LuchNet
import LuchProto

/// The Mac's ask port (PROTOCOL.md 4n) as a TV reaches it: TLS with the TV's certificate, one line. report_started
/// (6d) is taken only from the TV pinned under its id, once per report, at most 5 per TV in 10 minutes, and
/// answered with nothing.
final class AskPortTests: XCTestCase {
    // MARK: - the rule (luch-parity spec/report_started.json)

    /// The TXT says the port, and that it takes report_started only (PROTOCOL.md 1a): a TV lists this Mac for no
    /// screen request. Without a port, neither.
    func testTheAnnouncementSaysTheAskPortTakesReportsOnly() {
        XCTAssertEqual(Discovery.senderTXT(name: "Mac", id: "m-1", ask: 47804),
                       ["v=\(Proto.version)", "id=m-1", "name=Mac", "ask=47804", "asks=report"])
        XCTAssertEqual(Discovery.senderTXT(name: "Mac", id: "m-1", ask: nil), ["v=\(Proto.version)", "id=m-1", "name=Mac"])
    }

    // MARK: - reopening a port that failed

    /// A port that opens and fails at once is not reopened every 30 s forever: later each time, then every half hour.
    func testAPortThatKeepsFailingIsReopenedLessOftenThenNoMore() {
        var retry = AskPortRetry()
        XCTAssertEqual(retry.failed(upFor: 0), 30)
        XCTAssertEqual(retry.failed(upFor: 1), 60)
        XCTAssertEqual(retry.failed(upFor: nil), 120)
        XCTAssertEqual(retry.failed(upFor: 0), 240)
        XCTAssertEqual(retry.failed(upFor: 0), 480)
        // Not given up for good: every half hour from then on.
        XCTAssertEqual(retry.failed(upFor: 0), 1800)
        XCTAssertEqual(retry.failed(upFor: nil), 1800)
    }

    /// A port that was up for a while before it failed (the network changed) starts the count again.
    func testAPortUpForTenMinutesStartsTheCountAgain() {
        var retry = AskPortRetry()
        _ = retry.failed(upFor: nil)
        _ = retry.failed(upFor: 5)
        XCTAssertEqual(retry.failed(upFor: AskPortRetry.stableSeconds), 30)
        XCTAssertEqual(retry.failures, 1)
    }

    // MARK: - the announcement

    /// The registration and its TXT changes are made on Discovery's queue, in the order asked: a change asked right
    /// after publish, from another thread, is the one announced. (Announced on this Mac alone.)
    func testAnAskPortSetRightAfterPublishIsAnnounced() {
        let d = Discovery(announceOn: UInt32(bitPattern: -1))  // kDNSServiceInterfaceIndexLocalOnly
        d.publish(name: "Luch test \(UUID().uuidString.prefix(6))", id: "test-1")
        let done = expectation(description: "set")
        DispatchQueue.global().async {
            d.setAsk(47804)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertTrue(d.currentTXT.contains("ask=47804"), "\(d.currentTXT)")
        d.setAsk(nil)
        XCTAssertFalse(d.currentTXT.contains { $0.hasPrefix("ask=") })
    }

    /// A Discovery let go takes its registration with it: a reply that comes later finds nothing (no freed object).
    func testADiscoveryLetGoTakesItsRegistrationWithIt() {
        for n in 0..<20 {
            let d = Discovery(announceOn: UInt32(bitPattern: -1))
            d.publish(name: "Luch test \(n) \(UUID().uuidString.prefix(6))", id: "test-\(n)")
            d.setAsk(UInt16(47804 + n))
            if n % 2 == 0 { XCTAssertFalse(d.currentTXT.isEmpty) }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    }

    func testTheRule() {
        XCTAssertTrue(ReportStartedGate.decide(paired: true, seen: false, earlier: []))
        XCTAssertFalse(ReportStartedGate.decide(paired: false, seen: false, earlier: []))
        XCTAssertFalse(ReportStartedGate.decide(paired: true, seen: true, earlier: [30]))
        XCTAssertFalse(ReportStartedGate.decide(paired: true, seen: false, earlier: [10, 100, 200, 300, 400]))
        XCTAssertTrue(ReportStartedGate.decide(paired: true, seen: false, earlier: [10, 100, 200, 300, 600]))
        XCTAssertTrue(ReportStartedGate.decide(paired: true, seen: false, earlier: [10, 20, 30, 40]))
    }

    func testTheGateKeepsWhatItTook() {
        let g = ReportStartedGate()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let ids = (0..<7).map { String(format: "%032x", $0) }
        XCTAssertFalse(g.take(tv: "tv-1", report: ids[0], paired: false, now: t0))
        XCTAssertTrue(g.take(tv: "tv-1", report: ids[0], paired: true, now: t0), "an unpaired try kept nothing")
        XCTAssertFalse(g.take(tv: "tv-1", report: ids[0], paired: true, now: t0), "once per report id")
        for i in 1...4 { XCTAssertTrue(g.take(tv: "tv-1", report: ids[i], paired: true, now: t0 + Double(i))) }
        XCTAssertFalse(g.take(tv: "tv-1", report: ids[5], paired: true, now: t0 + 10), "the sixth in 10 minutes")
        XCTAssertTrue(g.take(tv: "tv-2", report: ids[5], paired: true, now: t0 + 10), "another TV has its own")
        XCTAssertTrue(g.take(tv: "tv-1", report: ids[6], paired: true, now: t0 + 600), "the first is 10 minutes old")
    }

    // MARK: - over TLS on loopback

    private var dir: URL!
    private var mac: SenderCertificate!
    private var tv: SenderCertificate!
    private var port: AskPort!
    /// What the port told, from its queue.
    private final class Heard: @unchecked Sendable {
        let lock = NSLock()
        var items: [AskPort.ReportStarted] = []
        var logged: [String] = []
    }

    private let heard = Heard()

    override func setUpWithError() throws {
        dir = try tempDir()
        let macDir = dir.appendingPathComponent("mac"), tvDir = dir.appendingPathComponent("tv")
        try FileManager.default.createDirectory(at: macDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tvDir, withIntermediateDirectories: true)
        mac = try SenderCertificate.load(dir: macDir)
        tv = try SenderCertificate.load(dir: tvDir)
        port = try AskPort(identity: mac.identity, pins: macDir, preferred: 0, onReportStarted: { [heard] r in
            heard.lock.lock()
            heard.items.append(r)
            heard.lock.unlock()
        }, say: { [heard] line in
            heard.lock.lock()
            heard.logged.append(line)
            heard.lock.unlock()
        })
    }

    override func tearDown() {
        port?.stop()
        port = nil
    }

    private var taken: [AskPort.ReportStarted] {
        heard.lock.lock()
        defer { heard.lock.unlock() }
        return heard.items
    }

    private var logged: [String] {
        heard.lock.lock()
        defer { heard.lock.unlock() }
        return heard.logged
    }

    private func pin(_ id: String, _ fp: Fingerprint, name: String = "Living room TV") throws {
        try Pins.pin(id, fp: fp, name: name, dir: dir.appendingPathComponent("mac"))
    }

    /// The TV's side: TLS with its certificate (checking the Mac's), one line, then all the Mac says until it closes.
    private func ask(_ line: [String: Any], as cert: SenderCertificate? = nil) throws -> Data {
        let (link, fp) = try TLSLink.connect(ip: "127.0.0.1", port: port.port, interfaceIndex: 0,
                                             identity: (cert ?? tv).identity, pinned: mac.fp, timeout: 5)
        XCTAssertEqual(fp, mac.fp)
        var d = try JSONSerialization.data(withJSONObject: line)
        d.append(0x0A)
        XCTAssertTrue(link.write(d))
        var got = Data()
        while let chunk = try? link.read(), !chunk.isEmpty { got.append(chunk) }
        link.close()
        return got
    }

    private func started(_ report: String, id: String = "tv-1") -> [String: Any] {
        ["t": "report_started", "id": id, "name": "Living room TV", "report": report, "app": "luch-android/0.6.3"]
    }

    private let r1 = "0123456789abcdef0123456789abcdef"

    func testAPairedTVsReportIsTakenAndAnsweredWithNothing() throws {
        try pin("tv-1", tv.fp)
        XCTAssertEqual(try ask(started(r1)), Data(), "nothing answered, closed")
        XCTAssertEqual(taken.map(\.report), [r1])
        XCTAssertEqual(taken.first?.id, "tv-1")
        XCTAssertEqual(taken.first?.name, "Living room TV")
    }

    func testAnUnpairedTVIsClosedSilently() throws {
        XCTAssertEqual(try ask(started(r1)), Data())
        XCTAssertEqual(taken.count, 0)
    }

    func testACertificatePinnedUnderAnotherIdIsNotThatTV() throws {
        try pin("tv-1", tv.fp)
        let other = try SenderCertificate.load(dir: try tempDir())
        try pin("tv-2", other.fp)
        XCTAssertEqual(try ask(started(r1, id: "tv-2")), Data(), "tv-1's certificate saying it is tv-2")
        XCTAssertEqual(taken.count, 0)
    }

    func testAReportIdIsTakenOnce() throws {
        try pin("tv-1", tv.fp)
        _ = try ask(started(r1))
        _ = try ask(started(r1))
        XCTAssertEqual(taken.count, 1)
    }

    func testAtMostFivePerTVInTenMinutes() throws {
        try pin("tv-1", tv.fp)
        for i in 0..<6 { _ = try ask(started(String(format: "%032x", i + 1))) }
        XCTAssertEqual(taken.count, 5)
    }

    func testAWrongReportIdIsNotTaken() throws {
        try pin("tv-1", tv.fp)
        _ = try ask(started("LUCH-0123"))
        XCTAssertEqual(taken.count, 0)
    }

    /// What a TV not paired here says reaches no log line: at most the fixed line with its address.
    func testAnUnpairedPeersWordsAreNotLogged() throws {
        _ = try ask(["t": "report_started", "id": "EVIL-ID\nforged line", "name": "EVIL NAME", "report": r1])
        _ = try ask(["t": "screen_request", "id": "EVIL-ID", "name": "EVIL NAME"])
        _ = try ask(["t": "EVIL-TYPE", "id": "EVIL-ID"])
        XCTAssertEqual(taken.count, 0)
        XCTAssertFalse(logged.contains { $0.contains("EVIL") || $0.contains("forged") }, "\(logged)")
        XCTAssertLessThanOrEqual(logged.filter { $0.contains("not paired") }.count, 1, "rate limited: \(logged)")
    }

    /// The name said is the one stored at pairing; a name without one loses its control and format characters.
    func testTheNameShownIsThePairingsOrCleaned() throws {
        try pin("tv-1", tv.fp, name: "Living room TV")
        _ = try ask(started(r1).merging(["name": "Evil\u{202E}VT"]) { $1 })
        XCTAssertEqual(taken.first?.name, "Living room TV")
        XCTAssertEqual(AskPort.cleanName("Liv\u{202E}ing\u{0007} room\nTV\u{200B}"), "Living room TV")
        XCTAssertEqual(AskPort.cleanName(String(repeating: "x", count: 300)).count, 200)
    }

    /// The line is the schema's: a field it does not have, a name too long, an id too long are not taken.
    func testALineBeyondTheSchemaIsNotTaken() throws {
        try pin("tv-1", tv.fp)
        let long = String(repeating: "i", count: 65)
        try pin(long, tv.fp)
        _ = try ask(started(r1).merging(["extra": 1]) { $1 })
        _ = try ask(started(String(format: "%032x", 2)).merging(["name": String(repeating: "n", count: 201)]) { $1 })
        _ = try ask(started(String(format: "%032x", 3), id: long))
        _ = try ask(started(String(format: "%032x", 4)).merging(["app": 5]) { $1 })
        _ = try ask(started(String(format: "%032x", 5)).merging(["app": ["x": 1]]) { $1 })
        XCTAssertEqual(taken.count, 0)
    }

    /// The schema's lengths are code points: 200 of them taken, even when they make fewer characters.
    func testANamesLengthIsItsCodePoints() throws {
        try pin("tv-1", tv.fp)
        let e = "e\u{301}"  // two code points, one character
        _ = try ask(started(r1).merging(["name": String(repeating: e, count: 101)]) { $1 })
        XCTAssertEqual(taken.count, 0, "202 code points")
        _ = try ask(started(String(format: "%032x", 2)).merging(["name": String(repeating: e, count: 100)]) { $1 })
        XCTAssertEqual(taken.count, 1, "200 code points")
    }

    /// A name that cleans to nothing, with none stored at pairing, is shown as TV.
    func testANameOfNothingButControlsIsShownAsTV() throws {
        try pin("tv-1", tv.fp, name: "\u{200B}")
        _ = try ask(started(r1).merging(["name": "\u{202E}\u{200B}\u{0007}"]) { $1 })
        XCTAssertEqual(taken.first?.name, "TV")
    }

    /// A line longer than 64 KiB ends the connection, nothing taken.
    func testAnOversizedLineIsDropped() throws {
        try pin("tv-1", tv.fp)
        let (link, _) = try TLSLink.connect(ip: "127.0.0.1", port: port.port, interfaceIndex: 0, identity: tv.identity,
                                            pinned: mac.fp, timeout: 5)
        defer { link.close() }
        var line = Data(#"{"t":"report_started","id":"tv-1","name":""#.utf8)
        line.append(Data(repeating: 0x61, count: 70 * 1024))
        _ = link.write(line)
        let start = Date()
        while let chunk = try? link.read(), !chunk.isEmpty {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 4.5, "closed before the deadline")
        XCTAssertEqual(taken.count, 0)
    }

    /// A TLS client that shows no certificate does not get through.
    func testATLSClientWithNoCertificateGetsNothing() throws {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, done in done(true) },
                                              DispatchQueue(label: "test.nocert"))
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port.port)!,
                                using: NWParameters(tls: tls))
        let state = DispatchSemaphore(value: 0)
        let ready = Box(false)
        conn.stateUpdateHandler = { s in
            switch s {
            case .ready: ready.value = true; state.signal()
            case .failed, .waiting, .cancelled: state.signal()
            default: break
            }
        }
        conn.start(queue: DispatchQueue(label: "test.nocert.conn"))
        _ = state.wait(timeout: .now() + 6)
        if ready.value {
            // Some TLS 1.3 stacks finish the client's side before the server refuses it: the line goes nowhere.
            let line = Data((#"{"t":"report_started","id":"tv-1","name":"x","report":"\#(r1)"}"# + "\n").utf8)
            conn.send(content: line, completion: .idempotent)
            Thread.sleep(forTimeInterval: 0.5)
        }
        conn.cancel()
        XCTAssertEqual(taken.count, 0)
    }

    /// Both families (PROTOCOL.md 4n): a TV that found this Mac at an IPv6 address, a link-local one with its zone
    /// too (Apple's peer-to-peer Wi-Fi), reaches the ask port there.
    func testTheAskPortTakesIPv6Too() throws {
        for host in ["::1", "fe80::1%lo0"] {
            let (link, fp) = try TLSLink.connect(ip: host, port: port.port, interfaceIndex: 0, identity: tv.identity,
                                                 pinned: mac.fp, timeout: 2)
            XCTAssertEqual(fp, mac.fp, host)
            link.close()
        }
    }

    func testAnotherFirstLineIsAnsweredUnknown() throws {
        let got = try ask(["t": "hello"])
        let m = try JSONSerialization.jsonObject(with: got.prefix { $0 != 0x0A }) as? [String: String]
        XCTAssertEqual(m, ["t": "error", "code": "unknown", "for": "hello"])
    }

    func testAScreenRequestIsAnswered() throws {
        let stranger = try ask(["t": "screen_request", "id": "tv-1", "name": "Living room TV"])
        let a = try JSONSerialization.jsonObject(with: stranger.prefix { $0 != 0x0A }) as? [String: Any]
        XCTAssertEqual(a?["t"] as? String, "screen_answer")
        XCTAssertEqual(a?["answer"] as? String, "no")
        XCTAssertEqual(a?["reason"] as? String, "not_paired")
        try pin("tv-1", tv.fp)
        let paired = try ask(["t": "screen_request", "id": "tv-1", "name": "Living room TV"])
        let b = try JSONSerialization.jsonObject(with: paired.prefix { $0 != 0x0A }) as? [String: Any]
        XCTAssertEqual(b?["answer"] as? String, "no")
        XCTAssertEqual(b?["reason"] as? String, "unavailable", "this Mac does not show its screen on request yet")
    }

    func testAClientWithNoCertificateGetsNothing() throws {
        // A plain TCP client: the handshake fails, nothing is taken.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &a.sin_addr)
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(ok, 0)
        let line = Array((#"{"t":"report_started","id":"tv-1","name":"x","report":"\#(r1)"}"# + "\n").utf8)
        _ = line.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        var buf = [UInt8](repeating: 0, count: 256)
        var tv = timeval(tv_sec: 6, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = recv(fd, &buf, buf.count, 0)
        XCTAssertEqual(taken.count, 0)
    }
}
