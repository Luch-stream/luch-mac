// An encoder that refuses at the start or breaks in the middle of a show: the show goes on with the next rung of its
// ladder (EncoderLadder), a new `start` when the codec changes, a keyframe when it does not (PROTOCOL.md 4, "A start
// again"); the Mac's receiver says so and opens a new decoder. End to end with the test switch (LUCH_ENCODER) that
// breaks a real VideoToolbox session after a number of frames, as a GPU reset would.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Foundation
@testable import LuchEngine
import LuchMedia
@testable import LuchNet
import LuchProto
import LuchReceive
import VideoToolbox
import XCTest

final class EncoderStepDownTests: XCTestCase {
    private let hevcHW = EncoderRung(codec: .hevc, mode: .hardware)
    private let h264HW = EncoderRung(codec: .h264, mode: .hardware)
    private let h264SW = EncoderRung(codec: .h264, mode: .software)

    // MARK: - the ladder

    func testTheLadderIsThePickThenTheOtherHardwareCodecThenH264InSoftware() {
        let all: (VideoCodec) -> Bool = { _ in true }
        XCTAssertEqual(EncoderLadder.build(first: .hevc, shows: all, hardware: all), [hevcHW, h264HW, h264SW])
        XCTAssertEqual(EncoderLadder.build(first: .h264, shows: all, hardware: all), [h264HW, hevcHW, h264SW])
        // Only what the receiver shows.
        XCTAssertEqual(EncoderLadder.build(first: .h264, shows: { $0 == .h264 }, hardware: all), [h264HW, h264SW])
        // No hardware HEVC encoder (an Intel Mac): its HEVC is no rung, H.264 in hardware first.
        XCTAssertEqual(EncoderLadder.build(first: .hevc, shows: all, hardware: { $0 == .h264 }), [h264HW, h264SW])
        // A receiver of HEVC alone and no hardware for it: what VideoToolbox picks, as before the ladder.
        XCTAssertEqual(EncoderLadder.build(first: .hevc, shows: { $0 == .hevc }, hardware: { _ in false }),
                       [EncoderRung(codec: .hevc, mode: .any)])
        // A codec the person chose: no other in hardware, H.264 in software last all the same.
        XCTAssertEqual(EncoderLadder.build(first: .h264, chosen: true, shows: all, hardware: all), [h264HW, h264SW])
        XCTAssertEqual(EncoderLadder.build(first: .hevc, chosen: true, shows: all, hardware: all), [hevcHW, h264SW])
    }

    /// A later start's ready must bring a new media key: the frames are numbered from 0 again, and under the same
    /// key the same numbers would be the same nonces.
    func testALaterStartUnderTheSameMediaKeyIsRefused() {
        let k: [UInt8] = Array(repeating: 7, count: 16)
        XCTAssertNoThrow(try Engine.checkFreshKey(k, after: nil), "the first start")
        XCTAssertNoThrow(try Engine.checkFreshKey(Array(repeating: 8, count: 16), after: k), "a new key")
        XCTAssertNoThrow(try Engine.checkFreshKey(nil, after: nil), "plain media (v0)")
        XCTAssertThrowsError(try Engine.checkFreshKey(k, after: k)) { e in
            XCTAssertTrue(e.localizedDescription.contains("same media key"), e.localizedDescription)
        }
    }

    /// Only a show that steps down (onBroken set: the engine's) stops feeding a broken encoder. One that does not
    /// (a TV's mirror, a group) keeps trying every frame, as before the ladder: never a picture frozen for good.
    func testAnEncoderNobodyStepsDownKeepsTryingEachFrame() throws {
        func frame() throws -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
            XCTAssertEqual(CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &pb),
                           kCVReturnSuccess)
            return try XCTUnwrap(pb)
        }
        let fault = EncoderFault("fail-after:0")
        let alone = try XCTUnwrap(VideoEncoder(codec: .h264, width: 320, height: 240, fps: 30, kbps: 1000, fault: fault))
        for i in 0..<5 { alone.encode(try frame(), pts: CMTime(value: Int64(i), timescale: 30), forceIDR: i == 0) }
        XCTAssertNil(alone.broken, "nobody to step down: nothing latched")

        let stepped = try XCTUnwrap(VideoEncoder(codec: .h264, width: 320, height: 240, fps: 30, kbps: 1000, fault: fault))
        var heard: [String] = []
        stepped.onBroken = { heard.append($0) }
        for i in 0..<5 { stepped.encode(try frame(), pts: CMTime(value: Int64(i), timescale: 30), forceIDR: i == 0) }
        XCTAssertEqual(heard.count, 1, "\(heard)")
        XCTAssertNotNil(stepped.broken)
    }

    func testEachRungHasItsEncodersName() {
        XCTAssertEqual(hevcHW.name, "hevc_videotoolbox")
        XCTAssertEqual(h264HW.name, "h264_videotoolbox")
        XCTAssertEqual(h264SW.name, "h264_videotoolbox_sw")
    }

    func testABrokenRungStepsDownAndTheLastEndsTheShowNamingEach() {
        var climb = EncoderClimb([hevcHW, h264HW, h264SW])
        XCTAssertEqual(climb.rung, hevcHW)
        XCTAssertEqual(climb.failed("encode failed: -12903 (the session is no longer valid)"), .next(h264HW))
        XCTAssertEqual(climb.failed("no frame out for 2.0 s while 9 went in"), .next(h264SW))
        guard case let .end(words) = climb.failed("encode failed 3 times in a row, last -12902") else {
            return XCTFail("the last rung ends the show")
        }
        for said in ["video/hevc hevc_videotoolbox: encode failed: -12903 (the session is no longer valid)",
                     "video/avc h264_videotoolbox: no frame out for 2.0 s while 9 went in",
                     "video/avc h264_videotoolbox_sw: encode failed 3 times in a row, last -12902"] {
            XCTAssertTrue(words.contains(said), words)
        }
        XCTAssertNil(climb.rung)
    }

    func testARungThatBrokeIsSkippedForTheRestOfTheSession() {
        let climb = EncoderClimb([hevcHW, h264HW, h264SW], skipping: [hevcHW])
        XCTAssertEqual(climb.rung, h264HW, "a screen made again in the same session does not try it again")
        XCTAssertNil(EncoderClimb([hevcHW], skipping: [hevcHW]).rung)
    }

    func testTheLogSaysWhatBrokeAndWhatComesNext() {
        XCTAssertEqual(EncoderClimb.failureLine(hevcHW, "encode failed: -12903", midShow: true, next: h264HW),
                       "encoder video/hevc hevc_videotoolbox broke mid-show: encode failed: -12903; "
                           + "next video/avc h264_videotoolbox")
        XCTAssertEqual(EncoderClimb.failureLine(hevcHW, "did not open", midShow: false, next: nil),
                       "encoder video/hevc hevc_videotoolbox refused at start: did not open; no other encoder")
        XCTAssertEqual(EncoderClimb.startAgainLine(h264HW, width: 1920, height: 1080, after: hevcHW, midShow: true),
                       "start again with video/avc 1920x1080: hevc_videotoolbox broke mid-show")
        XCTAssertEqual(EncoderClimb.startAgainLine(h264HW, width: 1280, height: 720, after: hevcHW, midShow: false),
                       "start again with video/avc 1280x720: hevc_videotoolbox refused at start")
        XCTAssertEqual(EncoderClimb.goesOnLine(h264SW),
                       "video/avc goes on with h264_videotoolbox_sw: no new start, a keyframe first")
    }

    // MARK: - when a session counts as broken

    func testASessionThatIsGoneBreaksAtOnceAndOtherFailuresAfterThreeInARow() {
        var h = EncoderHealth()
        XCTAssertEqual(h.failed(kVTInvalidSessionErr), "encode failed: -12903 (the session is no longer valid)")
        XCTAssertNil(h.failed(kVTInvalidSessionErr), "said once")

        h = EncoderHealth()
        XCTAssertNil(h.failed(-12902))
        XCTAssertNil(h.failed(-12902))
        h.answered()
        XCTAssertNil(h.failed(-12902), "a frame out in between: the count starts again")
        XCTAssertNil(h.failed(-12902))
        XCTAssertEqual(h.failed(-12902), "encode failed 3 times in a row, last -12902")
    }

    func testAnEncoderThatTakesFramesAndGivesNoneBackIsBroken() {
        var h = EncoderHealth()
        for i in 0..<4 { XCTAssertNil(h.fed(at: Double(i))) }  // four in four seconds: a still screen, say
        XCTAssertEqual(h.fed(at: 4), "no frame out for 4.0 s while 5 went in")

        h = EncoderHealth()
        for i in 0..<30 { XCTAssertNil(h.fed(at: Double(i) / 60), "half a second of frames: not long enough") }
        h.answered()
        for i in 0..<4 { XCTAssertNil(h.fed(at: 10 + Double(i))) }
        XCTAssertNotNil(h.fed(at: 14))

        // The software encoder, slowed by a busy Mac, gets longer.
        h = EncoderHealth(software: true)
        for i in 0..<6 { XCTAssertNil(h.fed(at: Double(i)), "\(i) s") }
        XCTAssertEqual(h.fed(at: 6), "no frame out for 6.0 s while 7 went in")
    }

    func testTheTestSwitch() {
        XCTAssertNil(EncoderFault(nil))
        XCTAssertNil(EncoderFault("nonsense"))
        XCTAssertNil(EncoderFault("fail-after:x"))
        let every = EncoderFault("fail-after:30")
        XCTAssertEqual(every?.breaks(.hevc, "hevc_videotoolbox"), 30)
        XCTAssertEqual(every?.breaks(.h264, "h264_videotoolbox_sw"), 30)
        let one = EncoderFault("fail-after:10:video/hevc,refuse:h264_videotoolbox")
        XCTAssertEqual(one?.breaks(.hevc, "hevc_videotoolbox"), 10)
        XCTAssertNil(one?.breaks(.h264, "h264_videotoolbox"))
        XCTAssertEqual(one?.refuses(.h264, "h264_videotoolbox"), true)
        XCTAssertEqual(one?.refuses(.h264, "h264_videotoolbox_sw"), false)
    }

    // MARK: - the receiver

    func testTheReceiverSaysWhatASecondStartChanged() {
        XCTAssertNil(StartAgain.line(from: nil, to: ("video/hevc", 1920, 1080)), "the first start of a session")
        XCTAssertEqual(StartAgain.line(from: ("video/hevc", 1920, 1080), to: ("video/avc", 1920, 1080)),
                       "start again in this session: video/hevc 1920x1080 -> video/avc 1920x1080; decoder reopened")
    }

    // MARK: - end to end

    /// HEVC (the person's choice) breaks after 20 frames: the receiver gets a start in H.264 (in software, as the
    /// choice leaves no other codec in hardware), opens a new decoder and the picture goes on.
    func testAHevcEncoderThatBreaksMidShowGoesOnInH264WithANewStart() throws {
        let run = try show(codec: .hevc, fault: "fail-after:20:video/hevc")
        defer { run.end() }
        try run.waitFor("decoder reopened")
        let before = run.sink.count
        run.waitUntil { run.sink.count >= before + 15 }
        XCTAssertGreaterThanOrEqual(run.sink.count, before + 15, "the picture goes on after the step")
        let log = run.log()
        XCTAssertTrue(log.contains("encoder video/hevc hevc_videotoolbox broke mid-show: encode failed: -12903"), log)
        XCTAssertTrue(log.contains("; next video/avc h264_videotoolbox_sw"), log)
        XCTAssertTrue(log.contains("start again with video/avc 1280x720: hevc_videotoolbox broke mid-show"), log)
        XCTAssertTrue(log.contains(
            "viewer: start again in this session: video/hevc 1280x720 -> video/avc 1280x720; decoder reopened"), log)
        XCTAssertNil(run.stopped.value, "the show did not end")
    }

    /// H.264 (the person's choice) breaks in hardware: the software encoder of the same codec takes over without a
    /// new start.
    /// The frames' numbers run on without a gap or a step back, their pts keep increasing, and the TV's grant of
    /// control (its input flow's token) stays as it was: the same sockets and key, only another encoder.
    func testTheSameCodecOnAnotherEncoderNeedsNoNewStart() throws {
        let run = try show(codec: .h264, fault: "fail-after:20:h264_videotoolbox", input: true)
        defer { run.end() }
        let input = try XCTUnwrap(run.engine.input)
        // The grant out, and come to the TV: what it shows then is what must not change.
        run.waitUntil {
            input.token != nil && input.granted && ![.idle, .unavailable].contains(run.receiver.input.status)
        }
        let token = try XCTUnwrap(input.token, "the grant went out with the picture")
        XCTAssertTrue(input.granted)
        let status = run.receiver.input.status
        XCTAssertEqual(status, .paused, "granted unasked: it waits for the person")
        try run.waitFor("no new start, a keyframe first")
        let before = run.sink.count
        run.waitUntil { run.sink.count >= before + 15 }
        XCTAssertGreaterThanOrEqual(run.sink.count, before + 15, "the picture goes on after the step")
        let log = run.log()
        XCTAssertTrue(log.contains("encoder video/avc h264_videotoolbox broke mid-show"), log)
        XCTAssertTrue(log.contains("video/avc goes on with h264_videotoolbox_sw: no new start, a keyframe first"), log)
        XCTAssertFalse(log.contains("start again"), log)
        XCTAssertNil(run.stopped.value)

        let frames = run.wire.value
        XCTAssertEqual(run.senders.value, 1, "one picture sender for the whole show")
        XCTAssertGreaterThan(frames.count, 30, "frames of both encoders")
        for (a, b) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(b.seq, a.seq &+ 1, "numbers run on across the handover")
            XCTAssertGreaterThan(b.pts, a.pts, "pts keep increasing across the handover")
        }
        XCTAssertEqual(input.token, token, "the same input flow")
        XCTAssertTrue(input.granted, "control stays granted")
        XCTAssertEqual(run.receiver.input.status, status, "the TV saw no new grant, no \"off\"")
    }

    /// An HDR show whose HEVC breaks and whose next rung is H.264: H.264 cannot carry the capture's HDR frames, so
    /// the show ends saying so, and the next show of this run goes in SDR as those words promise.
    func testAnHDRShowWhoseHEVCBreaksEndsAndTheNextGoesInSDR() throws {
        try XCTSkipUnless(VideoEncoder.supportsTenBit(.hevc), "no 10-bit HEVC encoder on this Mac")
        Engine.hdrBrokeInThisRun = false
        defer { Engine.hdrBrokeInThisRun = false }
        // HEVC asked for: with "auto" the plan goes by the decoders' bench, and on a busy runner H.264 won (60.2 to
        // 53.8), so no HEVC ever broke and the show never ended. Its ladder still has H.264 (in software) next.
        let run = try show(codec: .hevc, fault: "fail-after:20:video/hevc", color: .pq)
        run.waitUntil { run.stopped.value != nil }
        let why = try XCTUnwrap(run.stopped.value, run.log())
        XCTAssertEqual(why, Engine.hdrBrokeWords(EncoderRung(codec: .hevc, mode: .hardware),
                                                 "encode failed: -12903 (the session is no longer valid)"))
        XCTAssertTrue(run.log().contains("color: \(StreamColor.pq)"), run.log())
        XCTAssertFalse(run.log().contains("start again with video/avc"), "no PQ frames sent as H.264")
        run.end()

        let again = try show(codec: .auto, fault: "", color: .pq)
        defer { again.end() }
        again.waitUntil { again.sink.count >= 10 }
        XCTAssertTrue(again.log().contains("color: \(StreamColor.sdr) — an HDR show's encoder broke earlier"),
                      again.log())
    }

    /// Every encoder breaks: each is tried once, and the show ends with words naming each.
    func testWhenEveryEncoderBreaksTheShowEndsNamingEach() throws {
        let run = try show(codec: .auto, fault: "fail-after:10")
        defer { run.end() }
        run.waitUntil { run.stopped.value != nil }
        let why = try XCTUnwrap(run.stopped.value)
        for name in ["hevc_videotoolbox:", "h264_videotoolbox:", "h264_videotoolbox_sw:"] {
            XCTAssertTrue(why.contains(name), why)
        }
        XCTAssertTrue(run.log().contains("broke mid-show: encode failed: -12903 (the session is no longer valid); "
                                             + "no other encoder"), run.log())
    }

    /// The chosen HEVC refuses to open: the start goes out in the next rung's codec at once, no second start.
    func testARungThatWillNotOpenIsSkippedBeforeTheStart() throws {
        let run = try show(codec: .hevc, fault: "refuse:video/hevc")
        defer { run.end() }
        run.waitUntil { run.sink.count >= 10 }
        XCTAssertGreaterThanOrEqual(run.sink.count, 10)
        let log = run.log()
        XCTAssertTrue(log.contains("encoder video/hevc hevc_videotoolbox refused at start: did not open; "
                                       + "next video/avc h264_videotoolbox_sw"), log)
        XCTAssertTrue(log.contains("viewer: start 1280x720@30 video/avc"), log)
        XCTAssertFalse(log.contains("start again"), log)
    }

    // MARK: - helpers

    private final class Run {
        let sink: FrameSink
        let receiver: LuchReceive.Receiver
        let engine: Engine
        let path: String
        let stopped = Box<String?>(nil)
        /// Every picture frame on the wire, and how many picture senders the show had.
        let wire = Guarded<[(seq: UInt32, pts: UInt32)]>([])
        let senders = Guarded(0)

        init(sink: FrameSink, receiver: LuchReceive.Receiver, engine: Engine, path: String) {
            self.sink = sink
            self.receiver = receiver
            self.engine = engine
            self.path = path
        }

        func log() -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }

        /// Waits for `done`, a minute at most: a busy Mac is slow, not wrong.
        func waitUntil(_ done: () -> Bool) {
            let until = Date().addingTimeInterval(60)
            while !done(), Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        }

        func waitFor(_ text: String) throws {
            waitUntil { log().contains(text) }
            XCTAssertTrue(log().contains(text), "never said \"\(text)\":\n\(log())")
        }

        func end() {
            try? runBlocking { await self.engine.stop(reason: "test") }
            receiver.stop()
            setLogFile(nil)
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    private func show(codec: CodecChoice, fault: String, input: Bool = false, color: StreamColor? = nil) throws -> Run {
        let path = NSTemporaryDirectory() + "luch-stepdown-\(UUID().uuidString).log"
        setLogFile(path)
        let sink = FrameSink()
        let receiver = LuchReceive.Receiver(name: "Test Mac", sink: sink, port: 0, announce: false,
                                            id: UUID().uuidString, inputDevices: input ? ["keyboard", "mouse"] : [])
        try receiver.start()
        var o = MirrorOptions()
        o.synthetic = true
        o.audio = false
        o.fps = 30
        o.width = 1280
        o.height = 720
        o.explicitSize = true
        o.codec = codec
        o.encoderFault = EncoderFault(fault)
        o.colorForTests = color
        let engine = Engine(options: o)
        let run = Run(sink: sink, receiver: receiver, engine: engine, path: path)
        engine.onStopped = { why in run.stopped.value = why }
        engine.onVideoSender = { tx in
            run.senders.change { $0 += 1 }
            tx.onFrame = { seq, pts in run.wire.change { $0.append((seq, pts)) } }
        }
        if input {
            engine.input = InputControl(always: true, ask: { _, _, reply in reply(.always) }, remember: { _ in },
                                        permission: InputPermission(allowed: { true }, request: {}), post: { _ in })
        }
        let target = LuchNet.Receiver(id: receiver.id, name: "Test Mac", model: "", address: "127.0.0.1",
                                      interfaceName: "lo0", interfaceIndex: 0, port: receiver.port, service: "luch")
        let started = expectation(description: "the engine starts")
        DispatchQueue.global().async {
            try? runBlocking { try await engine.start(receiver: target) }
            started.fulfill()
        }
        wait(for: [started], timeout: 60)
        return run
    }
}

/// Counts the decoded frames the receiver hands to its picture.
/// A value written from the sender's threads and read by the test.
final class Guarded<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.withLock { v } }
    func change(_ f: (inout T) -> Void) { lock.withLock { f(&v) } }
}

final class FrameSink: VideoSink, @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    var count: Int { lock.withLock { frames } }
    func enqueue(_ sample: CMSampleBuffer) { lock.withLock { frames += 1 } }
    func flush() {}
}

