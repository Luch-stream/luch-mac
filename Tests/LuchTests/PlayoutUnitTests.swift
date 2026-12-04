// The playout's parts one by one: the ring, the opus head, the PCM concealment, the audio thread's fades.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import XCTest
import LuchAudio
import LuchMedia
@testable import LuchPlayout
import LuchProto
import LuchReceive

final class PlayoutUnitTests: XCTestCase {
    func testRingWrapsAndNeverOverwritesWhatIsUnread() {
        let ring = AudioRing(channels: 2, minimumFrames: 1000)
        XCTAssertEqual(ring.capacity, 1024)
        var out = [Float](repeating: 0, count: 2048 * 2)
        var next: Float = 0
        var expected: Float = 0
        for _ in 0..<50 {
            let chunk = (0..<700).flatMap { i -> [Float] in let v = next + Float(i); return [v, -v] }
            let took = chunk.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: 700) }
            next += Float(took)
            XCTAssertLessThanOrEqual(ring.available, ring.capacity)
            let n = min(ring.available, 600)
            out.withUnsafeMutableBufferPointer { ring.peek(offset: 0, into: $0.baseAddress!, frames: n) }
            ring.advance(n)
            for f in 0..<n {
                XCTAssertEqual(out[2 * f], expected)
                XCTAssertEqual(out[2 * f + 1], -expected)
                expected += 1
            }
        }
    }

    func testTheSameOpusHeadAgainKeepsTheDecoder() throws {
        let codec = OpusCodec()
        let head = Proto.opusHead(preSkip: 312)
        XCTAssertTrue(codec.configure(head: head))
        // The sender repeats it with every video IDR: a new decoder would cut the pre-skip again, a click each time.
        XCTAssertFalse(codec.configure(head: head))
        XCTAssertTrue(codec.configure(head: Proto.opusHead(preSkip: 120)))
        XCTAssertEqual(codec.preSkip, 120)
    }

    /// A packet that never came is told to the decoder, which is given the last packet again, unheard: the one after
    /// the gap decodes at its own length, carrying the tone on.
    func testOpusPreSkipIsDroppedOnceAndALossKeepsTheDecoderInStep() throws {
        let sender = try XCTUnwrap(OpusAudio())
        var packets: [[UInt8]] = []
        sender.onPacket = { data, _ in packets.append([UInt8](data)) }
        let tone = (0..<(240 * 4)).flatMap { i -> [Float] in
            let v = Float(0.5 * sin(2 * Double.pi * 997 * Double(i) / 48_000)); return [v, v]
        }
        sender.emit(tone, pts: .zero)
        let codec = OpusCodec()
        codec.configure(head: [UInt8](sender.head))
        var out: [Float] = []
        XCTAssertEqual(codec.decode(packets[0], into: &out), 240 - Int(sender.preSkip))
        XCTAssertEqual(codec.decode(packets[1], into: &out), 240)
        codec.lost()
        XCTAssertEqual(codec.decode(packets[3], into: &out), 240)
        XCTAssertGreaterThan(out[0..<480].map(abs).max() ?? 0, 0.1, "the tone goes on after the gap")
    }

    /// A tone of `hz` in 5 ms PCM packets through the playout (a 128-frame device, the network looking in every ms),
    /// packets `lost` never coming, those in `late` coming `lateMs` late: the left channel of what was played.
    private func playTone(hz: Double, lost: Set<Int> = [], late: Set<Int> = [], lateMs: Double = 0) -> [Float] {
        let playout = Playout(codec: PcmCodec())
        playout.deviceFrames = 128
        func frame(_ k: Int) -> [UInt8] {
            (0..<240).flatMap { i -> [UInt8] in
                let v = Int16(16384 * sin(2 * Double.pi * hz * Double(k * 240 + i) / 48_000))
                let u = UInt16(bitPattern: v)
                return [UInt8(u & 0xff), UInt8(u >> 8), UInt8(u & 0xff), UInt8(u >> 8)]
            }
        }
        var arrivals: [(at: Double, k: Int)] = (0..<600).filter { !lost.contains($0) }.map {
            (Double($0) * 0.005 + 0.001 + (late.contains($0) ? lateMs / 1000 : 0), $0)
        }
        arrivals.sort { $0.at < $1.at }
        var out = [Float](repeating: 0, count: 256)
        var played: [Float] = []
        var rendered = 0.0
        var next = 0
        for ms in 0..<3000 {
            let now = Double(ms) / 1000
            while next < arrivals.count, arrivals[next].at <= now {
                let k = arrivals[next].k
                playout.push(seq: UInt32(k), pts: UInt32(k * 5000), packet: frame(k), now: arrivals[next].at)
                next += 1
            }
            playout.tick(now: now)
            while rendered + 128.0 / 48_000 <= now {
                out.withUnsafeMutableBufferPointer { playout.render(frames: 128, into: $0.baseAddress!) }
                played += stride(from: 0, to: 256, by: 2).map { out[$0] }
                rendered += 128.0 / 48_000
            }
        }
        return played
    }

    /// A lost frame of a tone, with the next one here, is concealed for its length from the tone's own period, and
    /// skipped: no dip, no phase jump, no click. Notes whose period is no whole number of samples too: the lag is
    /// found to a twentieth of a sample (a whole-sample lag misses by up to half a sample: 0.065 rad at 1 kHz).
    func testALostFrameIsConcealedFromTheTonesPeriod() {
        for hz in [261.63, 440, 523.25, 997, 1234.5, 1760, 2093] {
            let played = playTone(hz: hz, lost: [200, 300, 301])
            let r = Sim.analyse(Array(played[48_000..<(played.count - 9600)]), tone: hz)
            XCTAssertEqual(r.discontinuities, 0, "\(hz) Hz: \(r.events)")
            XCTAssertEqual(r.clicks.count, 0, "\(hz) Hz: \(r.clicks)")
            XCTAssertEqual(r.gaps.count, 0, "\(hz) Hz")
            XCTAssertLessThan(r.thdnDb, -30, "\(hz) Hz")
        }
    }

    /// Nothing at all for 30 ms (a stall: the packets of it come together at its end): the sound is stretched a
    /// period at a time meanwhile, what comes is played, and what that added is caught up by leaving out periods.
    /// No click, no gap; a stretch or a period left out moves the tone's phase over a cross-fade, not at once.
    func testAStallIsStretchedOverAndCaughtUp() {
        for hz in [440, 997, 1234.5] {
            let stall = Set(300..<306)
            let played = playTone(hz: hz, late: stall, lateMs: 30)
            let r = Sim.analyse(Array(played[48_000..<(played.count - 9600)]), tone: hz)
            XCTAssertEqual(r.clicks.count, 0, "\(hz) Hz: \(r.clicks)")
            XCTAssertEqual(r.gaps.count, 0, "\(hz) Hz")
        }
    }

    /// luch-latency's click and gap detector (Sim.clicksAndGaps): silence cut in at once is a gap with clicks at its
    /// edges; the same faded out and in over 5 ms is a soft gap with none, and a fade of 1 ms none either. A phase
    /// jump of 0.3 rad at once is a click, the same jump over a cross-fade of 5 ms is not.
    func testACutIsAClickAndAFadeIsASoftGap() {
        let w = 2 * Double.pi * 997 / 48_000
        func sine(_ n: Int, jump: (Int) -> Double = { _ in 0 }) -> [Float] {
            (0..<n).map { Float(0.5 * sin(w * Double($0) + jump($0))) }
        }
        var cut = sine(48_000 * 4)
        for i in 96_010..<96_970 { cut[i] = 0 }
        var r = Sim.analyse(cut)
        XCTAssertEqual(r.clicks.count, 2)
        XCTAssertEqual(r.gaps.count, 1)
        XCTAssertEqual(r.softGaps, 0)
        for fade in [240, 48] {
            var x = sine(48_000 * 4)
            let (a, b) = (96_010, 96_010 + 2 * fade + 480)
            for i in 0..<(b - a) {
                let g = i < fade ? 1 - Double(i) / Double(fade)
                    : i >= b - a - fade ? Double(i - (b - a - fade)) / Double(fade) : 0
                x[a + i] *= Float(g)
            }
            r = Sim.analyse(x)
            XCTAssertEqual(r.clicks.count, 0, "\(fade)")
            XCTAssertEqual(r.gaps.count, 1, "\(fade)")
            XCTAssertEqual(r.softGaps, 1, "\(fade)")
        }
        r = Sim.analyse(sine(48_000 * 3) { $0 < 96_013 ? 0 : 0.3 })
        XCTAssertEqual(r.clicks.count, 1, "a phase jump at once")
        r = Sim.analyse(sine(48_000 * 3) { 0.3 * min(1, max(0, Double($0 - 96_013) / 240)) })
        XCTAssertEqual(r.clicks.count, 0, "the same jump over a cross-fade")
    }

    /// The audio thread: an empty ring ramps down from the last sample (no step) and the sound fades back in.
    func testAnEmptyRingFadesInsteadOfClicking() {
        let playout = Playout(codec: PcmCodec())
        playout.deviceFrames = 128
        let level: Int16 = 16384
        let packet = (0..<240).flatMap { _ -> [UInt8] in
            let u = UInt16(bitPattern: level)
            return [UInt8(u & 0xff), UInt8(u >> 8), UInt8(u & 0xff), UInt8(u >> 8)]
        }
        var t = 0.0
        for seq in 0..<4 {
            playout.push(seq: UInt32(seq), pts: UInt32(seq * 5000), packet: packet, now: t)
            t += 0.005
        }
        var out = [Float](repeating: 0, count: 4096 * 2)
        var played: [Float] = []
        for _ in 0..<20 {
            out.withUnsafeMutableBufferPointer { playout.render(frames: 128, into: $0.baseAddress!) }
            played += stride(from: 0, to: 256, by: 2).map { out[$0] }
        }
        // No step larger than a 3 ms ramp's from full level.
        let steps = zip(played, played.dropFirst()).map { abs($1 - $0) }
        XCTAssertLessThan(steps.max() ?? 1, 0.5 / 100)
        XCTAssertEqual(playout.stats().underruns, 1)
    }

    /// Packets that come together are one arrival, as late as the first of them: four 5 ms frames at a time, the
    /// first 15 ms older than the last, are all 15 ms late, not 0, 5, 10 and 15 (whose 95th percentile, over the
    /// packets, would be the firsts' 80th).
    func testPacketsThatComeTogetherAreOneArrival() {
        let window = JitterWindow(seconds: 2)
        for burst in 0..<100 {
            let at = Double(burst) * 0.02 + (burst % 10 == 0 ? 0.004 : 0)
            for k in 0..<4 { window.add(at: at + Double(k) * 0.00005, offset: at - Double(burst * 4 + k) * 0.005) }
        }
        XCTAssertEqual(window.lateness(quantile: 0.5), 0.015, accuracy: 0.0001)
        XCTAssertEqual(window.lateness(quantile: 0.95), 0.019, accuracy: 0.0001, "the late tenth, whole")
    }

    /// A device that runs dry before the first packet starts the sound once: the second packet must not put in
    /// silence and fade in again (a dip a few ms into every start).
    func testADeviceThatRanDryFirstStartsTheSoundOnce() {
        let playout = Playout(codec: PcmCodec())
        playout.deviceFrames = 128
        var starts = 0
        playout.trace = { if $0.hasPrefix("start") { starts += 1 } }
        var out = [Float](repeating: 0, count: 128 * 2)
        out.withUnsafeMutableBufferPointer { playout.render(frames: 128, into: $0.baseAddress!) }
        let packet = [UInt8](repeating: 0, count: 960)
        playout.push(seq: 0, pts: 0, packet: packet, now: 0)
        playout.push(seq: 1, pts: 5000, packet: packet, now: 0.005)
        XCTAssertEqual(starts, 1)
    }

    /// What waited in the socket while the device started: only the decoder's config and the newest frame are
    /// played, and the socket is not waited on once it is empty.
    func testASinkStartsFromTheNewestFrameOfTheBacklog() throws {
        let rx = socket(AF_INET, SOCK_DGRAM, 0), tx = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(tx) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = Darwin.bind(rx, $0, len)
                _ = getsockname(rx, $0, &len)
                _ = connect(tx, $0, len)
            }
        }
        func send(seq: UInt32, flags: PacketFlags, _ body: [UInt8]) {
            let d = Proto.header(kind: .audio, flags: flags, shard: 0, shards: 1, seq: seq, ptsUS: seq * 5000,
                                 frameLen: UInt32(body.count), hostLat: 0) + body
            _ = d.withUnsafeBytes { Darwin.send(tx, $0.baseAddress, d.count, 0) }
        }
        send(seq: 0, flags: .config, Array("OpusHead".utf8) + [UInt8](repeating: 1, count: 11))
        for seq in 1...5 { send(seq: UInt32(seq), flags: [], [UInt8](repeating: UInt8(seq), count: 40)) }
        let input = AudioInput(fd: rx)
        defer { input.close() }
        usleep(20_000)
        let start = input.backlog()
        XCTAssertEqual(start.map(\.isConfig), [true, false])
        XCTAssertEqual(start.last?.seq, 5)
        let began = Date()
        XCTAssertTrue(input.backlog().isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.1, "a quiet socket is waited on 2 ms, no more")
    }

    func testStatsAreReadyForTheReceiversMessage() {
        let json = Playout.Stats().json
        for key in ["underruns", "overflow_dropped", "plc", "dropped", "repeated", "audio_ms_p50", "audio_ms_p99"] {
            XCTAssertNotNil(json[key], key)
        }
    }
}
