// Framing of the control channel: one JSON object per line, at most MAX_LINE bytes (PROTOCOL.md 3).
// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchProto
import LuchNet

final class ControlLineTests: XCTestCase {
    func testAWholeLineDecodesToAMessage() throws {
        let line = Data("{\"t\":\"ping\",\"n\":1}\n".utf8)
        let message = try ControlLine.parse(line).get()
        guard case let .ping(p) = message else { return XCTFail("not ping") }
        XCTAssertEqual(p.n, 1)
    }

    func testALineWithoutItsNewlineIsTruncated() {
        let line = Data("{\"t\":\"ping\",\"n\":1}".utf8)
        XCTAssertThrowsError(try ControlLine.parse(line).get()) { error in
            XCTAssertEqual(error as? ControlLineError, .tooLongOrTruncated)
        }
    }

    func testALineOverMaxLineIsRefused() {
        let big = Data(repeating: UInt8(ascii: "a"), count: Proto.maxLine + 1) + Data([0x0a])
        XCTAssertThrowsError(try ControlLine.parse(big).get()) { error in
            XCTAssertEqual(error as? ControlLineError, .tooLongOrTruncated)
        }
    }

    func testBadJSONIsReportedAsSuch() {
        let line = Data("not json\n".utf8)
        XCTAssertThrowsError(try ControlLine.parse(line).get()) { error in
            guard case .json = (error as? ControlLineError) else { return XCTFail("\(error)") }
        }
    }

    func testEncodingEndsTheLine() throws {
        let ping = Message.ping(PingPayload(n: 3))
        let data = try XCTUnwrap(ControlLine.encode(ping))
        XCTAssertEqual(data.last, 0x0a)
        let back = try ControlLine.parse(data).get()
        guard case let .ping(p) = back else { return XCTFail("not ping") }
        XCTAssertEqual(p.n, 3)
    }

    func testTrailingBytesAfterANewlineAreNotSwallowed() {
        let two = Data("{\"t\":\"ping\",\"n\":1}\n{\"t\":\"pong\",\"n\":1}\n".utf8)
        XCTAssertThrowsError(try ControlLine.parse(two).get()) { error in
            XCTAssertEqual(error as? ControlLineError, .tooLongOrTruncated)
        }
    }
}
