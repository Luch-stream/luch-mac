// Cast Streaming (mirroring to a Chromecast without Luch): the packet, RTCP and AES-CTR code against Open Screen's
// test bytes and NIST SP 800-38A, the sender's rules, AAC with ADTS, and whole sessions against the fake Chromecast's
// mirroring receiver (FakeCastMirror.swift). The cases and vectors are luchd's (luch-linux luchd/src/tv/cast_stream/
// and tv/tests.rs `cast_mirroring`), so both senders agree.
// SPDX-License-Identifier: GPL-3.0-or-later
import AudioToolbox
import Foundation
import XCTest
@testable import LuchTV

final class CastStreamTests: XCTestCase {
    func hex(_ s: String) -> [UInt8] {
        stride(from: 0, to: s.count, by: 2).map {
            UInt8(s[s.index(s.startIndex, offsetBy: $0)..<s.index(s.startIndex, offsetBy: $0 + 2)], radix: 16)!
        }
    }

    // MARK: - AES-CTR

    /// NIST SP 800-38A, F.5.1 CTR-AES128.Encrypt: frame 0 leaves the mask as the initial counter block.
    func testFrameZeroIsTheNISTCounterModeVector() {
        let c = FrameCipher(key: hex("2b7e151628aed2a6abf7158809cf4f3c"), mask: hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"))
        let plain = hex("6bc1bee22e409f96e93d7e117393172a" + "ae2d8a571e03ac9c9eb76fac45af8e51"
            + "30c81c46a35ce411e5fbc1191a0a52ef" + "f69f2445df4f9b17ad2b417be66c3710")
        let want = hex("874d6191b620e3261bef6864990db6ce" + "9806f66b7970fdff8617187bb9fffdff"
            + "5ae4df3edbd5d35e5b4f09020db03eab" + "1e031dda2fbe03d1792170a0f3009cee")
        var data = plain
        c.apply(0, &data)
        XCTAssertEqual(data, want)
        // Block 2's counter (..fdff00) carried from the last byte into the one before: a 128-bit count.
        c.apply(0, &data)
        XCTAssertEqual(data, plain)
        // A part of a block (the last of a frame) uses the start of its key stream.
        var short = Array(plain[0..<20])
        c.apply(0, &short)
        XCTAssertEqual(short, Array(want[0..<20]))
    }

    /// The frame id is XORed into bytes 8..12 of the mask; the count carries through all 128 bits.
    func testTheFrameIDMovesTheCounter() {
        let key = hex("2b7e151628aed2a6abf7158809cf4f3c")
        let mask = hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
        var moved = mask
        for (i, x) in [UInt8(1), 2, 3, 4].enumerated() { moved[8 + i] ^= x }
        var a = [UInt8](repeating: 0, count: 40), b = a, c = a
        FrameCipher(key: key, mask: mask).apply(0x0102_0304, &a)
        FrameCipher(key: key, mask: moved).apply(0, &b)
        XCTAssertEqual(a, b)
        FrameCipher(key: key, mask: mask).apply(1, &c)
        XCTAssertNotEqual(a, c)
        // All ones: the second block's counter wraps to zero through every byte.
        let ones = [UInt8](repeating: 0xff, count: 16)
        var two = [UInt8](repeating: 0, count: 32), zero = [UInt8](repeating: 0, count: 16)
        FrameCipher(key: key, mask: ones).apply(0, &two)
        FrameCipher(key: key, mask: [UInt8](repeating: 0, count: 16)).apply(0, &zero)
        XCTAssertEqual(Array(two[16...]), zero)
    }

    // MARK: - OFFER and ANSWER

    func streams() -> [CastOffer.Stream] {
        [CastOffer.Stream(index: 0, mime: MirrorCodec.hevc, ssrc: 11, key: [UInt8](repeating: 0xab, count: 16),
                          mask: [UInt8](repeating: 1, count: 16)),
         CastOffer.Stream(index: 1, mime: MirrorCodec.avc, ssrc: 12, key: [UInt8](repeating: 0xcd, count: 16),
                          mask: [UInt8](repeating: 2, count: 16)),
         CastOffer.Stream(index: 2, mime: CastOffer.opus, ssrc: 13, key: [UInt8](repeating: 0, count: 16),
                          mask: [UInt8](repeating: 3, count: 16))]
    }

    func testTheOfferNamesEveryStreamAsOpenScreenParsesIt() {
        let p = MirrorPicture(codec: MirrorCodec.avc, width: 1920, height: 1080, fps: 60, kbps: 8000)
        let o = CastOffer.offer(seq: 4, streams: streams(), picture: p, delayMs: 100)
        XCTAssertEqual(o["type"] as? String, "OFFER")
        let offer = o["offer"] as! [String: Any]
        XCTAssertEqual(offer["castMode"] as? String, "mirroring")
        let s = offer["supportedStreams"] as! [[String: Any]]
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(s[0]["codecName"] as? String, "hevc")
        XCTAssertEqual(s[1]["codecName"] as? String, "h264")
        XCTAssertEqual(s[1]["type"] as? String, "video_source")
        XCTAssertEqual(s[1]["rtpPayloadType"] as? Int, 96)
        XCTAssertEqual(s[1]["timeBase"] as? String, "1/90000")
        XCTAssertEqual(s[1]["targetDelay"] as? Int, 100)
        XCTAssertEqual(s[1]["maxBitRate"] as? Int, 8_000_000)
        XCTAssertEqual(s[1]["maxFrameRate"] as? String, "60000/1000")
        XCTAssertEqual(s[1]["aesKey"] as? String, String(repeating: "cd", count: 16))
        XCTAssertEqual(s[1]["aesIvMask"] as? String, String(repeating: "02", count: 16))
        XCTAssertEqual(s[1]["rtpExtensions"] as? [String], ["adaptive_playout_delay"])
        XCTAssertEqual(s[2]["type"] as? String, "audio_source")
        XCTAssertEqual(s[2]["codecName"] as? String, "opus")
        XCTAssertEqual(s[2]["rtpPayloadType"] as? Int, 127)
        XCTAssertEqual(s[2]["timeBase"] as? String, "1/48000")
        XCTAssertEqual(s[2]["channels"] as? Int, 2)
        let late = CastOffer.offer(seq: 1, streams: streams(), picture: p, delayMs: 9000)
        XCTAssertEqual(((late["offer"] as! [String: Any])["supportedStreams"] as! [[String: Any]])[0]["targetDelay"] as? Int, 5000)
        // The offer goes on the wire as JSON.
        XCTAssertTrue(JSONSerialization.isValidJSONObject(o))
    }

    func testAnAnswerSaysWhatWasTakenAndTheLimits() throws {
        let v: [String: Any] = ["type": "ANSWER", "seqNum": 4, "result": "ok", "answer": [
            "udpPort": 47439, "sendIndexes": [1, 2], "ssrcs": [22, 23], "castMode": "mirroring",
            "constraints": ["video": ["maxBitRate": 5_000_000, "maxDimensions": ["width": 1280, "height": 720], "maxDelay": 3000],
                            "audio": ["maxBitRate": 128_000]]]]
        let a = try XCTUnwrap(CastOffer.answer(v, seq: 4)).get()
        XCTAssertEqual(a.udpPort, 47439)
        XCTAssertEqual(a.taken.map(\.index), [1, 2])
        XCTAssertEqual(a.taken.map(\.ssrc), [22, 23])
        XCTAssertEqual(a.maxBps, 5_000_000)
        XCTAssertEqual(a.maxSize?.0, 1280)
        XCTAssertEqual(a.maxSize?.1, 720)
        XCTAssertEqual(a.maxDelayMs, 3000)
        XCTAssertNil(CastOffer.answer(v, seq: 5), "the answer to another offer")
        // A delay below 1 ms is the TV's mistake: it is taken as 1 ms, never a negative one.
        for bad in [0, -40] {
            let w: [String: Any] = ["type": "ANSWER", "seqNum": 4, "result": "ok", "answer": [
                "udpPort": 47439, "constraints": ["video": ["maxDelay": bad]]]]
            XCTAssertEqual(try XCTUnwrap(CastOffer.answer(w, seq: 4)).get().maxDelayMs, 1)
        }
        let no: [String: Any] = ["type": "ANSWER", "seqNum": 1, "result": "error",
                                 "error": ["code": 2, "description": "no supported streams"]]
        XCTAssertEqual(try? XCTUnwrap(CastOffer.answer(no, seq: 1)).get(), nil)
        if case .failure(let e)? = CastOffer.answer(no, seq: 1) {
            XCTAssertEqual(e.message, "the TV refused the stream: no supported streams")
        } else {
            XCTFail("a refusal")
        }
    }

    func testAPictureIsFittedToWhatTheTVTakes() {
        XCTAssertTrue(fitPicture(1920, 1080, into: nil) == (1920, 1080))
        XCTAssertTrue(fitPicture(1920, 1080, into: (1280, 720)) == (1280, 720))
        XCTAssertTrue(fitPicture(1728, 1080, into: (1280, 720)) == (1152, 720))
        XCTAssertTrue(fitPicture(1280, 720, into: (1920, 1080)) == (1280, 720))
    }

    func testTheStartDelayComesFromTheEnvironmentThenTheSetting() {
        XCTAssertEqual(CastMirror.startDelay(environment: [:]), 100)
        XCTAssertEqual(CastMirror.startDelay(preferred: 60, environment: [:]), 60)
        XCTAssertEqual(CastMirror.startDelay(preferred: 60, environment: ["LUCH_CAST_DELAY_MS": "30"]), 30)
        XCTAssertEqual(CastMirror.startDelay(environment: ["LUCH_CAST_DELAY_MS": "90000"]), 5000)
        XCTAssertEqual(CastMirror.startDelay(environment: ["LUCH_CAST_DELAY_MS": "0"]), 1)
    }

    // MARK: - RTP

    /// Open Screen's `rtp_packet_parser_unittest.cc`, "ParsesPacketWithAdaptiveLatencyExtension": a key frame with
    /// its reference and a new playout delay of 270 ms. Our packetizer makes these very bytes, and reads them back.
    func testAPacketIsLaidOutAsOpenScreenTestsIt() throws {
        let want: [UInt8] = [
            0b1000_0000, 96, 0xde, 0xad,
            2, 4, 6, 8,
            0, 0, 1, 1,
            0b1100_0001, 64, 0x0, 0x0, 0x0, 0xc, 64,
            4, 2, 1, 14,
            1, 3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25, 27, 29,
        ]
        let p = try XCTUnwrap(CastRTP.parse(want))
        XCTAssertEqual(p.payloadType, 96)
        XCTAssertEqual(p.seq, 0xdead)
        XCTAssertEqual(p.rtpTimestamp, 0x0204_0608)
        XCTAssertEqual(p.ssrc, 0x101)
        XCTAssertTrue(p.key)
        XCTAssertEqual([p.frame, p.referenced], [64, 64])
        XCTAssertEqual([p.packetID, p.lastPacketID], [0, 12])
        XCTAssertEqual(p.newDelayMs, 270)
        XCTAssertEqual(p.payload, Array(want[23...]))
        let f = CastRTP.Frame(id: 0x140, referenced: 0x140, key: true, rtpTimestamp: 0x0204_0608, newDelayMs: 270,
                              data: Array(want[23...]))
        // Open Screen's packet is the first of 13; ours is a frame of one: its last, with the marker.
        var got = f.packet(0, payloadType: 96, ssrc: 0x101, seq: 0xdead)
        XCTAssertEqual(got[1], 0x80 | 96)
        XCTAssertEqual(Array(got[16..<18]), [0, 0])
        got[1] = 96
        got[16] = 0
        got[17] = 0x0c
        XCTAssertEqual(got, want)
    }

    /// "ParsesPacketForNonKeyFrameWithoutReferenceFrameId": without the bit, the frame before is implied.
    func testAPacketWithoutAReferenceMeansTheFrameBefore() throws {
        let b: [UInt8] = [0b1000_0000, 96, 0xde, 0xad, 2, 4, 6, 8, 0, 0, 1, 1, 0, 42, 0x0, 0xb, 0x0, 0xc, 1, 3, 5]
        let p = try XCTUnwrap(CastRTP.parse(b))
        XCTAssertFalse(p.key)
        XCTAssertEqual([p.frame, p.referenced], [42, 41])
        XCTAssertEqual([p.packetID, p.lastPacketID], [11, 12])
        XCTAssertEqual(p.payload, [1, 3, 5])
        var bad = b
        bad[15] = 13 // packet 13 of a frame whose last is 12
        XCTAssertNil(CastRTP.parse(bad))
    }

    func testAFrameIsCutAtTheSamePlacesWithOrWithoutANewDelay() throws {
        let data = (0..<CastRTP.maxPayload * 2 + 10).map { UInt8(truncatingIfNeeded: $0) }
        let f = CastRTP.Frame(id: 7, referenced: 6, key: false, rtpTimestamp: 1, newDelayMs: 60, data: data)
        XCTAssertEqual(f.packets, 3)
        var joined: [UInt8] = []
        for i in 0..<3 {
            let raw = f.packet(UInt16(i), payloadType: 96, ssrc: 9, seq: UInt16(100 + i))
            XCTAssertLessThanOrEqual(raw.count, CastRTP.maxPacket)
            let p = try XCTUnwrap(CastRTP.parse(raw))
            XCTAssertEqual(p.newDelayMs, i == 0 ? 60 : 0)
            XCTAssertEqual(raw[1] & 0x80 != 0, i == 2, "the marker is on the last packet")
            joined += p.payload
        }
        XCTAssertEqual(joined, data)
        let empty = CastRTP.Frame(id: 7, referenced: 6, key: false, rtpTimestamp: 1, newDelayMs: 0, data: [])
        XCTAssertEqual(empty.packets, 1)
        XCTAssertEqual(CastRTP.parse(empty.packet(0, payloadType: 96, ssrc: 9, seq: 1))?.payload, [])
    }

    // MARK: - RTCP

    /// Open Screen's `compound_rtcp_parser_unittest.cc`, "ParsesFeedbackWithNacks" (receiver SSRC 2, sender 1).
    func testFeedbackWithNacksReadsAsOpenScreenReadsIt() {
        let b: [UInt8] = [
            0b1000_0000 | 15, 206, 0x00, 0x0b,
            0, 0, 0, 2, 0, 0, 0, 1,
            67, 65, 83, 84, 0x0a, 0x07, 0x02, 0x28,
            0x0b, 0x00, 0x03, 0b0000_0000,
            0x0b, 0x00, 0x07, 0b1000_1101,
            0x0d, 0xff, 0xff, 0b0000_0000,
            0x0b, 0x00, 0x0b, 0b0000_0000,
            0x0c, 0xff, 0xff, 0b0000_0000,
            0x0d, 0x00, 0x01, 0b0000_0000,
            0x0e, 0x00, 0x00, 0b0100_0010,
        ]
        let items = CastRTCP.parse(b)
        XCTAssertEqual(items.count, 1)
        guard case let .feedback(sender, checkpoint, delay, nacks, acks) = items[0] else { return XCTFail() }
        XCTAssertEqual(sender, 1)
        XCTAssertEqual(checkpoint, 10)
        XCTAssertEqual(delay, 552)
        XCTAssertTrue(acks.isEmpty)
        XCTAssertTrue(items[0].forStream(1) && !items[0].forStream(2))
        XCTAssertEqual(nacks.count, 7)
        XCTAssertEqual(nacks[1].packets(last: 100), [7, 8, 10, 11, 15])
        XCTAssertEqual(nacks[2].packets(last: 3), [0, 1, 2, 3])
        XCTAssertEqual(nacks[6].packets(last: 100), [0, 2, 7])
        XCTAssertEqual(nacks[6].packets(last: 2), [0, 2], "only packets the frame has")
    }

    /// "ParsesFeedbackWithAcks": the CST2 bit vector, its first bit the checkpoint plus two.
    func testAcksReadAsOpenScreenReadsThem() {
        let b: [UInt8] = [
            0b1000_0000 | 15, 206, 0x00, 0x08,
            0, 0, 0, 2, 0, 0, 0, 1,
            67, 65, 83, 84, 0x0a, 0x00, 0x01, 0x26,
            67, 83, 84, 50, 0x99, 0x0a,
            0xff, 0xff, 0, 1, 0, 0, 0, 0, 0, 0x80,
        ]
        guard case let .feedback(_, _, delay, _, acks)? = CastRTCP.parse(b).first else { return XCTFail() }
        XCTAssertEqual(delay, 294)
        XCTAssertEqual(acks.map { 10 + $0 }, Array(12...27) + [36, 91])
        // What the fake receiver builds reads back the same.
        let built = CastRTCP.feedback(receiver: 2, sender: 1, checkpoint: 10, delayMs: 294, nacks: [], acks: acks)
        XCTAssertEqual(built.count % 4, 0)
        guard case let .feedback(_, _, _, _, again)? = CastRTCP.parse(built).first else { return XCTFail() }
        XCTAssertEqual(again, acks)
    }

    /// "ParsesPictureLossIndicatorMessage", and a Receiver Report's block.
    func testPictureLossAndReports() {
        let pli: [UInt8] = [0b1000_0001, 206, 0, 2, 0, 0, 0, 2, 0, 0, 0, 1]
        XCTAssertEqual(CastRTCP.parse(pli), [.pictureLoss(sender: 1)])
        XCTAssertEqual(CastRTCP.pictureLoss(receiver: 2, sender: 1), pli)
        let both = CastRTCP.receiverReport(receiver: 2, to: 1, lastReport: 0x1234_5678, since: 65_536) + pli
        XCTAssertEqual(CastRTCP.parse(both), [.report(to: 1, lastReport: 0x1234_5678, since: 65_536), .pictureLoss(sender: 1)])
        let sr = CastRTCP.senderReport(ssrc: 7, ntp: 0x0102_0304_0506_0708, rtpTimestamp: 99, packets: 3, octets: 4)
        XCTAssertEqual(sr.count, 28)
        let back = CastRTCP.parseSenderReport(sr)
        XCTAssertEqual(back?.ssrc, 7)
        XCTAssertEqual(back?.ntp, 0x0102_0304_0506_0708)
        XCTAssertEqual(back?.rtp, 99)
        XCTAssertEqual(CastRTCP.reportID(0x0102_0304_0506_0708), 0x0304_0506)
        XCTAssertTrue(CastRTCP.parse([0xde, 0xad]).isEmpty)
        // The NTP time counts from 1900.
        XCTAssertEqual(CastRTCP.ntp(Date(timeIntervalSince1970: 1)) >> 32, 2_208_988_801)
        XCTAssertEqual(CastRTCP.ntp(Date(timeIntervalSince1970: 0.5)) & 0xffff_ffff, 0x8000_0000)
    }

    func testFrameIDsComeBackFromTheirLowBits() {
        XCTAssertEqual(CastRTCP.expand(10, newest: 42), 10)
        XCTAssertEqual(CastRTCP.expand(0x0a, newest: 0x22a), 0x20a)
        XCTAssertEqual(CastRTCP.expand(0xff, newest: 0x100), 0xff)
        XCTAssertEqual(CastRTCP.expand(0x00, newest: 0x100), 0x100)
        XCTAssertEqual(CastRTCP.after(0x0b, checkpoint: 0x20a), 0x20b)
        XCTAssertEqual(CastRTCP.after(0x01, checkpoint: 0x2ff), 0x301)
        XCTAssertNil(CastRTCP.after(0x0a, checkpoint: 0x20a))
        XCTAssertEqual(CastRTCP.roundTripUS(sentUS: 1_000_000, nowUS: 1_600_000, since: 65_536 / 2), 100_000)
        XCTAssertEqual(CastRTCP.roundTripUS(sentUS: 1_000_000, nowUS: 1_000_010, since: 0), 75)
    }

    // MARK: - the sender's rules

    /// A sender whose packets the test reads; `video` ones depend on the frame before.
    func sender(video: Bool = true, delayMs: Int = 100) -> (CastSender, Box<[[UInt8]]>) {
        let out = Box<[[UInt8]]>([])
        let s = CastOffer.Stream(index: 0, mime: video ? MirrorCodec.avc : CastOffer.opus, ssrc: 77,
                                 key: [UInt8](repeating: 7, count: 16), mask: [UInt8](repeating: 9, count: 16))
        return (CastSender(.init(s, delayMs: delayMs), rtpBase: 1000) { out.value += $0 }, out)
    }

    func rtp(_ packets: [[UInt8]]) -> [CastRTP.Packet] { packets.compactMap(CastRTP.parse) }

    func testFramesGetIDsReferencesAndCaptureTimestamps() {
        let (s, out) = sender()
        s.send([UInt8](repeating: 1, count: 3000), key: false, atUS: 1_000_000, nowUS: 1_000_000)
        XCTAssertTrue(rtp(out.value).isEmpty, "the picture waits for a key frame")
        s.send([UInt8](repeating: 1, count: 3000), key: true, atUS: 1_000_000, nowUS: 1_000_000)
        s.send([UInt8](repeating: 2, count: 100), key: false, atUS: 1_016_667, nowUS: 1_016_700)
        let p = rtp(out.value)
        XCTAssertNotNil(CastRTCP.parseSenderReport(out.value[0]), "a report first, to place frames in time")
        XCTAssertEqual(p.count, 4, "3000 bytes in three packets, then one")
        XCTAssertEqual(p.map(\.frame), [0, 0, 0, 1])
        XCTAssertEqual(p[0].key, true)
        XCTAssertEqual(p[3].referenced, 0)
        XCTAssertEqual(p[3].rtpTimestamp &- p[0].rtpTimestamp, 1500, "1/60 s on the 90 kHz clock")
        XCTAssertEqual(p[0].rtpTimestamp, 1000 &+ 90_000, "the capture time on the RTP clock")
        XCTAssertEqual(p.map(\.seq), [1000, 1001, 1002, 1003])
        XCTAssertEqual(s.numbers.dropped, 1)
    }

    func testNackedPacketsAreSentAgainButNotWithinARoundTrip() {
        let (s, out) = sender()
        s.send([UInt8](repeating: 1, count: 3000), key: true, atUS: 0, nowUS: 0)
        out.value = []
        let nack = CastRTCP.Nack(frame: 0, packet: 1, more: 0)
        s.onRTCP([.feedback(sender: 77, checkpoint: 0xff, delayMs: 100, nacks: [nack], acks: [])], nowUS: 10_000)
        XCTAssertEqual(rtp(out.value).map(\.packetID), [1])
        XCTAssertEqual(s.numbers.retransmits, 1)
        // A round trip known: a NACK right after is the same one crossing the packet.
        s.onRTCP([.report(to: 77, lastReport: 0, since: 0)], nowUS: 10_000)
        out.value = []
        s.onRTCP([.feedback(sender: 77, checkpoint: 0xff, delayMs: 100, nacks: [nack], acks: [])], nowUS: 10_000)
        XCTAssertEqual(rtp(out.value).count, 1, "no round trip yet: sent again")
        // ACKed: gone from the frames in flight, nothing to send again.
        s.onRTCP([.feedback(sender: 77, checkpoint: 0, delayMs: 100, nacks: [], acks: [])], nowUS: 20_000)
        out.value = []
        s.onRTCP([.feedback(sender: 77, checkpoint: 0xff, delayMs: 100, nacks: [CastRTCP.Nack(frame: 0, packet: CastRTCP.allPackets, more: 0)], acks: [])],
                 nowUS: 30_000)
        XCTAssertTrue(rtp(out.value).isEmpty)
    }

    func testAPictureLossAsksForAKeyFrameUnlessOneIsOnItsWay() {
        let (s, _) = sender()
        var asked = 0
        s.onKeyframe = { asked += 1 }
        s.onRTCP([.pictureLoss(sender: 77)], nowUS: 0)
        XCTAssertEqual(asked, 1)
        s.send([1, 2, 3], key: true, atUS: 0, nowUS: 1_000)
        s.onRTCP([.pictureLoss(sender: 77)], nowUS: 100_000)
        XCTAssertEqual(asked, 1, "the key frame in flight answers it")
        s.onRTCP([.pictureLoss(sender: 77)], nowUS: 700_000)
        XCTAssertEqual(asked, 2, "unless it is old")
        s.onRTCP([.pictureLoss(sender: 78)], nowUS: 800_000)
        XCTAssertEqual(asked, 2, "another stream's")
    }

    func testTooMuchInFlightDropsAndWaitsForAKeyFrame() {
        let (s, out) = sender(delayMs: 100)
        var asked = 0
        s.onKeyframe = { asked += 1 }
        // Nothing ACKed: two thirds of 100 ms at most, 81.7 ms at least, at 60 fps.
        var t: UInt64 = 0
        s.send([1], key: true, atUS: t, nowUS: t)
        for _ in 0..<10 {
            t += 16_667
            s.send([2], key: false, atUS: t, nowUS: t)
        }
        XCTAssertGreaterThan(s.numbers.dropped, 0)
        XCTAssertEqual(asked, 1, "a key frame asked for once")
        let sentFrames = Set(rtp(out.value).map(\.frame))
        XCTAssertLessThanOrEqual(sentFrames.count, 6)
        // The receiver catches up: deltas still wait for the key frame.
        s.onRTCP([.feedback(sender: 77, checkpoint: UInt8(sentFrames.count - 1), delayMs: 100, nacks: [], acks: [])], nowUS: t)
        let before = s.numbers.frames
        s.send([3], key: false, atUS: t + 16_667, nowUS: t + 16_667)
        XCTAssertEqual(s.numbers.frames, before)
        s.send([4], key: true, atUS: t + 33_333, nowUS: t + 33_333)
        XCTAssertEqual(s.numbers.frames, before + 1)
    }

    /// A sender made with a delay below 1 ms (from a TV's answer) holds 1 ms and sends, not traps.
    func testASenderNeverHoldsADelayBelowOneMillisecond() {
        for ms in [0, -40] {
            let (s, out) = sender(video: false, delayMs: ms)
            XCTAssertEqual(s.delay, 1)
            s.send([1], key: true, atUS: 0, nowUS: 0)
            XCTAssertEqual(rtp(out.value).count, 1)
        }
    }

    func testSoundIsAlwaysKeyedAndMayFillTheDelay() {
        let (s, out) = sender(video: false, delayMs: 100)
        for i in 0..<15 { s.send([UInt8(i)], key: false, atUS: UInt64(i) * 5000, nowUS: UInt64(i) * 5000) }
        let p = rtp(out.value)
        XCTAssertEqual(p.count, 15, "75 ms of 5 ms frames fits a 100 ms delay")
        XCTAssertTrue(p.allSatisfy(\.key))
        XCTAssertEqual(p[1].rtpTimestamp &- p[0].rtpTimestamp, 240, "5 ms on the 48 kHz clock")
        XCTAssertEqual(p[0].payloadType, 127)
    }

    func testReportsKickstartsAndANewDelay() {
        let (s, out) = sender()
        s.send([UInt8](repeating: 1, count: 3000), key: true, atUS: 0, nowUS: 0)
        out.value = []
        s.tick(nowUS: 100_000)
        // A report is due after 500 ms; the last packet goes again when the receiver says nothing of the frame.
        XCTAssertEqual(rtp(out.value).map(\.packetID), [2])
        XCTAssertEqual(s.numbers.kickstarts, 1)
        out.value = []
        s.tick(nowUS: 600_000)
        XCTAssertNotNil(out.value.lazy.compactMap(CastRTCP.parseSenderReport).first)
        // A Receiver Report on that report gives the round trip.
        let report = CastRTCP.parseSenderReport(out.value.first { CastRTCP.parseSenderReport($0) != nil }!)!
        s.onRTCP([.report(to: 77, lastReport: CastRTCP.reportID(report.ntp), since: 65_536 / 100)], nowUS: 640_000)
        XCTAssertEqual(s.stats()["rtt_ms"] as? Double, 30)
        // A new delay goes with the next frame's first packet.
        s.setDelay(60)
        out.value = []
        s.onRTCP([.feedback(sender: 77, checkpoint: 0, delayMs: 100, nacks: [], acks: [])], nowUS: 650_000)
        s.send([5], key: false, atUS: 16_667, nowUS: 660_000)
        XCTAssertEqual(rtp(out.value).first?.newDelayMs, 60)
        XCTAssertEqual(s.delay, 60)
    }

    // MARK: - AAC

    func testAACFramesComeWithADTSHeaders1024SamplesApart() throws {
        let e = try XCTUnwrap(AACEncoder())
        XCTAssertEqual(AACEncoder.adts(100), [0xff, 0xf1, 0x4c, 0x80, 0x0d, 0x7f, 0xfc])
        var frames: [(frame: [UInt8], ptsUS: UInt64)] = []
        // One second of a quiet 440 Hz tone in 5 ms frames of 240 samples, as the capture gives them.
        for k in 0..<200 {
            var pcm = Data(count: 240 * 4)
            pcm.withUnsafeMutableBytes { raw in
                let s = raw.bindMemory(to: Int16.self)
                for i in 0..<240 {
                    let v = Int16(sin(Double(k * 240 + i) * 2 * .pi * 440 / 48_000) * 3000)
                    s[2 * i] = v.littleEndian
                    s[2 * i + 1] = v.littleEndian
                }
            }
            frames += e.push(pcm, ptsUS: 10_000_000 + UInt64(k) * 5000)
        }
        XCTAssertGreaterThanOrEqual(frames.count, 44)
        for f in frames {
            XCTAssertEqual(Array(f.frame[0..<2]), [0xff, 0xf1])
            let length = Int(f.frame[3] & 3) << 11 | Int(f.frame[4]) << 3 | Int(f.frame[5]) >> 5
            XCTAssertEqual(length, f.frame.count, "the ADTS length is the whole frame")
        }
        let gaps = zip(frames.dropFirst(), frames).map { Int($0.ptsUS) - Int($1.ptsUS) }
        XCTAssertTrue(gaps.allSatisfy { abs($0 - 21_333) <= 1 }, "\(gaps)")
        // The encoder's priming is taken off: the first frame's sound starts before the first sample.
        XCTAssertLessThan(frames[0].ptsUS, 10_000_000)
    }

    /// What the TV hears: the ADTS stream decoded back by the system's AAC decoder is the tone that went in, with no
    /// click where the 5 ms capture frames or the 1024-sample AAC frames meet, and starts where the times say.
    func testAACDecodesBackCleanAndInStep() throws {
        let e = try XCTUnwrap(AACEncoder())
        let amp = 8000.0, hz = 440.0, rate = Double(AACEncoder.rate)
        var stream: [UInt8] = []
        var times: [UInt64] = []
        for k in 0..<400 { // two seconds
            var pcm = Data(count: 240 * 4)
            pcm.withUnsafeMutableBytes { raw in
                let s = raw.bindMemory(to: Int16.self)
                for i in 0..<240 {
                    let v = Int16(sin(Double(k * 240 + i) * 2 * .pi * hz / rate) * amp)
                    s[2 * i] = v.littleEndian
                    s[2 * i + 1] = v.littleEndian
                }
            }
            for f in e.push(pcm, ptsUS: UInt64(k) * 5000 + 1_000_000) {
                stream += f.frame
                times.append(f.ptsUS)
            }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("luch-aac-\(UUID().uuidString).aac")
        try Data(stream).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let decoded = try decodeAAC(url)
        // Each decoded frame n starts at times[n]: sample j of the decode was captured at times[0] + j / rate.
        let lead = Double(Int64(times[0]) - 1_000_000) * rate / 1_000_000 // in samples, negative: the priming
        XCTAssertGreaterThan(decoded.count, Int(rate) * 3 / 2)
        var err = 0.0, sig = 0.0, worstJump = 0.0
        // Skip the start (the encoder's fade-in) and the end (the last frame's look-ahead).
        let from = 4096, to = decoded.count - 4096
        for j in from..<to {
            let t = Double(j) + lead
            guard t >= 0 else { continue }
            let want = sin(t * 2 * .pi * hz / rate) * amp
            err += (decoded[j] - want) * (decoded[j] - want)
            sig += want * want
            worstJump = max(worstJump, abs(decoded[j] - decoded[j - 1]))
        }
        let snr = 10 * log10(sig / err)
        // A clean tone and the times right to the sample give well over 30 dB; a click, a lost or doubled frame, or a
        // time a few samples off falls far below.
        XCTAssertGreaterThan(snr, 30, "SNR \(snr) dB")
        // A 440 Hz sine of 8000 moves at most 2π·440/48000·8000 ≈ 461 a sample; a click jumps far more.
        XCTAssertLessThan(worstJump, 600, "the biggest step between two samples")
    }

    /// The left channel of an ADTS AAC file as doubles, through AudioToolbox.
    private func decodeAAC(_ url: URL) throws -> [Double] {
        var file: ExtAudioFileRef?
        XCTAssertEqual(ExtAudioFileOpenURL(url as CFURL, &file), noErr)
        let f = try XCTUnwrap(file)
        defer { ExtAudioFileDispose(f) }
        var client = AudioStreamBasicDescription(
            mSampleRate: Float64(AACEncoder.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16,
            mReserved: 0)
        XCTAssertEqual(ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat,
                                               UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client), noErr)
        var out: [Double] = []
        var buf = [Int16](repeating: 0, count: 4096 * 2)
        while true {
            var frames: UInt32 = 4096
            let status: OSStatus = buf.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                return ExtAudioFileRead(f, &frames, &list)
            }
            XCTAssertEqual(status, noErr)
            if status != noErr || frames == 0 { break }
            for i in 0..<Int(frames) { out.append(Double(buf[2 * i])) }
        }
        return out
    }
}

/// A value the test and a closure share.
final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ v: T) { value = v }
}
