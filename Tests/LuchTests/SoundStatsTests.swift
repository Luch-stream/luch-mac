// The receiver's sound in `stats` (PROTOCOL.md 3, 4): arrival to ear and how far the sound trails the picture are two
// keys, as on every receiver.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchProto
@testable import LuchReceive

final class SoundStatsTests: XCTestCase {
    func testArrivalToEarAndSoundAfterPictureAreKeptApart() throws {
        let audio: [String: Any] = ["audio_ms_p50": 41.6, "audio_ms_p99": 55.0, "plc": 2]
        let s = Receiver.soundStats(audio, decodeMs: 6.2)
        XCTAssertEqual(s["audio_latency_ms"] as? Int, 42, "arrival to ear, p50")
        XCTAssertEqual(s["audio_after_video_ms"] as? Int, 35, "less the picture's own decode")
        XCTAssertEqual((s["audio"] as? [String: Any])?["plc"] as? Int, 2)

        // As a sender reads it.
        let data = try JSONSerialization.data(withJSONObject: s.merging(["t": "stats"]) { $1 })
        guard case let .stats(p) = try JSONDecoder().decode(Message.self, from: data) else {
            return XCTFail("not stats")
        }
        XCTAssertEqual(p.audio_latency_ms, 42)
        XCTAssertEqual(p.audio_after_video_ms, 35)
        XCTAssertEqual(p.audio?["plc"], .int(2))
    }

    func testThePictureSlowerThanTheSoundIsNoNegativeLag() {
        let s = Receiver.soundStats(["audio_ms_p50": 10.0], decodeMs: 25)
        XCTAssertEqual(s["audio_after_video_ms"] as? Int, 0)
    }

    func testNoNumbersYetNoKeys() {
        let s = Receiver.soundStats(["plc": 0], decodeMs: 5)
        XCTAssertNil(s["audio_latency_ms"])
        XCTAssertNil(s["audio_after_video_ms"])
        XCTAssertNotNil(s["audio"])
    }
}
