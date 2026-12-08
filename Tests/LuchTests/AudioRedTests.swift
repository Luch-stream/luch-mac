// Redundant sound (PROTOCOL.md 4): each packet carries frames n−2 and n−4 as they went, and they read back. The
// first three are luch-android's AudioRedTest, vector for vector: the two sides make and read the same bytes.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
@testable import LuchEngine
@testable import LuchNet
import LuchPlayout
import LuchProto
@testable import LuchReceive
import XCTest

final class AudioRedTests: XCTestCase {
    /// A packet as AudioRedTest makes it: the header with the flag, then `len` bytes counting up from `seq`.
    private func frame(_ seq: UInt32, _ len: Int) -> [UInt8] {
        var b: [UInt8] = [2, PacketFlags.red.rawValue, 0, 0, 0, 1, 0, 0]
        b += be32(seq) + be32(seq &* 5000) + be32(UInt32(len)) + [0, 0, 0, 0]
        b += (0..<len).map { UInt8(truncatingIfNeeded: Int(seq) + $0) }
        return b
    }

    private func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)]
    }

    func testFiveMillisecondFramesCarryTheTwoAndFourBefore() {
        var red = AudioRed(frameMs: 5)
        var last: [UInt8] = []
        for seq in UInt32(0)...10 {
            last = frame(seq, 96)
            red.append(to: &last, seq: seq)
        }
        let copies = AudioRed.copies(in: last, frameEnd: Proto.headerSize + 96, end: last.count)
        XCTAssertEqual(copies.map { last.be32($0.header.lowerBound + 8) }, [8, 6])
        for c in copies {
            XCTAssertEqual(c.payload.count, 96)
            let s = last.be32(c.header.lowerBound + 8)
            XCTAssertEqual(Array(last[c.header.lowerBound..<c.payload.upperBound]), frame(s, 96))
        }
        XCTAssertEqual(last.count, Proto.headerSize + 96 + 1 + 2 * (Proto.headerSize + 96))
        XCTAssertEqual(last[Proto.headerSize + 96], 2)
    }

    func testCopiesThatDoNotFitAreLeftOutAndLongFramesCarryTheOneBefore() {
        XCTAssertEqual(AudioRed.distances(frameMs: 20), [1])
        XCTAssertEqual(AudioRed.distances(frameMs: 10), [1, 2])
        var red = AudioRed(frameMs: 5)
        var last: [UInt8] = []
        for seq in UInt32(0)...4 {
            last = frame(seq, 960)  // raw PCM: no room for a copy
            red.append(to: &last, seq: seq)
        }
        XCTAssertEqual(last.count, Proto.headerSize + 960 + 1)
        XCTAssertEqual(last[Proto.headerSize + 960], 0)
    }

    func testATrailerThatDoesNotAddUpIsIgnored() {
        var p = frame(9, 10) + [UInt8](repeating: 0, count: 64)
        p[Proto.headerSize + 10] = 3  // three copies said, none there
        XCTAssertTrue(AudioRed.copies(in: p, frameEnd: Proto.headerSize + 10, end: Proto.headerSize + 11 + 5).isEmpty)
    }

    /// The Mac's sender seals each frame and its copies go as they went; the receiver opens every copy with its own
    /// header, and reads the frame itself as an older receiver would. The OpusHead takes no frame's number.
    func testTheSendersSealedCopiesOpenAtTheReceiver() throws {
        let udp = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(udp) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = Darwin.bind(udp, $0, len)
                _ = getsockname(udp, $0, &len)
            }
        }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(udp, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let seal = try XCTUnwrap(MediaSeal(key: try XCTUnwrap(MediaSeal.newKey())))
        let tx = try XCTUnwrap(UdpSender.open(kind: .audio, ip: "127.0.0.1", port: UInt16(bigEndian: a.sin_port),
                                              interfaceIndex: 0, dscp: 48, seal: seal))
        tx.sendCopies(frameMs: 5)
        let frames = (0..<6).map { k in (0..<100).map { UInt8(truncatingIfNeeded: k * 7 + $0) } }
        tx.send(frame: Array(Proto.opusHead(preSkip: 120)), flags: .config, ptsUS: 0, hostLat: 0)
        for (k, f) in frames.enumerated() { tx.send(frame: f, flags: [], ptsUS: UInt32(k * 5000), hostLat: 0) }

        let input = AudioInput(fd: -1, seal: seal)
        var buffer = [UInt8](repeating: 0, count: 2048)
        var got: [AudioFrame] = []
        for _ in 0...frames.count {
            let n = recv(udp, &buffer, buffer.count, 0)
            XCTAssertGreaterThan(n, 0)
            XCTAssertLessThanOrEqual(n, AudioRed.maxDatagram)
            got.append(try XCTUnwrap(input.take(buffer, count: n)))
        }
        XCTAssertTrue(got[0].isConfig)
        XCTAssertEqual(got[0].flags & PacketFlags.red.rawValue, 0, "an OpusHead carries no copies")
        XCTAssertTrue(got[0].copies.isEmpty)
        XCTAssertEqual(got[0].seq, 0x8000_0000, "sealed, the OpusHead's number is from the top half")
        let sound = Array(got.dropFirst())
        XCTAssertEqual(sound.map(\.bytes), frames, "the frame itself as an older receiver reads it")
        XCTAssertEqual(sound.map(\.seq), Array(0..<6), "the frames' numbers run on without a gap for the head")
        XCTAssertEqual(sound[0].copies.count, 0)
        XCTAssertEqual(sound[2].copies.map(\.seq), [0])
        XCTAssertEqual(sound[5].copies.map(\.seq), [3, 1])
        XCTAssertEqual(sound[5].copies.map(\.bytes), [frames[3], frames[1]])
        XCTAssertEqual(sound[5].copies.map(\.pts), [15_000, 5_000])
    }

    /// A copy that does not open (forged, or another key) is left out; the frame that carried it still plays.
    func testACopyThatDoesNotOpenIsLeftOut() throws {
        let seal = try XCTUnwrap(MediaSeal(key: try XCTUnwrap(MediaSeal.newKey())))
        var red = AudioRed(frameMs: 5)
        var datagrams: [[UInt8]] = []
        for seq in UInt32(0)...4 {
            let body = [UInt8](repeating: UInt8(seq), count: 50)
            let h = Proto.header(kind: .audio, flags: .red, shard: 0, shards: 1, seq: seq, ptsUS: seq * 5000,
                                 frameLen: UInt32(body.count + MediaSeal.tag), hostLat: 0)
            var d = h + seal.seal(header: h, frame: body)
            red.append(to: &d, seq: seq)
            datagrams.append(d)
        }
        var forged = datagrams[4]
        let copies = AudioRed.copies(in: forged, frameEnd: Proto.headerSize + 50 + MediaSeal.tag, end: forged.count)
        XCTAssertEqual(copies.count, 2)
        forged[copies[0].payload.lowerBound] ^= 1
        let input = AudioInput(fd: -1, seal: seal)
        let f = try XCTUnwrap(input.take(forged, count: forged.count))
        XCTAssertEqual(f.bytes, [UInt8](repeating: 4, count: 50))
        XCTAssertEqual(f.copies.map(\.seq), [0], "n−2 forged, n−4 opens")
    }

    /// Both receivers say they read copies; a sender sends them only to one that says so, and a group only when
    /// every member that plays its sound does.
    func testCopiesOnlyToReceiversThatReadThem() {
        let welcome = ReceiveCaps.welcome(name: "Living room TV", id: "1", accepting: true)
        XCTAssertEqual((welcome["hw"] as? [String: Any])?["audio_red"] as? Bool, true)
        func caps(_ audio: [String], red: Bool?) -> ReceiverCaps {
            var hw: [String: Any] = ["audio": audio, "display": ["type": "tv", "modes": ["1920x1080@60"]]]
            if let red { hw["audio_red"] = red }
            return ReceiverCaps(welcome: message(["t": "welcome", "name": "tv", "modes": ["mirror"],
                                                  "decoders": ["video/avc"], "hw": hw]))!
        }
        let opus = ["audio/opus"], pcm = ["audio/pcm"]
        XCTAssertTrue(caps(opus, red: true).audioRed)
        XCTAssertFalse(caps(opus, red: false).audioRed)
        XCTAssertFalse(caps(opus, red: nil).audioRed, "an older receiver")
        XCTAssertTrue(GroupSession.copiesAgreed([caps(opus, red: true), caps(opus, red: true)], sound: "audio/opus"))
        XCTAssertFalse(GroupSession.copiesAgreed([caps(opus, red: true), caps(opus, red: nil)], sound: "audio/opus"))
        XCTAssertTrue(GroupSession.copiesAgreed([caps(opus, red: true), caps(pcm, red: nil)], sound: "audio/opus"),
                      "a member that gets no sound has no say")
        XCTAssertFalse(GroupSession.copiesAgreed([caps(opus, red: true)], sound: nil))
    }

    /// The playout: a lost frame whose copy comes in a later packet is played from it, not concealed; a frame whose
    /// copy came first is no repair and is not played twice. With copies sent, a lost frame whose copy is still on its
    /// way is waited for (stretched), the first loss too; a loss is known by a copy that comes before its frame, and
    /// from then on the target waits for the nearest copy (10 ms). (Until December 2026 the first loss was concealed:
    /// a copy was waited for only once losses came.)
    func testACopyFillsALostFrameBeforeItIsConcealed() {
        func tone(_ k: Int) -> [UInt8] {
            (0..<240).flatMap { i -> [UInt8] in
                let u = UInt16(bitPattern: Int16(16384 * sin(2 * Double.pi * 997 * Double(k * 240 + i) / 48_000)))
                return [UInt8(u & 0xff), UInt8(u >> 8), UInt8(u & 0xff), UInt8(u >> 8)]
            }
        }
        let playout = Playout(codec: PcmCodec())
        playout.deviceFrames = 128
        if ProcessInfo.processInfo.environment["LUCH_SIM_TRACE"] != nil { playout.trace = { note($0) } }
        // Each packet as the sender makes it: the copies of n−2 and n−4 with it (pushed first, as the sinks do).
        func send(_ k: Int, now: Double) {
            for back in [2, 4] where k >= back {
                let c = UInt32(k - back)
                playout.pushCopy(seq: c, pts: c * 5000, packet: tone(k - back), carrier: UInt32(k), now: now)
            }
            playout.push(seq: UInt32(k), pts: UInt32(k * 5000), packet: tone(k), now: now)
        }
        var out = [Float](repeating: 0, count: 256)
        var played: [Float] = []
        var rendered = 0.0
        // 50 lost alone, 100 and 101 in a row; 203 only late, after its copy came in 205. A copy of n−2 comes 10 ms
        // after its frame would have, n−4's 20 ms after.
        let lost: Set<Int> = [50, 100, 101, 203]
        for ms in 0..<2000 {
            let now = Double(ms) / 1000
            if ms % 5 == 0 {
                let k = ms / 5
                if !lost.contains(k) { send(k, now: now) }
                if k == 206 { playout.push(seq: 203, pts: 203 * 5000, packet: tone(203), now: now) }
            } else {
                playout.tick(now: now)
            }
            while rendered + 128.0 / 48_000 <= now {
                out.withUnsafeMutableBufferPointer { playout.render(frames: 128, into: $0.baseAddress!) }
                played += stride(from: 0, to: 256, by: 2).map { out[$0] }
                rendered += 128.0 / 48_000
            }
        }
        let s = playout.stats()
        XCTAssertEqual(s.plc - s.stretched, 0, "none concealed")
        XCTAssertEqual(s.stretched, 1, "50 waited for over a stretch; by 100 the target had grown by the copies' wait")
        XCTAssertEqual(s.repaired, 3, "50, 100 and 101 from copies; 203's copy came first, it was not lost")
        XCTAssertEqual(s.late, 0)
        XCTAssertEqual(s.underruns, 0)
        // Neither the concealment nor the stretch is heard as a click or a gap.
        let r = Sim.analyse(Array(played[9600..<(played.count - 4800)]))
        XCTAssertEqual(r.clicks.count, 0, "\(r.clicks)")
        XCTAssertEqual(r.gaps.count, 0)
        // After the stretch every loss is played from its copy without a mark.
        XCTAssertEqual(Sim.analyse(Array(played[28_800..<(played.count - 4800)])).discontinuities, 0)
    }

    /// A lost frame whose copy's packet has not come is waited for (`copyToCome`); but when that packet never comes
    /// either and nothing more does (the network gone quiet, one packet behind the lost frame here), the wait ends:
    /// concealed, the packet behind played, and the sound stops as any starved one does (luch-recv's and the Windows
    /// receiver's a_copy_waited_for_is_given_up_when_nothing_more_comes).
    func testACopyWaitedForIsGivenUpWhenNothingMoreComes() {
        let playout = Playout(codec: PcmCodec())
        playout.deviceFrames = 128
        if ProcessInfo.processInfo.environment["LUCH_SIM_TRACE"] != nil { playout.trace = { note($0) } }
        func frame(_ k: Int) -> [UInt8] {
            let u = UInt16(bitPattern: Int16(k))
            return (0..<480).flatMap { _ in [UInt8(u & 0xff), UInt8(u >> 8)] }
        }
        func send(_ k: Int, now: Double) {
            for back in [2, 4] where k >= back {
                let c = UInt32(k - back)
                playout.pushCopy(seq: c, pts: c * 5000, packet: frame(k - back), carrier: UInt32(k), now: now)
            }
            playout.push(seq: UInt32(k), pts: UInt32(k * 5000), packet: frame(k), now: now)
        }
        var out = [Float](repeating: 0, count: 256)
        var rendered = 0.0
        var before = Playout.Stats()
        // 2 s steady with copies; frame 200 lost, then 300 lost and only 301 after it, then 1 s of nothing.
        for ms in 0..<2510 {
            let now = Double(ms) / 1000
            if ms % 5 == 0, ms / 5 <= 301, ms / 5 != 200, ms / 5 != 300 { send(ms / 5, now: now) } else { playout.tick(now: now) }
            if ms == 1505 { before = playout.stats() }
            while rendered + 128.0 / 48_000 <= now {
                out.withUnsafeMutableBufferPointer { playout.render(frames: 128, into: $0.baseAddress!) }
                rendered += 128.0 / 48_000
            }
        }
        let s = playout.stats()
        let name = "\(before)\n\(s)"
        // Stretched by periods of 10 to 15 ms: for the copy up to redWait + maxWait (40 ms), then 301 played, then up
        // to the 90 ms a starved sound is concealed for: (40 + 90) / 10 at most. Then it stopped.
        XCTAssertLessThanOrEqual(s.stretched - before.stretched, 13, name)
        XCTAssertEqual(s.underruns - before.underruns, 1, name)
        XCTAssertEqual(s.repaired, 1, "200 from its copy: \(name)")
        // 301 taken in after the wait, not waited for on and on: decoded, and all but 2 of its samples left out with the
        // concealed 300 in one period (`accelerated`), to catch up the 40 ms waited (luch-recv and Windows do the same).
        XCTAssertEqual(s.accelerated - before.accelerated, 1, "301 taken: \(name)")
    }
}
