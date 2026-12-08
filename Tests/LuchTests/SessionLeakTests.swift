// What a session leaves behind once it is over: nothing. A Mac that shows its screen many times a day must not keep a
// session's sockets or its sound encoder; 50 sessions in a row kept 100 UDP sockets and 50 Opus encoders before.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Darwin
import Foundation
@testable import LuchEngine
import LuchMedia
@testable import LuchNet
import LuchProto
import LuchReceive
import XCTest

final class SessionLeakTests: XCTestCase {
    /// The sockets this process has open.
    private func sockets() -> Int {
        let hint = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard hint > 0 else { return -1 }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(hint) / MemoryLayout<proc_fdinfo>.stride + 16)
        let got = list.withUnsafeMutableBytes {
            proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        return list.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride)
            .filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }.count
    }

    private func isOpen(_ fd: Int32) -> Bool { fcntl(fd, F_GETFD) != -1 }

    func testAMediaSocketIsClosedWithItsSender() throws {
        let fd: Int32
        do {
            let tx = try XCTUnwrap(UdpSender.open(kind: .video, ip: "127.0.0.1", port: 9, interfaceIndex: 0, dscp: 0))
            fd = tx.fd
            withExtendedLifetime(tx) { XCTAssertTrue(isOpen(fd)) }
        }
        XCTAssertFalse(isOpen(fd), "the socket goes with the sender that opened it")
    }

    func testASessionWithSoundLeavesNoSocketsAndNoEncoderBehind() throws {
        let receiver = LuchReceive.Receiver(name: "Test Mac", sink: NullSink(), port: 0, announce: false,
                                            id: UUID().uuidString)
        try receiver.start()
        defer { receiver.stop() }
        let before = sockets()

        weak var sound: OpusAudio?
        weak var gone: Engine?
        do {
            var o = MirrorOptions()
            o.synthetic = true
            o.audio = true
            o.toneHz = 440
            o.fps = 30
            o.width = 640
            o.height = 360
            o.explicitSize = true
            let engine = Engine(options: o)
            let target = LuchNet.Receiver(id: receiver.id, name: "Test Mac", model: "", address: "127.0.0.1",
                                          interfaceName: "lo0", interfaceIndex: 0, port: receiver.port,
                                          service: "luch")
            let started = expectation(description: "the engine starts")
            let failure = Slot<Error?>(nil)
            DispatchQueue.global().async {
                do { try runBlocking { try await engine.start(receiver: target) } } catch { failure.value = error }
                started.fulfill()
            }
            wait(for: [started], timeout: 15)
            XCTAssertNil(failure.value)
            sound = engine.audio
            XCTAssertNotNil(sound, "the session has sound")
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            let stopped = expectation(description: "the engine stops")
            DispatchQueue.global().async {
                try? runBlocking { await engine.stop(reason: "test") }
                stopped.fulfill()
            }
            wait(for: [stopped], timeout: 15)
            gone = engine
        }
        let until = Date().addingTimeInterval(5)
        while gone != nil || sound != nil || sockets() > before, Date() < until {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertNil(gone, "the engine goes once nobody holds it")
        XCTAssertNil(sound, "the sound encoder goes with its session")
        // At most as many as before: other tests running in this process may close their own meanwhile.
        XCTAssertLessThanOrEqual(sockets(), before, "the session's sockets are closed")
    }
}

private final class NullSink: VideoSink, @unchecked Sendable {
    func enqueue(_ sample: CMSampleBuffer) {}
    func flush() {}
}
