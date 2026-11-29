// The pages and test vectors the Mac shares with luch-linux (luchd's web, presenter and latency pages, the GNOME
// extension's plain words) live in that repository. The tests that keep both copies equal read it from LUCH_LINUX,
// or from a luch-linux checkout next to this one, and are skipped when there is none.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest

enum LuchLinux {
    /// The luch-linux checkout, if one is found.
    static var root: URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["LUCH_LINUX"], !env.isEmpty {
            candidates.append(URL(fileURLWithPath: env, isDirectory: true))
        }
        // Tests/LuchTests/LuchLinux.swift -> the repository -> its parent.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        candidates.append(repo.deletingLastPathComponent().appendingPathComponent("luch-linux", isDirectory: true))
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("luchd/src").path) }
    }

    /// A file of luch-linux, or a skip when the checkout is not there.
    static func file(_ path: String) throws -> URL {
        guard let root else {
            throw XCTSkip("no luch-linux checkout (set LUCH_LINUX) for \(path)")
        }
        return root.appendingPathComponent(path)
    }
}

/// A fixture kept in Tests/Fixtures.
func fixture(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/\(name)")
}
