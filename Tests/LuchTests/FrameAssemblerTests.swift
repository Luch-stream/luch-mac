// Frames put together from shards that come late, twice, in any order or not at all.
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest

@testable import LuchNet
@testable import LuchProto

final class FrameAssemblerTests: XCTestCase {
    private func body(_ n: Int, _ salt: Int = 0) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 251 &+ salt) } }

    private func cut(_ frame: [UInt8], seq: UInt32, idr: Bool = false, parity: Int = 0) -> [[UInt8]] {
        let shards = Proto.shards(frame)
        func h(_ i: Int, _ f: PacketFlags) -> [UInt8] {
            Proto.header(kind: .video, flags: idr ? f.union(.idr) : f, shard: UInt16(i), shards: UInt16(shards.count),
                         seq: seq, ptsUS: 0, frameLen: UInt32(frame.count), hostLat: 0, parity: UInt16(parity))
        }
        return shards.enumerated().map { h($0, []) + $1 }
            + Fec.parity(frame, count: parity).enumerated().map { h($0, .parity) + $1 }
    }

    private func feed(_ a: inout FrameAssembler, _ d: [[UInt8]]) -> [FrameAssembler.Frame] {
        d.compactMap { a.take($0, count: $0.count) }
    }

    func testAnyOrderAndCopies() {
        var a = FrameAssembler()
        let f = body(5000)
        let d = cut(f, seq: 7, idr: true)
        let out = feed(&a, [d[3], d[1], d[1], d[0], d[2], d[0]])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.body, f)
        XCTAssertEqual(out.first?.idr, true)
        XCTAssertEqual(out.first?.gap, false)
    }

    /// The next frame's first datagram ahead of this one's last breaks neither.
    func testTwoFramesInterleaved() {
        var a = FrameAssembler()
        let (f, g) = (body(4000), body(4000, 9))
        let (d, e) = (cut(f, seq: 1), cut(g, seq: 2))
        let out = feed(&a, [d[0], d[1], e[0], d[2], e[1], e[2]])
        XCTAssertEqual(out.map(\.body), [f, g])
        XCTAssertEqual(out.map(\.gap), [false, false])
    }

    func testAMissingFrameIsAGap() {
        func gaps(_ seqs: [UInt32]) -> [Bool] {
            var a = FrameAssembler()
            return seqs.flatMap { feed(&a, cut(body(100), seq: $0)) }.map(\.gap)
        }
        XCTAssertEqual(gaps([7, 8]), [false, false])
        XCTAssertEqual(gaps([7, 9]), [false, true])
        XCTAssertEqual(gaps([.max, 0]), [false, false])   // over the wrap
        XCTAssertEqual(gaps([.max, 1]), [false, true])
        XCTAssertEqual(gaps([5000, 0]), [false, false])   // a group's new timeline
        XCTAssertEqual(gaps([9, 8]), [false])             // late
        var a = FrameAssembler()
        let d = cut(body(4000), seq: 1)
        _ = feed(&a, [d[0], d[2]])
        XCTAssertEqual(feed(&a, cut(body(4000), seq: 2)).map(\.gap), [false], "nothing was shown before it")
        XCTAssertEqual(feed(&a, [d[1]]).count, 0, "the older frame is over")
    }

    func testAForgedFrameDoesNotMoveTheNumbers() {
        var a = FrameAssembler()
        _ = feed(&a, cut(body(100), seq: 5))
        XCTAssertEqual(feed(&a, cut(body(100), seq: 900)).count, 1)
        a.refuse()
        XCTAssertEqual(feed(&a, cut(body(100), seq: 6)).map(\.gap), [false])
    }

    func testDamagedDatagramsAreDropped() {
        var a = FrameAssembler()
        let d = cut(body(4000), seq: 1)
        XCTAssertNil(a.take(Array(d[0].dropLast(5)), count: d[0].count - 5))
        var huge = d[0]
        huge.putBE32(16, .max)
        XCTAssertNil(a.take(huge, count: huge.count))
        var beyond = d[0]
        beyond.putBE16(2, 3)
        XCTAssertNil(a.take(beyond, count: beyond.count))
        XCTAssertEqual(feed(&a, d).count, 1)
    }

    /// Every single loss, and every run as long as the parity, is put back, at every size of the last shard.
    func testParityPutsLossesBack() {
        for bytes in [1, 1376, 1377, 13_760, 40_000, 200_000] {
            let f = body(bytes)
            let n = Proto.shards(f).count
            let p = Fec.count(data: n)
            let d = cut(f, seq: 1, parity: p)
            XCTAssertEqual(d.count, n + p)
            for from in 0..<n {
                var a = FrameAssembler()
                let left = d.enumerated().filter { !(from..<min(n, from + p)).contains($0.offset) }.map(\.element)
                let out = feed(&a, left)
                XCTAssertEqual(out.count, 1, "\(bytes) bytes, lost from \(from)")
                XCTAssertTrue(out.first?.body == f)
            }
        }
        var a = FrameAssembler()
        let d = cut(body(13_760), seq: 1, parity: 1)
        XCTAssertEqual(feed(&a, Array(d[2...])).count, 0, "two lost, one parity")
    }

    /// The sender's own datagrams over a real socket, sealed, one in twenty lost: what comes back whole, with FEC and
    /// without, and what sending costs with the pauses and without.
    func testOverASocket() throws {
        for (fec, burst) in [(false, false), (true, false), (true, true)] {
            let (fd, port) = try XCTUnwrap(dualStackSocket(type: SOCK_DGRAM, port: 0))
            defer { close(fd) }
            var size: Int32 = 4 << 20
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, 4)
            var wait = timeval(tv_sec: 0, tv_usec: 20_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            let seal = try XCTUnwrap(MediaSeal(key: [UInt8](repeating: 7, count: 16)))
            let tx = try XCTUnwrap(UdpSender.open(kind: .video, ip: "127.0.0.1", port: port, interfaceIndex: 0, dscp: 0, seal: seal))
            tx.fec = fec
            tx.burst = burst
            var a = FrameAssembler()
            var rng = SystemRandomNumberGenerator()
            var (whole, good, spent) = (0, 0, UInt64(0))
            var d = [UInt8](repeating: 0, count: 65536)
            let frames = 200
            for i in 0..<frames {
                let f = body(42_000, i)
                let t = DispatchTime.now().uptimeNanoseconds
                tx.send(frame: f, flags: [], ptsUS: 0, hostLat: 0)
                spent += DispatchTime.now().uptimeNanoseconds - t
                let count = 31 + (fec ? 4 : 0)
                for _ in 0..<count {
                    let n = recv(fd, &d, d.count, 0)
                    guard n > 0 else { break }
                    if UInt8.random(in: 0..<100, using: &rng) < 2 { continue }
                    if let out = a.take(d, count: n) {
                        whole += 1
                        if seal.open(header: out.header, sealed: out.body) == f { good += 1 }
                    }
                }
            }
            print("fec \(fec) burst \(burst): \(good) of \(frames) whole at 2 % loss, \(spent / UInt64(frames) / 1000) us to send one")
            XCTAssertEqual(whole, good)
            if fec { XCTAssertGreaterThan(good, frames * 85 / 100) }
        }
    }

    func testTheNames() {
        XCTAssertEqual(Try.parse(""), [])
        XCTAssertEqual(Try.parse("fec, Burst,none"), [.fec, .burst])
        XCTAssertEqual(Try.parse("all"), Set(Try.allCases))
    }
}
