// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import LuchApp
@testable import LuchReport

/// The form's Send: Stop only asks the upload to stop; what the form does next is what the upload says it did. A
/// report whose event is in counts as sent even when Stop was pressed (PROTOCOL.md 6b).
final class ReportSendFlowTests: XCTestCase {
    /// An upload that ends only when the test says so; Stop makes it end with `onStop`.
    private final class FakeSending: ReportSending, @unchecked Sendable {
        var finished: ((Result<ReportSender.Sent, ReportError>) -> Void)?
        var onStop: Result<ReportSender.Sent, ReportError>?
        var cancels = 0

        func start(progress: @escaping (Double) -> Void,
                   finished: @escaping (Result<ReportSender.Sent, ReportError>) -> Void) {
            self.finished = finished
        }

        func cancel() {
            cancels += 1
            if let r = onStop {
                let f = finished
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { f?(r) }
            }
        }
    }

    private let sent = ReportSender.Sent(number: "LUCH-01234567", eventID: String(repeating: "e", count: 32),
                                         reportID: "0123456789abcdef0123456789abcdef", notSent: ["a.mp4: stopped"])

    func testStopAfterTheEventIsInEndsAsSent() {
        let fake = FakeSending()
        fake.onStop = .success(sent)
        let ended = expectation(description: "ended")
        var got: Result<ReportSender.Sent, ReportError>?
        let flow = ReportSendFlow(fake, progress: { _ in }) { r in
            got = r
            ended.fulfill()
        }
        flow.stop()
        XCTAssertTrue(flow.stopping)
        flow.stop()
        XCTAssertEqual(fake.cancels, 1, "one Stop")
        wait(for: [ended], timeout: 2)
        guard case let .success(s)? = got else { return XCTFail("a sent report is not thrown away: \(String(describing: got))") }
        XCTAssertEqual(s.number, "LUCH-01234567")
        XCTAssertEqual(ReportSendFlow.next(got!), .sent)
    }

    func testStopBeforeTheEventIsInGoesBackToTheFile() {
        let fake = FakeSending()
        fake.onStop = .failure(ReportError(ReportSender.stopped))
        let ended = expectation(description: "ended")
        var got: Result<ReportSender.Sent, ReportError>?
        let flow = ReportSendFlow(fake, progress: { _ in }) { r in
            got = r
            ended.fulfill()
        }
        flow.stop()
        wait(for: [ended], timeout: 2)
        XCTAssertEqual(ReportSendFlow.next(got!), .backToFile)
    }

    func testTheEndIsSaidOnceAndAFailureIsAFailure() {
        let fake = FakeSending()
        var ends = 0
        _ = ReportSendFlow(fake, progress: { _ in }) { _ in ends += 1 }
        fake.finished?(.failure(ReportError("the developers' server answered HTTP 502")))
        fake.finished?(.success(sent))
        XCTAssertEqual(ends, 1)
        XCTAssertEqual(ReportSendFlow.next(.failure(ReportError("x"))), .failed("x"))
        XCTAssertEqual(ReportSendFlow.next(.success(sent)), .sent)
    }
}
