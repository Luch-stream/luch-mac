// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import LuchProto

final class LogConcurrencyTests: XCTestCase {
    func testConcurrentLogsDoNotLoseOrInterleaveLines() throws {
        let path = NSTemporaryDirectory() + "luch-log-test-\(UUID().uuidString).log"
        logFile = path
        defer {
            logFile = nil
            try? FileManager.default.removeItem(atPath: path)
        }
        DispatchQueue.concurrentPerform(iterations: 1000) { i in
            log("line \(i)")
        }
        let text = RotatingLog.tail(path, maxBytes: 1 << 20)
        let lines = text.split(separator: "\n").filter { $0.contains("line ") }
        XCTAssertEqual(lines.count, 1000)
    }
}
