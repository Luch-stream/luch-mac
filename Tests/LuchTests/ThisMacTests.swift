// This Mac's own speakers in step with a group (TappedOutput.swift, ThisMac.swift): the delay line that plays the
// tapped sound back late, the sweeps of a calibration put into it, and the speaker as one more member of a group: its
// need in D, its correction per output device, its probe answered, its own failure.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
import Darwin
import Foundation
import XCTest
@testable import LuchEngine
@testable import LuchMedia
@testable import LuchProto

final class DelayLineTests: XCTestCase {
    /// Stereo frames whose left sample is their own sample time (and the right its negative).
    private func ramp(_ from: Int64, _ n: Int) -> [Float] {
        (0..<n).flatMap { i -> [Float] in let v = Float(from + Int64(i)); return [v, -v] }
    }

    private func read(_ line: DelayLine, _ n: Int, wanted: Double) -> (start: Int64, left: [Float]) {
        var out = [Float](repeating: 99, count: n * 2)
        let start = out.withUnsafeMutableBufferPointer { line.read(frames: n, wanted: wanted, into: $0.baseAddress!) }
        return (start, stride(from: 0, to: out.count, by: 2).map { out[$0] })
    }

    func testPlaysBackWhatWasCapturedThatManyFramesLater() {
        let line = DelayLine(channels: 2, rate: 48_000)
        var s: Int64 = 1_000_000
        // Six cycles of 512 frames written, then read 1500 frames behind the newest, cycle after cycle.
        for _ in 0..<6 {
            line.write(ramp(s, 512), frames: 512, at: s)
            s += 512
        }
        var wanted = Double(s - 1500)
        let first = read(line, 512, wanted: wanted)
        XCTAssertEqual(first.start, s - 1500)
        // The first cycle after a start fades in over 3 ms; past it every frame is the one captured.
        XCTAssertEqual(first.left[0], 0)
        XCTAssertEqual(Array(first.left[200..<512]), (200..<512).map { Float(s - 1500 + Int64($0)) })
        for _ in 0..<4 {
            line.write(ramp(s, 512), frames: 512, at: s)
            s += 512
            wanted += 512
            let r = read(line, 512, wanted: wanted)
            XCTAssertEqual(r.left, (0..<512).map { Float(Int64(wanted) + Int64($0)) })
        }
        XCTAssertEqual(line.starved, 0)
        XCTAssertEqual(line.jumps, 0)
    }

    func testASmallDriftIsMadeUpOneFrameAtATimeAndABigChangeJumps() {
        let line = DelayLine(channels: 2, rate: 48_000)
        line.write(ramp(0, 40_000), frames: 40_000, at: 0)
        var at = read(line, 100, wanted: 10_000).start
        XCTAssertEqual(at, 10_000)
        // Wanted 3 frames further than reading goes on: one frame skipped per cycle, never a jump.
        at = read(line, 100, wanted: 10_103).start
        XCTAssertEqual(at, 10_101)
        at = read(line, 100, wanted: 10_203).start
        XCTAssertEqual(at, 10_202)
        at = read(line, 100, wanted: 10_303).start
        XCTAssertEqual(at, 10_302, "within a frame: left as it goes")
        XCTAssertEqual(line.jumps, 0)
        // A new D (20 ms later): a jump, faded in.
        let jumped = read(line, 200, wanted: 10_402 - 960)
        XCTAssertEqual(jumped.start, 10_402 - 960)
        XCTAssertEqual(line.jumps, 1)
        XCTAssertEqual(jumped.left[0], 0)
        XCTAssertLessThan(jumped.left[50], Float(jumped.start + 50))
        XCTAssertEqual(jumped.left[199], Float(jumped.start + 199))
    }

    func testWhatWasNotCapturedYetOrIsLongGoneIsSilence() {
        let line = DelayLine(channels: 2, rate: 1000, seconds: 2)
        XCTAssertEqual(line.capacity, 2000)
        line.write(ramp(5000, 3000), frames: 3000, at: 5000)
        // Only the last capacity's frames are kept; reading past the newest is too soon (D too short).
        let old = read(line, 10, wanted: 5500)
        XCTAssertEqual(old.left, [Float](repeating: 0, count: 10))
        let ahead = read(line, 10, wanted: 7995)
        XCTAssertEqual(Array(ahead.left[5...]), [0, 0, 0, 0, 0])
        XCTAssertEqual(line.starved, 15)
        // A gap in what was captured plays as silence, not as what the ring held before.
        line.write(ramp(8100, 10), frames: 10, at: 8100)
        line.reset()
        line.write(ramp(9000, 100), frames: 100, at: 9000)
        line.write(ramp(9150, 100), frames: 100, at: 9150)
        let gap = read(line, 100, wanted: 9090)
        XCTAssertEqual(Array(gap.left[20..<60]), [Float](repeating: 0, count: 40))
        XCTAssertEqual(gap.left[99], 9189)
    }

    func testSweepsReplaceTheSoundAtTheirCaptureTimesAndAreTimedAsTheyPlay() {
        let rate = 1000.0
        let sweep = [Float](repeating: 0.5, count: 50)
        let done = expectation(description: "played")
        var got: [Double]?
        // Capture times 10.0 s and 10.2 s; frame f is captured at 10 + (f − 10_000) / rate.
        let job = SweepJob(sweep: sweep, startsHost: [10.0, 10.2]) { got = $0; done.fulfill() }
        let frame = { (host: Double) -> Int64 in 10_000 + Int64(((host - 10) * rate).rounded()) }
        var out = [Float](repeating: 0.1, count: 2 * 100)
        var finished = false
        for start in stride(from: Int64(9_950), to: 10_300, by: 100) {
            out = [Float](repeating: 0.1, count: 2 * 100)
            // The cycle reaches the air at 20 s + its frame / rate.
            finished = out.withUnsafeMutableBufferPointer { p in
                job.overlay(p.baseAddress!, frames: 100, channels: 2, start: start, frame: frame,
                            air: { 20 + Double(start - 9_950) / rate + Double($0) / rate })
            }
            if start == 9_950 {
                XCTAssertEqual(out[2 * 49], 0.1, "before the first sweep: the sound")
                XCTAssertEqual(out[2 * 50], 0.1, accuracy: 1e-6, "its first sample: faded")
                XCTAssertEqual(out[2 * 75], 0.5, accuracy: 1e-6, "its middle: the sweep alone")
            }
        }
        XCTAssertTrue(finished)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(got?.count, 2)
        XCTAssertEqual(got?[0] ?? 0, 20.05, accuracy: 1e-9)
        XCTAssertEqual(got?[1] ?? 0, 20.25, accuracy: 1e-9)
    }

    func testASweepAlreadyPastIsLate() {
        let done = expectation(description: "late")
        var got: [Double]? = [1]
        let job = SweepJob(sweep: [0.5, 0.5], startsHost: [1.0]) { got = $0; done.fulfill() }
        var out = [Float](repeating: 0, count: 20)
        let finished = out.withUnsafeMutableBufferPointer { p in
            job.overlay(p.baseAddress!, frames: 10, channels: 2, start: 500, frame: { _ in 100 }, air: { _ in 0 })
        }
        XCTAssertTrue(finished)
        wait(for: [done], timeout: 2)
        XCTAssertNil(got)
    }
}

/// This Mac's speakers as the group sees them, without Core Audio: a need, an output, the delay it was told, and probes
/// played into a room at pts + its delay, `hidden` later still.
final class FakeSpeaker: GroupSpeaker {
    let id = ThisMac.macID
    let name = "This Mac"
    var route = "BuiltInSpeakerDevice"
    var needMs: Double?
    var failing: String?
    var heardSource: [Bool] = []
    var stopped = false
    var onProbe: ((ProbePayload, Double, Double) -> Message)?
    private let lock = NSLock()
    private var delays: [Double] = []

    init(needMs: Double?) { self.needMs = needMs }

    var delay: Double? {
        lock.lock()
        defer { lock.unlock() }
        return delays.last
    }

    func setDelay(ms: Double) {
        lock.lock()
        delays.append(ms)
        lock.unlock()
    }

    func probe(_ probe: ProbePayload, clockZero: Double, answer: @escaping @Sendable (Message) -> Void) {
        guard let onProbe else { return }
        let reply = onProbe(probe, clockZero, delay ?? 0)
        DispatchQueue.global().async { answer(reply) }
    }

    func check(sourceHeard: Bool) -> Bool {
        lock.lock()
        heardSource.append(sourceHeard)
        lock.unlock()
        return failing == nil
    }

    var why: String? { failing }
    var json: [String: Any] { ["id": id, "name": name, "route": route, "need_ms": needMs ?? NSNull()] }
    func stop() { stopped = true }
}

final class ThisMacGroupTests: XCTestCase {
    private var store: SyncStore!

    override func setUp() {
        signal(SIGPIPE, SIG_IGN)
        store = SyncStore(defaults: scratchDefaults())
    }

    private func options() -> MirrorOptions {
        var o = MirrorOptions()
        o.synthetic = true
        o.width = 640
        o.height = 360
        o.explicitSize = true
        return o
    }

    private func eventually(_ seconds: Double = 4, _ check: () -> Bool) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if check() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return check()
    }

    func testThisMacPlaysAtTheGroupsDelayPlusItsCorrectionKeptForItsOutput() throws {
        let kitchen = FakeSyncReceiver(name: "Kitchen", needMs: 20)
        let den = FakeSyncReceiver(name: "Den", needMs: 20)
        let g = GroupSession(members: [GroupMember(kitchen.receiver, role: .audio), GroupMember(den.receiver, role: .audio)],
                             mode: .watching, soundOnly: true, options: options(), store: store)
        try runBlocking { try await g.start() }
        defer { try? runBlocking { await g.stop(reason: "test") } }
        // A correction kept for another output does not apply to this one.
        store.setOffset(75, key: Sync.offsetKey(ThisMac.macID, route: "Headphones"))
        store.setOffset(-8, key: Sync.offsetKey(ThisMac.macID, route: "BuiltInSpeakerDevice"))
        let mac = FakeSpeaker(needMs: 30)
        g.attach(mac)
        XCTAssertTrue(g.attached === mac)
        XCTAssertEqual(store.route(ThisMac.macID), "BuiltInSpeakerDevice")
        XCTAssertTrue(eventually { g.delay.audio == 150 && mac.delay == 142 }, "D (the floor) plus its −8 ms: \(mac.delay ?? -1)")
        XCTAssertEqual(g.sounding.map(\.id), ["kitchen", "den", ThisMac.macID])
        XCTAssertEqual(g.members.count, 2, "not a receiver: the members are the TVs")

        // The stats tell how it plays; its correction, at once, as a receiver's.
        XCTAssertTrue(eventually { g.stats.group.thisMac != nil })
        let shown = g.stats.group.thisMac ?? [:]
        XCTAssertEqual(shown["offset_ms"]?.double, -8)
        XCTAssertEqual(shown["playing"], .bool(true))
        XCTAssertTrue(try runBlocking { await g.setOffset(20, for: ThisMac.macID) })
        XCTAssertEqual(mac.delay, 170)
        XCTAssertFalse(try runBlocking { await g.send(.latency(LatencyPayload(on: true)), to: ThisMac.macID) },
                       "only probes are for it")

        // Another output: its own correction.
        mac.route = "Headphones"
        g.speakerRouteChanged()
        XCTAssertEqual(mac.delay, 225)
        XCTAssertEqual(store.route(ThisMac.macID), "Headphones")

        // Taken out: stopped, and no longer counted.
        XCTAssertTrue(g.detach() === mac)
        XCTAssertTrue(mac.stopped)
        XCTAssertEqual(g.sounding.map(\.id), ["kitchen", "den"])
        XCTAssertFalse(try runBlocking { await g.setOffset(0, for: ThisMac.macID) })
    }

    func testItsNeedRaisesDForEveryoneUnlessItsOutputIsTooSlowToWaitFor() throws {
        let kitchen = FakeSyncReceiver(name: "Kitchen", needMs: 20)
        let den = FakeSyncReceiver(name: "Den", needMs: 20)
        let g = GroupSession(members: [GroupMember(kitchen.receiver, role: .audio), GroupMember(den.receiver, role: .audio)],
                             mode: .watching, soundOnly: true, options: options(), store: store)
        try runBlocking { try await g.start() }
        defer { try? runBlocking { await g.stop(reason: "test") } }
        // Bluetooth headphones: 230 ms of their own. D rises for all, 10 ms above it.
        let mac = FakeSpeaker(needMs: 230)
        g.attach(mac)
        XCTAssertTrue(eventually { g.delay.audio == 240 })
        XCTAssertTrue(eventually { kitchen.media(kind: 2).last.map { $0.be16(22) } == 2400 }, "in every packet")
        XCTAssertEqual(mac.delay, 240)
        g.detach()

        // AirPlay: two seconds. Not waited for; it plays as soon as it can, late of the others.
        let slow = FakeSpeaker(needMs: 2000)
        g.attach(slow)
        Thread.sleep(forTimeInterval: 1.3)
        XCTAssertEqual(g.delay.audio, 240, "D did not rise for it (and falls only after 30 s)")
        XCTAssertEqual(slow.delay, ThisMac.needCapMs, "as soon as it may")
    }

    func testASpeakerThatGivesUpLeavesTheGroupPlaying() throws {
        let kitchen = FakeSyncReceiver(name: "Kitchen", needMs: 20)
        let den = FakeSyncReceiver(name: "Den", needMs: 20)
        let g = GroupSession(members: [GroupMember(kitchen.receiver, role: .audio), GroupMember(den.receiver, role: .audio)],
                             mode: .watching, soundOnly: true, options: options(), store: store)
        try runBlocking { try await g.start() }
        defer { try? runBlocking { await g.stop(reason: "test") } }
        let ended = expectation(description: "ended")
        var why = ""
        g.onSpeakerEnded = { why = $0; ended.fulfill() }
        let mac = FakeSpeaker(needMs: 30)
        g.attach(mac)
        XCTAssertTrue(eventually { !mac.heardSource.isEmpty })
        XCTAssertEqual(mac.heardSource.first, false, "synthetic silence: nothing heard to check the tap against")
        mac.failing = "no permission"
        wait(for: [ended], timeout: 3)
        XCTAssertEqual(why, "no permission")
        XCTAssertTrue(mac.stopped)
        XCTAssertNil(g.attached)
        let before = kitchen.media(kind: 2).count
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertGreaterThan(kitchen.media(kind: 2).count, before, "the TVs play on")
    }

    func testStoppingTheGroupStopsThisMac() throws {
        let kitchen = FakeSyncReceiver(name: "Kitchen", needMs: 20)
        let den = FakeSyncReceiver(name: "Den", needMs: 20)
        let g = GroupSession(members: [GroupMember(kitchen.receiver, role: .audio), GroupMember(den.receiver, role: .audio)],
                             mode: .watching, soundOnly: true, options: options(), store: store)
        try runBlocking { try await g.start() }
        let mac = FakeSpeaker(needMs: 30)
        g.attach(mac)
        try runBlocking { await g.stop(reason: "test") }
        XCTAssertTrue(mac.stopped)
        XCTAssertNil(g.attached)
        // One that comes after the end is not kept playing.
        let late = FakeSpeaker(needMs: 30)
        g.attach(late)
        XCTAssertTrue(late.stopped)
        XCTAssertNil(g.attached)
    }

    func testAProbeForThisMacIsAnsweredThroughTheGroupAsAReceiversIs() throws {
        let kitchen = FakeSyncReceiver(name: "Kitchen", needMs: 20)
        let den = FakeSyncReceiver(name: "Den", needMs: 20)
        let g = GroupSession(members: [GroupMember(kitchen.receiver, role: .audio), GroupMember(den.receiver, role: .audio)],
                             mode: .watching, soundOnly: true, options: options(), store: store)
        try runBlocking { try await g.start() }
        defer { try? runBlocking { await g.stop(reason: "test") } }
        let mac = FakeSpeaker(needMs: 30)
        mac.onProbe = { m, _, d in
            .probeDone(ProbeDonePayload(id: m.id, played: [(m.at ?? 0) + Int(d * 1000)], src: "timestamp"))
        }
        g.attach(mac)
        let got = expectation(description: "answer")
        let answer = Handoff<(String, Message)>()
        // Only this Mac's answer: a member's other messages go to onMessage too, and one more fulfill (even after
        // the test, from the group still stopping) is an API violation that ends the whole test process.
        g.onMessage = { id, m in
            guard id == ThisMac.macID, case .probeDone = m, answer.value == nil else { return }
            answer.set((id, m))
            got.fulfill()
        }
        XCTAssertTrue(try runBlocking { await g.send(.probe(ProbePayload(at: 5_000_000, id: "p1")), to: ThisMac.macID) })
        wait(for: [got], timeout: 2)
        XCTAssertEqual(answer.value?.0, ThisMac.macID)
        guard case let .probeDone(done)? = answer.value?.1 else { return XCTFail("not a probe_done: \(String(describing: answer.value?.1))") }
        XCTAssertEqual(done.id, "p1")
    }

    func testThisMacRefusesAProbeWhileItsOutputIsClosed() {
        let mac = ThisMac()
        let got = expectation(description: "refused")
        let reply = Handoff<Message>()
        mac.probe(ProbePayload(at: 1, gap_ms: 500, id: "x", ms: 200, n: 4), clockZero: 0) {
            reply.set($0)
            got.fulfill()
        }
        wait(for: [got], timeout: 2)
        guard case let .error(e)? = reply.value else { return XCTFail("not an error: \(String(describing: reply.value))") }
        XCTAssertEqual(e.for, "probe")
        XCTAssertEqual(e.code, "not_playing")
        XCTAssertEqual(mac.route, "unknown")
        XCTAssertNil(mac.needMs)
    }
}
