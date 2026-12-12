// AirPlay TVs that show codes as an LG does (the LG field report, luchd 0.7.3, a 50UK6550PLD; luchd's
// a_tv_that_pairs_once_shows_its_code_and_pair_setup_waits_for_it and its neighbours): "pair once" means the code at
// once, no transient try; only /pair-pin-start until the code is typed, then M1 to M6 together; HomeKit's backoff at M2
// waited out, or the code given back with its wait, or the lockout.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import XCTest
@testable import LuchTV

final class AirPlayBackoffTests: XCTestCase {
    /// An LG webOS TV as the fake plays it (`FakeAppleTV.Config.lg`): "pair once" in its status flags, no PIN bit.
    private func lgTarget(_ tv: FakeAppleTV) -> AirPlayTarget {
        var t = tv.target()
        t.flags = AirPlayFlags.oneTimePairing
        return t
    }

    private func codeOf(_ f: () throws -> AirPlayLink) -> AirPlayPendingCode? {
        do {
            let l = try f()
            l.close()
            XCTFail("no code asked for: linked")
        } catch AirPlayFail.code(let p) {
            return p
        } catch {
            XCTFail("no code asked for: \(error.localizedDescription)")
        }
        return nil
    }

    private func store() throws -> (AirPlayPairings, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airplay-backoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (AirPlayPairings(dir: dir), dir)
    }

    /// A TV whose flags say "pair once" gets no transient try first, and only `/pair-pin-start` until its code is
    /// typed; the code typed then goes with M1 to M6 at once: one code, no wrong code, paired.
    func testATVThatPairsOnceShowsItsCodeAndPairSetupWaitsForIt() throws {
        let tv = try FakeAppleTV(.lg("6476"))
        defer { tv.stop() }
        let t = lgTarget(tv)
        let pending = try XCTUnwrap(codeOf { try AirPlayLink.open(t, pairing: nil) })
        XCTAssertEqual(tv.log.with { [$0.transientM1s, $0.wrongCodes, $0.pinStarts, $0.setupM1s] }, [0, 0, 1, 0],
                       "only the code shown: \(tv.log.with { $0.requests })")
        XCTAssertNil(pending.waitLeft)
        // The person reads the code and types it: longer than the TV's first backoff (1 s).
        Thread.sleep(forTimeInterval: 1.1)
        _ = try pending.finish("6476")
        XCTAssertEqual(tv.log.with { [$0.pinStarts, $0.setupM1s, $0.wrongCodes] }, [1, 1, 0])
        XCTAssertEqual(tv.log.with { $0.tries }, 0, "a pairing starts its throttle over")
    }

    /// The code typed within the TV's backoff: M2 says the retry delay, and M1 goes again after it on the same
    /// connection, with no new `/pair-pin-start` (it makes a new code; M1 makes none).
    func testACodeTypedWithinTheBackoffGoesAgainAfterItWithTheSameCode() throws {
        let tv = try FakeAppleTV(.lg("6476"))
        defer { tv.stop() }
        let pending = try XCTUnwrap(codeOf { try AirPlayLink.open(lgTarget(tv), pairing: nil) })
        let at = Date()
        _ = try pending.finish("6476")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(at), 0.9, "M1 again only after the delay")
        XCTAssertEqual(tv.log.with { [$0.pinStarts, $0.setupM1s, $0.wrongCodes, $0.transientM1s] }, [1, 2, 0, 0],
                       "\(tv.log.with { $0.requests })")
    }

    /// A backoff longer than finish waits but short enough for a person (15 s to 2 min): the code on the screen is
    /// given back with the wait, the connection kept, nothing more sent. Longer: the lockout, said as one.
    func testALongerBackoffGivesTheCodeBackWithTheWaitAndALongOneIsALockout() throws {
        let tv = try FakeAppleTV(.lg("6476", locked: 30))
        defer { tv.stop() }
        let pending = try XCTUnwrap(codeOf { try AirPlayLink.open(lgTarget(tv), pairing: nil) })
        do {
            _ = try pending.finish("6476")
            XCTFail("paired in a backoff")
        } catch AirPlayFail.code(let again) {
            let left = try XCTUnwrap(again.waitLeft, "its wait")
            XCTAssertTrue(left > AirPlayPendingCode.finishWaits && left <= 30, "\(left)")
            XCTAssertFalse(again.closed)
            again.cancel()
        }
        XCTAssertEqual(tv.log.with { [$0.pinStarts, $0.setupM1s, $0.wrongCodes] }, [1, 1, 0])

        let long = try FakeAppleTV(.lg("6476", locked: 200))
        defer { long.stop() }
        let p = try XCTUnwrap(codeOf { try AirPlayLink.open(lgTarget(long), pairing: nil) })
        do {
            _ = try p.finish("6476")
            XCTFail("paired in a backoff")
        } catch AirPlayFail.locked(let d, _) {
            XCTAssertGreaterThan(d, AirPlayPendingCode.keepCodeFor)
        }
    }

    /// The fake LG as the field log shows it: each code shown is a try, and M1 waits 2^(n-1) s after the nth.
    func testTheFakeLGCountsEachCodeShownAndDoublesItsBackoff() throws {
        let tv = try FakeAppleTV(.lg("6476"))
        defer { tv.stop() }
        for _ in 0..<4 { codeOf { try AirPlayLink.open(lgTarget(tv), pairing: nil) }?.cancel() }
        XCTAssertEqual(tv.log.with { [$0.pinStarts, $0.tries] }, [4, 4])
        let left = try XCTUnwrap(tv.log.with { $0.lockedUntil }) - Date().timeIntervalSince1970
        XCTAssertTrue(left > 7 && left <= 8, "\(left)")
    }

    /// Through the gate as the app goes (luchd's an_lg_shows_one_code_and_a_backoff_keeps_it_with_the_wait): typed at
    /// once it pairs with one code shown. A TV in a 30 s backoff gives the code back with its wait (the gate's
    /// `waitLeft`, counted down in the window); a code typed before it is over is not sent, a show asked meanwhile
    /// sends nothing.
    func testAnLGShowsOneCodeAndABackoffKeepsItWithTheWait() throws {
        let (pairings, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tv = try FakeAppleTV(.lg("6476"))
        defer { tv.stop() }
        let gate = AirPlayGate()
        let id = "airplay:test-\(UUID().uuidString)"
        try airPlayLink(lgTarget(tv), id: id, pairings: pairings, gate: gate) { _ in
            XCTAssertEqual(gate.step(id), "code")
            return "6476"
        }.close()
        try airPlayLink(lgTarget(tv), id: id, pairings: pairings, gate: gate) { _ in
            XCTFail("asked again once paired")
            return nil
        }.close()
        XCTAssertEqual(tv.log.with { [$0.transientM1s, $0.pinStarts, $0.setupM1s, $0.wrongCodes] }, [0, 1, 2, 0],
                       "\(tv.log.with { $0.requests })")

        // Still in a 30 s backoff from tries before.
        let slow = try FakeAppleTV(.lg("6476", locked: 30))
        defer { slow.stop() }
        let id2 = "airplay:test-\(UUID().uuidString)"
        var asks = 0
        var sent = 0
        var shownAgain = ""
        let w: String
        do {
            try airPlayLink(lgTarget(slow), id: id2, pairings: pairings, gate: gate) { _ in
                asks += 1
                switch asks {
                case 1: return "6476"
                case 2:
                    XCTAssertEqual(gate.step(id2), "code")
                    let left = gate.waitLeft(id2) ?? 0
                    XCTAssertTrue(left > 27 && left <= 30, "\(left)")
                    sent = slow.log.with { $0.requests.count }
                    return "6476" // typed before the wait is over: kept, not sent
                default:
                    // A show asked meanwhile: the same code, nothing to the TV.
                    do {
                        try airPlayLink(lgTarget(slow), id: id2, pairings: pairings, gate: gate) { _ in nil }.close()
                    } catch {
                        shownAgain = error.localizedDescription
                    }
                    return nil
                }
            }.close()
            w = "started"
        } catch {
            w = error.localizedDescription
        }
        XCTAssertEqual(asks, 3, w)
        XCTAssertTrue(shownAgain.contains("type the code it shows"), shownAgain)
        XCTAssertEqual(slow.log.with { $0.requests.count }, sent, "nothing went to the TV in its wait")
        XCTAssertEqual(slow.log.with { [$0.pinStarts, $0.setupM1s, $0.wrongCodes] }, [1, 1, 0])
        // Given up in the wait: its lockout stands (a new show would be another code shown, another try).
        XCTAssertEqual(gate.step(id2), "locked")
    }

    /// An Apple device saying "pair once" (a Mac's 0x204, allowing anyone) takes a transient pairing: it gets one
    /// transient M1 and no request for a code.
    func testAnAppleDeviceThatPairsOnceStillGetsTransientFirst() throws {
        var cfg = FakeAppleTV.Config()
        cfg.flags = 0x204
        let tv = try FakeAppleTV(cfg)
        defer { tv.stop() }
        var t = tv.target()
        t.flags = 0x204
        let l = try AirPlayLink.open(t, pairing: nil)
        l.close()
        XCTAssertEqual(l.how, "transient")
        XCTAssertEqual(tv.log.with { [$0.transientM1s, $0.pinStarts] }, [1, 0])
    }

    /// The words of a code typed while the TV refuses tries (the window says them and stays open).
    func testACodeTypedTooEarlyIsRefusedWithTheWait() {
        XCTAssertEqual(AirPlayFail.codeLater("Living room TV", 30),
                       "Living room TV refuses tries for 30 s: then type the code on its screen again")
    }
}
