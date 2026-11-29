// Which sound a receiver gets and at what rate: raw PCM for one without an Opus decoder (the iOS app), the automatic
// bitrates, and PCM's frames.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
@testable import LuchEngine
import LuchMedia
import LuchProto
import XCTest

final class SoundChoiceTests: XCTestCase {
    private func caps(audio: [String]) -> ReceiverCaps {
        ReceiverCaps(welcome: [
            "t": "welcome", "name": "tv", "model": "m", "max": "1920x1080", "modes": ["mirror"],
            "decoders": ["video/avc"],
            "hw": ["video": ["video/avc": ["decoder": "a", "max": "1920x1080", "1080p60": true]],
                   "audio": audio, "display": ["type": "tv", "modes": ["1920x1080@60"]]],
        ])!
    }

    func testTheReceiversOwnOrderPicksTheSound() {
        XCTAssertEqual(caps(audio: ["audio/opus"]).audioCodec, "audio/opus")
        XCTAssertEqual(caps(audio: ["audio/pcm"]).audioCodec, "audio/pcm", "the iOS app has no Opus decoder")
        XCTAssertEqual(caps(audio: ["audio/pcm", "audio/opus"]).audioCodec, "audio/pcm")
        XCTAssertEqual(caps(audio: ["audio/aac", "audio/opus"]).audioCodec, "audio/opus")
        XCTAssertNil(caps(audio: []).audioCodec)
    }

    func testAReceiverWithPCMOnlyStillGetsSound() {
        let options = MirrorOptions()
        XCTAssertTrue(CodecPlanner.plan(caps: caps(audio: ["audio/pcm"]), receiverID: nil, options: options).audio)
        XCTAssertFalse(CodecPlanner.plan(caps: caps(audio: []), receiverID: nil, options: options).audio)
    }

    func testTheStartSaysWhichSound() {
        let block = AudioMode.on.startBlock(limits: [], frameMs: 5, codec: "audio/pcm")
        XCTAssertEqual(block?["codec"] as? String, "audio/pcm")
        XCTAssertEqual(block?["frame_ms"] as? Int, 5)
        XCTAssertEqual(AudioMode.on.startBlock(limits: [], frameMs: 20)?["codec"] as? String, "audio/opus")
    }

    func testPCMFramesAreFiveMillisecondsOfLittleEndianSamples() throws {
        let pcm = try XCTUnwrap(OpusAudio(frameMs: 20, pcm: true))
        XCTAssertEqual(pcm.frameMs, 5, "one frame per datagram")
        XCTAssertEqual(pcm.codec, "audio/pcm")
        XCTAssertFalse(pcm.needsHead)
        XCTAssertTrue(pcm.head.isEmpty)
        var packets: [Data] = []
        pcm.onPacket = { d, _ in packets.append(d) }
        var samples = [Float](repeating: 0, count: 480)
        samples[0] = 1
        samples[1] = -1
        samples[2] = 0.5
        pcm.emit(samples, pts: .zero)
        XCTAssertEqual(packets.count, 1)
        let p = try XCTUnwrap(packets.first)
        XCTAssertEqual(p.count, 960, "240 stereo samples of 2 bytes")
        XCTAssertLessThan(p.count, Proto.shardSize)
        XCTAssertEqual(Int16(littleEndian: p.withUnsafeBytes { $0.load(fromByteOffset: 0, as: Int16.self) }), 32767)
        XCTAssertEqual(Int16(littleEndian: p.withUnsafeBytes { $0.load(fromByteOffset: 2, as: Int16.self) }), -32767)
        XCTAssertEqual(Int16(littleEndian: p.withUnsafeBytes { $0.load(fromByteOffset: 4, as: Int16.self) }), 16383)
    }

    func testATestToneIsAWholeNumberOfFrames() throws {
        let opus = try XCTUnwrap(OpusAudio(frameMs: 10))
        XCTAssertEqual(opus.tone(ms: 150, pts: .zero).count, 15)
    }

    func testAutomaticBitrates() {
        XCTAssertEqual(AutoBitrate.videoKbps(width: 1920, height: 1080, fps: 60, codec: .hevc), 20_000)
        XCTAssertEqual(AutoBitrate.videoKbps(width: 1920, height: 1080, fps: 60, codec: .h264), 25_000)
        XCTAssertEqual(AutoBitrate.videoKbps(width: 3840, height: 2160, fps: 60, codec: .hevc), 40_000,
                       "4K: twice 1080p, not four times")
        XCTAssertEqual(AutoBitrate.videoKbps(width: 640, height: 360, fps: 30, codec: .hevc), 3_000, "the floor")
        XCTAssertEqual(AutoBitrate.audioBps(channels: 2, frameMs: 20), 96_000)
        var o = MirrorOptions()
        o.audioBitrate = 0
        o.audioFrameMs = 20
        XCTAssertEqual(o.audioBps, 96_000)
        o.audioBitrate = 64_000
        XCTAssertEqual(o.audioBps, 64_000)
        o.bitrate = 0
        let plan = CodecPlan(codec: .hevc, width: 1920, height: 1080, fps: 30, audio: true, reason: "")
        XCTAssertEqual(o.videoKbps(plan), 10_000)
        o.bitrate = 12_000
        XCTAssertEqual(o.videoKbps(plan), 12_000)
    }
}
