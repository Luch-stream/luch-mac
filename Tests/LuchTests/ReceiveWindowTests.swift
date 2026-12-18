// The receiving Mac's window (MacReceiver.swift): a session brings it up and takes it away again when it ends; one
// its person opened stays; a sender that starts again at once keeps it.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import LuchReceiveUI
import XCTest

@MainActor
final class ReceiveWindowTests: XCTestCase {
    private func made() -> MacReceiver {
        _ = NSApplication.shared
        let r = MacReceiver()
        r.hideAfter = 0.2
        addTeardownBlock { @MainActor in
            r.window?.orderOut(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return r
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testTheWindowASessionBroughtUpGoesWhenItEnds() {
        let r = made()
        r.session("PC")
        XCTAssertEqual(r.window?.isVisible, true)
        r.session(nil)
        XCTAssertEqual(r.window?.isVisible, true, "not at once: the sender may start again")
        spin(0.6)
        XCTAssertEqual(r.window?.isVisible, false)
        r.session("PC")
        XCTAssertEqual(r.window?.isVisible, true, "the next session brings it up again")
        r.session(nil)
        spin(0.6)
        XCTAssertEqual(r.window?.isVisible, false)
    }

    func testASenderThatStartsAgainAtOnceKeepsTheWindow() {
        let r = made()
        r.session("PC")
        r.session(nil)
        spin(0.05)
        r.session("PC")
        spin(0.6)
        XCTAssertEqual(r.window?.isVisible, true)
        r.session(nil)
        spin(0.6)
        XCTAssertEqual(r.window?.isVisible, false, "and it still goes with that session")
    }

    func testTheWindowItsPersonOpenedStays() {
        let r = made()
        r.showWindow()
        r.session("PC")
        r.session(nil)
        spin(0.6)
        XCTAssertEqual(r.window?.isVisible, true)
    }

    func testAWindowItsPersonAskedForDuringASessionStays() {
        let r = made()
        r.session("PC")
        r.showWindow()
        r.session(nil)
        spin(0.6)
        XCTAssertEqual(r.window?.isVisible, true)
    }

    func testASessionThatDoesNotBringTheWindowUpLeavesItAlone() {
        let r = made()
        r.bringToFront = false
        r.session("PC")
        XCTAssertNil(r.window)
        r.session(nil)
        spin(0.6)
        XCTAssertNil(r.window)
    }
}
