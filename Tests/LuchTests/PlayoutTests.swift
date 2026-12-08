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
        // `LUCH_SIM_EVENTS=1`: where each discontinuity, click and gap is (seconds from the start).
        if ProcessInfo.processInfo.environment["LUCH_SIM_EVENTS"] != nil {
            note("    events " + r.events.map { String(format: "%.3f s %.3f rad %.1f dB", 1 + Double($0.block) / 1000,
                                                       $0.jump, $0.db) }.joined(separator: ", "))
            note("    clicks " + r.clicks.map { String(format: "%.3f s %.1f dB", 1 + $0.at, $0.db) }
                .joined(separator: ", "))
            note("    gaps " + r.gaps.map { String(format: "%.3f s %.0f ms%@", 1 + $0.at, $0.ms, $0.soft ? "" : " hard") }
                .joined(separator: ", "))
        }
        judge(r, st)
    }

    /// No network trouble: not a click, the wait at about a cycle and a half of the device, 2 ms, and the 2 ms kept
    /// back for a splice (the delay is read anywhere in the device's cycle: up to one more).
    func testACleanNetworkPlaysWithoutADiscontinuity() {
        for pcm in [false, true] {
            check(Scenario(name: "clean", seconds: 6, pcm: pcm)) { r, st in
                XCTAssertEqual(r.discontinuities, 0)
                XCTAssertEqual(st.plc, 0)
                XCTAssertEqual(st.underruns, 0)
                XCTAssertLessThan(r.latencyP99Ms, 17.5)
                XCTAssertEqual(r.clicks.count, 0)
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
                XCTAssertLessThan(r.latencyMaxMs, 18.5)
                XCTAssertLessThan(r.latencyLastMs, 15)
                // Made up by the rate, never by whole frames: about 4 ms of 20 s (200 ppm).
                if ppm > 0 { XCTAssertGreaterThan(st.dropped, st.repeated) } else { XCTAssertGreaterThan(st.repeated, st.dropped) }
            }
        }
    }

    /// Pareto jitter (netem's 5 ms ± 10 ms), packets overtaking each other, 1 % lost, and all of it with drift: PCM
    /// is concealed from the tone's own period without a discontinuity, and the delay stays bounded: the network's
    /// part is never more than 30 ms (the slots' 95th percentile reaches it on pareto's tail), then the device's
    /// cycles, the margin and the splice's 2 ms. (It was the last 2 s's 95th percentile alone, under 30 ms in all.)
    func testABadNetworkIsConcealedWithoutADiscontinuity() {
        let networks = [
            Scenario(name: "jitter 5±10", seconds: 12, jitterMean: 5, jitterSd: 10, pcm: true),
            Scenario(name: "reordering", seconds: 12, jitterMean: 1, jitterSd: 1, swaps: 0.02, pcm: true),
            Scenario(name: "loss 1 %", seconds: 12, loss: 0.01, jitterMean: 1, jitterSd: 1, pcm: true),
            Scenario(name: "all", seconds: 20, senderPpm: -200, loss: 0.01, jitterMean: 5, jitterSd: 10, pcm: true),
        ]
        for s in networks {
            check(s) { r, st in
                // A discontinuity only where pareto's tail stalls the stream for 80 ms or more: the concealment fades
                // out, a soft gap. (The old playout dropped such a packet after a shorter concealment.)
                XCTAssertLessThanOrEqual(r.discontinuities, r.gaps.count, s.name)
                XCTAssertLessThanOrEqual(r.gaps.count, 1, s.name)
                XCTAssertEqual(r.softGaps, r.gaps.count, s.name)
                XCTAssertGreaterThan(st.plc, 0, s.name)
                XCTAssertEqual(r.clicks.count, 0, s.name)
                XCTAssertLessThan(r.latencyP99Ms, 50, s.name)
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
                XCTAssertLessThan(r.latencyP99Ms, 18, "never a packet's length more: \(clean.name)")
            }
            guard ms < 60 else { continue }
            var lossy = Scenario(name: "\(ms) ms, 2 % lost, copies", seconds: 20, loss: 0.02, jitterMean: 1,
                                 jitterSd: 1)
            lossy.frameMs = ms
            lossy.red = true
            check(lossy) { r, st in
                XCTAssertGreaterThan(st.repaired, 0, lossy.name)
                XCTAssertEqual(st.underruns, 0, lossy.name)
                XCTAssertEqual(r.clicks.count, 0, lossy.name)
                XCTAssertEqual(r.softGaps, r.gaps.count, lossy.name)
                // A 40 ms frame concealed (before copies are waited for, or a copy too late) dips as the concealment
                // fades after 30 ms: a discontinuity of a dB, not a click.
                if ms <= 20 { XCTAssertLessThanOrEqual(r.discontinuities, 3, lossy.name) }
            }
        }
    }

    /// Opus over the same network: concealed by the playout from the sound's own period (the decoder only kept in
    /// step), as PCM is: every discontinuity is a concealment, none is a click or an underrun, and the delay stays
    /// bounded (the network's part at most 30 ms). (Before December 2026 libopus's own PLC made it up, and about
    /// every other concealment showed.)
    func testOpusIsConcealedWithoutAClick() {
        let s = Scenario(name: "all", seconds: 20, senderPpm: 200, loss: 0.01, jitterMean: 5, jitterSd: 10)
        check(s) { r, st in
            XCTAssertLessThanOrEqual(r.discontinuities, st.plc)
            XCTAssertEqual(r.clicks.count, 0)
            XCTAssertEqual(r.softGaps, r.gaps.count)
            XCTAssertEqual(st.underruns, 0)
            XCTAssertLessThan(r.latencyP99Ms, 55)
        }
    }

    /// Opus with copies of earlier frames (PROTOCOL.md 4, redundancy) over the lossy network: nearly every lost frame
    /// is played from its copy instead of concealed. What is left is a stall of pareto's tail that no copy helps, the
    /// same with copies and without (a fade, no click). PCM's 5 ms frames are too large for a copy to fit a
    /// datagram: the same packets, nothing repaired.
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
        XCTAssertLessThanOrEqual(with.discontinuities, max(1, without.discontinuities / 4))
        XCTAssertEqual(with.clicks.count, 0)
        XCTAssertEqual(without.clicks.count, 0)
        XCTAssertEqual(copies.underruns, 0)
        XCTAssertLessThan(with.latencyP99Ms, 60, "the copies' wait is in the target, and no more")

        var pcm = red
        pcm.pcm = true
        check(pcm) { _, st in XCTAssertEqual(st.repaired, 0, "PCM carries no copies") }
    }

    /// A network that starts losing while the sound plays, with 4 to 5 ms of jitter (luch-recv's
    /// `a_copy_on_its_way_is_waited_for_when_losses_begin`): the frames right behind a lost one are here before its
    /// turn, its copy (two packets later) a few ms after. The target grows by the copy's wait at once, the sound
    /// follows it slowly; meanwhile the copy is waited for (stretched), not given up for a concealment and then
    /// thrown away as late. Before, 2 of the 14 lost frames whose nearest copy came were concealed while the packet
    /// behind them was here, their copy coming 0.1 to 0.8 ms later; now all 15 are played from a copy. The wait
    /// (arrival to ear, p99) goes from 21 to 34 ms: the sound reaches the target at once, a whole period over it.
    func testACopyOnItsWayIsWaitedForWhenLossesBegin() {
        for jitter in [4.0, 5.0] {
            var s = Scenario(name: "3 % lost from 5 s, jitter up to \(jitter) ms, copies", seconds: 8, loss: 0.03)
            s.lossFrom = 5
            s.jitterMaxMs = jitter
            s.red = true
            let packets = Sim.packets(s)
            let arrivals = Sim.network(packets, s)
            let came = Set(arrivals.map(\.0.seq))
            // Lost before the stats are read (at `seconds`, a frame and the wait before the last sent are played).
            let lostSeqs = packets.filter { !$0.config && !came.contains($0.seq) && $0.sent < s.seconds - 0.05 }
                .map(\.seq)
            let lost = lostSeqs.count
            // Those whose nearest copy (two packets on, for 5 ms frames) came: each is to be played from it.
            let recoverable = lostSeqs.filter { came.contains($0 &+ 2) }.count
            let receiver = PlayoutReceiver(s)
            if ProcessInfo.processInfo.environment["LUCH_SIM_TRACE"] != nil { receiver.playout.trace = { note($0) } }
            let r = Sim.run(s, receiver, playout: receiver.playout, arrivals: arrivals)
            let st = r.stats ?? Playout.Stats()
            let name = "\(s.name): \(lost) lost (\(recoverable) with the nearest copy here), repaired \(st.repaired), plc \(st.plc), stretched \(st.stretched), " +
                "late \(st.late), " +
                String(format: "arrival to ear p99 %.1f ms, target %.1f ms, ", st.audioMsP99, st.targetMs) + r.line
            note(name)
            XCTAssertGreaterThan(lost, 10, name)
            XCTAssertGreaterThanOrEqual(st.repaired * 10, lost * 8, name)
            XCTAssertGreaterThanOrEqual(st.repaired, recoverable, "a copy that came was played: \(name)")
            XCTAssertEqual(st.underruns, 0, name)
            XCTAssertEqual(st.resyncs, 0, name)
            // luch-recv's bound, 30 ms, is of its wait alone: the card's buffer comes on top. Here the wait also holds
            // the device's cycle and a half and the 2 ms kept back for a splice.
            let device = 1.5 * Double(s.deviceFrames) / Sim.rate * 1000 + 2
            XCTAssertLessThan(st.audioMsP99, 30 + device, name)
            XCTAssertLessThan(r.latencyP99Ms, 30 + device, name)
            XCTAssertEqual(r.discontinuities, 0, name)
            XCTAssertEqual(r.clicks.count, 0, name)
            XCTAssertEqual(r.softGaps, r.gaps.count, name)
        }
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

    /// Two Wi-Fi stalls of 150 ms: each is stretched over while it lasts (90 ms of it, then the concealment has faded
    /// out and the sound stops, an underrun with soft edges), and the burst after it is played, not dropped as late.
    /// Nothing of it is kept as a delay: a few seconds on the wait is what it was before. (Until December 2026 the
    /// first stall's length was held for a minute so that the second played through, at 150 ms more delay.)
    func testAStallIsStretchedOverAndNotKeptAsADelay() {
        let s = Scenario(name: "stall", seconds: 12, jitterMean: 1, jitterSd: 1, bursts: [(4, 0.15), (8, 0.15)],
                         pcm: true)
        check(s) { r, st in
            XCTAssertEqual(r.clicks.count, 0, "\(r.clicks)")
            XCTAssertEqual(r.softGaps, r.gaps.count, "every gap soft")
            XCTAssertLessThanOrEqual(st.underruns, 2, "the stalls longer than the concealment, no more")
            XCTAssertEqual(st.resyncs, 0, "nothing of the bursts is skipped at once")
            // (The sim brings a burst in by number modulo 64: the second's first two dozen come after the rest, and
            // after their turn.)
            XCTAssertLessThan(st.late, 30)
            XCTAssertLessThan(r.latencyLastMs, 30, "the network's own jitter, the device and the margin: no stall")
        }
    }

    /// Opus of 5, 10 and 20 ms with copies and without, and PCM: the cases the Wi-Fi takes run.
    static let wifiCases: [(pcm: Bool, ms: Int, red: Bool)] = [(true, 5, false)]
        + [5, 10, 20].flatMap { [(false, $0, false), (false, $0, true)] }

    /// `seconds` of the tone over a Mac's Wi-Fi (`Scenario.wifi`, seed `seed`), the sender 50 ppm fast, 4 ms on the way
    /// otherwise, a 128-frame device.
    private func wifiTake(_ c: (pcm: Bool, ms: Int, red: Bool), seconds: Double, seed: UInt64) -> (SimResult, String) {
        var s = Scenario(name: "wifi", seconds: seconds, senderPpm: 50, jitterMean: 3, jitterSd: 0.25,
                         deviceFrames: 128, pcm: c.pcm)
        s.frameMs = c.ms
        s.red = c.red
        s.wifi = seed
        let receiver = PlayoutReceiver(s)
        let name = "\(c.pcm ? "pcm " : "opus") \(c.ms) ms\(c.red ? " red" : "    ")"
        // `LUCH_SIM_TRACE="opus 10 ms red"` (seed `LUCH_SIM_TRACE_SEED`): that case's every decision.
        let env = ProcessInfo.processInfo.environment
        if env["LUCH_SIM_TRACE"] == name.trimmingCharacters(in: .whitespaces),
           env["LUCH_SIM_TRACE_SEED"].map({ $0 == "\(seed)" }) ?? true {
            receiver.playout.trace = { note($0) }
        }
        let r = Sim.run(s, receiver, playout: receiver.playout)
        let st = r.stats ?? Playout.Stats()
        let line = String(format: "%@: delay p50 %5.1f p99 %5.1f ms | clicks %3d | gaps %3d (%3d soft, %5.0f ms) | " +
                          "plc %d stretched %d accelerated %d underruns %d resyncs %d skipped %d late %d " +
                          "repaired %d target %.1f ms", name, r.latencyP50Ms, r.latencyP99Ms, r.clicks.count,
                          r.gaps.count, r.softGaps, r.gaps.map(\.ms).reduce(0, +), st.plc, st.stretched,
                          st.accelerated, st.underruns, st.resyncs, st.overflowDropped, st.late, st.repaired,
                          st.targetMs)
            + (r.clicks.isEmpty ? "" : " | clicks at " + r.clicks.map { String(format: "%.4f s %.1f dB", 1 + $0.at, $0.db) }
                .joined(separator: ", "))
        return (r, line)
    }

    /// A Mac's Wi-Fi as real runs showed it (`Scenario.wifi`: nothing through for 40 to 80 ms every 0.3 to 1.2 s, for
    /// 150 to 250 ms every 10 to 20 s, a burst after each), 60 s of PCM and of Opus in 5, 10 and 20 ms packets, with
    /// copies and without. The short stalls are waited out within the cap (30 ms) and stretched past it, what they
    /// leave behind caught up by leaving out periods; only the long ones run dry, faded. No click anywhere, every gap
    /// soft, and the wait no more than the cap's. Until December 2026 each stall's length was held for a minute: 250
    /// to 300 ms of delay (luch-recv's same test, a_wifi_that_stalls_plays_without_a_click_at_a_low_wait).
    func testAWifiThatStallsPlaysWithoutAClickAtALowWait() {
        let seconds = 60.0, seed: UInt64 = 5
        let stalls = Sim.wifi(seconds: seconds, seed: seed)
        let long = stalls.filter { $0.to - $0.from > 0.1 }.count
        note("wifi: \(stalls.count) stalls, \(long) longer than 100 ms")
        var bad: [String] = []
        for c in Self.wifiCases {
            let (r, line) = wifiTake(c, seconds: seconds, seed: seed)
            let st = r.stats ?? Playout.Stats()
            let ok = r.clicks.isEmpty && r.softGaps == r.gaps.count && r.latencyP50Ms < 55
                && st.underruns <= long + 1 && st.resyncs == 0
            note((ok ? "" : "FAILED ") + line)
            if !ok { bad.append(line + " clicks at \(r.clicks.map { String(format: "%.3f", 1 + $0.at) })") }
        }
        XCTAssert(bad.isEmpty, bad.joined(separator: "\n"))
    }

    /// The Wi-Fi takes, 150 s each over seeds 5 and 6 (`LUCH_WIFI_SEEDS=5,6,7` for others), printed:
    /// `LUCH_WIFI_TABLE=1 swift test -c release --filter testWifiTable`. Nothing asserted.
    func testWifiTable() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["LUCH_WIFI_TABLE"] != nil, "the table is on demand")
        let seeds = (env["LUCH_WIFI_SEEDS"] ?? "5,6").split(separator: ",").compactMap { UInt64($0) }
        for seed in seeds {
            for c in Self.wifiCases {
                let name = "\(c.pcm ? "pcm" : "opus") \(c.ms) ms\(c.red ? " red" : "")"
                // `LUCH_WIFI_ONLY="opus 10 ms red"`: that case alone.
                if let only = env["LUCH_WIFI_ONLY"], only != name { continue }
                note("seed \(seed) " + wifiTake(c, seconds: 150, seed: seed).1)
            }
        }
    }

    /// One packet 100 ms late in a steady stream: it is concealed (or waited for, the sound stretched while nothing
    /// came) and skipped, its turn gone, and it raises the target for no more than the 2 s it is in the jitter's
    /// window: one late slot of the 60 is not in their 95th percentile. 25 s on, the target is what the same stream
    /// without it has. Before, its lateness was held for a minute (5 ms of it).
    func testOneLatePacketIsConcealedAndNotKeptAsADelay() {
        var s = Scenario(name: "one late packet", seconds: 30, jitterMean: 0.3, jitterSd: 0.3, deviceFrames: 128,
                         pcm: true)
        let packets = Sim.packets(s)
        var arrivals = Sim.network(packets, s)
        let base = arrivals.firstIndex { $0.0.seq == packets[0].seq &+ 1000 }!
        func run(until: Double, _ arrivals: [(Packet, Double)]) -> (SimResult, Playout.Stats) {
            s.seconds = until
            let receiver = PlayoutReceiver(s)
            let r = Sim.run(s, receiver, playout: receiver.playout, arrivals: arrivals.filter { $0.1 < until })
            return (r, r.stats ?? Playout.Stats())
        }
        let plain = arrivals
        arrivals[base].1 += 0.1
        arrivals.sort { $0.1 < $1.1 }
        let (_, before) = run(until: 30, plain)
        let (r, after) = run(until: 30, arrivals)
        note("without it \(before)\nwith it \(after)\n\(r.line)")
        XCTAssertEqual(after.late, 1)
        XCTAssertEqual(after.underruns, 0)
        XCTAssertEqual(after.resyncs, 0)
        XCTAssertGreaterThanOrEqual(after.plc, 1)
        XCTAssertLessThanOrEqual(after.plc - after.stretched, 1)
        XCTAssertLessThan(after.targetMs, before.targetMs + 0.5, "not kept as a delay: as without it")
        XCTAssertEqual(r.clicks.count, 0)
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
