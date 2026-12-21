// The words of the pages the Mac serves as luchd does (the web receiver, the presenter view): luchd's JSON files,
// one per language (luch-linux luchd/lang/pages, copied by Tools/sync-page-words.sh into PageWordsFiles.swift). A
// page holds `/*luch:words*/{}` where its words go; every language's file is put there as the page is served,
// `{"en": {..}, "ru": {..}}`, and the page takes its section in the browser's language, as luchd's pages.rs does.
// SPDX-License-Identifier: GPL-3.0-or-later

public enum PageWords {
    /// Where a page's words go.
    public static let mark = "/*luch:words*/{}"

    /// Every language's words as one script object, `{"en": <en.json>, "ru": <ru.json>, ..}`.
    public static let words: String = {
        let parts = languages.map { lang -> String in
            var file = Substring(lang.file)
            while file.last?.isWhitespace == true { file.removeLast() }
            return "\"\(lang.code)\": \(file)"
        }
        return "{" + parts.joined(separator: ", ") + "}"
    }()

    /// The page `src` with the words in its mark.
    public static func withWords(_ src: String) -> String {
        guard let range = src.range(of: mark) else { return src }
        return src.replacingCharacters(in: range, with: words)
    }
}
