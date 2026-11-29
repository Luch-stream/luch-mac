// What leaves no trace of the person in an automatic report: their home folder's name, the disks they named, the
// addresses on their network, the names of their computer and their receivers (which are often people's names:
// "Anna's TV"), e-mail addresses and the names of files in Apple's “quoted” messages. Addresses become "<ip>", as the
// Android receiver's Reports.scrub writes them. A problem report made by hand has its own Redactor (LuchReport),
// which keeps who is who; this one only has to keep what failed.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

public enum Scrub {
    /// `text` without the personal parts; `names` are hidden too (3 letters or more, as whole words, in any case).
    public static func text(_ text: String, names: [String] = []) -> String {
        var t = text
        // Names first, the longest first, so a short one inside a longer one waits.
        for name in Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter({ $0.count >= 3 })
            .sorted(by: { $0.count > $1.count }) {
            t = replace(nameRegex(name), in: t) { _ in "<name>" }
        }
        t = replace(home, in: t) { _ in "/Users/<user>" }
        t = replace(volume, in: t) { _ in "/Volumes/<disk>" }
        t = replace(url, in: t) { m in
            let scheme = m.prefix { $0 != ":" }
            return "\(scheme)://<host>"
        }
        t = replace(email, in: t) { _ in "<email>" }
        t = replace(localHost, in: t) { _ in "<host>.local" }
        t = replace(quoted, in: t) { _ in "“<…>”" }
        t = replace(mac, in: t) { _ in "<mac>" }
        t = replace(ipv6, in: t) { m in
            var a = in6_addr()
            return inet_pton(AF_INET6, m, &a) == 1 ? "<ip>" : m
        }
        t = replace(ipv4, in: t) { m in
            var a = in_addr()
            return inet_pton(AF_INET, m, &a) == 1 ? "<ip>" : m
        }
        return t
    }

    /// The same failure however it varies: hex numbers and long numbers (times, sizes, pointers) and ports.
    public static func normalized(_ text: String) -> String {
        var t = replace(hex, in: text) { _ in "0x…" }
        t = replace(port, in: t) { m in String(m.prefix { $0 != ":" }) + ":N" }
        t = replace(long, in: t) { _ in "N" }
        return t
    }

    // MARK: - patterns

    private static func re(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: o)
    }

    private static let home = re(#"/Users/(?!Shared(?:/|\b))[^/\s:'"“”]+"#)
    /// A disk's name may have spaces: up to the next slash or the end of the clause.
    private static let volume = re(#"/Volumes/[^/\n:;,'"“”]+"#)
    private static let url = re(#"\b(?:https?|wss?|rtsp|ftp)://[^/\s:?#'"“”<>]+"#, [.caseInsensitive])
    private static let email = re(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
    private static let localHost = re(#"(?<![\w.-])[\w-]+(?:\.[\w-]+)*\.local\b\.?"#, [.caseInsensitive])
    private static let quoted = re(#"“[^”\n]{1,200}”"#)
    private static let ipv4 = re(#"(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9]|\.[0-9])"#)
    private static let ipv6 = re(#"(?<![\w:.])[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?:\.[0-9]{1,3}){0,3}(?:%[\w]+)?(?![\w:])"#)
    private static let mac = re(#"(?<![\w:-])[0-9A-Fa-f]{2}([:-])[0-9A-Fa-f]{2}(?:\1[0-9A-Fa-f]{2}){4}(?![\w:-])"#)
    private static let hex = re(#"\b0x[0-9A-Fa-f]+\b"#)
    private static let port = re(#"(<ip>|<host>(?:\.local)?|localhost):[0-9]{1,5}\b"#)
    private static let long = re(#"(?<![\w.])[0-9]{6,}(?![\w])"#)

    /// The name as a whole word, in any case; a name ending in a letter does not eat the start of a longer word.
    private static func nameRegex(_ name: String) -> NSRegularExpression {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let start = name.first.map { $0.isLetter || $0.isNumber } == true ? #"(?<![\p{L}\p{N}])"# : ""
        let end = name.last.map { $0.isLetter || $0.isNumber } == true ? #"(?![\p{L}\p{N}])"# : ""
        return re(start + escaped + end, [.caseInsensitive])
    }

    private static func replace(_ re: NSRegularExpression, in text: String, with f: (String) -> String) -> String {
        let ns = text as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += f(ns.substring(with: m.range))
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
}
