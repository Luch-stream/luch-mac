// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import LuchNet
import LuchProto

/// A TV asking this Mac for its screen over the ask port (PROTOCOL.md 4n), as a TV does it: TLS with its certificate,
/// `screen_request`, then the answers until the Mac closes. The person and the show are a fake host.
final class AskPortScreenTests: XCTestCase {
    /// The person (an answer after a moment, or none) and the show.
    final class FakeScreen: ScreenHost, @unchecked Sendable {
        let lock = NSLock()
        var answer: ScreenAsk.Person?
        var asked: [(tv: String, name: String, always: Bool)] = []
        var takenAway = 0
        var started: [String] = []
        var showingTVs: Set<String> = []

        func showing(_ tv: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return showingTVs.contains(tv)
        }

        func ask(tv: String, name: String, always: Bool,
                 answer: @escaping @Sendable (ScreenAsk.Person) -> Void) -> @Sendable () -> Void {
            lock.lock()
            asked.append((tv, name, always))
            let a = self.answer
            lock.unlock()
            if let a { DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { answer(a) } }
            return { [self] in
                lock.lock()
                takenAway += 1
                lock.unlock()
            }
        }

        func start(tv: String, name: String) {
            lock.lock()
            started.append(tv)
            lock.unlock()
        }

        func read<T>(_ f: (FakeScreen) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return f(self)
        }
    }

    private var dir: URL!
    private var mac: SenderCertificate!
    private var tv: SenderCertificate!
    private var port: AskPort!
    private let host = FakeScreen()

    override func setUpWithError() throws {
        dir = try tempDir()
        let macDir = dir.appendingPathComponent("mac"), tvDir = dir.appendingPathComponent("tv")
        try FileManager.default.createDirectory(at: macDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tvDir, withIntermediateDirectories: true)
        mac = try SenderCertificate.load(dir: macDir)
        tv = try SenderCertificate.load(dir: tvDir)
        port = try AskPort(identity: mac.identity, pins: macDir, preferred: 0, screen: host, me: "Test Mac",
                           askFor: 1.0, onReportStarted: { _ in }, say: { _ in })
    }

    override func tearDown() {
        port?.stop()
        port = nil
    }

    private var macDir: URL { dir.appendingPathComponent("mac") }

    private func pin(_ id: String = "tv-1", _ cert: SenderCertificate? = nil) throws {
        try Pins.pin(id, fp: (cert ?? tv).fp, name: "Living room TV", dir: macDir)
    }

    private func request(id: String = "tv-1") -> [String: Any] {
        ["t": "screen_request", "id": id, "name": "Living room TV", "app": "luch-android/0.6.4"]
    }

    private func open(_ cert: SenderCertificate? = nil) throws -> TLSLink {
        try TLSLink.connect(ip: "127.0.0.1", port: port.port, interfaceIndex: 0, identity: (cert ?? tv).identity,
                            pinned: mac.fp, timeout: 5).0
    }

    private func write(_ link: TLSLink, _ line: [String: Any]) throws {
        var d = try JSONSerialization.data(withJSONObject: line)
        d.append(0x0A)
        XCTAssertTrue(link.write(d))
    }

    /// Every line the Mac says until it closes.
    private func lines(_ link: TLSLink) -> [[String: Any]] {
        var got = Data()
        while let chunk = try? link.read(), !chunk.isEmpty { got.append(chunk) }
        link.close()
        return got.split(separator: 0x0A).compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private func ask(id: String = "tv-1", as cert: SenderCertificate? = nil) throws -> [[String: Any]] {
        let link = try open(cert)
        try write(link, request(id: id))
        return lines(link)
    }

    private func answers(_ l: [[String: Any]]) -> [String] {
        l.map { [$0["answer"] as? String, $0["reason"] as? String].compactMap { $0 }.joined(separator: " ") }
    }

    private func waitFor(_ what: String, _ cond: () -> Bool) {
        let until = Date() + 3
        while !cond() && Date() < until { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(cond(), what)
    }

    func testTheAnnouncementSaysTheAskPortTakesBoth() {
        XCTAssertEqual(Discovery.senderTXT(name: "Mac", id: "m-1", ask: 47804, screen: true),
                       ["v=\(Proto.version)", "id=m-1", "name=Mac", "ask=47804"])
    }

    func testAStrangerIsNotPairedAndNobodyIsAsked() throws {
        XCTAssertEqual(answers(try ask()), ["no not_paired"])
        let other = try SenderCertificate.load(dir: try tempDir())
        try pin("tv-1", other)
        XCTAssertEqual(answers(try ask()), ["no not_paired"], "the certificate pinned under that id is another")
        XCTAssertEqual(host.read { $0.asked.count }, 0)
        XCTAssertTrue(ScreenAskSettings.all(macDir).isEmpty, "nothing kept")
    }

    func testAPairedTVIsAskedAndAnAllowStartsTheShow() throws {
        try pin()
        host.answer = .allow
        XCTAssertEqual(answers(try ask()), ["asking", "yes"])
        XCTAssertEqual(host.read { $0.asked.map(\.name) }, ["Living room TV"])
        XCTAssertEqual(host.read { $0.asked.map(\.always) }, [true], "the first time offers Allow always")
        waitFor("the show started") { host.read { $0.started } == ["tv-1"] }
        XCTAssertEqual(host.read { $0.takenAway }, 0)
    }

    func testAllowAlwaysIsRememberedAndThenYesUnasked() throws {
        try pin()
        host.answer = .allowAlways
        XCTAssertEqual(answers(try ask()), ["asking", "yes"])
        let second = try ask()
        XCTAssertEqual(answers(second), ["yes"])
        XCTAssertEqual(second.first?["remembered"] as? Bool, true)
        XCTAssertEqual(host.read { $0.asked.count }, 1)
        waitFor("both started") { host.read { $0.started.count } == 2 }
    }

    func testNeverIsRefusedUnasked() throws {
        try pin()
        try ScreenAskSettings.set("tv-1", .never, always: false, dir: macDir)
        let got = try ask()
        XCTAssertEqual(answers(got), ["no never"])
        XCTAssertEqual(got.first?["detail"] as? String, "Test Mac is set to never show its screen on Living room TV")
        XCTAssertEqual(host.read { $0.asked.count }, 0)
    }

    func testAskEveryTimeOffersNoAllowAlways() throws {
        try pin()
        try ScreenAskSettings.set("tv-1", .ask, always: false, dir: macDir)
        host.answer = .allowAlways
        XCTAssertEqual(answers(try ask()), ["asking", "yes"])
        XCTAssertEqual(host.read { $0.asked.map(\.always) }, [false])
        XCTAssertFalse(ScreenAskSettings.get("tv-1", dir: macDir).always)
    }

    func testAlreadyShowingIsYesAndStartsNothingNew() throws {
        try pin()
        host.showingTVs = ["tv-1"]
        XCTAssertEqual(answers(try ask()), ["yes"])
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(host.read { $0.started }, [])
        XCTAssertEqual(host.read { $0.asked.count }, 0)
    }

    func testThreeDeniesAndTheTVIsDeniedWithoutAQuestion() throws {
        try pin()
        host.answer = .deny
        for _ in 0..<3 { XCTAssertEqual(answers(try ask()), ["asking", "no denied"]) }
        let fourth = try ask()
        XCTAssertEqual(answers(fourth), ["no denied"])
        XCTAssertGreaterThan(fourth.first?["retry_s"] as? Int ?? 0, 3500)
        XCTAssertEqual(host.read { $0.asked.count }, 3)
        XCTAssertEqual(host.read { $0.started }, [])
    }

    func testNobodyAnsweringIsATimeoutAndTheQuestionGoes() throws {
        try pin()
        let got = try ask()
        XCTAssertEqual(answers(got), ["asking", "no timeout"])
        XCTAssertEqual(got.last?["detail"] as? String, "Nobody answered on Test Mac")
        waitFor("the question taken away") { host.read { $0.takenAway } == 1 }
    }

    /// The TV going (Back while waiting) withdraws the request: the question goes, and the next is not busy.
    func testTheTVGoingTakesTheQuestionAway() throws {
        try pin()
        let link = try open()
        try write(link, request())
        let first = try link.read()
        XCTAssertEqual(try JSONSerialization.jsonObject(with: first.prefix { $0 != 0x0A }) as? [String: String],
                       ["t": "screen_answer", "answer": "asking"])
        link.close()
        waitFor("the question taken away") { host.read { $0.takenAway } == 1 }
        host.answer = .allow
        XCTAssertEqual(answers(try ask()), ["asking", "yes"], "the one question up is free again")
        XCTAssertEqual(host.read { $0.started }.count, 1)
    }

    /// One question at a time for all TVs: another TV asking meanwhile is busy, 30 s.
    func testAnotherTVsQuestionUpIsBusy() throws {
        try pin()
        let other = try SenderCertificate.load(dir: try tempDir())
        try pin("tv-2", other)
        let link = try open()
        try write(link, request())
        _ = try link.read()
        let second = try ask(id: "tv-2", as: other)
        XCTAssertEqual(answers(second), ["no busy"])
        XCTAssertEqual(second.first?["retry_s"] as? Int, 30)
        link.close()
    }

    /// The question waits past the 5 s for the handshake and the request.
    func testAQuestionOutlastsTheRequestsDeadline() throws {
        port.stop()
        port = try AskPort(identity: mac.identity, pins: macDir, preferred: 0, screen: host, me: "Test Mac",
                           askFor: 7, onReportStarted: { _ in }, say: { _ in })
        try pin()
        let link = try open()
        try write(link, request())
        _ = try link.read()
        let start = Date()
        let rest = lines(link)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 5.5, "\(rest)")
        XCTAssertEqual(answers(rest), ["no timeout"])
    }

    /// Paired again with another key while the question was up: the answer is for a pairing that is gone.
    func testPairedAgainWhileAskedIsNotPairedAndKeepsNothing() throws {
        try pin()
        let link = try open()
        try write(link, request())
        _ = try link.read()
        let other = try SenderCertificate.load(dir: try tempDir())
        try pin("tv-1", other)
        XCTAssertEqual(answers(lines(link)), ["no not_paired"])
        XCTAssertTrue(ScreenAskSettings.all(macDir).isEmpty)
        XCTAssertEqual(host.read { $0.started }, [])
    }
}
