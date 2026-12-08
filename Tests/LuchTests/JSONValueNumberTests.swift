// JSONValue and large whole numbers: from the local socket (JSONSerialization's NSNumbers) an integer is read as one,
// not through a double that turns 2^53+1 into 2^53; the wire (JSONDecoder) keeps it the same; reading a huge double as
// an Int does not trap. JSONValue passes any number on as it came: a limit where one matters (an episode's numbers,
// at most 2^53−1) is the reader's (EpisodeNav.swift).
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

    func testWholeNumbersStayExact() throws {
        for read in [socket, wire] {
            XCTAssertEqual(try read("9007199254740991"), .int(9_007_199_254_740_991))
            XCTAssertEqual(try read("-9007199254740991"), .int(-9_007_199_254_740_991))
            XCTAssertEqual(try read("1"), .int(1))
            XCTAssertEqual(try read("12.5"), .double(12.5))
            // Beyond a double's exact integers, still within Int: the same number, not its rounded neighbour.
            XCTAssertEqual(try read("9007199254740993"), .int(9_007_199_254_740_993))
            XCTAssertEqual(try read("-9007199254740993"), .int(-9_007_199_254_740_993))
            XCTAssertEqual(try read("9223372036854775807"), .int(Int.max))
        }
    }

    /// Beyond Int there is no integer to keep: it is a double, as JSONDecoder reads it too.
    func testWholeNumbersBeyondIntAreDoubles() throws {
        for read in [socket, wire] {
            XCTAssertEqual(try read("18446744073709551615"), .double(18_446_744_073_709_551_615), "UInt64.max")
            XCTAssertEqual(try read("1e20"), .double(1e20))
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
