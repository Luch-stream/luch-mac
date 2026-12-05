// The Mac as a receiver (LuchReceive) with the Mac's own sender on the other end: both halves of this repository
// speak the same protocol, end to end on loopback, with nothing announced on the network.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
import LuchEngine
import LuchNet
import LuchProto
import LuchReceive
import XCTest

/// Counts the decoded frames the receiver hands to its picture.
private final class CountingSink: VideoSink, @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var sizes: Set<String> = []

    var count: Int { lock.withLock { frames } }
    var seen: Set<String> { lock.withLock { sizes } }

    func enqueue(_ sample: CMSampleBuffer) {
        var size = ""
        if let image = CMSampleBufferGetImageBuffer(sample) {
            size = "\(CVPixelBufferGetWidth(image))x\(CVPixelBufferGetHeight(image))"
        }
        lock.withLock {
            frames += 1
            if !size.isEmpty { sizes.insert(size) }
        }
    }

    func flush() {}
}

final class ReceiveTests: XCTestCase {
    func testTheMacsSenderMirrorsToTheMacsReceiver() throws {
        let sink = CountingSink()
        let receiver = LuchReceive.Receiver(name: "Test Mac", sink: sink, port: 0, announce: false,
                                            id: UUID().uuidString)
        let session = expectation(description: "the receiver names the sender")
        session.assertForOverFulfill = false
        let senderName = Locked<String?>(nil)
        receiver.onSession = { name in
            if let name {
                senderName.value = name
                session.fulfill()
            }
        }
        try receiver.start()
        defer { receiver.stop() }
        XCTAssertGreaterThan(receiver.port, 0)

        var o = MirrorOptions()
        o.synthetic = true
        o.audio = false
        o.fps = 30
        o.width = 1280
        o.height = 720
        o.explicitSize = true
        let engine = Engine(options: o)
        let target = LuchNet.Receiver(id: receiver.id, name: "Test Mac", model: "", address: "127.0.0.1",
                                      interfaceName: "lo0", interfaceIndex: 0, port: receiver.port, service: "luch")
        // The receiver reads this Mac's screen on the main thread for its welcome: the start waits elsewhere.
        let started = expectation(description: "the engine starts")
        let failure = Locked<Error?>(nil)
        DispatchQueue.global().async {
            do { try runBlocking { try await engine.start(receiver: target) } } catch { failure.value = error }
            started.fulfill()
        }
        defer { try? runBlocking { await engine.stop(reason: "test") } }
        wait(for: [started, session], timeout: 15)
        XCTAssertNil(failure.value)
        XCTAssertNotNil(senderName.value)

        let until = Date().addingTimeInterval(10)
        while sink.count < 10, Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertGreaterThanOrEqual(sink.count, 10, "decoded frames reach the picture")
        XCTAssertEqual(sink.seen.count, 1, "one size for the whole session: \(sink.seen)")
    }

    func testTheWelcomeSaysWhatThisMacDecodes() {
        let w = ReceiveCaps.welcome(name: "Test Mac", id: "x", accepting: true)
        XCTAssertEqual(w["t"] as? String, "welcome")
        XCTAssertEqual(w["modes"] as? [String], ["mirror", "audio"], "the screen, and its sound alone as a speaker")
        let hw = w["hw"] as? [String: Any]
        XCTAssertNotNil((hw?["video"] as? [String: Any])?["video/avc"], "every Mac decodes H.264")
        XCTAssertEqual(hw?["audio"] as? [String], ["audio/opus"])
        XCTAssertEqual(ReceiveCaps.welcome(name: "", id: "", accepting: false)["modes"] as? [String], [])
    }

    /// A frame whose first datagram was lost leaves only a gap in the numbers: the receiver must see it, or the frames
    /// after it decode against a picture it never had (the picture fell apart on a Mac in a two-screen show).
    func testAFrameThatNeverStartedIsSeenAsLost() {
        XCTAssertFalse(VideoSession.skipped(after: nil, 7))         // the first frame of a session
        XCTAssertFalse(VideoSession.skipped(after: 7, 8))           // the next one
        XCTAssertTrue(VideoSession.skipped(after: 7, 9))            // frame 8 never came
        XCTAssertTrue(VideoSession.skipped(after: UInt32.max, 1))   // over the wrap, frame 0 missing
        XCTAssertFalse(VideoSession.skipped(after: UInt32.max, 0))  // over the wrap, in order
        XCTAssertFalse(VideoSession.skipped(after: 5000, 0))        // a group's new timeline starts from 0
        XCTAssertFalse(VideoSession.skipped(after: 9, 8))           // a late datagram of an older frame
    }
}

/// A value two threads share in a test.
private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ v: T) { stored = v }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
