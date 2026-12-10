// Settings for one test that leave nothing behind on the Mac that ran it.
// SPDX-License-Identifier: GPL-3.0-or-later
//
// A named suite (UserDefaults(suiteName: "luch-test-…")) writes ~/Library/Preferences/<name>.plist, and removing
// the domain afterwards does not take the file away: cfprefsd writes it back empty when the test process exits, so
// every run added one more entry to `defaults domains`. Here the suite is a plist file of its own in a folder of
// its own under the temporary directory (CFPreferences takes an absolute path as a domain), and the folder goes
// when the test ends, so cfprefsd has nowhere to write it back.
import Foundation
import XCTest

extension XCTestCase {
    /// Settings that start empty, are this test's alone and are gone, file and all, when it ends. Call it from
    /// setUp() or from the test itself.
    func scratchDefaults(file: StaticString = #filePath, line: UInt = #line) -> UserDefaults {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("luch-defaults-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            XCTFail("no folder for the test's settings: \(error)", file: file, line: line)
        }
        let path = dir.appendingPathComponent("settings.plist").path
        guard let defaults = UserDefaults(suiteName: path) else {
            XCTFail("no settings at \(path)", file: file, line: line)
            return UserDefaults()
        }
        addTeardownBlock {
            try? fm.removeItem(at: dir)
            XCTAssertFalse(fm.fileExists(atPath: dir.path), "the test's settings are left at \(dir.path)",
                           file: file, line: line)
        }
        return defaults
    }
}

/// No test opens a named settings suite of its own: every one goes through scratchDefaults(), so a run leaves no
/// luch-test-… domain behind in ~/Library/Preferences.
final class DefaultsLeakTests: XCTestCase {
    func testNoTestOpensANamedSuite() throws {
        let here = URL(fileURLWithPath: "\(#filePath)")
        let tests = here.deletingLastPathComponent().deletingLastPathComponent()
        let fm = FileManager.default
        let files = try XCTUnwrap(fm.enumerator(at: tests, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" && $0 != here }
        XCTAssertFalse(files.isEmpty)
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.contains("UserDefaults(suiteName") || line.contains("removePersistentDomain") {
                XCTFail("\(url.lastPathComponent):\(n + 1) opens settings of its own; use scratchDefaults(), "
                        + "a named suite stays in ~/Library/Preferences after the run")
            }
        }
    }

    func testScratchSettingsLiveOutsideThePreferencesFolder() throws {
        let defaults = scratchDefaults()
        defaults.set(42, forKey: "probe")
        XCTAssertEqual(defaults.integer(forKey: "probe"), 42)
        let prefs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: prefs.path)) ?? []
        XCTAssertFalse(names.contains { $0.contains("luch-defaults-") }, "a scratch suite landed in \(prefs.path)")
    }
}
