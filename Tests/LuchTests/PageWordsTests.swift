// The words of the pages shared with luchd (the web receiver, the presenter view): luchd's files, every language
// with every text, put into the page as luchd's pages.rs puts them.
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
import LuchProto
@testable import LuchPresent
@testable import LuchWeb

final class PageWordsTests: XCTestCase {
    private func sections(_ file: String) throws -> [String: [String: Any]] {
        let any = try JSONSerialization.jsonObject(with: Data(file.utf8))
        return try XCTUnwrap(any as? [String: [String: Any]], "a language file is sections of texts")
    }

    /// The copy is luchd's lang/pages, file for file (Tools/sync-page-words.sh).
    func testTheWordsAreLuchds() throws {
        let dir = try LuchLinux.file("luchd/lang/pages")
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { throw XCTSkip("this luch-linux has no luchd/lang/pages") }
        let names = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".json") }
            .map { String($0.dropLast(5)) }
        let codes = ["en"] + names.filter { $0 != "en" }.sorted()
        XCTAssertEqual(PageWords.languages.map(\.code), codes, "run Tools/sync-page-words.sh")
        for (code, file) in PageWords.languages {
            let original = try String(contentsOf: dir.appendingPathComponent("\(code).json"), encoding: .utf8)
            XCTAssertEqual(file + "\n", original, "\(code).json changed in luchd: run Tools/sync-page-words.sh")
        }
    }

    func testEveryLanguageHasEveryTextOfEveryPage() throws {
        XCTAssertEqual(PageWords.languages.first?.code, "en")
        let keys = { (file: String) in try self.sections(file).mapValues { Set($0.keys) } }
        let english = try keys(PageWords.languages[0].file)
        for (code, file) in PageWords.languages {
            XCTAssertEqual(try keys(file), english, "\(code).json")
            for (page, texts) in try sections(file) {
                for (key, text) in texts {
                    let text = try XCTUnwrap(text as? String, "\(code) \(page).\(key) is text")
                    XCTAssertFalse(text.contains("<"), "\(code) \(page).\(key) goes into a <script> as it is")
                }
            }
        }
    }

    /// The pages served with words have the mark once, and nothing of it is left once they are in.
    func testThePagesHaveTheirMark() {
        for (name, page) in [("web", WebPage.html), ("present.js", PresentPage.script)] {
            XCTAssertEqual(page.components(separatedBy: PageWords.mark).count, 2, name)
            let served = PageWords.withWords(page)
            XCTAssertTrue(served.contains(PageWords.words) && !served.contains(PageWords.mark), name)
        }
    }

    func testTheWordsGoInAsTheFilesSay() throws {
        let page = PageWords.withWords("const TEXTS = /*luch:words*/{};")
        let object = String(page.dropFirst("const TEXTS = ".count).dropLast())
        let words = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(object.utf8)) as? [String: Any])
        XCTAssertEqual(words.count, PageWords.languages.count)
        for (code, file) in PageWords.languages {
            let one = try JSONSerialization.jsonObject(with: Data(file.utf8)) as? NSDictionary
            XCTAssertEqual(words[code] as? NSDictionary, one, code)
        }
    }
}
