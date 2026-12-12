// AirPlay TVs that show a code (LUCH-6K, LUCH-5J; as luchd's a_tv_showing_its_code_gets_no_new_try_until_it_is_typed
// and a_locked_out_tv_gets_nothing_until_its_time_and_says_how_long): one try at a time to a TV, nothing new while its
// code waits, nothing while it is locked out after wrong codes, a code typed when none waits never sent.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import XCTest
@testable import LuchTV

final class AirPlayGateTests: XCTestCase {
    private func store() throws -> (AirPlayPairings, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airplay-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (AirPlayPairings(dir: dir), dir)
    }

    private func words(_ f: () throws -> AirPlayLink) -> String {
        do {
            let l = try f()
            l.close()
            return "started"
        } catch {
            return error.localizedDescription
        }
    }

    func testATVShowingItsCodeGetsNoNewTryUntilItIsTyped() throws {
        // As an LG says it: "pair once", a transient pairing refused, the code shown after /pair-pin-start.
        let tv = try FakeAppleTV(.init(pairing: .code("4821"), pinInInfo: false))
        defer { tv.stop() }
        let (pairings, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = AirPlayGate()
        let id = "airplay:test-\(UUID().uuidString)"
        let asked = DispatchSemaphore(value: 0)
        let typed = DispatchSemaphore(value: 0)
        let asks = Locked(0)
        let results = Locked<[String]>([])

        // Two shows at once (a double click, the menu and luchctl): one try reaches the TV, one code on its screen.
        for _ in 0..<2 {
            Thread.detachNewThread {
                let w = self.words {
                    try airPlayLink(tv.target(), id: id, pairings: pairings, gate: gate) { password in
                        XCTAssertFalse(password)
                        asks.withLock { $0 += 1 }
                        asked.signal()
                        typed.wait()
                        return "4821"
                    }
                }
                results.withLock { $0.append(w) }
            }
        }
        XCTAssertEqual(asked.wait(timeout: .now() + 10), .success)
        let deadline = Date().addingTimeInterval(10)
        while results.withLock({ $0.count }) < 1, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(results.withLock { $0.count }, 1, "the second show ended at once")
        XCTAssertEqual(asks.withLock { $0 }, 1)
        XCTAssertEqual(tv.log.with { $0.pinStarts }, 1)
        XCTAssertEqual(gate.step(id), "code")

        // Asked again and again while the code waits: the same code is asked for, nothing goes to the TV.
        let sent = tv.log.with { $0.requests.count }
        for _ in 0..<10 {
            let w = words {
                try airPlayLink(tv.target(), id: id, pairings: pairings, gate: gate) { _ in
                    XCTFail("a second window for the code")
                    return nil
                }
            }
            XCTAssertTrue(w.contains("type the code it shows"), w)
        }
        XCTAssertEqual(tv.log.with { $0.requests.count }, sent, "nothing went to the TV while its code waited")

        typed.signal()
        while results.withLock({ $0.count }) < 2, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertTrue(results.withLock { $0 }.contains("started"), "\(results.withLock { $0 })")
        XCTAssertEqual(tv.log.with { [$0.pinStarts, $0.wrongCodes] }, [1, 0])
        XCTAssertNotNil(pairings.pairing(id))
        XCTAssertEqual(gate.step(id), "none")

        // Forgotten: a TV that showed a code goes straight to its code, no transient pairing tried first.
        pairings.forget(id)
        let transients = tv.log.with { $0.transientM1s }
        // The person types after the code's time is up: not sent (it would be a wrong code), the TV told nothing.
        gate.askFor = 0.3
        var atAsk = 0
        let late = words {
            try airPlayLink(tv.target(), id: id, pairings: pairings, gate: gate) { _ in
                atAsk = tv.log.with { $0.requests.count }
                Thread.sleep(forTimeInterval: 0.6)
                XCTAssertFalse(gate.codeWaits(id))
                return "4821"
            }
        }
        XCTAssertTrue(late.contains("no longer shows that code"), late)
        XCTAssertEqual(tv.log.with { $0.transientM1s }, transients, "straight to its code")
        XCTAssertEqual(tv.log.with { $0.requests.count }, atAsk, "a code with none waiting is not sent")
        XCTAssertEqual(tv.log.with { $0.wrongCodes }, 0)

        // Given up (Cancel): the code is let go, the next show may ask for a new one.
        gate.askFor = 180
        let cancelled = words {
            try airPlayLink(tv.target(), id: id, pairings: pairings, gate: gate) { _ in nil }
        }
        XCTAssertTrue(cancelled.contains("cancelled"), cancelled)
        XCTAssertEqual(gate.step(id), "none")
    }

    func testALockedOutTVGetsNothingUntilItsTimeAndSaysHowLong() throws {
        // Its lockout longer than a code is kept through (2 min): a lockout, not a wait with the code kept.
        let tv = try FakeAppleTV(.init(pairing: .code("4821"), lockAfterWrong: 200))
        defer { tv.stop() }
        let (pairings, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = AirPlayGate()
        let id = "airplay:test-\(UUID().uuidString)"
        let wrong = words { try airPlayLink(tv.target(), id: id, pairings: pairings, gate: gate) { _ in "0000" } }
        XCTAssertTrue(wrong.contains("wrong"), wrong)
        // Asked again after the wrong code: a new code shown (pair-setup waits for the code typed), and the code
        // typed meets the lockout at M1.
        var asked = 0
        let locked = words {
            try airPlayLink(tv.target(), id: id, pairings: pairings, gate: gate) { _ in
                asked += 1
                return "4821"
            }
        }
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(locked.contains("refuses new tries") && locked.contains("try again in 4 min"), locked)
        XCTAssertEqual(gate.step(id), "locked")
        let sent = tv.log.with { $0.requests.count }
        for _ in 0..<10 {
            let w = words {
                try airPlayLink(tv.target(), id: id, pairings: pairings, gate: gate) { _ in
                    XCTFail("asked while locked out")
                    return nil
                }
            }
            XCTAssertTrue(w.contains("try again in"), w)
        }
        XCTAssertEqual(tv.log.with { $0.requests.count }, sent, "nothing went to the TV while it was locked out")
        XCTAssertEqual(tv.log.with { [$0.pinStarts, $0.setupM1s, $0.wrongCodes] }, [2, 2, 1])
        // Its time over (made short here), a try goes to it again: a new code shown.
        gate.lockOut(id, 0.2)
        Thread.sleep(forTimeInterval: 0.3)
        _ = words { try airPlayLink(tv.target(), id: id, pairings: pairings, gate: gate) { _ in nil } }
        XCTAssertEqual(tv.log.with { $0.pinStarts }, 3, "a try once the lockout is over")
    }

    /// The lockout a pair-setup M2 says (luch-parity's pair_codes.json `locked_at_m2` rows).
    func testTheLockoutIsReadAtM2() {
        func hex(_ s: String) -> [UInt8] {
            stride(from: 0, to: s.count, by: 2).map {
                let i = s.index(s.startIndex, offsetBy: $0)
                return UInt8(s[i..<s.index(i, offsetBy: 2)], radix: 16)!
            }
        }
        XCTAssertEqual(AirPlayGate.lockout(in: hex("06010207010308011e")), 30)
        XCTAssertEqual(AirPlayGate.lockout(in: hex("060102070103")), 60)
        XCTAssertEqual(AirPlayGate.lockout(in: hex("060102070105")), 60)
        XCTAssertEqual(AirPlayGate.lockout(in: hex("06010207010308020020")), 3600, "8192 s taken as an hour")
        XCTAssertNil(AirPlayGate.lockout(in: hex("0601020210f5b63999cc2973352f1318e9faf3744e")))
        XCTAssertNil(AirPlayGate.lockout(in: hex("060102070107")))
        XCTAssertEqual(AirPlayGate.wait(45), "45 s")
        XCTAssertEqual(AirPlayGate.wait(600), "10 min")
    }
}
