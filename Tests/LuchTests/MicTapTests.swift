// An Objective-C exception (what AVAudioNode installTap throws when the microphone refuses its format, LUCH-BR) is a
// Swift error through catchingObjC, not an abort.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import LuchFind
import XCTest

final class MicTapTests: XCTestCase {
    func testAnExceptionIsAnError() {
        XCTAssertThrowsError(try catchingObjC {
            NSException(name: .invalidArgumentException, reason: "required condition is false: format.sampleRate == hwFormat.sampleRate").raise()
        }) { error in
            XCTAssertTrue(error.localizedDescription.contains("hwFormat.sampleRate"), error.localizedDescription)
        }
    }

    func testNoExceptionNoError() throws {
        var ran = false
        try catchingObjC { ran = true }
        XCTAssertTrue(ran)
    }
}
