// The receiving Mac's question panel (PairPanel.swift): one up at a time, taken down whenever its question is over,
// and kept by the panels' registry until it is off the screen, never by whoever asked.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchReceive
@testable import LuchReceiveUI
import XCTest

@MainActor
final class PairPanelTests: XCTestCase {
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [PromptAnswer] = []
        func add(_ a: PromptAnswer) { lock.withLock { got.append(a) } }
        var all: [PromptAnswer] { lock.withLock { got } }
    }

    /// The app the panels belong to; whatever a test leaves up goes after it.
    private func begin() {
        _ = NSApplication.shared
        addTeardownBlock { @MainActor in
            PairPanels.up?.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
    }

    /// Lets the main queue run what was sent to it.
    private func spin(_ seconds: TimeInterval = 0.1) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Lets the main queue run until `done`, or 5 s: a test alone in its process (swift test --parallel) makes its
    /// first panel cold, which can take longer than spin()'s tenth of a second.
    private func spin(until done: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// The windows of this process the window server still shows, at the panels' level.
    private func panelsOnScreen() -> Int {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.filter {
            ($0[kCGWindowOwnerPID as String] as? Int32) == getpid()
                && ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.floatingWindow))
        }.count
    }

    func testTheQuestionGoesWhenTheReceiverIsDoneWithIt() {
        begin()
        let prompt = PanelPrompt()
        let answers = Answers()
        let close = prompt.ask(.code(sender: "iPhone", code: "123456")) { answers.add($0) }
        spin()
        XCTAssertEqual(PairPanels.up?.isUp, true)
        XCTAssertEqual(panelsOnScreen(), 1)
        close?()
        spin()
        XCTAssertNil(PairPanels.up, "let go once it is down")
        XCTAssertEqual(panelsOnScreen(), 0, "nothing of it left on the screen")
        XCTAssertEqual(answers.all, [], "taken down by the receiver: no answer")
    }

    /// The receiver drops what takes the question down without calling it: the panel is still the registry's, so it
    /// stays a real panel (its buttons work) and goes by itself later, never a window nobody owns.
    func testAPanelWhoseCloseIsDroppedIsStillOwned() {
        begin()
        let prompt = PanelPrompt()
        let answers = Answers()
        _ = prompt.ask(.code(sender: "iPhone", code: "123456")) { answers.add($0) }
        spin()
        let box = PairPanels.up
        XCTAssertEqual(box?.isUp, true)
        box?.dismiss()
        spin()
        XCTAssertEqual(answers.all, [.dismissed])
        XCTAssertNil(PairPanels.up)
        XCTAssertEqual(panelsOnScreen(), 0)
    }

    /// A new question takes the one before down (closed without an answer): one panel at a time.
    func testANewQuestionReplacesTheOneUp() {
        begin()
        let prompt = PanelPrompt()
        let first = Answers()
        let second = Answers()
        _ = prompt.ask(.code(sender: "iPhone", code: "111111")) { first.add($0) }
        spin()
        let close2 = prompt.ask(.code(sender: "iPhone", code: "222222")) { second.add($0) }
        spin()
        XCTAssertEqual(first.all, [.dismissed], "the earlier question is over")
        XCTAssertEqual(second.all, [])
        XCTAssertEqual(panelsOnScreen(), 1, "one panel up")
        close2?()
        spin()
        XCTAssertEqual(panelsOnScreen(), 0)
    }

    /// The red button: closed without an answer, and the panel is let go only after AppKit is done closing it.
    func testTheRedButtonDismisses() {
        begin()
        let prompt = PanelPrompt()
        let answers = Answers()
        let close = prompt.ask(.allow(sender: "Laptop", why: .withoutEncryption)) { answers.add($0) }
        spin()
        let window = NSApp.windows.first { $0 is NSPanel && $0.isVisible }
        XCTAssertNotNil(window)
        window?.performClose(nil)
        XCTAssertNotNil(PairPanels.up, "not let go from inside its own close")
        spin()
        XCTAssertEqual(answers.all, [.dismissed])
        XCTAssertNil(PairPanels.up)
        close?()  // the receiver takes it down after the answer too: nothing happens
        spin()
        XCTAssertEqual(panelsOnScreen(), 0)
    }

    /// Taken down before the main thread got to put it up: it never shows.
    func testClosedBeforeShownNeverShows() {
        begin()
        let prompt = PanelPrompt()
        let close = prompt.ask(.code(sender: "iPhone", code: "123456")) { _ in }
        close?()
        // The show and the close are both queued on the main queue: run it first, then give a cold process time.
        spin()
        spin(until: { PairPanels.up == nil && panelsOnScreen() == 0 })
        XCTAssertNil(PairPanels.up)
        XCTAssertEqual(panelsOnScreen(), 0)
    }
}
