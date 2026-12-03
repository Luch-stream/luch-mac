// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchMedia
import LuchProto
import CoreMedia

final class AudioTests: XCTestCase {
    func testOpusHeadUsesEncoderPreSkip() throws {
        let audio = try XCTUnwrap(OpusAudio())
        let head = audio.head
        XCTAssertEqual(head.count, 19)
        XCTAssertEqual(String(decoding: head[0..<8], as: UTF8.self), "OpusHead")
        XCTAssertEqual(head[9], 2)
        let preSkip = UInt16(head[10]) | UInt16(head[11]) << 8
        XCTAssertEqual(preSkip, audio.preSkip)
        XCTAssertGreaterThan(preSkip, 0)
        let rate = UInt32(head[12]) | UInt32(head[13]) << 8 | UInt32(head[14]) << 16 | UInt32(head[15]) << 24
        XCTAssertEqual(rate, 48_000)
    }

    func testFramesAreCutToFiveMilliseconds() throws {
        let audio = try XCTUnwrap(OpusAudio())
        var packets: [Data] = []
        audio.onPacket = { data, _ in packets.append(data) }

        audio.emit([Float](repeating: 0, count: 480), pts: .zero) // exactly 5 ms stereo
        XCTAssertEqual(packets.count, 1)

        audio.emit([Float](repeating: 0, count: 960), pts: .zero) // exactly 10 ms
        XCTAssertEqual(packets.count, 3)
        XCTAssertTrue(packets.allSatisfy { !$0.isEmpty && $0.count < 4000 })
    }

    func testPartialFrameIsBuffered() throws {
        let audio = try XCTUnwrap(OpusAudio())
        var packets: [Data] = []
        audio.onPacket = { data, _ in packets.append(data) }
        audio.emit([Float](repeating: 0, count: 300), pts: .zero) // 3.1 ms: not a whole frame
        XCTAssertEqual(packets.count, 0)
        audio.emit([Float](repeating: 0, count: 180), pts: .zero) // tops it up to 5 ms
        XCTAssertEqual(packets.count, 1)
    }

    /// A packet's pts is its first sample's time, from the buffer it came in: steady 20 ms buffers give pts 20 ms
    /// apart (they ran twice as fast once, and every receiver in a group resynced every second packet).
    func testPacketPtsFollowTheSamples() throws {
        let audio = try XCTUnwrap(OpusAudio(frameMs: 20))
        var pts: [Double] = []
        audio.onPacket = { _, t in pts.append(CMTimeGetSeconds(t) * 1000) }
        let ms20 = [Float](repeating: 0, count: 960 * 2)
        for i in 0..<5 { audio.emit(ms20, pts: CMTime(value: CMTimeValue(1000 + 20 * i), timescale: 1000)) }
        XCTAssertEqual(pts.map { $0.rounded() }, [1000, 1020, 1040, 1060, 1080])

        // Buffers that don't fall on packet edges: 30 ms each, a packet starts 10 ms into the second one.
        pts.removeAll()
        let other = try XCTUnwrap(OpusAudio(frameMs: 20))
        other.onPacket = { _, t in pts.append(CMTimeGetSeconds(t) * 1000) }
        let ms30 = [Float](repeating: 0, count: 1440 * 2)
        for i in 0..<4 { other.emit(ms30, pts: CMTime(value: CMTimeValue(500 + 30 * i), timescale: 1000)) }
        XCTAssertEqual(pts.map { $0.rounded() }, [500, 520, 540, 560, 580, 600])
    }

    /// Silence is sent like sound: a packet every 5 ms, all the same size (CBR, no DTX), so the receiver's playout
    /// sees an even stream and never takes a quiet passage for a stall. The pre-skip is the encoder's own lookahead
    /// (2.5 ms in the restricted low-delay mode), not a guessed 312.
    func testSilenceKeepsAnEvenStreamAndThePreSkipIsTheEncoders() throws {
        let audio = try XCTUnwrap(OpusAudio())
        XCTAssertEqual(audio.preSkip, 120)
        var sizes: [Int] = []
        var pts: [Double] = []
        audio.onPacket = { data, t in
            sizes.append(data.count)
            pts.append(CMTimeGetSeconds(t) * 1000)
        }
        let tone = (0..<480).flatMap { i -> [Float] in
            let v = Float(0.3 * sin(2 * Double.pi * 440 * Double(i) / 48_000)); return [v, v]
        }
        let quiet = [Float](repeating: 0, count: 480 * 2)
        for i in 0..<40 {
            audio.emit(i % 10 < 5 ? tone : quiet, pts: CMTime(value: CMTimeValue(10 * i), timescale: 1000))
        }
        XCTAssertEqual(sizes.count, 80)
        XCTAssertEqual(Set(sizes).count, 1, "CBR: silence costs as much as sound")
        XCTAssertEqual(zip(pts, pts.dropFirst()).map { ($1 - $0).rounded() }, [Double](repeating: 5, count: 79))
    }
}
