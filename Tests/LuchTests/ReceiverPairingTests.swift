// The Mac as a v1 receiver (PROTOCOL.md 3a, 4): its TLS port announced, a sender paired with the code shown here and
// let in by its certificate afterwards, the media sealed; the plain port only with the person's Allow. The Mac's own
// sender is on the other end, on loopback, with directories of its own and nothing announced: what luchd 0.5 and
// the Windows sender do against it (they decide on TXT `tls` the same way, Connector.swift and luchd's Connect).
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import CryptoKit
import Darwin
import Foundation
import LuchEngine
@testable import LuchNet
import LuchProto
@testable import LuchReceive
import XCTest

/// The person at the receiving Mac: answers Allow questions as told, and shows the code to the test.
final class TestPrompt: ReceiverPrompt, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [PromptQuestion] = []
    private var answers: [@Sendable (PromptAnswer) -> Void] = []
    private var down = 0
    /// What an Allow question gets at once; nil leaves it up.
    var allow: PromptAnswer? = .allow
    /// Nobody here: every question is refused before it is put up.
    var nobody = false

    func ask(_ question: PromptQuestion, answer: @escaping @Sendable (PromptAnswer) -> Void)
        -> (@Sendable () -> Void)?
    {
        if nobody { return nil }
        lock.withLock {
            asked.append(question)
            answers.append(answer)
        }
        if case .allow = question, let a = lock.withLock({ allow }) {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { answer(a) }
        }
        return { [weak self] in self?.lock.withLock { self?.down += 1 } }
    }

    var questions: [PromptQuestion] { lock.withLock { asked } }
    var takenDown: Int { lock.withLock { down } }

    /// The code shown last, waiting for it a moment.
    func code() -> String? {
        let until = Date().addingTimeInterval(5)
        while Date() < until {
            for q in questions.reversed() { if case let .code(_, c) = q { return c } }
            usleep(20_000)
        }
        return nil
    }

    /// The person presses a button on the question up last.
    func press(_ a: PromptAnswer) {
        lock.withLock { answers.last }?(a)
    }
}

private final class FrameCounter: VideoSink, @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    var count: Int { lock.withLock { frames } }
    func enqueue(_ sample: CMSampleBuffer) { lock.withLock { frames += 1 } }
    func flush() {}
}

final class ReceiverPairingTests: XCTestCase {
    var prompt: TestPrompt!
    var trust: ReceiverTrust!
    var rx: LuchReceive.Receiver!
    var connector: Connector!
    var me: SenderCertificate!
    private let sink = FrameCounter()

    /// The hello as a plain sender writes it, and as the connector takes it.
    let helloFields: [String: Any] = ["t": "hello", "v": 0, "id": "mac-1", "name": "Laptop", "app": "test",
                                      "want": ["mirror"]]
    let hello = HelloPayload(app: "test", id: "mac-1", name: "Laptop", v: 0, want: ["mirror"])

    override func setUpWithError() throws {
        prompt = TestPrompt()
        var t = try ReceiverTrust.load(dir: try tempDir(), prompt: prompt)
        t.tlsPort = 0
        trust = t
        rx = LuchReceive.Receiver(name: "Test Mac", sink: sink, port: 0, announce: false, id: UUID().uuidString,
                                  trust: t)
        try rx.start()
        let senderDir = try tempDir()
        let mine = try SenderCertificate.load(dir: senderDir)
        me = mine
        connector = Connector(dir: senderDir, certificate: { mine })
    }

    override func tearDown() {
        rx.stop()
    }

    /// The receiver as the sender finds it: mDNS's TXT gives both ports.
    var target: LuchNet.Receiver {
        LuchNet.Receiver(id: rx.id, name: "Test Mac", model: "", address: "127.0.0.1", interfaceName: "lo0",
                         interfaceIndex: 0, port: rx.port, service: "luch", tlsPort: rx.tlsPort)
    }

    func waitFor(_ step: String) -> String? {
        let until = Date().addingTimeInterval(5)
        while Date() < until {
            let st = connector.pairing(rx.id)["step"] as? String
            if st == step || st == "failed" { return st }
            usleep(20_000)
        }
        return connector.pairing(rx.id)["step"] as? String
    }

    // MARK: - what it announces

    /// The cause of luchd 0.5 connecting to this Mac "not encrypted": no `tls` in the TXT record, so every sender
    /// took the plain port. Now it is there, and the plain welcome says where the TLS port is too.
    func testTheTLSPortIsAnnounced() throws {
        XCTAssertGreaterThan(rx.tlsPort, 0)
        XCTAssertNotEqual(rx.tlsPort, rx.port)
        let txt = ControlServer.txt(id: "x", name: "Mac", model: "Mac", decoders: "avc", tlsPort: 47802)
        XCTAssertEqual(txt, ["v=0", "id=x", "name=Mac", "model=Mac", "dec=avc", "tls=47802"])
        XCTAssertFalse(ControlServer.txt(id: "x", name: "Mac", model: "Mac", decoders: "avc", tlsPort: 0)
            .contains { $0.hasPrefix("tls=") }, "no TLS port, no promise of one")

        let plain = try XCTUnwrap(SyncChannel.open(ip: "127.0.0.1", port: rx.port, interfaceIndex: 0))
        defer { plain.closeChannel("test") }
        plain.send(["t": "hello", "v": 0, "id": "probe", "name": "Probe", "probe": true])
        let w = try XCTUnwrap(offMain { plain.waitForAny(["welcome"], timeout: 5) })
        XCTAssertEqual(w["v"] as? Int, 0)
        XCTAssertEqual(w["id"] as? String, rx.id)
        XCTAssertEqual((w["tls_port"] as? NSNumber)?.uint16Value, rx.tlsPort)
        XCTAssertTrue(prompt.questions.isEmpty, "a probe asks nobody")
    }

    // MARK: - pairing

    func testASenderPairsWithTheCodeShownHereThenComesInByItsCertificate() throws {
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } }) { e in
            guard case ConnectError.pairingNeeded = e else { return XCTFail("\(e)") }
        }
        let code = try XCTUnwrap(prompt.code(), "the code is shown on this Mac")
        XCTAssertEqual(code.count, 6)
        XCTAssertEqual(prompt.questions, [.code(sender: "Laptop", code: code)])
        XCTAssertEqual(try offMain { try runBlocking { try await self.connector.pair(self.rx.id, code: code) } }, "Test Mac")
        XCTAssertEqual(waitFor("paired"), "paired")
        XCTAssertEqual(Pins.fingerprint(rx.id, dir: connector.dir), rx.fingerprint, "the sender pinned this Mac")
        XCTAssertEqual(rx.paired.map(\.fp), [PairCheck.hex(me.fp)], "and this Mac the sender")
        XCTAssertEqual(rx.paired.first?.id, "mac-1")
        XCTAssertEqual(rx.paired.first?.name, "Laptop")
        XCTAssertGreaterThanOrEqual(prompt.takenDown, 1, "the code goes once paired")

        let c = try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } }
        defer { try? runBlocking { await c.channel.bye() } }
        XCTAssertTrue(c.secure)
        XCTAssertEqual(c.welcome["v"] as? Int, 1)
        XCTAssertEqual(prompt.questions.count, 1, "paired: nothing asked again")
    }

    func testAWrongCodePairsNothing() throws {
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } })
        let code = try XCTUnwrap(prompt.code())
        let wrong = String(code.map { $0 == "0" ? "1" : "0" })
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.pair(self.rx.id, code: wrong) } }) { e in
            XCTAssertEqual(e.localizedDescription, "wrong code: try again, Test Mac shows a new one")
        }
        XCTAssertNil(Pins.fingerprint(rx.id, dir: connector.dir))
        XCTAssertTrue(rx.paired.isEmpty)
    }

    func testDenyHereRefusesThePairing() throws {
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } })
        XCTAssertNotNil(prompt.code())
        prompt.press(.deny)
        XCTAssertEqual(waitFor("failed"), "failed")
        XCTAssertEqual(connector.pairing(rx.id)["reason"] as? String, "Test Mac refused the connection")
        XCTAssertTrue(rx.paired.isEmpty)
    }

    /// A sender that lost its pin says "pair" in its hello: it pairs again, not let in unpaired (which it refuses).
    func testASenderThatForgotThisMacPairsAgain() throws {
        trust.gate.pair(fp: PairCheck.hex(me.fp), id: "mac-1", name: "Laptop", now: Gate.now())
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } }) { e in
            guard case ConnectError.pairingNeeded = e else { return XCTFail("\(e)") }
        }
        let code = try XCTUnwrap(prompt.code())
        try offMain { try runBlocking { try await self.connector.pair(self.rx.id, code: code) } }
        XCTAssertNotNil(Pins.fingerprint(rx.id, dir: connector.dir))
    }

    /// The person is not here (or the Mac shows no panel): nothing gets in.
    func testNobodyToShowTheCodeToRefuses() throws {
        prompt.nobody = true
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } }) { e in
            XCTAssertTrue(e.localizedDescription.contains("busy") || e.localizedDescription.contains("already asking"),
                          e.localizedDescription)
        }
    }

    /// Waits up to five seconds for `cond`.
    func eventually(_ cond: () -> Bool) -> Bool {
        let until = Date().addingTimeInterval(5)
        while Date() < until {
            if cond() { return true }
            usleep(20_000)
        }
        return cond()
    }

    /// The code is up and the person on the sender gives up (closes the code window there): the code here goes at
    /// once, not when it times out two minutes later.
    func testTheCodeGoesWhenTheSenderGivesUp() throws {
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } })
        XCTAssertNotNil(prompt.code())
        XCTAssertEqual(prompt.takenDown, 0)
        try offMain { try runBlocking { await self.connector.cancelPairing(self.rx.id) } }
        XCTAssertTrue(eventually { self.prompt.takenDown == 1 }, "the code is taken down here")
        XCTAssertEqual(waitFor("failed"), "failed")
        XCTAssertTrue(rx.paired.isEmpty)
        // And the next try asks again at once, not told to wait for a question that is over.
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } }) { e in
            guard case ConnectError.pairingNeeded = e else { return XCTFail("\(e)") }
        }
        XCTAssertEqual(prompt.questions.count, 2)
    }

    /// The same sender asks again while its code is up (its app restarted and forgot it was pairing): its earlier
    /// question goes and the new one is asked, one question up at a time, and the new code pairs.
    func testTheSameSenderAskingAgainReplacesItsQuestion() throws {
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } })
        let first = try XCTUnwrap(prompt.code())
        // Another connector with the same key: what the restarted app is.
        let again = Connector(dir: connector.dir, certificate: { self.me })
        XCTAssertThrowsError(try offMain { try runBlocking { try await again.open(self.target, hello: self.hello) } }) { e in
            guard case ConnectError.pairingNeeded = e else { return XCTFail("not asked again: \(e)") }
        }
        XCTAssertTrue(eventually { self.prompt.questions.count == 2 })
        XCTAssertGreaterThanOrEqual(prompt.takenDown, 1, "the first code was taken down")
        let second = try XCTUnwrap(prompt.code())
        XCTAssertEqual(try offMain { try runBlocking { try await again.pair(self.rx.id, code: second) } }, "Test Mac")
        XCTAssertEqual(rx.paired.map(\.fp), [PairCheck.hex(me.fp)])
        _ = first
    }

    /// Another sender, while a code is up for the first, is still told to wait: it does not take the question over.
    func testAnotherSenderDoesNotReplaceTheQuestionUp() throws {
        XCTAssertThrowsError(try offMain { try runBlocking { try await self.connector.open(self.target, hello: self.hello) } })
        XCTAssertNotNil(prompt.code())
        let otherDir = try tempDir()
        let other = try SenderCertificate.load(dir: otherDir)
        let stranger = Connector(dir: otherDir, certificate: { other })
        let theirs = HelloPayload(app: "test", id: "mac-2", name: "Other", v: 0, want: ["mirror"])
        XCTAssertThrowsError(try offMain { try runBlocking { try await stranger.open(self.target, hello: theirs) } }) { e in
            if case ConnectError.pairingNeeded = e { XCTFail("asked about while another question is up") }
        }
        XCTAssertEqual(prompt.questions.count, 1)
        XCTAssertEqual(prompt.takenDown, 0)
    }

    // MARK: - sealed media

    /// Paired, the Mac's sender mirrors to the Mac's receiver over TLS: the key comes in `ready`, the sender seals
    /// every frame and the receiver opens them; a frame that did not open would never reach the picture.
    func testAPairedSendersMirrorIsSealedAndShown() throws {
        trust.gate.pair(fp: PairCheck.hex(me.fp), id: "mac-1", name: "Laptop", now: Gate.now())
        try Pins.pin(rx.id, fp: try XCTUnwrap(rx.fingerprint), name: "Test Mac", dir: connector.dir)
        let saved = Connector.shared
        Connector.shared = connector
        defer { Connector.shared = saved }

        var o = MirrorOptions()
        o.synthetic = true
        o.audio = false
        o.fps = 30
        o.width = 1280
        o.height = 720
        o.explicitSize = true
        let engine = Engine(options: o)
        let started = expectation(description: "the engine starts")
        let failure = Slot<Error?>(nil)
        DispatchQueue.global().async {
            do { try runBlocking { try await engine.start(receiver: self.target) } } catch { failure.value = error }
            started.fulfill()
        }
        defer { try? runBlocking { await engine.stop(reason: "test") } }
        wait(for: [started], timeout: 15)
        XCTAssertNil(failure.value)
        let until = Date().addingTimeInterval(10)
        while sink.count < 10, Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertGreaterThanOrEqual(sink.count, 10, "sealed frames open and reach the picture")
    }

    /// The same over IPv6 (PROTOCOL.md 2): a receiver found at `::1`, or at a link-local address with its zone (what
    /// mDNS gives over AWDL, `fe80::…%awdl0`; loopback's own is `fe80::1%lo0`): TLS, the plain port, and the sealed
    /// media to the same address all go over IPv6, and the receiver takes the media from there.
    func testAPairedSendersMirrorGoesOverIPv6() throws {
        trust.gate.pair(fp: PairCheck.hex(me.fp), id: "mac-1", name: "Laptop", now: Gate.now())
        try Pins.pin(rx.id, fp: try XCTUnwrap(rx.fingerprint), name: "Test Mac", dir: connector.dir)
        let saved = Connector.shared
        Connector.shared = connector
        defer { Connector.shared = saved }
        for host in ["::1", "fe80::1%lo0"] {
            let plain = try XCTUnwrap(SyncChannel.open(ip: host, port: rx.port, interfaceIndex: if_nametoindex("lo0")), host)
            plain.send(["t": "hello", "v": 0, "id": "probe", "name": "Probe", "probe": true])
            XCTAssertEqual(offMain { plain.waitForAny(["welcome"], timeout: 5) }?["id"] as? String, rx.id, host)
            plain.closeChannel("test")

            var at = target
            at.address = host
            at.interfaceIndex = if_nametoindex("lo0")
            let r = at
            var o = MirrorOptions()
            o.synthetic = true
            o.audio = false
            o.fps = 30
            o.width = 640
            o.height = 360
            o.explicitSize = true
            let engine = Engine(options: o)
            let before = sink.count
            let started = expectation(description: "the engine starts over \(host)")
            let failure = Slot<Error?>(nil)
            DispatchQueue.global().async {
                do { try runBlocking { try await engine.start(receiver: r) } } catch { failure.value = error }
                started.fulfill()
            }
            wait(for: [started], timeout: 15)
            XCTAssertNil(failure.value, host)
            let until = Date().addingTimeInterval(10)
            while sink.count < before + 10, Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            try? runBlocking { await engine.stop(reason: "test") }
            XCTAssertGreaterThanOrEqual(sink.count, before + 10, "sealed frames over \(host) reach the picture")
        }
    }

    /// PROTOCOL.md 4 over IPv6: media from the control connection's IPv6 address only.
    func testMediaFromAnotherIPv6AddressIsDropped() throws {
        let (udp, port) = try XCTUnwrap(dualStackSocket(type: SOCK_DGRAM, port: 0))
        defer { close(udp) }
        var timeout = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(udp, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let here = try XCTUnwrap(HostAddress("::1"))
        let out = socket(AF_INET6, SOCK_DGRAM, 0)
        defer { close(out) }
        func send() {
            let d: [UInt8] = Array(repeating: 1, count: 40)
            _ = here.withSockaddr(port: port) { sendto(out, d, d.count, 0, $0, $1) }
        }
        var buffer = [UInt8](repeating: 0, count: 2048)
        send()
        XCTAssertEqual(MediaSource.receive(udp, &buffer, from: HostAddress("2001:db8::7")), -1, "not the sender's: dropped")
        send()
        XCTAssertEqual(MediaSource.receive(udp, &buffer, from: here), 40)
        send()
        XCTAssertEqual(MediaSource.receive(udp, &buffer, from: HostAddress("127.0.0.1")), -1, "another family: dropped")
    }

    func testASealedFrameOpensAndAForgedOneDoesNot() throws {
        let key = try XCTUnwrap(MediaSeal.newKey())
        let seal = try XCTUnwrap(MediaSeal(key: key))
        var h = [UInt8](repeating: 0, count: Proto.headerSize)
        h[0] = MediaKind.video.rawValue
        h[8..<12] = [0, 0, 0, 7]
        let frame = [UInt8](repeating: 0xab, count: 3000)
        let sealed = seal.seal(header: h, frame: frame)
        var second = h
        second[3] = 2  // another shard of the same frame: the same seal
        XCTAssertEqual(seal.open(header: second, sealed: sealed), frame)
        var forged = sealed
        forged[10] ^= 1
        XCTAssertNil(seal.open(header: h, sealed: forged))
        var other = h
        other[11] = 8  // another frame's number
        XCTAssertNil(seal.open(header: other, sealed: sealed))
        XCTAssertNil(MediaSeal(key: [UInt8](repeating: 1, count: 16))!.open(header: h, sealed: sealed))
        let ready = MediaSeal.ready(key: key)
        guard case let .ready(typed) = message(ready.merging(["t": "ready"]) { $1 }) else { return XCTFail("not ready") }
        XCTAssertEqual(try MediaSeal.key(ready: typed), key, "what the sender reads from ready")
    }

    // MARK: - older senders, on the plain port

    /// A sender that cannot pair is welcomed, but nothing else is let through until the person allows it here.
    func testAPlainSenderIsAllowedHereFirst() throws {
        prompt.allow = nil
        let plain = try XCTUnwrap(SyncChannel.open(ip: "127.0.0.1", port: rx.port, interfaceIndex: 0))
        defer { plain.closeChannel("test") }
        plain.send(helloFields)
        XCTAssertEqual(offMain { plain.waitForAny(["welcome"], timeout: 5) }?["v"] as? Int, 0)
        plain.send(["t": "start", "mode": "mirror", "video": ["codec": "video/avc"]])
        let e = try XCTUnwrap(offMain { plain.waitForAny(["error", "ready"], timeout: 5) })
        XCTAssertEqual(e["code"] as? String, "not_allowed")
        XCTAssertEqual(prompt.questions,
                       [.allow(sender: "Laptop", why: .withoutEncryption)])
        prompt.press(.allow)
        usleep(200_000)
        plain.send(["t": "start", "mode": "mirror", "video": ["codec": "video/avc", "width": 640, "height": 360]])
        let ready = try XCTUnwrap(offMain { plain.waitForAny(["error", "ready"], timeout: 5) })
        XCTAssertEqual(ready["t"] as? String, "ready")
        XCTAssertNil(ready["key"], "nothing to seal with on the plain port")
    }

    /// Without a certificate (it could not be made) there is no TLS port, but the plain port still asks.
    func testWithoutACertificateThePlainPortStillAsks() throws {
        prompt.allow = nil
        let r = LuchReceive.Receiver(name: "No Cert Mac", sink: FrameCounter(), port: 0, announce: false,
                                     id: UUID().uuidString, trust: .askOnly(prompt))
        try r.start()
        defer { r.stop() }
        XCTAssertEqual(r.tlsPort, 0)
        let plain = try XCTUnwrap(SyncChannel.open(ip: "127.0.0.1", port: r.port, interfaceIndex: 0))
        defer { plain.closeChannel("test") }
        plain.send(helloFields)
        let w = try XCTUnwrap(offMain { plain.waitForAny(["welcome"], timeout: 5) })
        XCTAssertNil(w["tls_port"], "no TLS port promised")
        plain.send(["t": "start", "mode": "mirror", "video": ["codec": "video/avc"]])
        XCTAssertEqual(offMain { plain.waitForAny(["error", "ready"], timeout: 5) }?["code"] as? String, "not_allowed")
        XCTAssertEqual(prompt.questions, [.allow(sender: "Laptop", why: .withoutEncryption)])
    }

    func testAPlainSenderDeniedHereIsClosed() throws {
        prompt.allow = .deny
        let plain = try XCTUnwrap(SyncChannel.open(ip: "127.0.0.1", port: rx.port, interfaceIndex: 0))
        defer { plain.closeChannel("test") }
        plain.send(helloFields)
        XCTAssertNotNil(offMain { plain.waitForAny(["welcome"], timeout: 5) })
        let e = try XCTUnwrap(offMain { plain.waitForAny(["error"], timeout: 5) })
        XCTAssertEqual(e["detail"] as? String, "refused on this Mac")
        let until = Date().addingTimeInterval(3)
        while !plain.isClosed, Date() < until { usleep(20_000) }
        XCTAssertTrue(plain.isClosed)
    }

    // MARK: - who may take the screen, what is not known, where media may come from

    /// A receiver that lets plain senders in, for the tests of what comes after the way in.
    private func openReceiver() throws -> LuchReceive.Receiver {
        var t = trust!
        t.allowPlain = true
        let r = LuchReceive.Receiver(name: "Open Mac", sink: FrameCounter(), port: 0, announce: false,
                                     id: UUID().uuidString, trust: t)
        try r.start()
        return r
    }

    private func sender(_ r: LuchReceive.Receiver, id: String, name: String) throws -> SyncChannel {
        let c = try XCTUnwrap(SyncChannel.open(ip: "127.0.0.1", port: r.port, interfaceIndex: 0))
        c.send(["t": "hello", "v": 0, "id": id, "name": name, "app": "test"])
        XCTAssertNotNil(offMain { c.waitForAny(["welcome"], timeout: 5) })
        return c
    }

    private let start: [String: Any] = ["t": "start", "mode": "mirror",
                                        "video": ["codec": "video/avc", "width": 640, "height": 360]]

    /// PROTOCOL.md 4: another computer asks the person first; Deny keeps what is shown; Allow ends it with `replaced`
    /// to its sender; the same computer on another connection takes the screen without a question.
    func testAnotherComputerAsksBeforeTakingTheScreen() throws {
        let r = try openReceiver()
        defer { r.stop() }
        let a = try sender(r, id: "computer-a", name: "Laptop A")
        defer { a.closeChannel("test") }
        a.send(start)
        XCTAssertEqual(offMain { a.waitForAny(["ready", "error"], timeout: 5) }?["t"] as? String, "ready")

        prompt.allow = .deny
        let b = try sender(r, id: "computer-b", name: "Laptop B")
        defer { b.closeChannel("test") }
        b.send(start)
        let refused = try XCTUnwrap(offMain { b.waitForAny(["ready", "error"], timeout: 5) })
        XCTAssertEqual(refused["code"] as? String, "busy")
        XCTAssertEqual(prompt.questions.last, .allow(sender: "Laptop B", why: .instead(of: "Laptop A")))
        XCTAssertNil(offMain { a.waitForAny(["stop"], timeout: 0.5) }, "Deny: what is shown goes on")

        prompt.allow = .allow
        b.send(start)
        XCTAssertEqual(offMain { b.waitForAny(["ready", "error"], timeout: 5) }?["t"] as? String, "ready")
        let stop = try XCTUnwrap(offMain { a.waitForAny(["stop"], timeout: 5) })
        XCTAssertEqual(stop["reason"] as? String, "replaced")
        XCTAssertEqual(stop["by"] as? String, "receiver")

        let asked = prompt.questions.count
        let b2 = try sender(r, id: "computer-b", name: "Laptop B")
        defer { b2.closeChannel("test") }
        b2.send(start)
        XCTAssertEqual(offMain { b2.waitForAny(["ready", "error"], timeout: 5) }?["t"] as? String, "ready")
        XCTAssertEqual(prompt.questions.count, asked, "its own show: nothing asked")
        XCTAssertEqual(offMain { b.waitForAny(["stop"], timeout: 5) }?["reason"] as? String, "replaced")
    }

    /// PROTOCOL.md 4n: the sender whose screen the person here asked for takes it from another without a question.
    func testTheScreenAskedForComesWithoutAQuestion() throws {
        let r = try openReceiver()
        defer { r.stop() }
        XCTAssertNotNil(r.identity)
        let a = try sender(r, id: "computer-a", name: "Laptop A")
        defer { a.closeChannel("test") }
        a.send(start)
        XCTAssertEqual(offMain { a.waitForAny(["ready", "error"], timeout: 5) }?["t"] as? String, "ready")

        trust.gate.pair(fp: PairCheck.hex(me.fp), id: "mac-1", name: "Laptop", now: Gate.now())
        r.accepting = false
        let refused = try SyncChannel.openTLS(port: r.tlsPort, me: me, pinned: try XCTUnwrap(r.fingerprint))
        refused.send(helloFields)
        XCTAssertEqual(offMain { refused.waitForAny(["welcome"], timeout: 5) }?["modes"] as? [String], [])
        refused.closeChannel("test")
        r.asked = me.fp
        XCTAssertFalse(r.shows(me.fp))
        let b = try SyncChannel.openTLS(port: r.tlsPort, me: me, pinned: try XCTUnwrap(r.fingerprint))
        defer { b.closeChannel("test") }
        b.send(helloFields)
        XCTAssertNotEqual(offMain { b.waitForAny(["welcome"], timeout: 5) }?["modes"] as? [String], [])
        XCTAssertFalse(r.accepting)
        b.send(start)
        XCTAssertEqual(offMain { b.waitForAny(["ready", "error"], timeout: 5) }?["t"] as? String, "ready")
        XCTAssertEqual(offMain { a.waitForAny(["stop"], timeout: 5) }?["reason"] as? String, "replaced")
        XCTAssertEqual(prompt.questions, [])
        XCTAssertTrue(r.shows(me.fp))
    }

    /// PROTOCOL.md 3: an unknown `t` is answered with an error naming it; what a sender says in passing is not.
    func testAnUnknownMessageIsAnsweredWithAnError() throws {
        let r = try openReceiver()
        defer { r.stop() }
        let c = try sender(r, id: "computer-a", name: "Laptop")
        defer { c.closeChannel("test") }
        c.send(["t": "sender_stats", "fps": 60])
        c.send(["t": "photo", "url": "http://x"])
        let e = try XCTUnwrap(offMain { c.waitForAny(["error"], timeout: 5) })
        XCTAssertEqual(e["code"] as? String, "unknown")
        XCTAssertEqual(e["for"] as? String, "photo", "nothing said about sender_stats first")
    }

    /// PROTOCOL.md 4, "When sound comes and no picture": the sender's stats and no video datagram for 5 s are said,
    /// with the reason (here its fps 0), once; the first video datagram takes the words down; a new start clears them.
    func testSoundAndNoPictureIsSaidThenGoesWhenThePictureComes() throws {
        let r = try openReceiver()
        defer { r.stop() }
        let said = Slot<[String]>([])
        r.onNoPicture = { why, sender in said.value.append(why.map { "\($0.wire) \(sender)" } ?? "-") }
        let c = try sender(r, id: "computer-a", name: "Laptop")
        defer { c.closeChannel("test") }
        c.send(start)
        let ready = try XCTUnwrap(offMain { c.waitForAny(["ready", "error"], timeout: 5) })
        let videoPort = try XCTUnwrap((ready["video_port"] as? NSNumber)?.uint16Value)
        XCTAssertEqual(said.value, ["-"], "the start takes down an earlier session's words")
        let began = Date()
        while Date().timeIntervalSince(began) < 6.5, !said.value.contains("not_made Laptop") {
            c.send(["t": "sender_stats", "fps": 0, "mbps": 0])
            _ = offMain { c.waitForAny(["never"], timeout: 0.5) }
        }
        XCTAssertEqual(said.value, ["-", "not_made Laptop"], "said once, after 5 s")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), 4.5)

        let udp = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(udp) }
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_addr.s_addr = inet_addr("127.0.0.1")
        to.sin_port = videoPort.bigEndian
        let d = [UInt8](repeating: 0, count: 40)
        withUnsafePointer(to: &to) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = sendto(udp, d, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let came = Date()
        while Date().timeIntervalSince(came) < 2.5, said.value.last != "-" {
            c.send(["t": "sender_stats", "fps": 0])
            _ = offMain { c.waitForAny(["never"], timeout: 0.3) }
        }
        XCTAssertEqual(said.value, ["-", "not_made Laptop", "-"], "the picture came: the words go")

        // Review: no picture for 10 s with the sender's stats still coming keeps the session (it ended at 10 s).
        let ended = Slot(false)
        r.onSession = { if $0 == nil { ended.value = true } }
        while Date().timeIntervalSince(began) < 12 {
            c.send(["t": "sender_stats", "fps": 0])
            _ = offMain { c.waitForAny(["never"], timeout: 0.5) }
        }
        XCTAssertFalse(ended.value, "the sender is there: its missing picture is said, the session goes on")
    }

    /// PROTOCOL.md 4: media is taken only from the address of the control connection.
    func testMediaFromAnotherAddressIsDropped() throws {
        let udp = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(udp) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = Darwin.bind(udp, $0, len)
                _ = getsockname(udp, $0, &len)
            }
        }
        var timeout = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(udp, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let out = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(out) }
        func send() {
            let d: [UInt8] = Array(repeating: 1, count: 40)
            withUnsafePointer(to: &a) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = sendto(out, d, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        var buffer = [UInt8](repeating: 0, count: 2048)
        send()
        XCTAssertEqual(MediaSource.receive(udp, &buffer, from: HostAddress("192.0.2.7")), -1,
                       "from 127.0.0.1, not the sender's address: dropped")
        send()
        XCTAssertEqual(MediaSource.receive(udp, &buffer, from: HostAddress("127.0.0.1")), 40)
    }

    /// Sound in shards, sealed, comes out as one frame; a forged one never does.
    func testSealedSoundIsJoinedAndOpened() throws {
        let key = try XCTUnwrap(MediaSeal.newKey())
        let seal = try XCTUnwrap(MediaSeal(key: key))
        let frame = (0..<2000).map { UInt8($0 % 251) }
        var h = [UInt8](repeating: 0, count: Proto.headerSize)
        h[0] = MediaKind.audio.rawValue
        h[5] = 2  // two shards: the header the seal binds says so
        h[8..<12] = [0, 0, 1, 2]
        let length = UInt32(frame.count + MediaSeal.tag)
        h[16..<20] = [UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)]
        let sealed = seal.seal(header: h, frame: frame)
        let cut = [Array(sealed[0..<Proto.shardSize]), Array(sealed[Proto.shardSize...])]
        func datagrams(_ body: [[UInt8]]) -> [[UInt8]] {
            body.enumerated().map { i, part in
                var d = h
                d[3] = UInt8(i)
                return d + part
            }
        }
        let input = AudioInput(fd: -1, seal: seal)
        let parts = datagrams(cut)
        XCTAssertNil(input.take(parts[1], count: parts[1].count), "the second shard first: not whole yet")
        let whole = try XCTUnwrap(input.take(parts[0], count: parts[0].count))
        XCTAssertEqual(whole.bytes, frame)
        XCTAssertEqual(whole.seq, 0x0102)
        var forged = parts[0]
        forged[Proto.headerSize] ^= 1
        XCTAssertNil(input.take(forged, count: forged.count))
        XCTAssertNil(input.take(parts[1], count: parts[1].count), "a forged frame does not open")
    }

    // MARK: - the gate (as luch-recv's gate.rs tests it)

    func testAPairedSenderIsInAndAnUnknownOneIsAskedOneAtATime() {
        let g = Gate(file: nil)
        XCTAssertEqual(g.check(fp: "aa", address: "10.0.0.2", now: 0), .prompt)
        XCTAssertEqual(g.check(fp: "bb", address: "10.0.0.3", now: 1), .busy)
        XCTAssertEqual(g.retryMs(fp: "bb", address: "10.0.0.3", now: 1), Gate.busyRetryMs)
        g.pair(fp: "aa", id: "laptop", name: "Linux Laptop", now: 2)
        g.promptEnded()
        XCTAssertEqual(g.check(fp: "aa", address: "10.0.0.2", now: 3), .paired)
        XCTAssertEqual(g.check(fp: "aa", address: "10.0.0.2", now: 3, repair: true), .prompt, "pairs again if asked")
        g.promptEnded()
        XCTAssertEqual(g.check(fp: "bb", address: "10.0.0.3", now: 4), .prompt)
    }

    func testThreeRefusalsBanTheKeyAndTheAddressForAnHour() {
        let g = Gate(file: nil)
        for t in UInt64(0)..<3 {
            XCTAssertEqual(g.check(fp: "aa", address: "10.0.0.2", now: t), .prompt)
            g.strike(fp: "aa", address: "10.0.0.2", now: t)
            g.promptEnded()
        }
        XCTAssertEqual(g.check(fp: "aa", address: "10.0.0.9", now: 10), .banned)
        XCTAssertEqual(g.check(fp: "new key", address: "10.0.0.2", now: 10), .banned)
        XCTAssertEqual(g.check(fp: nil, address: "10.0.0.2", now: 10), .banned, "a plain sender too")
        XCTAssertGreaterThan(g.retryMs(fp: "aa", address: "10.0.0.2", now: 10), Gate.banMs - 100)
        XCTAssertEqual(g.check(fp: "aa", address: "10.0.0.2", now: 2 + Gate.banMs), .prompt)
    }

    func testAtMostFiveQuestionsInTenMinutes() {
        let g = Gate(file: nil)
        for i in 0..<UInt64(Gate.prompts) {
            XCTAssertEqual(g.check(fp: "k\(i)", address: "10.0.0.\(i)", now: i), .prompt)
            g.promptEnded()
        }
        XCTAssertEqual(g.check(fp: "k9", address: "10.0.0.9", now: 100), .busy)
        XCTAssertEqual(g.retryMs(fp: "k9", address: "10.0.0.9", now: 100), Gate.promptWindowMs - 100)
        XCTAssertEqual(g.check(fp: "k9", address: "10.0.0.9", now: Gate.promptWindowMs), .prompt)
    }

    func testPinsAreKeptOnDiskOneKeyPerSenderAtMostTwenty() throws {
        let file = try tempDir().appendingPathComponent("receiver-paired.json")
        let fp = { (s: String) in String(repeating: s, count: 64).prefix(64).description }
        let g = Gate(file: file)
        g.pair(fp: fp("a"), id: "laptop", name: "Linux Laptop", now: 1)
        g.pair(fp: fp("b"), id: "laptop", name: "Linux Laptop", now: 2)
        for i in 0..<Gate.maxPaired {
            g.pair(fp: fp(String(format: "%02d", i)), id: "id\(i)", name: "x", now: 10 + UInt64(i))
        }
        let again = Gate(file: file)
        XCTAssertFalse(again.isPaired(fp("a")), "the same sender's new key replaced it")
        XCTAssertFalse(again.isPaired(fp("b")), "the least recently used went past 20")
        XCTAssertTrue(again.isPaired(fp("00")) && again.isPaired(fp("19")))
        XCTAssertEqual(again.paired.count, Gate.maxPaired)
        XCTAssertEqual(again.paired.first?.fp, fp("19"))
        XCTAssertEqual(again.forget("id3"), 1)
        XCTAssertEqual(again.forget(nil), Gate.maxPaired - 1)
        XCTAssertTrue(Gate(file: file).paired.isEmpty)
    }

    func testTheCodeIsSixDigits() {
        var seen = Set<UInt8>()
        for _ in 0..<200 {
            let c = PairCheck.newCode()!
            XCTAssertEqual(c.count, 6)
            XCTAssertTrue(c.allSatisfy { (0x30...0x39).contains($0) })
            seen.formUnion(c)
        }
        XCTAssertEqual(seen.count, 10)
    }
}

/// Runs `work` on another thread while this one's run loop turns: the receiver reads the screen on the main thread
/// for its welcome, as the app does.
func offMain<T>(_ work: @escaping () throws -> T) throws -> T {
    let done = Slot<Result<T, Error>?>(nil)
    DispatchQueue.global().async { done.value = Result { try work() } }
    while done.value == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    return try done.value!.get()
}

func offMain<T>(_ work: @escaping () -> T) -> T {
    try! offMain { () throws -> T in work() }
}

final class Slot<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}
