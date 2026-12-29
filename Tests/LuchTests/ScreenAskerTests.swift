// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import LuchNet
import LuchProto

/// This Mac asking another device for its screen (PROTOCOL.md 4n), against the real ask port of a sender (AskPort) on
/// this Mac's loopback; the sender's person is AskPortScreenTests' fake.
final class ScreenAskerTests: XCTestCase {
    private final class States: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [ScreenAsker.State] = []
        func add(_ s: ScreenAsker.State) { lock.withLock { all.append(s) } }
        var value: [ScreenAsker.State] { lock.withLock { all } }
    }

    private var senderDir: URL!
    private var laptop: SenderCertificate!
    private var receiver: SenderCertificate!
    private var port: AskPort!
    private let host = AskPortScreenTests.FakeScreen()
    private let logged = Box<[String]>([])
    private let id = "8F0E6A1C-2B3D-4E5F-8A9B-0C1D2E3F4A5B"

    override func setUpWithError() throws {
        senderDir = try tempDir()
        laptop = try SenderCertificate.load(dir: senderDir)
        receiver = try SenderCertificate.load(dir: try tempDir())
        port = try AskPort(identity: laptop.identity, pins: senderDir, preferred: 0, screen: host, me: "Linux Laptop",
                           askFor: 1, onReportStarted: { _ in }, say: { [logged] in logged.value += [$0] })
        try Pins.pin(id, fp: receiver.fp, name: "Test Mac", dir: senderDir)
    }

    override func tearDown() { port.stop() }

    private func device(_ id: String = "laptop-1", _ name: String = "Linux Laptop", ask: UInt16) -> Receiver {
        Receiver(id: id, name: name, model: "", address: "127.0.0.1", interfaceName: "lo0", interfaceIndex: 0, port: 9,
                 service: name, askPort: ask)
    }

    private func asker(pin: Fingerprint? = nil) -> ScreenAsker {
        ScreenAsker(device(ask: port.port), pin: pin ?? laptop.fp, identity: receiver.identity, id: id, name: "Test Mac")
    }

    private func ask(_ a: ScreenAsker, startFor: TimeInterval = 3, came: () -> Bool = { true }) -> [ScreenAsker.State] {
        let states = States()
        a.run(startFor: startFor, came: came) { states.add($0) }
        return states.value
    }

    private func waitFor(_ what: String, _ cond: () -> Bool) {
        let until = Date() + 5
        while !cond() && Date() < until { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(cond(), what)
    }

    func testAYesAndTheScreenComes() {
        host.answer = .allow
        XCTAssertEqual(ask(asker(), came: { self.host.read { $0.started } == [self.id] }),
                       [.connecting, .asking, .starting, .showing])
        XCTAssertEqual(host.read { $0.asked.map(\.name) }, ["Test Mac"])
    }

    func testAYesAndNoScreenIsSaid() {
        host.answer = .allow
        XCTAssertEqual(ask(asker(), startFor: 0.3, came: { false }), [.connecting, .asking, .starting, .notStarted])
    }

    /// Another certificate at that address: the request does not go, though that sender would have taken it.
    func testAnotherCertificateIsSentNothing() throws {
        let other = try SenderCertificate.load(dir: try tempDir())
        XCTAssertEqual(ask(asker(pin: other.fp)),
                       [.connecting, .no(reason: "not_paired", retryS: nil, detail: "")])
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(host.read { $0.asked.count }, 0)
        XCTAssertEqual(logged.value.filter { !$0.contains("listening") }, [], "no line reached it")
    }

    func testCancelWithdrawsTheQuestion() {
        port.stop()
        port = try? AskPort(identity: laptop.identity, pins: senderDir, preferred: 0, screen: host,
                            askFor: 30, onReportStarted: { _ in }, say: { _ in })
        let a = asker(), states = States()
        let over = expectation(description: "over")
        DispatchQueue.global().async {
            a.run(came: { true }) { states.add($0) }
            over.fulfill()
        }
        waitFor("asked") { states.value.last == .asking && host.read { $0.asked.count } == 1 }
        a.cancel()
        waitFor("the question taken away") { host.read { $0.takenAway } == 1 }
        wait(for: [over], timeout: 3)
        XCTAssertEqual(states.value, [.connecting, .asking], "nothing is said after a cancel")
    }

    func testCancelledBeforeItConnectedSendsNothing() {
        let a = asker()
        a.cancel()
        XCTAssertEqual(ask(a), [])
        XCTAssertEqual(host.read { $0.asked.count }, 0)
    }

    func testRefusalsComeWithTheirReason() throws {
        host.answer = .deny
        XCTAssertEqual(ask(asker()).last, .no(reason: "denied", retryS: nil, detail: "Denied on Linux Laptop"))
        host.answer = .dismissed
        XCTAssertEqual(ask(asker()).last,
                       .no(reason: "dismissed", retryS: nil, detail: "The question was closed on Linux Laptop"))
        host.answer = nil
        XCTAssertEqual(ask(asker()).last, .no(reason: "timeout", retryS: nil, detail: "Nobody answered on Linux Laptop"))
        try ScreenAskSettings.set(id, .never, always: false, dir: senderDir)
        guard case .no("never", nil, _)? = ask(asker()).last else { return XCTFail("never") }
        port.stop()
        guard case .failed? = ask(asker()).last else { return XCTFail("nobody there") }
    }

    func testTheSendersLines() {
        func read(_ s: String) -> ScreenAsker.State? { ScreenAsker.read(Data(s.utf8)) }
        XCTAssertEqual(read(#"{"t":"screen_answer","answer":"yes","remembered":true}"#), .starting)
        XCTAssertEqual(read(#"{"t":"screen_answer","answer":"no","reason":"busy","retry_s":30}"#),
                       .no(reason: "busy", retryS: 30, detail: ""))
        XCTAssertEqual(read(#"{"t":"error","code":"unknown","for":"screen_request"}"#),
                       .no(reason: "unavailable", retryS: nil, detail: ""))
        XCTAssertNil(read(#"{"t":"later"}"#))
        XCTAssertNil(read("not json"))
    }

    func testTheRequestIsTheSchemas() throws {
        let v = try SchemaValidator()
        let request = try JSONSerialization.data(withJSONObject: asker().request)
        XCTAssertEqual(v.errors("screen_request", try JSONDecoder().decode(JSONValue.self, from: request)), [])
    }

    /// Every reason has words of its own in every language, the device named; a newer reason is said by its detail.
    func testEveryReasonInWords() {
        let reasons = ["denied", "never", "not_paired", "busy", "timeout", "dismissed", "unavailable"]
        let states: [ScreenAsker.State] = [.connecting, .asking, .starting, .showing, .notStarted, .failed("x")]
            + reasons.map { .no(reason: $0, retryS: nil, detail: "") }
            + ["denied", "busy"].map { .no(reason: $0, retryS: 90, detail: "") }
        for l in NoPictureWords.languages {
            let texts = states.map { AskWords.text($0, "Pixel 9", l) }
            XCTAssertEqual(Set(texts).count, states.count, l)
            for t in texts { XCTAssertTrue(t.contains("Pixel 9"), "\(l): \(t)") }
        }
        XCTAssertEqual(AskWords.text(.no(reason: "busy", retryS: 90, detail: ""), "Pixel 9", "en"),
                       "Pixel 9 is answering another request. Try again in 2 min.")
        XCTAssertEqual(AskWords.text(.no(reason: "moon", retryS: nil, detail: "Not at full moon"), "P", "ru"),
                       "Not at full moon")
        XCTAssertEqual(AskWords.menu("ru"), "Запросить экран")
    }

    func testThisMacAndThoseThatTakeNoRequestsAreNotListed() {
        let found = [device("me", "This Mac", ask: 1), device("b", "Pixel 9", ask: 2), device("a", "Laptop", ask: 3),
                     device("a", "Laptop (2)", ask: 3), device("c", "Old one", ask: 0)]
        XCTAssertEqual(ScreenAsker.listed(found, me: "me").map(\.id), ["a", "b"])
        XCTAssertEqual(Discovery.askPort(["ask": "47804"]), 47804)
        XCTAssertEqual(Discovery.askPort(["ask": "47804", "asks": "report"]), 0)
        XCTAssertEqual(Discovery.askPort(["ask": "47804", "asks": "report,screen"]), 47804)
        XCTAssertEqual(Discovery.askPort(["ask": "99999"]), 0)
        XCTAssertEqual(Discovery.askPort([:]), 0)
    }

    /// A sender announced on this Mac alone is found among the senders with its ask port, not among the receivers.
    func testASenderIsFoundWithItsAskPort() {
        let name = "Luch test \(UUID().uuidString.prefix(6))"
        let sender = Discovery(announceOn: UInt32(bitPattern: -1))  // kDNSServiceInterfaceIndexLocalOnly
        sender.publish(name: name, id: name, ask: 47804)
        sender.setAsk(47805, screen: true)
        let senders = Discovery(type: Proto.senderType)
        senders.start()
        waitFor("found") { senders.all().contains { $0.name == name && $0.askPort == 47805 } }
    }
}
