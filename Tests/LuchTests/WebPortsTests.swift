// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchProto

final class WebPortsTests: XCTestCase {
    func testWebReceiverPortsSitNextToControl() {
        XCTAssertEqual(Proto.controlPort, 47800)
        XCTAssertEqual(Proto.webPort, 47801)
        XCTAssertEqual(Proto.caPort, 47803)
    }

    func testPortsAreDistinct() {
        XCTAssertEqual(Set([Proto.controlPort, Proto.webPort, Proto.caPort]).count, 3)
    }
}
