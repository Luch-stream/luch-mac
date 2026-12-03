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

    /// Two Wi-Fi stalls of 150 ms: the first is concealed while it lasts, and the packets that come at once after it
    /// are played after the concealment instead of dropped as late, so the ring holds the stall from then on; the
    /// second plays through without a concealment. (Before, both were concealed, their bursts dropped: about 30
    /// concealed and 30 late each, and the delay back at a few ms for the next to be concealed again.)
    func testAStallIsHeldAndTheNextPlaysThrough() {
        let s = Scenario(name: "stall", seconds: 12, jitterMean: 1, jitterSd: 1, bursts: [(4, 0.15), (8, 0.15)],
                         pcm: true)
        check(s) { r, st in
            XCTAssertLessThan(st.late, 5)
            XCTAssertLessThan(st.plc, 40, "the first stall's 30, and none for the second")
            XCTAssertEqual(st.underruns, 0)
            XCTAssertEqual(st.resyncs, 0, "nothing of the bursts is skipped")
            XCTAssertLessThanOrEqual(r.discontinuities, 1)
            XCTAssertGreaterThan(r.latencyLastMs, 150)
            XCTAssertLessThan(r.latencyLastMs, 180, "the stall, a packet and a few ms")
        }
    }

    /// Wi-Fi that stalls, as a Mac's did on real runs (nothing through for 40 to 420 ms every few seconds, then all of
    /// it at once; 4 ms on the way otherwise): here 80 to 250 ms every 5 to 20 s for 90 s, then 150 s without one.
    /// Opus of 5, 10 and 20 ms with copies and without, and PCM.
    ///
    /// The first stall is concealed or runs the sound dry: nothing was there to play. Its length is then held as a late
    /// packet's lateness is, so the stalls after it that are no longer are played through: no underrun, no click. The
    /// wait is no more than the longest stall of the last minute needs (or an older one's, falling at 1 ms a second
    /// once its minute is over: the ring follows it by playing 0.1 % fast, not by a skip); a minute after the last
    /// one it falls.
    func testAStallIsPlayedThroughOnceItsLengthIsHeld() {
        let until = 90.0, seed: UInt64 = 23, seconds = 240.0
        let hold = Playout.Config().holdSeconds
        let st = Sim.stalls(until: until, seed: seed)
        func length(_ i: Int) -> Double { st[i].to - st[i].from }
        // The stalls longer than any in the minute before: only these may be heard.
        let records = st.indices.filter { i in
            length(i) > (st.indices.filter { $0 < i && st[i].to - st[$0].to < hold }.map(length).max() ?? 0)
        }
        // The longest of the last minute's stalls, held after the last.
        let last = st[st.count - 1]
        let heldIndex = st.indices.filter { last.to - st[$0].to < hold }.max { length($0) < length($1) }!
        let held = length(heldIndex)
        let config = Playout.Config()
        // What may still be held a second after the last stall: the longest of the minute before, or an older one
        // falling.
        let holding = st.indices.map {
            length($0) - config.holdFall * max(0, last.to + 1 - st[$0].to - hold)
        }.max()!
        note("stalls: " + st.map { String(format: "%.2f s %.0f ms", $0.from, ($0.to - $0.from) * 1000) }
            .joined(separator: ", "))
        var cases: [(pcm: Bool, ms: Int, red: Bool)] = [(true, 5, false)]
        for ms in [5, 10, 20] { cases += [(false, ms, false), (false, ms, true)] }
        var bad: [String] = []
        for (index, c) in cases.enumerated() {
            var s = Scenario(name: "stalls", seconds: seconds, senderPpm: 50, jitterMean: 3, jitterSd: 0.25, pcm: c.pcm)
            s.frameMs = c.ms
            s.red = c.red
            s.stalls = (until, seed)
            let receiver = PlayoutReceiver(s)
            // `LUCH_SIM_TRACE=<case>`: that case's every decision (0 is PCM, then 5, 10, 20 ms Opus, each plain and
            // with copies).
            if ProcessInfo.processInfo.environment["LUCH_SIM_TRACE"] == "\(index)" {
                receiver.playout.trace = { note($0) }
            }
            var dry: [Double] = []
            var runs = 0
            // The target after the last stall, before the hold of the longest one ends, and at the end.
            let marks = [last.to + 1, st[heldIndex].to + hold - 1, seconds - 0.05]
            var targets = [Double](repeating: 0, count: marks.count)
            let r = Sim.run(s, receiver, playout: receiver.playout) { now in
                let u = receiver.playout.stats().underruns
                if u > runs {
                    runs = u
                    dry.append(now)
                }
                for k in marks.indices where targets[k] == 0 && now >= marks[k] {
                    targets[k] = receiver.playout.target * 1000
                }
            }
            let st2 = r.stats ?? Playout.Stats()
            // Within a stall that was the longest of its minute, or just after it (as long as the sound is behind).
            let inRecord = { (t: Double) in records.contains { t > st[$0].from && t < st[$0].to + 0.35 } }
            let strayDry = dry.filter { $0 > 3 && $0 < seconds && !inRecord($0) }
            let clicks = r.events.map { 1 + Double($0.block) / 1000 }
            let strayClicks = clicks.filter { $0 > 3 && !inRecord($0) }
            let line = String(format: "%@ %d ms%@: %d stalls, %d longest of their minute | %@ | underruns %d " +
                              "(stray %d), clicks stray %d, resyncs %d, plc %d | target %.1f ms after the last " +
                              "stall (longest of the minute %.1f, held %.1f), %.1f as the hold ends, %.1f at the end",
                              c.pcm ? "pcm" : "opus", c.ms, c.red ? " with copies" : "", st.count, records.count,
                              r.line, st2.underruns, strayDry.count, strayClicks.count, st2.resyncs, st2.plc,
                              targets[0], held * 1000, holding * 1000, targets[1], targets[2])
            let packet = Double(c.ms)
            let ok = strayDry.isEmpty && strayClicks.isEmpty
                // It covers the longest stall, and not much more: a packet (the stall may have begun as one was
                // sent), the jitter's few ms, the device and the margin; with copies, the wait for one.
                && targets[0] > held * 1000 && targets[0] < holding * 1000 + packet + 15 + (c.red ? 20 : 0)
                && targets[1] > held * 1000
                && targets[2] < targets[1] - 50
            note((ok ? "" : "FAILED ") + line + (ok ? "" : " (underruns at \(dry), clicks at \(clicks))"))
            if !ok { bad.append(line) }
        }
        XCTAssert(bad.isEmpty, bad.joined(separator: "\n"))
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
