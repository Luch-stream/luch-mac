// macOS and iOS let Bonjour traffic through only for the service types an app's Info.plist names (NSBonjourServices):
// a type the code browses or publishes and the list leaves out is blocked without a word ("tv: cannot browse
// _googlecast._tcp"). The lists of Luch.app, LuchViewer.app and the iOS app against the types in their code.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest

final class BonjourServicesTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    /// Every `"_name._tcp"` / `"_name._udp"` literal in the Swift files under `dirs`.
    private func typesInCode(_ dirs: [String]) throws -> Set<String> {
        var out = Set<String>()
        let pattern = try NSRegularExpression(pattern: #""(_[a-z0-9-]+\._(?:tcp|udp))""#)
        for dir in dirs {
            let base = root.appendingPathComponent(dir)
            guard let e = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let f as URL in e where f.pathExtension == "swift" {
                let text = try String(contentsOf: f, encoding: .utf8)
                for m in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    out.insert(String(text[Range(m.range(at: 1), in: text)!]))
                }
            }
        }
        return out
    }

    /// The `<string>` entries of the NSBonjourServices array in a plist written inside a file (the build scripts).
    private func plistList(_ file: String) throws -> Set<String> {
        let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        guard let key = text.range(of: "<key>NSBonjourServices</key>"),
              let end = text.range(of: "</array>", range: key.upperBound..<text.endIndex) else { return [] }
        let block = String(text[key.upperBound..<end.lowerBound])
        let pattern = try NSRegularExpression(pattern: #"<string>([^<]+)</string>"#)
        return Set(pattern.matches(in: block, range: NSRange(block.startIndex..., in: block)).map {
            String(block[Range($0.range(at: 1), in: block)!])
        })
    }

    /// The NSBonjourServices list of the iOS app in ios/project.yml.
    private func yamlList(_ file: String) throws -> Set<String> {
        let lines = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8).components(separatedBy: "\n")
        guard let at = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "NSBonjourServices:" }) else {
            return []
        }
        var out = Set<String>()
        for l in lines[(at + 1)...] {
            let t = l.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("- ") else { break }
            out.insert(String(t.dropFirst(2)))
        }
        return out
    }

    func testLuchAppNamesEveryServiceItUses() throws {
        let code = try typesInCode(["Sources"])
        XCTAssertTrue(code.contains("_googlecast._tcp"), "the scan finds the Cast browser's type")
        XCTAssertEqual(try plistList("Tools/make-app.sh"), code)
    }

    func testTheViewerAndTheIOSAppNameEveryServiceTheirCodeUses() throws {
        let viewer = try typesInCode(["Sources/LuchProto", "Sources/LuchReceive", "Sources/LuchReceiveUI",
                                      "Sources/LuchAudio", "Sources/LuchViewer"])
        XCTAssertTrue(viewer.isSubset(of: try plistList("Tools/make-viewer.sh")), "\(viewer)")
        let ios = try typesInCode(["Sources/LuchProto", "Sources/LuchReceive", "ios/Sources"])
        XCTAssertTrue(ios.isSubset(of: try yamlList("ios/project.yml")), "\(ios)")
    }
}
