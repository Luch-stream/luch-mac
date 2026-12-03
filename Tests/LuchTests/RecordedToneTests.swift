// What a receiver really played, recorded by LuchSoundCheck on the way to the device, through the same discontinuity
// detector and THD+N as the playout's simulations. On demand: `LUCH_TONE_WAV=out.wav swift test --filter
// RecordedToneTests`. The fade in at the start and the fade out at the end are not counted.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest

final class RecordedToneTests: XCTestCase {
    func testTheRecordedTone() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["LUCH_TONE_WAV"] != nil, "the recording is on demand")
        let path = env["LUCH_TONE_WAV"] ?? ""
        let hz = Double(env["LUCH_TONE_HZ"] ?? "") ?? Sim.tone
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        // LuchSoundCheck's own layout: a 44-byte header, then 32-bit float mono.
        XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
        let samples = data.dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let loud: (Float) -> Bool = { abs($0) > 0.01 }
        let first = try XCTUnwrap(samples.firstIndex(where: loud), "the recording is silent")
        let last = try XCTUnwrap(samples.lastIndex(where: loud))
        // A second past the fade in, a second before the end; whole 1 ms blocks from the start of the stream, which
        // the detector's phase is counted from.
        let from = (first + 48_000) / 48 * 48
        let to = max(from, last - 48_000)
        let r = Sim.analyse(Array(samples[from..<to]), tone: hz)
        let peak = samples[from..<to].reduce(Float(0)) { max($0, abs($1)) }
        note(String(format: "recorded %@: %.1f s analysed, peak %.3f, discontinuities %d, THD+N %.1f dB",
                    (path as NSString).lastPathComponent, Double(to - from) / 48_000, peak, r.discontinuities,
                    r.thdnDb))
        for e in r.events.prefix(50) {
            note(String(format: "    at %8.3f s: phase jump %+.3f rad, level %+.1f dB",
                        Double(from / 48 + e.block) / 1000, e.jump, e.db))
        }
    }
}
