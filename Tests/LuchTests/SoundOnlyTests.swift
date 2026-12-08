// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import os
import XCTest
@testable import LuchEngine
@testable import LuchNet
@testable import LuchProto

/// A receiver on loopback that speaks the control protocol and records what arrives (PROTOCOL.md 4d).
private final class FakeReceiver {
    let port: UInt16
    let audioPort: UInt16
    private let listener: Int32
    private let udp: Int32
    var start: [String: Any]?
    private let started = DispatchSemaphore(value: 0)
    /// The control connection, once the sender is in.
    private var connection: Int32 = -1

    /// `extra`: more fields of the welcome; `pushes`: lines the receiver says by itself once the session runs.
    init(modes: [String], audio: [String] = ["audio/opus"], extra: [String: Any] = [:], pushes: [[String: Any]] = []) {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        port = FakeReceiver.bind(listener)
        listen(listener, 1)
        udp = socket(AF_INET, SOCK_DGRAM, 0)
        audioPort = FakeReceiver.bind(udp)
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(udp, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var welcome: [String: Any] = ["t": "welcome", "v": 1, "name": "Living room TV", "modes": modes,
                                      "hw": ["audio": audio]]
        welcome.merge(extra) { _, new in new }
        let audioPort = self.audioPort
        Thread.detachNewThread { [self] in
            let c = accept(listener, nil, nil)
            guard c >= 0 else { return }
            self.connection = c
            let input = FileHandle(fileDescriptor: c, closeOnDealloc: false)
            var buffer = Data()
            func line() -> [String: Any]? {
                while true {
                    if let nl = buffer.firstIndex(of: 10) {
                        let one = buffer[buffer.startIndex..<nl]
                        buffer.removeSubrange(buffer.startIndex...nl)
                        return try? JSONSerialization.jsonObject(with: one) as? [String: Any]
                    }
                    let more = input.availableData
                    if more.isEmpty { return nil }
                    buffer.append(more)
                }
            }
            func send(_ o: [String: Any]) {
                var d = try! JSONSerialization.data(withJSONObject: o)
                d.append(10)
                _ = d.withUnsafeBytes { write(c, $0.baseAddress, d.count) }
            }
            _ = line() // hello
            send(welcome)
            while let m = line() {
                if m["t"] as? String == "start" {
                    self.start = m
                    send(["t": "ready", "audio_port": Int(audioPort)])
                    pushes.forEach(send)
                    self.started.signal()
                }
            }
            close(c)
        }
    }

    deinit {
        close(listener)
        close(udp)
    }

    private static func bind(_ s: Int32) -> UInt16 {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(s, $0, &len) } }
        return UInt16(bigEndian: a.sin_port)
    }

    func waitStart() -> Bool { started.wait(timeout: .now() + 5) == .success }

    /// The receiver goes away without a word, as one that quits or loses the network does.
    func hangUp() { shutdown(connection, SHUT_RDWR) }

    /// The next audio datagram, or nil after 3 s of silence on the wire.
    func packet() -> [UInt8]? {
        var b = [UInt8](repeating: 0, count: 2048)
        let n = recv(udp, &b, b.count, 0)
        return n > 0 ? Array(b[0..<n]) : nil
    }

    var receiver: Receiver {
        Receiver(id: "test", name: "Living room TV", model: "", address: "127.0.0.1", interfaceName: "",
                 interfaceIndex: 0, port: port, service: "")
    }
}

final class SoundOnlyTests: XCTestCase {
    private func options() -> MirrorOptions {
        var o = MirrorOptions()
        o.soundOnly = true
        o.synthetic = true
        return o
    }

    func testSoundOnlyStartsWithoutVideoAndSendsConfigFirst() throws {
        let tv = FakeReceiver(modes: ["mirror", "audio"])
        let engine = Engine(options: options())
        try runBlocking { try await engine.start(receiver: tv.receiver) }
        defer { try? runBlocking { await engine.stop(reason: "test") } }
        XCTAssertTrue(tv.waitStart())
        XCTAssertEqual(tv.start?["mode"] as? String, "audio")
        XCTAssertNil(tv.start?["video"], "sound only sends no video block")
        let audio = tv.start?["audio"] as? [String: Any]
        XCTAssertEqual(audio?["codec"] as? String, "audio/opus")

        let first = try XCTUnwrap(tv.packet())
        XCTAssertEqual(first[0], MediaKind.audio.rawValue)
        XCTAssertEqual(first[1], PacketFlags.config.rawValue, "the decoder's config goes first")
        XCTAssertEqual(Array(first[Proto.headerSize...].prefix(8)), Array("OpusHead".utf8))

        // Then Opus at the real pace, 20 ms frames: 40 packets after the first ten take about 0.8 s, never a burst
        // (a slow CI machine starts late, so the pace is timed once it runs, not from the start).
        var count = 0
        var tenth = Date()
        let until = Date().addingTimeInterval(10)
        while count < 50, Date() < until, let p = tv.packet() {
            XCTAssertEqual(p[0], MediaKind.audio.rawValue)
            XCTAssertEqual(p[1], 0)
            count += 1
            if count == 10 { tenth = Date() }
        }
        XCTAssertEqual(count, 50)
        let took = Date().timeIntervalSince(tenth)
        XCTAssertGreaterThan(took, 0.6, "faster than real time")
        // The upper bound only catches a sender that stalls; a loaded machine may stretch 0.8 s a good deal.
        XCTAssertLessThan(took, 6.0)
    }

    /// The TV's levels in a session (PROTOCOL.md 4e): the welcome's, then what the TV pushes, each change told.
    func testTheSessionKeepsTheTVsLevels() throws {
        let tv = FakeReceiver(modes: ["mirror", "audio"],
                              extra: ["volume": ["level": 35, "muted": false],
                                      "hw": ["audio": ["audio/opus"], "device": ["battery": 80, "charging": false]]],
                              pushes: [["t": "volume", "level": 20, "muted": true],
                                       ["t": "device", "battery": 79, "charging": true]])
        let engine = Engine(options: options())
        let told = OSAllocatedUnfairLock(initialState: [String]())
        engine.onLevels = { l in told.withLock { $0.append(l.text) } }
        try runBlocking { try await engine.start(receiver: tv.receiver) }
        defer { try? runBlocking { await engine.stop(reason: "test") } }
        XCTAssertTrue(tv.waitStart())
        let until = Date().addingTimeInterval(5)
        while engine.levels.text != "🔇 20% · 🔌 79%", Date() < until { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(engine.levels.text, "🔇 20% · 🔌 79%")
        XCTAssertEqual(told.withLock { $0 }.first, "🔊 35% · 🔋 80%")
    }

    /// "Watch the TV's Heat and Battery" goes to the receiver in the start; off, the start says nothing (PROTOCOL.md 5).
    func testTheStartAsksForTheHeatBadgeOnlyWhenWatching() throws {
        for watch in [false, true] {
            let tv = FakeReceiver(modes: ["mirror", "audio"])
            var o = options()
            o.watchDevice = watch
            let engine = Engine(options: o)
            try runBlocking { try await engine.start(receiver: tv.receiver) }
            XCTAssertTrue(tv.waitStart())
            try? runBlocking { await engine.stop(reason: "test") }
            if watch { XCTAssertEqual(tv.start?["watch_device"] as? Bool, true) }
            else { XCTAssertNil(tv.start?["watch_device"], "missing means off, as from an older sender") }
        }
    }

    /// PCM by the person's choice or the receiver's own order: 5 ms frames of 960 bytes, no OpusHead (PROTOCOL.md 4).
    func testSoundOnlyGoesAsPCMWhenChosenOrWhenTheReceiverHasNoOpus() throws {
        for (audio, format) in [(["audio/opus", "audio/pcm"], SoundFormat.pcm), (["audio/pcm"], .auto),
                                (["audio/pcm"], .opus)] {
            let tv = FakeReceiver(modes: ["audio"], audio: audio)
            var o = options()
            o.soundFormat = format
            let engine = Engine(options: o)
            try runBlocking { try await engine.start(receiver: tv.receiver) }
            defer { try? runBlocking { await engine.stop(reason: "test") } }
            XCTAssertTrue(tv.waitStart())
            let block = tv.start?["audio"] as? [String: Any]
            XCTAssertEqual(block?["codec"] as? String, "audio/pcm", "\(audio) \(format)")
            XCTAssertEqual(block?["frame_ms"] as? Int, 5)
            for _ in 0..<3 {
                let p = try XCTUnwrap(tv.packet())
                XCTAssertEqual(p[1], 0, "no codec config before PCM")
                XCTAssertEqual(p.count, Proto.headerSize + 960)
            }
        }
    }

    func testOpusWhenChosenAndPlayed() throws {
        let tv = FakeReceiver(modes: ["audio"], audio: ["audio/pcm", "audio/opus"])
        var o = options()
        o.soundFormat = .opus
        let engine = Engine(options: o)
        try runBlocking { try await engine.start(receiver: tv.receiver) }
        defer { try? runBlocking { await engine.stop(reason: "test") } }
        XCTAssertTrue(tv.waitStart())
        XCTAssertEqual((tv.start?["audio"] as? [String: Any])?["codec"] as? String, "audio/opus")
        XCTAssertEqual(try XCTUnwrap(tv.packet())[1], PacketFlags.config.rawValue, "OpusHead first")
    }

    /// PCM's 5 ms frames go one at a time at their own pace (a strict timer, a tick per frame), not four at once
    /// every 20 ms: the first of four would wait 15 ms longer than the last at every receiver.
    func testSyntheticPCMGoesFrameByFrame() throws {
        let tv = FakeReceiver(modes: ["audio"], audio: ["audio/pcm"])
        let engine = Engine(options: options())
        try runBlocking { try await engine.start(receiver: tv.receiver) }
        defer { try? runBlocking { await engine.stop(reason: "test") } }
        XCTAssertTrue(tv.waitStart())
        var times: [Double] = []
        while times.count < 100, tv.packet() != nil { times.append(Date().timeIntervalSince1970) }
        XCTAssertEqual(times.count, 100)
        let gaps = zip(times.dropFirst(10), times.dropFirst(11)).map { $1 - $0 }.sorted()
        XCTAssertGreaterThan(gaps[gaps.count / 2], 0.003, "the median gap is a frame's 5 ms, not 0 inside a burst")
    }

    /// The receiver closing the connection ends the session: nothing more is sent to it.
    func testTheSessionEndsWhenTheReceiverHangsUp() throws {
        let tv = FakeReceiver(modes: ["audio"])
        let engine = Engine(options: options())
        let stopped = DispatchSemaphore(value: 0)
        let reason = OSAllocatedUnfairLock<String?>(initialState: nil)
        engine.onStopped = { why in
            reason.withLock { $0 = why }
            stopped.signal()
        }
        try runBlocking { try await engine.start(receiver: tv.receiver) }
        XCTAssertTrue(tv.waitStart())
        XCTAssertNotNil(tv.packet())
        tv.hangUp()
        XCTAssertEqual(stopped.wait(timeout: .now() + 5), .success, "the sender noticed")
        XCTAssertTrue(reason.withLock { $0 }?.contains("closed") == true)
        // Whatever was on its way when it stopped, then nothing for the fake's 3 s.
        let until = Date().addingTimeInterval(2)
        while Date() < until, tv.packet() != nil {}
        XCTAssertNil(tv.packet(), "still sending")
    }

    /// `--seconds`: the session ends on time without the main queue (the CLI's top-level code holds it).
    func testTheSessionEndsAfterItsSeconds() throws {
        let tv = FakeReceiver(modes: ["audio"])
        let engine = Engine(options: options())
        let stopped = DispatchSemaphore(value: 0)
        engine.onStopped = { _ in stopped.signal() }
        try runBlocking { try await engine.start(receiver: tv.receiver) }
        XCTAssertTrue(tv.waitStart())
        let began = Date()
        engine.stopAfter(seconds: 0.5)
        XCTAssertEqual(stopped.wait(timeout: .now() + 5), .success)
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 0.4)
    }

    func testAReceiverWithoutSoundOnlyIsRefused() {
        let tv = FakeReceiver(modes: ["mirror"])
        let engine = Engine(options: options())
        XCTAssertThrowsError(try runBlocking { try await engine.start(receiver: tv.receiver) }) { error in
            guard case .noSoundOnly? = error as? EngineError else { return XCTFail("\(error)") }
        }
        XCTAssertNil(tv.start, "no start is sent")
    }
}
