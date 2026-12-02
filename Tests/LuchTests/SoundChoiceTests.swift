// Which sound a receiver gets and at what rate: raw PCM for one without an Opus decoder (the iOS app), the automatic
// bitrates, and PCM's frames.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreMedia
@testable import LuchEngine
import LuchMedia
import LuchProto
@testable import LuchReceive
import LuchReceiveUI
import XCTest

final class SoundChoiceTests: XCTestCase {
    private func caps(audio: [String]) -> ReceiverCaps {
        ReceiverCaps(welcome: message([
            "t": "welcome", "name": "tv", "model": "m", "max": "1920x1080", "modes": ["mirror"],
            "decoders": ["video/avc"],
            "hw": ["video": ["video/avc": ["decoder": "a", "max": "1920x1080", "1080p60": true]],
                   "audio": audio, "display": ["type": "tv", "modes": ["1920x1080@60"]]],
        ]))!
    }

    func testTheReceiversOwnOrderPicksTheSound() {
        XCTAssertEqual(caps(audio: ["audio/opus"]).audioCodec, "audio/opus")
        XCTAssertEqual(caps(audio: ["audio/pcm"]).audioCodec, "audio/pcm", "the iOS app has no Opus decoder")
        XCTAssertEqual(caps(audio: ["audio/pcm", "audio/opus"]).audioCodec, "audio/pcm")
        XCTAssertEqual(caps(audio: ["audio/aac", "audio/opus"]).audioCodec, "audio/opus")
        XCTAssertNil(caps(audio: []).audioCodec)
    }

    func testThePersonsFormatWinsWhenTheReceiverPlaysIt() {
        let both = ["audio/opus", "audio/pcm"]
        XCTAssertEqual(SoundFormat.auto.pick(both), "audio/opus", "auto: the receiver's order")
        XCTAssertEqual(SoundFormat.pcm.pick(both), "audio/pcm")
        XCTAssertEqual(SoundFormat.opus.pick(["audio/pcm", "audio/opus"]), "audio/opus")
        XCTAssertEqual(SoundFormat.opus.pick(["audio/pcm"]), "audio/pcm", "a choice it cannot play falls back")
        XCTAssertEqual(SoundFormat.pcm.pick(["audio/opus"]), "audio/opus")
        XCTAssertNil(SoundFormat.pcm.pick(["audio/aac"]))
        XCTAssertEqual(caps(audio: both).audioCodec(.pcm), "audio/pcm")
        XCTAssertEqual(caps(audio: both).audioCodec, "audio/opus")
    }

    func testAGroupAgreesOnOneFormat() {
        let both = ["audio/pcm", "audio/opus"], opus = ["audio/opus"], pcm = ["audio/pcm"]
        XCTAssertEqual(SoundFormat.auto.agree([both, opus]), "audio/opus", "the one every member plays")
        XCTAssertEqual(SoundFormat.auto.agree([both, pcm]), "audio/pcm")
        XCTAssertEqual(SoundFormat.auto.agree([opus, pcm]), "audio/opus", "none in common: the first one's best")
        XCTAssertEqual(SoundFormat.pcm.agree([opus, both]), "audio/opus", "PCM chosen, the first has none")
        XCTAssertEqual(SoundFormat.opus.agree([both, both]), "audio/opus", "a choice all play wins the order")
        XCTAssertEqual(SoundFormat.auto.agree([["audio/aac"], pcm]), "audio/pcm", "one that plays nothing has no say")
        XCTAssertNil(SoundFormat.auto.agree([]))
    }

    func testTheChoiceIsKeptPerReceiverWithADefault() throws {
        let suite = "luch.test.soundFormat.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SyncStore(defaults: defaults)
        XCTAssertEqual(store.defaultSoundFormat, .auto)
        XCTAssertNil(store.soundFormat("tv"))
        store.defaultSoundFormat = .pcm
        XCTAssertEqual(store.effectiveSoundFormat("tv"), .pcm, "the default")
        store.setSoundFormat(.opus, for: "tv")
        XCTAssertEqual(store.effectiveSoundFormat("tv"), .opus, "its own")
        XCTAssertEqual(store.effectiveSoundFormat("other"), .pcm)
        store.setSoundFormat(nil, for: "tv")
        XCTAssertEqual(store.effectiveSoundFormat("tv"), .pcm, "back to the default")
    }

    func testThisMacListsPCMAndPutsItFirstWhenPreferred() {
        XCTAssertEqual(MacReceiver.audioCodecs(preferPCM: false), ["audio/opus", "audio/pcm"])
        XCTAssertEqual(MacReceiver.audioCodecs(preferPCM: true), ["audio/pcm", "audio/opus"])
    }

    func testALostPCMFrameFadesInsteadOfClicking() {
        XCTAssertEqual(PcmFrames.samples([0xff, 0x7f, 0x00, 0x80, 0x00, 0x40, 0x01]), [32767 / 32768, -1, 0.5],
                       "little-endian, an odd byte dropped")
        let last = [Float](repeating: 0.8, count: 480) // 240 stereo frames, 5 ms
        let out = PcmFrames.fadeOut(last)
        XCTAssertEqual(out.count, last.count, "the lost frame's length")
        XCTAssertEqual(out[0], 0.8, accuracy: 1e-6, "it starts where the sound was")
        XCTAssertEqual(out[1], out[0], "both channels alike")
        XCTAssertEqual(out[478], 0, "and ends in silence")
        XCTAssertTrue(zip(out, out.dropFirst(2)).allSatisfy { $0 >= $1 }, "never rising")
        let next = PcmFrames.fadeIn([Float](repeating: 0.5, count: 480))
        XCTAssertEqual(next[0], 0)
        XCTAssertEqual(next[2 * 24], 0.25, accuracy: 1e-6, "half way at 0.5 ms")
        XCTAssertEqual(next[2 * 48], 0.5, "untouched after 1 ms")
        XCTAssertTrue(PcmFrames.fadeOut([]).isEmpty)
    }

    func testAReceiverWithPCMOnlyStillGetsSound() {
        let options = MirrorOptions()
        XCTAssertTrue(CodecPlanner.plan(caps: caps(audio: ["audio/pcm"]), receiverID: nil, options: options).audio)
        XCTAssertFalse(CodecPlanner.plan(caps: caps(audio: []), receiverID: nil, options: options).audio)
    }

    func testTheStartSaysWhichSound() {
        let block = AudioMode.on.startBlock(limits: [], frameMs: 5, codec: "audio/pcm")
        XCTAssertEqual(block?.codec, "audio/pcm")
        XCTAssertEqual(block?.frame_ms, 5)
        XCTAssertEqual(AudioMode.on.startBlock(limits: [], frameMs: 20)?.codec, "audio/opus")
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
