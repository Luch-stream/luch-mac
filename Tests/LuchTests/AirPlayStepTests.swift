// Each pairing step a TV gets wrong is named in the failure and in the pairing's log line (luchd's
// each_pair_setup_steps_failure_names_its_step and its neighbours; luch-parity pair_codes.json, `pair_step`); a
// signature in M6 that does not match the TV's key (LG's AirPlay SDK) is a warning, the pairing kept.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import XCTest
@testable import LuchTV

final class AirPlayStepTests: XCTestCase {
    /// A fake LG that gets `fault` wrong, named after it (the log lines of each test told apart).
    private func faultyLG(_ fault: AirPlayDevice.Fault?, locked: UInt8? = nil, name: String) throws
        -> (FakeAppleTV, AirPlayTarget) {
        var cfg = FakeAppleTV.Config.lg("6476", locked: locked)
        cfg.fault = fault
        let tv = try FakeAppleTV(cfg)
        var t = tv.target()
        t.flags = AirPlayFlags.oneTimePairing
        t.name = name
        return (tv, t)
    }

    /// The failure of the show and the code `code` typed into it.
    private func failure(_ t: AirPlayTarget, code: String = "6476") -> AirPlayFail? {
        do {
            let l = try AirPlayLink.open(t, pairing: nil)
            l.close()
        } catch AirPlayFail.code(let p) {
            do { _ = try p.finish(code) } catch { return AirPlayFail.from(error) }
        } catch {
            return AirPlayFail.from(error)
        }
        return nil
    }

    private func logged(_ name: String, _ words: String) -> Bool {
        AirPlayPairLog.last.contains { $0.contains("airplay: \(name): pairing") && $0.contains(words) }
    }

    func testEachPairSetupStepsFailureNamesItsStep() throws {
        let cases: [(AirPlayDevice.Fault, String)] = [
            (.pinStart, "the TV did not show a code: it answered the request to show a code with 500 (pin-start)"),
            (.m2Busy, "it is busy pairing with another device (M2)"),
            (.m2Unavailable, "it does not pair now (M2)"),
            (.m4BadProof, "the TV could not prove it knows the code (M4)"),
            (.m6NoIdentifier, "the TV did not confirm itself at the last step: it sent no identifier (M6)"),
            (.m6Undecryptable, "the TV did not confirm itself at the last step: its answer did not open (M6)"),
            (.m6NoKey, "the TV did not confirm itself at the last step: it sent no key (M6)"),
        ]
        for (fault, words) in cases {
            let (tv, t) = try faultyLG(fault, name: "TV with \(fault.rawValue)")
            defer { tv.stop() }
            let e = try XCTUnwrap(failure(t), "\(fault): paired")
            XCTAssertEqual(e.errorDescription, words, "\(fault)")
            XCTAssertTrue(logged(t.name, words), "\(fault): \(AirPlayPairLog.last)")
        }

        // The special cases as they were, with their step: a wrong code, and the lockout with its countdown.
        let (tv, t) = try faultyLG(nil, name: "TV with a wrong code")
        defer { tv.stop() }
        XCTAssertEqual(failure(t, code: "0000")?.errorDescription, "the code or password is wrong (M4)")
        XCTAssertTrue(logged(t.name, "(M4)"), "\(AirPlayPairLog.last)")
        let (long, lt) = try faultyLG(nil, locked: 200, name: "TV locked out")
        defer { long.stop() }
        let e = try XCTUnwrap(failure(lt))
        guard case .locked(_, .m2?) = e else { return XCTFail("not the lockout at M2: \(e)") }
        XCTAssertTrue(e.errorDescription!.hasPrefix("it refuses new tries for a while after wrong codes (M2): try again in "),
                      e.errorDescription!)
        XCTAssertTrue(logged(lt.name, "(M2)"), "\(AirPlayPairLog.last)")
    }

    /// A TV with no signature in M6 at all: the same warning kind, the pairing kept.
    func testATVWithNoM6SignaturePairsWithAWarning() throws {
        let (tv, t) = try faultyLG(.m6NoSignature, name: "TV with no M6 signature")
        defer { tv.stop() }
        var pairing: HAPPairing?
        do {
            _ = try AirPlayLink.open(t, pairing: nil)
        } catch AirPlayFail.code(let p) {
            pairing = try p.finish("6476")
        }
        XCTAssertEqual(try XCTUnwrap(pairing).pairing.theirID, tv.id)
        XCTAssertTrue(logged(t.name, "M6: warning: the TV sent no signature"), "\(AirPlayPairLog.last)")
    }

    /// Transient pair-setup (a TV that lets anyone play, or one that checks the fixed code against its own) names its
    /// steps too, in its log line "for this session".
    func testTransientPairingsFailuresNameTheirStep() throws {
        let cases: [(FakeAppleTV.Config, String)] = [
            ({ var c = FakeAppleTV.Config(); c.fault = .m2Busy; return c }(),
             "it is busy pairing with another device (M2)"),
            ({ var c = FakeAppleTV.Config(); c.fault = .m2Unavailable; return c }(), "it does not pair now (M2)"),
            ({ var c = FakeAppleTV.Config(); c.fault = .m4BadProof; return c }(),
             "the TV could not prove it knows the code (M4)"),
            ({ var c = FakeAppleTV.Config(pairing: .code("6476")); c.transientIsATry = true; c.flags = 0; return c }(),
             "it refused this Mac: it does not take the fixed code of a pairing for one session (M4)"),
        ]
        for (i, (cfg, words)) in cases.enumerated() {
            let tv = try FakeAppleTV(cfg)
            defer { tv.stop() }
            let t = tv.target(name: "Transient TV \(i)")
            XCTAssertEqual(tv.log.with { $0.pinStarts }, 0)
            let e = try XCTUnwrap(failure(t), "\(i): linked")
            XCTAssertEqual(e.errorDescription, words, "\(i)")
            XCTAssertTrue(logged(t.name, "for this session: " + words), "\(i): \(AirPlayPairLog.last)")
        }
    }

    /// An RTSP 453 while pairing is the TV busy playing, at its step; HomeKit's error 7 is busy pairing (above); a
    /// refusal at pin-start put in the words of what to allow keeps its step; the step is the last one named.
    func testBusyAndRefusalsKeepTheirStep() {
        XCTAssertEqual(codeFail(453, "/pair-setup").at(.m2).errorDescription, "it is busy playing for another device (M2)")
        XCTAssertEqual(AirPlayFail.refused(refusedWords).at(.pinStart).errorDescription,
                       "it refused this Mac: \(refusedWords) (pin-start)")
        XCTAssertEqual(AirPlayFail.other("TV (M2): it does not pair now").at(.m4).errorDescription,
                       "TV (M2): it does not pair now", "a step named already stays")
        XCTAssertEqual(AirPlayStep.named(in: "TV (M2): it does not pair now (M4)"), .m4)
        XCTAssertNil(AirPlayStep.named(in: "TV (M3): no step"))
    }

    /// A TV whose M6 signature does not match the key it sends (a local LG test receiver on LG's AirPlay SDK; pyatv
    /// does not check it): paired all the same, with a warning in the log naming M6; the key it sent is the one
    /// pair-verify then checks, strictly, and the next session goes in with it.
    func testATVWhoseM6SignatureIsWrongPairsWithAWarning() throws {
        let (tv, t) = try faultyLG(.m6BadSignature, name: "TV with a bad M6 signature")
        defer { tv.stop() }
        var pairing: HAPPairing?
        do {
            _ = try AirPlayLink.open(t, pairing: nil)
        } catch AirPlayFail.code(let p) {
            pairing = try p.finish("6476")
        }
        let p = try XCTUnwrap(pairing)
        XCTAssertEqual(p.pairing.theirID, tv.id)
        XCTAssertTrue(logged(t.name, "M6: warning: the TV's signature does not match its key"), "\(AirPlayPairLog.last)")
        let l = try AirPlayLink.open(t, pairing: p)
        XCTAssertEqual(l.how, "paired")
        l.close()
    }

    /// Pair-verify stays strict (pyatv's `verify1` checks the TV's signature too): a TV signing V2 with another key,
    /// or refusing our proof at V4, no longer takes the pairing, and the failure names its step.
    func testPairVerifysFailuresNameTheirStep() throws {
        let cases: [(AirPlayDevice.Fault, String)] = [
            (.v2BadSignature, "it no longer knows this Mac: the TV is not the one paired with (V2); pair again"),
            (.v4Refused, "it no longer knows this Mac: the TV refused this Mac's key (V4); pair again"),
        ]
        for (fault, words) in cases {
            let (tv, t) = try faultyLG(fault, name: "TV with \(fault.rawValue)")
            defer { tv.stop() }
            var pairing: HAPPairing?
            do {
                _ = try AirPlayLink.open(t, pairing: nil)
            } catch AirPlayFail.code(let p) {
                pairing = try p.finish("6476")
            }
            do {
                let l = try AirPlayLink.open(t, pairing: try XCTUnwrap(pairing))
                l.close()
                XCTFail("\(fault): verified")
            } catch let e as AirPlayFail {
                guard case .unpaired = e else { return XCTFail("\(fault): \(e)") }
                XCTAssertEqual(e.errorDescription, words, "\(fault)")
                XCTAssertTrue(logged(t.name, "pair-verify"), "\(AirPlayPairLog.last)")
            }
        }
    }
}
