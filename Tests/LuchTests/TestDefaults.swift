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

/// UserDefaults kept in a dictionary under a lock: the calls the app makes (object, string, bool, double, integer,
/// set, removeObject) never reach cfprefsd or a file.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() {
        super.init(suiteName: nil)!
    }

    override func object(forKey key: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    override func set(_ value: Any?, forKey key: String) {
        lock.lock()
        values[key] = value
        lock.unlock()
    }

    override func removeObject(forKey key: String) { set(nil, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Float, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ url: URL?, forKey key: String) { set(url as Any?, forKey: key) }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func url(forKey key: String) -> URL? { object(forKey: key) as? URL }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func dictionaryRepresentation() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

extension XCTestCase {
    /// Settings that start empty, are this test's alone and are gone when it ends: in memory, so what a test wrote
    /// is what it reads, at once, from any thread. A file-backed suite goes through cfprefsd, which writes behind
    /// the process's back: on a busy CI runner a value written one moment read back as the one before it
    /// (ThisMacGroupTests on 2026-12-18: the route just set to "Headphones" read "BuiltInSpeakerDevice").
    func scratchDefaults() -> UserDefaults {
        MemoryDefaults()
    }

    /// Settings kept in a file of their own, for a test about that file; the file goes when the test ends.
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
