// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import XCTest
@testable import LuchNet
@testable import LuchProto
@testable import LuchScreenSend

/// The iPhone's and iPad's screen on a TV (the broadcast extension's ScreenSender), against receivers made of Swift:
/// an older one on the plain port that asks about every connection on the TV (Allow, PROTOCOL.md 3a), and
/// FakeTLSReceiver for pairing and sealed media.
final class ScreenSendTests: XCTestCase {
    var dir: URL!
    var connector: Connector!
    var me: SenderCertificate!

    override func setUpWithError() throws {
        dir = try tempDir()
        let mine = try SenderCertificate.load(dir: dir)
        me = mine
        connector = Connector(dir: dir, certificate: { mine })
    }

    var fast: ScreenSender.Timing {
        var t = ScreenSender.Timing()
        t.allowRetry = 0.1
        t.allowFor = 5
        t.pairFor = 10
        return t
    }

    func receiver(port: UInt16 = 1, tls: UInt16 = 0) -> Receiver {
        Receiver(id: "tv-1", name: "Living room TV", model: "Acme Box", address: "127.0.0.1", interfaceName: "lo0",
                 interfaceIndex: 0, port: port, service: "tv", tlsPort: tls)
    }

    func sender(_ r: Receiver, timing: ScreenSender.Timing? = nil) -> (ScreenSender, StateLog) {
        let setup = ScreenSendSetup(receiver: r, id: "phone-1", name: "iPhone", app: "luch-ios/test",
                                    width: 1280, height: 720, fps: 30)
        let s = ScreenSender(setup, connector: connector, timing: timing ?? fast) { welcome in
            (welcome["decoders"] as? [String] ?? []).contains("video/hevc") ? "video/hevc" : "video/avc"
        }
        let states = StateLog()
        s.onState = { states.add($0) }
        return (s, states)
    }

    // MARK: - Allow on the TV (the plain port)

    /// The TV answers not_allowed until its person presses Allow, and says nothing when they do: the start goes again
    /// until the TV takes it, and the picture flows then.
    func testStartIsResentAfterNotAllowedThenAllowed() throws {
        let tv = PlainTV()
        tv.refuseStarts = 3
        let (s, states) = sender(receiver(port: tv.port))
        s.start()
        let last = states.wait { if case .streaming = $0 { return true } else { return false } }
        XCTAssertEqual(last, .streaming(codec: "video/avc", sealed: false))
        XCTAssertTrue(states.all.contains(.waitingForAllow), "the person is told to press Allow: \(states.all)")
        XCTAssertEqual(tv.heard.filter { $0["t"] as? String == "start" }.count, 4, "\(tv.heard)")
        let hello = tv.heard.first
        XCTAssertEqual(hello?["t"] as? String, "hello")
        XCTAssertEqual(hello?["want"] as? [String], ["mirror"])
        let start = tv.heard.last { $0["t"] as? String == "start" }
        XCTAssertEqual(start?["mode"] as? String, "mirror")
        XCTAssertEqual((start?["video"] as? [String: Any])?["codec"] as? String, "video/avc")
        XCTAssertEqual((start?["video"] as? [String: Any])?["width"] as? Int, 1280)
        XCTAssertEqual((start?["audio"] as? [String: Any])?["codec"] as? String, "audio/pcm", "the TV plays PCM")

        // The picture reaches the TV's media port, plain: an older receiver has no key.
        s.sendVideo([0, 0, 0, 1, 0x65, 1, 2, 3], ptsUS: 1000, keyframe: true)
        let got = tv.media.receive()
        XCTAssertEqual(got.map { Array($0.dropFirst(Proto.headerSize)) }, [0, 0, 0, 1, 0x65, 1, 2, 3])
        XCTAssertEqual(got?.first, MediaKind.video.rawValue)
        try runBlocking { await s.stop() }
        XCTAssertEqual(states.all.last, .ended(nil), "stopped here: no error to show")
    }

    /// Deny on the TV: the broadcast ends, and says so.
    func testDenyOnTheTVEndsTheBroadcastWithWords() throws {
        let tv = PlainTV()
        tv.refuseStarts = 1
        tv.denyAfterRefusals = true
        let (s, states) = sender(receiver(port: tv.port))
        s.start()
        guard case let .ended(words?) = states.wait({ if case .ended = $0 { return true } else { return false } }) else {
            return XCTFail("not ended with words: \(states.all)")
        }
        XCTAssertTrue(words.contains("Living room TV"), words)
        XCTAssertTrue(words.contains(ScreenSender.tr("отказ", uk: "відмов")), words)
    }

    /// Nobody answers on the TV: the broadcast does not wait forever.
    func testNobodyPressingAllowEndsTheBroadcast() throws {
        let tv = PlainTV()
        tv.refuseStarts = .max
        var t = fast
        t.allowFor = 0.6
        let (s, states) = sender(receiver(port: tv.port), timing: t)
        s.start()
        guard case let .ended(words?) = states.wait({ if case .ended = $0 { return true } else { return false } }) else {
            return XCTFail("not ended with words: \(states.all)")
        }
        XCTAssertTrue(words.contains(ScreenSender.tr("Разрешить", uk: "Дозволити")), words)
    }

    /// Any other error to the start ends the broadcast with the TV's own words, not in silence.
    func testAnErrorEndsTheBroadcastWithWords() throws {
        let tv = PlainTV()
        tv.startAnswer = ["t": "error", "code": "busy", "for": "start", "detail": "another phone is mirroring"]
        let (s, states) = sender(receiver(port: tv.port))
        s.start()
        guard case let .ended(words?) = states.wait({ if case .ended = $0 { return true } else { return false } }) else {
            return XCTFail("not ended with words: \(states.all)")
        }
        XCTAssertTrue(words.contains("Living room TV"), words)
        XCTAssertTrue(words.contains("another phone is mirroring"), words)
    }

    /// Stop on the TV (Back) while the picture plays: the broadcast ends and the phone says why.
    func testStopOnTheTVEndsTheBroadcast() throws {
        let tv = PlainTV()
        tv.afterReady = [["t": "keyframe"], ["t": "stop"]]
        let (s, states) = sender(receiver(port: tv.port))
        s.start()
        guard case let .ended(words?) = states.wait({ if case .ended = $0 { return true } else { return false } }) else {
            return XCTFail("not ended with words: \(states.all)")
        }
        XCTAssertTrue(words.contains(ScreenSender.tr("остановили", uk: "зупинили")), words)
        XCTAssertTrue(s.takeKeyframeRequest(), "the TV's keyframe request is kept for the encoder")
        XCTAssertFalse(s.takeKeyframeRequest(), "once")
    }

    /// No receiver at the address: the broadcast ends with words.
    func testNoReceiverEndsWithWords() throws {
        let tv = PlainTV()
        let port = tv.port
        tv.close()
        let (s, states) = sender(receiver(port: port))
        s.start()
        guard case let .ended(words?) = states.wait({ if case .ended = $0 { return true } else { return false } }) else {
            return XCTFail("not ended with words: \(states.all)")
        }
        XCTAssertTrue(words.contains("Living room TV"), words)
    }

    // MARK: - TLS and pairing (protocol v1)

    /// A receiver this phone paired with: TLS, the v1 hello, and every frame sealed with the session's key.
    func testAPairedReceiverGetsTLSAndSealedMedia() throws {
        let tv = try FakeTLSReceiver(dir: try tempDir())
        let media = UDPSink()
        tv.mediaPort = media.port
        tv.trust(me.fp)
        try Pins.pin("tv-1", fp: tv.certificate.fp, name: "Living room TV", dir: dir)
        let (s, states) = sender(receiver(port: 1, tls: tv.port))
        s.start()
        let last = states.wait { if case .streaming = $0 { return true } else { return false } }
        XCTAssertEqual(last, .streaming(codec: "video/avc", sealed: true))
        let hello = tv.messages.first
        XCTAssertEqual(hello?["v"] as? Int, 1)
        XCTAssertNil(hello?["pair"], "pinned: no pairing asked for")
        XCTAssertNil((tv.messages.last { $0["t"] as? String == "start" })?["audio"], "the TV plays no PCM")

        let frame: [UInt8] = [0, 0, 0, 1, 0x65] + Array(repeating: 7, count: 3000)
        s.sendVideo(frame, ptsUS: 5000, keyframe: true)
        var shards: [[UInt8]] = []
        while shards.count < 3, let d = media.receive() { shards.append(d) }
        guard shards.count == 3 else { return XCTFail("3005 bytes and the tag are three shards, got \(shards.count)") }
        let header = Array(shards[0].prefix(Proto.headerSize))
        let sealed = shards.flatMap { $0.dropFirst(Proto.headerSize) }
        XCTAssertNotEqual(Array(sealed.prefix(frame.count)), frame, "not in the clear")
        let opened = MediaSeal(key: tv.mediaKey)?.open(header: header, sealed: sealed)
        XCTAssertEqual(opened, frame, "the receiver's key opens it")
        try runBlocking { await s.stop() }
    }

    /// A receiver never paired with: the code shown on the TV, typed in the app, pairs, and the broadcast goes on.
    func testTheCodeTypedInTheAppPairsAndTheBroadcastGoesOn() throws {
        let tv = try FakeTLSReceiver(dir: try tempDir())
        tv.askFirst = true
        let media = UDPSink()
        tv.mediaPort = media.port
        let (s, states) = sender(receiver(port: 1, tls: tv.port))
        s.start()
        XCTAssertEqual(states.wait { $0 == .pairing(step: "code") }, .pairing(step: "code"), "\(states.all)")
        XCTAssertTrue(states.all.contains(.pairing(step: "allow")), "Allow on the TV first: \(states.all)")
        XCTAssertNotNil(try runBlocking { await s.enterCode("12345") }, "a code of the wrong form is words, not a hang")
        XCTAssertNil(try runBlocking { await s.enterCode("123 456") })
        let last = states.wait { if case .streaming = $0 { return true } else { return false } }
        XCTAssertEqual(last, .streaming(codec: "video/avc", sealed: true))
        XCTAssertTrue(tv.isPaired(me.fp))
        XCTAssertEqual(Pins.fingerprint("tv-1", dir: dir), tv.certificate.fp)
        try runBlocking { await s.stop() }
    }

    /// A wrong code: the broadcast ends and says what to do.
    func testAWrongCodeEndsWithWords() throws {
        let tv = try FakeTLSReceiver(dir: try tempDir())
        let (s, states) = sender(receiver(port: 1, tls: tv.port))
        s.start()
        XCTAssertEqual(states.wait { $0 == .pairing(step: "code") }, .pairing(step: "code"), "\(states.all)")
        _ = try runBlocking { await s.enterCode("654321") }
        guard case let .ended(words?) = states.wait({ if case .ended = $0 { return true } else { return false } }) else {
            return XCTFail("not ended with words: \(states.all)")
        }
        XCTAssertTrue(words.contains("код"), words)  // the same word in both languages
    }

    /// Stopped while the TV waits for its code: the TV is told, nothing hangs.
    func testStoppingWhilePairingEndsQuietly() throws {
        let tv = try FakeTLSReceiver(dir: try tempDir())
        let (s, states) = sender(receiver(port: 1, tls: tv.port))
        s.start()
        XCTAssertEqual(states.wait { $0 == .pairing(step: "code") }, .pairing(step: "code"), "\(states.all)")
        try runBlocking { await s.stop() }
        XCTAssertEqual(states.wait { if case .ended = $0 { return true } else { return false } }, .ended(nil))
        XCTAssertEqual(connector.pairing("tv-1")["step"] as? String, "failed", "the pairing was given up")
    }

    /// The TV goes away while the picture plays: the broadcast ends and says the connection was lost.
    func testLosingTheTVEndsTheBroadcastWithWords() throws {
        let tv = PlainTV()
        tv.closeAfterReady = true
        let (s, states) = sender(receiver(port: tv.port))
        s.start()
        XCTAssertNotNil(states.wait { if case .streaming = $0 { return true } else { return false } })
        guard case let .ended(words?) = states.wait({ if case .ended = $0 { return true } else { return false } }) else {
            return XCTFail("not ended with words: \(states.all)")
        }
        XCTAssertTrue(words.contains("Living room TV"), words)
        XCTAssertTrue(words.contains(ScreenSender.tr("потеряна", uk: "втрачено"))
            || words.contains(ScreenSender.tr("закрыл", uk: "закрив")), words)
    }

    /// A receiver this phone paired with shows another certificate: refused, in the phone's words (the way out is in
    /// the app's settings, not `luchctl`).
    func testAPinMismatchIsRefusedInThePhonesWords() throws {
        let tv = try FakeTLSReceiver(dir: try tempDir())
        tv.trust(me.fp)
        try Pins.pin("tv-1", fp: Array(repeating: 7, count: 32), name: "Living room TV", dir: dir)
        let (s, states) = sender(receiver(port: 1, tls: tv.port))
        s.start()
        guard case let .ended(words?) = states.wait({ if case .ended = $0 { return true } else { return false } }) else {
            return XCTFail("not ended with words: \(states.all)")
        }
        XCTAssertFalse(states.all.contains { if case .streaming = $0 { return true } else { return false } })
        XCTAssertFalse(words.contains("luchctl"), words)
        XCTAssertTrue(["Забыть телевизоры", "Забути телевізори", "Forget TVs"].contains { words.contains($0) }, words)
        XCTAssertNil(tv.messages.first { $0["t"] as? String == "start" }, "nothing asked of the wrong TV")
    }

    /// A receiver once paired that now offers no TLS (another device at its name, its TLS port left out of the line)
    /// is not spoken to in the clear: not even a hello goes.
    func testAPairedReceiverIsNeverSpokenToInTheClear() throws {
        let tv = PlainTV()
        try Pins.pin("tv-1", fp: Array(repeating: 9, count: 32), name: "Living room TV", dir: dir)
        let (s, states) = sender(receiver(port: tv.port, tls: 0))
        s.start()
        guard case let .ended(words?) = states.wait({ if case .ended = $0 { return true } else { return false } }) else {
            return XCTFail("not ended with words: \(states.all)")
        }
        usleep(100_000)
        XCTAssertTrue(tv.heard.isEmpty, "plain words to a paired id: \(tv.heard)")
        XCTAssertFalse(words.contains("luchctl"), words)
        XCTAssertTrue(["шифрования", "шифрування", "encryption"].contains { words.contains($0) }, words)
    }

    /// All three languages say what to do on the phone, and none names the Mac's command line.
    func testRefusalWordsForPhones() {
        let buttons = ["ru": "Забыть телевизоры", "uk": "Забути телевізори", "en": "Forget TVs"]
        for (language, button) in buttons {
            for why in ["Living room TV: \(pinMismatch). If it was reset, `luchctl forget tv-1` and pair again",
                        "Living room TV was paired but now offers no encryption: refused. `luchctl forget tv-1`"] {
                let words = ScreenSender.words(refused: why, tv: "Living room TV", language: language)
                XCTAssertFalse(words.contains("luchctl"), words)
                for other in buttons.values {
                    XCTAssertEqual(words.contains(other), other == button, words)
                }
            }
        }
    }

    /// The app's and the extension's words: Ukrainian for a phone that has it before Russian, else Russian.
    func testUkrainianWhenItComesBeforeRussian() {
        XCTAssertTrue(ScreenSender.readsUkrainian(["uk-UA", "ru-UA"]))
        XCTAssertTrue(ScreenSender.readsUkrainian(["en-GB", "uk"]))
        XCTAssertFalse(ScreenSender.readsUkrainian(["ru-UA", "uk-UA"]))
        XCTAssertFalse(ScreenSender.readsUkrainian(["en-US"]))
        XCTAssertFalse(ScreenSender.readsUkrainian([]))
    }

    /// A refusal's words: Ukrainian or Russian wherever it stands among the languages, else English.
    func testTheRefusalsLanguageTreatsBothAlike() {
        XCTAssertEqual(ScreenSender.language(["en-GB", "uk-UA"]), "uk")
        XCTAssertEqual(ScreenSender.language(["en-GB", "ru-RU"]), "ru")
        XCTAssertEqual(ScreenSender.language(["ru-UA", "uk-UA"]), "ru")
        XCTAssertEqual(ScreenSender.language(["uk-UA", "ru-UA"]), "uk")
        XCTAssertEqual(ScreenSender.language(["en-US"]), "en")
        XCTAssertEqual(ScreenSender.language([]), "en")
    }

    /// Settings → Forget TVs reaches the extension's own pins: one, or all of them.
    func testForgetDropsTheExtensionsPins() throws {
        try Pins.pin("tv-1", fp: Array(repeating: 1, count: 32), name: "One", dir: dir)
        try Pins.pin("tv-2", fp: Array(repeating: 2, count: 32), name: "Two", dir: dir)
        try Pins.pin("tv-3", fp: Array(repeating: 3, count: 32), name: "Three", dir: dir)
        XCTAssertEqual(ScreenSender.forget("tv-2", connector: connector), 1)
        XCTAssertFalse(connector.isPaired("tv-2"))
        XCTAssertTrue(connector.isPaired("tv-1"))
        XCTAssertEqual(ScreenSender.forget("tv-2", connector: connector), 0, "not paired any more")
        XCTAssertEqual(ScreenSender.forget(nil, connector: connector), 2)
        XCTAssertTrue(connector.paired().isEmpty)
    }

    // MARK: - the line between the app and the extension

    func testTheAppAndTheExtensionUnderstandEachOther() throws {
        let target = BroadcastLink.Target(id: "tv-1", name: "Living room TV", host: "192.168.1.5", port: 7000,
                                          tlsPort: 7001, interfaceIndex: 12)
        let line = BroadcastLink.encode(.target(target))
        XCTAssertEqual(line.last, 0x0a)
        XCTAssertEqual(BroadcastLink.decode(line), .target(target))
        for m: BroadcastLink.Message in [.status("кодирую"), .pairing(step: "code", name: "TV", reason: nil),
                                         .pairing(step: "failed", name: "TV", reason: "wrong code"),
                                         .code("123456"), .cancelPairing, .ended("Трансляцию остановили"),
                                         .ended(nil), .forget("tv-1"), .forget(nil)] {
            XCTAssertEqual(BroadcastLink.decode(BroadcastLink.encode(m)), m)
        }
        XCTAssertNil(BroadcastLink.decode(Data("{}\n".utf8)))
        XCTAssertEqual(target.receiver.tlsPort, 7001)
        XCTAssertEqual(target.receiver.interfaceIndex, 12)
        XCTAssertEqual(target.receiver.address, "192.168.1.5")
    }
}

/// The states a sender went through, for the test thread to wait on.
final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [ScreenSendState] = []

    func add(_ s: ScreenSendState) {
        lock.lock()
        states.append(s)
        lock.unlock()
    }

    var all: [ScreenSendState] {
        lock.lock()
        defer { lock.unlock() }
        return states
    }

    /// The first state that passes, waiting up to 10 s; the last one seen when none did.
    func wait(_ pass: (ScreenSendState) -> Bool) -> ScreenSendState? {
        let until = Date().addingTimeInterval(10)
        while Date() < until {
            if let hit = all.first(where: pass) { return hit }
            usleep(20_000)
        }
        return all.last
    }
}

/// A UDP socket on loopback: where a receiver's media would arrive.
final class UDPSink {
    let fd: Int32
    let port: UInt16

    init() {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        self.fd = fd
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: a.sin_port)
    }

    deinit { Darwin.close(fd) }

    /// The next datagram, or nil after 3 s.
    func receive() -> [UInt8]? {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 3000) > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: 2048)
        let n = recv(fd, &buf, buf.count, 0)
        return n > 0 ? Array(buf[0..<n]) : nil
    }
}

/// An older receiver's plain port as luch-android's ControlServer answers it (PROTOCOL.md 3, 3a): the welcome at
/// once, then not_allowed for everything but hello, ping, pong, bye and error until the person allows the
/// connection on the TV, and nothing said when they do.
final class PlainTV: @unchecked Sendable {
    let port: UInt16
    let media = UDPSink()
    /// Starts answered not_allowed before the TV's person presses Allow.
    var refuseStarts = 0
    /// After those: Deny on the TV (not_allowed without `for`, then the connection is closed).
    var denyAfterRefusals = false
    /// The answer to a start in place of ready.
    var startAnswer: [String: Any]?
    /// Sent after ready.
    var afterReady: [[String: Any]] = []
    /// The TV goes away after ready (switched off, out of the network): the connection is closed with no word.
    var closeAfterReady = false
    /// The welcome's `hw.audio`.
    var hwAudio = ["audio/pcm"]

    private let fd: Int32
    private let lock = NSLock()
    private var messages: [[String: Any]] = []

    var heard: [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }

    init() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        listen(fd, 4)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: a.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                guard c >= 0 else { return }
                Thread.detachNewThread { self.serve(c) }
            }
        }
    }

    func close() { Darwin.close(fd) }

    private func serve(_ c: Int32) {
        let link = Lines(SocketLink(fd: c))
        var refused = 0
        while let m = link.next() {
            let t = m["t"] as? String ?? ""
            if t == "ping" {
                link.send(["t": "pong", "n": m["n"] ?? 0])
                continue
            }
            if t == "pong" { continue }
            lock.lock()
            messages.append(m)
            lock.unlock()
            switch t {
            case "hello":
                link.send(["t": "welcome", "v": 0, "id": "tv-1", "name": "Living room TV", "tls_port": 0,
                           "decoders": ["video/avc", "audio/pcm"], "hw": ["audio": hwAudio],
                           "modes": ["mirror"]])
            case "start":
                if refused < refuseStarts {
                    refused += 1
                    link.send(["t": "error", "code": "not_allowed", "for": "start",
                               "detail": "allow it on the TV first"])
                    if denyAfterRefusals {
                        usleep(150_000)
                        link.send(["t": "error", "code": "not_allowed", "detail": "refused on the TV"])
                        link.link.close()
                        return
                    }
                } else if let startAnswer {
                    link.send(startAnswer)
                } else {
                    link.send(["t": "ready", "video_port": Int(media.port), "audio_port": Int(media.port)])
                    afterReady.forEach { usleep(50_000); link.send($0) }
                    if closeAfterReady {
                        usleep(100_000)
                        link.link.close()
                        return
                    }
                }
            case "bye":
                link.link.close()
                return
            default:
                break
            }
        }
    }
}
