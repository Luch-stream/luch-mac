// The playout (LuchPlayout) against synthetic networks, and the receivers it replaced against the same ones.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchAudio
import LuchPlayout

final class PlayoutTests: XCTestCase {
    static let scenarios: [Scenario] = [
        Scenario(name: "clean"),
        Scenario(name: "sender +200 ppm", seconds: 60, senderPpm: 200, jitterMean: 1, jitterSd: 1),
        Scenario(name: "sender -200 ppm", seconds: 60, senderPpm: -200, jitterMean: 1, jitterSd: 1),
        Scenario(name: "jitter 5±10 pareto", jitterMean: 5, jitterSd: 10),
        Scenario(name: "reordering 2 %", jitterMean: 1, jitterSd: 1, swaps: 0.02),
        Scenario(name: "bursts 150 ms /5 s", jitterMean: 1, jitterSd: 1,
                 bursts: stride(from: 3.0, to: 30, by: 5).map { ($0, 0.15) }),
        Scenario(name: "loss 1 %", loss: 0.01, jitterMean: 1, jitterSd: 1),
        Scenario(name: "all: ±200ppm 1% 5±10", seconds: 60, senderPpm: 200, loss: 0.01, jitterMean: 5, jitterSd: 10),
    ]

    /// Runs the playout through a network and checks what was heard.
    private func check(_ s: Scenario, file: StaticString = #filePath, line: UInt = #line,
                       _ judge: (SimResult, Playout.Stats) -> Void) {
        let receiver = PlayoutReceiver(s)
        // `LUCH_SIM_TRACE=1`: the playout's every decision, as a sound check's trace has them.
        if ProcessInfo.processInfo.environment["LUCH_SIM_TRACE"] != nil { receiver.playout.trace = { note($0) } }
        let r = Sim.run(s, receiver, playout: receiver.playout)
        let st = r.stats ?? Playout.Stats()
        note("\(s.pcm ? "pcm " : "opus")\(s.red ? "+red" : "") \(s.name): \(r.line), plc \(st.plc), " +
             "repaired \(st.repaired), underruns \(st.underruns)")
        judge(r, st)
    }

    /// No network trouble: not a click, the ring at about a cycle and a half of the device plus a millisecond.
    func testACleanNetworkPlaysWithoutADiscontinuity() {
        for pcm in [false, true] {
            check(Scenario(name: "clean", seconds: 6, pcm: pcm)) { r, st in
                XCTAssertEqual(r.discontinuities, 0)
                XCTAssertEqual(st.plc, 0)
                XCTAssertEqual(st.underruns, 0)
                XCTAssertLessThan(r.latencyP99Ms, 15)
                XCTAssertLessThan(r.thdnDb, -60)
            }
        }
    }

    /// The sender's clock 200 ppm fast or slow: followed by the regulator, the delay stays where it was (the old Mac
    /// path grew by 0.2 ms a second, or ran dry).
    func testClockDriftIsFollowedWithoutGrowingTheDelay() {
        for ppm in [200.0, -200.0] {
            check(Scenario(name: "\(ppm) ppm", seconds: 20, senderPpm: ppm, pcm: true)) { r, st in
                XCTAssertEqual(r.discontinuities, 0)
                XCTAssertEqual(st.underruns, 0)
                XCTAssertLessThan(r.latencyMaxMs, 16)
                XCTAssertLessThan(r.latencyLastMs, 12)
                // Made up by the rate, never by whole frames: about 4 ms of 20 s (200 ppm).
                if ppm > 0 { XCTAssertGreaterThan(st.dropped, st.repeated) } else { XCTAssertGreaterThan(st.repeated, st.dropped) }
            }
        }
    }

    /// Pareto jitter (netem's 5 ms ± 10 ms), packets overtaking each other, 1 % lost, and all of it with drift: PCM
    /// is concealed from the tone's own period without a discontinuity, and the delay stays bounded.
    func testABadNetworkIsConcealedWithoutADiscontinuity() {
        let networks = [
            Scenario(name: "jitter 5±10", seconds: 12, jitterMean: 5, jitterSd: 10, pcm: true),
            Scenario(name: "reordering", seconds: 12, jitterMean: 1, jitterSd: 1, swaps: 0.02, pcm: true),
            Scenario(name: "loss 1 %", seconds: 12, loss: 0.01, jitterMean: 1, jitterSd: 1, pcm: true),
            Scenario(name: "all", seconds: 20, senderPpm: -200, loss: 0.01, jitterMean: 5, jitterSd: 10, pcm: true),
        ]
        for s in networks {
            check(s) { r, st in
                XCTAssertEqual(r.discontinuities, 0, s.name)
                XCTAssertGreaterThan(st.plc, 0, s.name)
                XCTAssertLessThan(r.latencyP99Ms, 30, s.name)
                XCTAssertLessThan(r.thdnDb, -55, s.name)
            }
        }
    }

    /// Opus in every frame length a sender may use (the Mac sends 20 ms, luchd 5): each packet is decoded whole and
    /// played at its own length, on a clean network with drift; with copies, 2 % lost leaves next to nothing audible
    /// (the first loss may come before the wait covers its copy). 60 ms frames carry no copies: two do not fit a
    /// datagram at 128 kbit/s. (luch-recv and the web receiver took every packet for 5 ms until December 2026; this
    /// playout always went by the length of what it decoded.)
    func testOpusOfEveryFrameLengthPlaysCleanly() {
        for ms in [5, 10, 20, 40, 60] {
            var clean = Scenario(name: "\(ms) ms, clean, +100 ppm", seconds: 12, senderPpm: 100)
            clean.frameMs = ms
            check(clean) { r, st in
                XCTAssertEqual(r.discontinuities, 0, clean.name)
                XCTAssertEqual(st.plc, 0, clean.name)
                XCTAssertEqual(st.underruns, 0, clean.name)
                XCTAssertLessThan(r.latencyP99Ms, 15, "never a packet's length more: \(clean.name)")
            }
            guard ms < 60 else { continue }
            var lossy = Scenario(name: "\(ms) ms, 2 % lost, copies", seconds: 20, loss: 0.02, jitterMean: 1,
                                 jitterSd: 1)
            lossy.frameMs = ms
            lossy.red = true
            check(lossy) { r, st in
                XCTAssertGreaterThan(st.repaired, 0, lossy.name)
                XCTAssertEqual(st.underruns, 0, lossy.name)
                XCTAssertLessThanOrEqual(r.discontinuities, 3, lossy.name)
            }
        }
    }

    /// Opus over the same network: libopus's PLC is not seamless on a pure tone (about every other concealment shows),
    /// but every discontinuity is a concealment, none is an underrun, and the delay stays bounded.
    func testOpusConcealsWithItsOwnPLC() {
        let s = Scenario(name: "all", seconds: 20, senderPpm: 200, loss: 0.01, jitterMean: 5, jitterSd: 10)
        check(s) { r, st in
            XCTAssertLessThanOrEqual(r.discontinuities, st.plc)
            XCTAssertEqual(st.underruns, 0)
            XCTAssertLessThan(r.latencyP99Ms, 30)
        }
    }

    /// Opus with copies of earlier frames (PROTOCOL.md 4, redundancy) over the lossy network: nearly every lost frame
    /// is played from its copy instead of concealed, and what libopus's PLC would have shown is gone. PCM's 5 ms
    /// frames are too large for a copy to fit a datagram: the same packets, nothing repaired.
    func testCopiesRepairWhatTheNetworkLoses() {
        let s = Scenario(name: "all", seconds: 20, senderPpm: 200, loss: 0.01, jitterMean: 5, jitterSd: 10)
        var red = s
        red.red = true
        var results: [(SimResult, Playout.Stats)] = []
        for scenario in [s, red] {
            check(scenario) { r, st in results.append((r, st)) }
        }
        let (without, plain) = results[0], (with, copies) = results[1]
        XCTAssertGreaterThan(copies.repaired, 30, "about 40 of the 4000 packets are lost: most repaired")
        XCTAssertLessThan(copies.plc, plain.plc / 4)
        XCTAssertLessThan(with.discontinuities, max(1, without.discontinuities / 4))
        XCTAssertEqual(copies.underruns, 0)
        XCTAssertLessThan(with.latencyP99Ms, 60, "the copies' wait is in the target, and no more")

        var pcm = red
        pcm.pcm = true
        check(pcm) { _, st in XCTAssertEqual(st.repaired, 0, "PCM carries no copies") }
    }

    /// Copies on a network that loses nothing change nothing: no gap, so no copy is played and the target never
    /// waits for one; what is heard is what plain Opus plays over the same arrivals, to the sample. (A sound check
    /// on a Mac once showed more concealment with copies: its sender's timer, not the copies; see the next test.)
    func testCopiesOnALosslessNetworkPlayExactlyAsPlainOpus() {
        var s = Scenario(name: "lossless, 20 ms frames, sender's timer up to 9 ms late", seconds: 20,
                         jitterMean: 0.3, jitterSd: 0.3, deviceFrames: 128)
        s.frameMs = 20
        s.timerLateMs = 9
        var red = s
        red.red = true
        let plainReceiver = PlayoutReceiver(s), redReceiver = PlayoutReceiver(red)
        let plain = Sim.run(s, plainReceiver, playout: plainReceiver.playout)
        let copies = Sim.run(red, redReceiver, playout: redReceiver.playout)
        let a = plain.stats ?? Playout.Stats(), b = copies.stats ?? Playout.Stats()
        note("opus      \(s.name): \(plain.line), plc \(a.plc)")
        note("opus+red  \(s.name): \(copies.line), plc \(b.plc), repaired \(b.repaired)")
        XCTAssertEqual(b.repaired, 0, "nothing was lost")
        XCTAssertEqual(b.plc, a.plc)
        XCTAssertEqual(b.targetMs, a.targetMs)
        XCTAssertEqual(copies.discontinuities, plain.discontinuities)
        XCTAssertEqual(copies.latencyP99Ms, plain.latencyP99Ms)
    }

    /// PCM cut from 20 ms buffers goes four 5 ms frames at a time: the first of each four waits 15 ms longer than
    /// the last, and the sender's timer was up to 9 ms late (as a sound check measured). Before (the target from
    /// packets one by one, nothing held, half a millisecond to spare) 18 were concealed in 30 s here, about one a
    /// second on the sound check; now none.
    func testPcmInFoursIsNotConcealed() {
        var s = Scenario(name: "PCM four frames at a time, timer up to 9 ms late", seconds: 30, jitterMean: 0.3,
                         deviceFrames: 128, pcm: true)
        s.sendEvery = 4
        s.timerLateMs = 9
        check(s) { r, st in
            XCTAssertEqual(st.plc, 0)
            XCTAssertEqual(st.late, 0)
            XCTAssertEqual(st.underruns, 0)
            XCTAssertEqual(r.discontinuities, 0)
            XCTAssertLessThan(r.latencyP99Ms, 35, "the four's 15 ms and the timer's 9, and not much more")
        }
    }

    /// A Wi-Fi stall of 150 ms: concealed while it lasts, the packets that come at once after it are dropped as late,
    /// and the delay is back within a second or two instead of staying 150 ms behind.
    func testAStallDoesNotLeaveTheSoundBehind() {
        let s = Scenario(name: "stall", seconds: 12, jitterMean: 1, jitterSd: 1, bursts: [(4, 0.15), (8, 0.15)],
                         pcm: true)
        check(s) { r, st in
            XCTAssertGreaterThan(st.late, 40)
            XCTAssertEqual(st.underruns, 0)
            XCTAssertLessThan(r.discontinuities, 8)
            XCTAssertLessThan(r.latencyLastMs, 40)
        }
    }

    /// A sound check's recorded arrivals played through the playout here, with a 128-frame device: what that run
    /// would have played with this playout. On demand: `LUCH_ARRIVALS=run.trace LUCH_ARRIVALS_CODEC=opus20|pcm
    /// swift test --filter testRecordedArrivals`.
    func testRecordedArrivals() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["LUCH_ARRIVALS"] != nil, "the replay is on demand")
        let trace = try String(contentsOfFile: env["LUCH_ARRIVALS"] ?? "", encoding: .utf8)
        let pcm = env["LUCH_ARRIVALS_CODEC"] == "pcm"
        var s = Scenario(name: "recorded", seconds: 400, deviceFrames: 128, pcm: pcm)
        s.frameMs = pcm ? 5 : 20
        let arrivals = Sim.recorded(trace, s)
        s.seconds = (arrivals.last?.1 ?? 1) - 0.1
        let receiver = PlayoutReceiver(s)
        if env["LUCH_SIM_TRACE"] != nil { receiver.playout.trace = { note($0) } }
        let r = Sim.run(s, receiver, playout: receiver.playout, arrivals: arrivals)
        let st = r.stats ?? Playout.Stats()
        note("replayed \(arrivals.count) packets, \(String(format: "%.1f", s.seconds)) s: \(r.line)")
        note("    plc \(st.plc) late \(st.late) underruns \(st.underruns) resyncs \(st.resyncs) " +
             "overflow \(st.overflowDropped) target \(String(format: "%.1f", st.targetMs)) ms")
    }

    /// The table of before and after, for the record: `LUCH_PLAYOUT_TABLE=1 swift test -c release -Xswiftc
    /// -enable-testing --filter testBeforeAndAfter` (a few seconds in release, minutes in debug). Nothing asserted.
    func testBeforeAndAfter() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LUCH_PLAYOUT_TABLE"] != nil, "the table is on demand")
        for pcm in [false, true] {
            for base in Self.scenarios {
                var s = base
                s.pcm = pcm
                let codec = pcm ? "pcm " : "opus"
                let new = PlayoutReceiver(s)
                let after = Sim.run(s, new, playout: new.playout)
                let mac = Sim.run(s, LegacyMacReceiver(s))
                var ios = s
                ios.deviceFrames = 240
                let phone = Sim.run(ios, LegacyIOSReceiver(ios))
                note("[\(codec)] \(s.name.padding(toLength: 22, withPad: " ", startingAt: 0))")
                note("    mac before: \(mac.line)")
                note("    ios before: \(phone.line)")
                note("    after:      \(after.line)")
                if let st = after.stats {
                    note("    after stats: underruns \(st.underruns) plc \(st.plc) late \(st.late) " +
                          "dropped \(st.dropped) repeated \(st.repeated) resyncs \(st.resyncs) " +
                          "overflow \(st.overflowDropped) target \(String(format: "%.1f", st.targetMs)) ms")
                }
                // The lossy networks again with copies of earlier frames in each packet (PCM's never fit).
                guard s.loss > 0 else { continue }
                s.red = true
                let red = PlayoutReceiver(s)
                let copies = Sim.run(s, red, playout: red.playout)
                note("    with RED:   \(copies.line)")
                if let st = copies.stats {
                    note("    RED stats:  underruns \(st.underruns) plc \(st.plc) repaired \(st.repaired) " +
                          "late \(st.late) resyncs \(st.resyncs) target \(String(format: "%.1f", st.targetMs)) ms")
                }
            }
        }
    }
}

/// Straight to stderr: the table shows as it is made, even when a run is cut short.
func note(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}
