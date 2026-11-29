// What the menu stores between launches, read from a suite of its own so the real settings stay untouched.
// SPDX-License-Identifier: GPL-3.0-or-later
@testable import LuchApp
import XCTest

final class PreferencesTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "luch.tests.preferences.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testTheSoundFrameIsOneOfFiveTenTwentyAndAnythingElseIsTwenty() {
        let preferences = Preferences(defaults: defaults)
        XCTAssertEqual(preferences.audioFrameMs, 20, "nothing stored yet")
        for ms in Preferences.audioFrameMsChoices {
            preferences.audioFrameMs = ms
            XCTAssertEqual(preferences.audioFrameMs, ms)
            XCTAssertEqual(defaults.integer(forKey: "audioFrameMs"), ms)
        }
        defaults.set(7, forKey: "audioFrameMs")
        XCTAssertEqual(preferences.audioFrameMs, 20, "a value the menu never offers is not used")
        defaults.set(0, forKey: "audioFrameMs")
        XCTAssertEqual(preferences.audioFrameMs, 20)
    }
}
