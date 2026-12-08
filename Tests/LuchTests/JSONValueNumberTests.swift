// JSONValue and whole numbers a double cannot hold exactly (beyond ±(2^53−1)): from the local socket
// (JSONSerialization's NSNumbers) and from the wire (JSONDecoder), none goes on changed, and reading one as an Int
// does not trap.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import XCTest

final class JSONValueNumberTests: XCTestCase {
    private func socket(_ number: String) throws -> JSONValue {
        let read = try XCTUnwrap(JSONSerialization.jsonObject(with: Data("{\"n\":\(number)}".utf8)) as? [String: Any])
        return JSONValue.values(read)["n"] ?? .null
    }

    private func wire(_ number: String) throws -> JSONValue {
        try JSONDecoder().decode([String: JSONValue].self, from: Data("{\"n\":\(number)}".utf8))["n"] ?? .null
    }

    func testWholeNumbersADoubleHoldsStayExact() throws {
        for read in [socket, wire] {
            XCTAssertEqual(try read("9007199254740991"), .int(9_007_199_254_740_991))
            XCTAssertEqual(try read("-9007199254740991"), .int(-9_007_199_254_740_991))
            XCTAssertEqual(try read("1"), .int(1))
            XCTAssertEqual(try read("12.5"), .double(12.5))
        }
    }

    /// 2^53+1 read through a double became 2^53, a different number: such a number is not passed on (null).
    func testWholeNumbersBeyondADoublesAreNotPassedOnChanged() throws {
        for read in [socket, wire] {
            for n in ["9007199254740993", "-9007199254740993", "9223372036854775807", "18446744073709551615",
                      "99999999999999999999", "1e20"] {
                XCTAssertEqual(try read(n), .null, n)
            }
        }
    }

    func testReadingAHugeDoubleAsAnIntDoesNotTrap() {
        XCTAssertNil(JSONValue.double(1e20).int)
        XCTAssertNil(JSONValue.double(-1e300).int)
        XCTAssertNil(JSONValue.double(.nan).int)
        XCTAssertNil(JSONValue.double(.infinity).int)
        XCTAssertEqual(JSONValue.double(12.5).int, 12)
        XCTAssertEqual(JSONValue.double(-3.9).int, -3)
    }
}
