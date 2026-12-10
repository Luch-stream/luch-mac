// The shared text rule (PROTOCOL.md 4b, "Episodes"): text a page or another device gave, shown on a TV's button or in
// a menu, made one line without control or direction-changing characters, of a bounded length. EpisodeNav cleans a
// page's nav with it, TVShowing a show's title and its sender's name.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum OneLine {
    /// `text` as one line: C0 and C1 controls, line and paragraph separators, zero-width and invisible characters
    /// (U+200B-200D, U+2060-2065, U+FEFF, U+FFF9-FFFB) and the bidirectional marks, embeddings, overrides and isolates
    /// (U+200E/F, U+202A-202E, U+2066-2069, U+061C) become a space; runs of whitespace become one space; trimmed; at
    /// most `limit` code points (Unicode scalars, as Rust's `chars` counts them), trimmed again after the cut.
    public static func text(_ text: String, limit: Int) -> String {
        var out = String.UnicodeScalarView()
        var space = true // at the start: what would be a leading space is left out
        for u in text.unicodeScalars {
            if invisible(u) || u.properties.isWhitespace {
                if !space { out.append(" ") }
                space = true
            } else {
                out.append(u)
                space = false
            }
        }
        let cut = String(String.UnicodeScalarView(out.prefix(limit)))
        return cut.hasSuffix(" ") ? String(cut.dropLast()) : cut
    }

    private static func invisible(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029, 0x200B...0x200F, 0x2060...0x2065, 0xFEFF, 0xFFF9...0xFFFB,
             0x202A...0x202E, 0x2066...0x2069, 0x061C:
            return true
        default:
            return false
        }
    }
}
