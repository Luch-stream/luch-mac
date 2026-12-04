// The playout's parts one by one: the ring, the opus head, the PCM concealment, the audio thread's fades.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchAudio
import LuchMedia
import LuchPlayout
import LuchProto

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

    func testOpusPreSkipIsDroppedOnceAndConcealmentKeepsTheFrameLength() throws {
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
        XCTAssertEqual(codec.conceal(frames: 240, into: &out), 240)
        XCTAssertGreaterThan(out[0..<480].map(abs).max() ?? 0, 0.1, "PLC carries the tone on")
    }

    /// A lost PCM frame of a tone is made up from its period: no dip, no phase jump where it ends.
    func testPcmConcealmentCarriesAToneOn() {
        let codec = PcmCodec()
        func frame(_ k: Int) -> [UInt8] {
            (0..<240).flatMap { i -> [UInt8] in
                let v = Int16(16384 * sin(2 * Double.pi * 997 * Double(k * 240 + i) / 48_000))
                let u = UInt16(bitPattern: v)
                return [UInt8(u & 0xff), UInt8(u >> 8), UInt8(u & 0xff), UInt8(u >> 8)]
            }
        }
        var out: [Float] = []
        var left: [Float] = []
        for k in 0..<40 {
            let n = k == 20 ? codec.conceal(frames: 240, into: &out) : codec.decode(frame(k), into: &out)
            left += stride(from: 0, to: n * 2, by: 2).map { out[$0] }
        }
        let r = Sim.analyse(Array(left[960...]))
        XCTAssertEqual(r.discontinuities, 0)
        XCTAssertLessThan(r.thdnDb, -30)
    }

    /// Notes whose period is no whole number of samples: the concealment matches at a fraction of a sample, so the
    /// tone goes on without a phase step where the made-up frame starts or ends (a whole-sample lag misses by up to
    /// half a sample: 0.065 rad at 1 kHz). What Linux's sound path test found (luch-linux 7b6bd8c).
    func testPcmConcealmentMatchesAtAFractionOfASample() {
        var worst = 0.0
        for hz in [261.63, 440, 523.25, 997, 1234.5, 1760, 2093] {
            let codec = PcmCodec()
            func frame(_ k: Int) -> [UInt8] {
                (0..<240).flatMap { i -> [UInt8] in
                    let v = Int16(16384 * sin(2 * Double.pi * hz * Double(k * 240 + i) / 48_000))
                    let u = UInt16(bitPattern: v)
                    return [UInt8(u & 0xff), UInt8(u >> 8), UInt8(u & 0xff), UInt8(u >> 8)]
                }
            }
            var out: [Float] = []
            var left: [Float] = []
            for k in 0..<40 {
                let n = k == 20 ? codec.conceal(frames: 240, into: &out) : codec.decode(frame(k), into: &out)
                left += stride(from: 0, to: n * 2, by: 2).map { out[$0] }
            }
            // Against the tone itself: how far the made-up frame and the one after it are from it.
            let truth = (0..<left.count).map { Float(0.5 * sin(2 * Double.pi * hz * Double($0) / 48_000)) }
            let error = (4800..<5280).map { Double(abs(left[$0] - truth[$0])) }.max() ?? 1
            worst = max(worst, error)
            XCTAssertEqual(Sim.analyse(Array(left[960...]), tone: hz).discontinuities, 0, "\(hz) Hz")
        }
        note("concealment: worst error against the tone \(String(format: "%.4f", worst)) of 0.5")
        XCTAssertLessThan(worst, 0.01, "within 1 % of full scale, in the made-up frame and the next")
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

    func testStatsAreReadyForTheReceiversMessage() {
        let json = Playout.Stats().json
        for key in ["underruns", "overflow_dropped", "plc", "dropped", "repeated", "audio_ms_p50", "audio_ms_p99"] {
            XCTAssertNotNil(json[key], key)
        }
    }
}
