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
        scratchSettings(file: file, line: line).defaults
    }

    /// The same, and the one file they are kept in.
    func scratchSettings(file: StaticString = #filePath, line: UInt = #line) -> (defaults: UserDefaults, file: URL) {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("luch-defaults-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            XCTFail("no folder for the test's settings: \(error)", file: file, line: line)
        }
        let plist = dir.appendingPathComponent("settings.plist")
        let path = plist.path
        guard let defaults = UserDefaults(suiteName: path) else {
            XCTFail("no settings at \(path)", file: file, line: line)
            return (UserDefaults(), plist)
        }
        addTeardownBlock {
            try? fm.removeItem(at: dir)
            XCTAssertFalse(fm.fileExists(atPath: dir.path), "the test's settings are left at \(dir.path)",
                           file: file, line: line)
        }
        return (defaults, plist)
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
            where line.contains("suiteName:") || line.contains("addSuite(named") || line.contains("removePersistentDomain") {
                XCTFail("\(url.lastPathComponent):\(n + 1) opens settings of its own; use scratchDefaults(), "
                        + "a named suite stays in ~/Library/Preferences after the run")
            }
        }
    }

    func testScratchSettingsLiveOutsideThePreferencesFolder() throws {
        let (defaults, file) = scratchSettings()
        defaults.set(42, forKey: "probe")
        defaults.synchronize()
        XCTAssertEqual(UserDefaults(suiteName: file.path)?.integer(forKey: "probe"), 42)
        XCTAssertTrue(file.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "kept in its own file, not ~/Library/Preferences")
    }
}
