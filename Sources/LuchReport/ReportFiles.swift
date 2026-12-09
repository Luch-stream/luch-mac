// A problem report's files (PROTOCOL.md 6b): GlitchTip throws Sentry `attachment` items away, so the small ones go
// in the event (base64 in `extra`) and the others to luch-files after the event is in, by a PUT each. Here: where each
// file goes and under which name, and what each luch-files answer leads to; the PUTs themselves are ReportSender's.
// luch-parity's spec/report_files.json holds every sender to the same tables.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import LuchCrash
import UniformTypeIdentifiers

public enum ReportFiles {
    /// The inline files together at most, before base64.
    public static let inlineMax = 280 * 1024
    /// luch-files' limits per file, per event in bytes and in files.
    public static let uploadMax = 200 << 20
    public static let eventUploadsMax = 400 << 20
    public static let uploadsMax = 12
    static let nameMax = 80
    /// Files over this are asked about first with luch-files' pre-check (`OPTIONS …?size=N`, PROTOCOL.md 6b): a
    /// refusal while a big body goes is lost in a failed write.
    public static let checkOver = 1 << 20
    /// Pauses (s) before each retry: a network error, 400 incomplete, 429 and 503; and 403 event_unknown.
    static let again = [2, 4, 8, 16]
    static let queue = [5, 10, 20, 40]
    static let retryAfterMax = 60
    /// Answers after which the event's other files are left out too.
    static let stopRest: Set<String> = ["event_unknown", "event_expired", "event_too_large", "too_many_files",
                                        "storage_full"]

    /// A new report id: 32 lowercase hex digits.
    public static func newID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Whether `s` is a report id.
    public static func isID(_ s: String) -> Bool {
        s.utf8.count == 32 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public enum Where: String, Sendable {
        case inline
        case upload
        case leftOut = "left_out"
    }

    /// A file of the report: where it is, its size, its type and what it is for a developer.
    public struct File: Sendable {
        public var url: URL
        public var bytes: Int
        public var mime: String
        public var title: String

        public init(url: URL, bytes: Int, mime: String, title: String) {
            self.url = url
            self.bytes = bytes
            self.mime = mime
            self.title = title
        }

        /// The file on disk, its size and type read from it; nil when it cannot be read.
        public init?(_ url: URL, title: String) {
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]))
                .flatMap({ $0.isRegularFile == true ? $0.fileSize : nil }) else { return nil }
            self.init(url: url, bytes: size, mime: ReportFiles.mime(url), title: title)
        }
    }

    /// One file, where it goes and the name it goes under.
    public struct Placed: Sendable {
        public var name: String
        public var bytes: Int
        public var `where`: Where
    }

    public static func mime(_ url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    /// In order: inline while the inline ones stay within `inlineMax`, else uploaded within luch-files' limits, else
    /// left out. Every file takes its name, so the same file has the same name wherever it is said.
    public static func plan(sizes: [(String, Int)]) -> [Placed] {
        var taken: Set<String> = []
        var inline = 0, uploaded = 0, uploads = 0
        return sizes.map { raw, size in
            let name = unique(safeName(raw), &taken)
            let w: Where
            if inline + size <= inlineMax {
                w = .inline
                inline += size
            } else if size <= uploadMax, uploads < uploadsMax, uploaded + size <= eventUploadsMax {
                w = .upload
                uploads += 1
                uploaded += size
            } else {
                w = .leftOut
            }
            return Placed(name: name, bytes: size, where: w)
        }
    }

    /// `[A-Za-z0-9._-]`, 1 to 80, not starting with a dot: any other code point becomes '-', leading dots go (nothing
    /// left: "file"), a longer name keeps its last 80 (leading dots dropped again).
    public static func safeName(_ raw: String) -> String {
        let mapped = String(raw.unicodeScalars.map { c -> Character in
            let ok = ("a"..."z").contains(c) || ("A"..."Z").contains(c) || ("0"..."9").contains(c)
                || c == "." || c == "_" || c == "-"
            return ok ? Character(c) : "-"
        })
        var n = dropDots(mapped)
        if n.count > nameMax { n = dropDots(String(n.suffix(nameMax))) }
        return n.isEmpty ? "file" : n
    }

    private static func dropDots(_ s: String) -> String { String(s.drop { $0 == "." }) }

    /// `name`, or with -2, -3... before its extension (from its last dot) when taken; then taken. An extension that
    /// leaves no room keeps the suffix's last 80 characters; nothing left is "file-k".
    static func unique(_ name: String, _ taken: inout Set<String>) -> String {
        var n = name
        let dot = name.lastIndex(of: ".").flatMap { $0 > name.startIndex ? $0 : nil }
        let stem = dot.map { String(name[..<$0]) } ?? name, ext = dot.map { String(name[$0...]) } ?? ""
        var k = 2
        while taken.contains(n) {
            var suffix = "-\(k)\(ext)"
            if suffix.count > nameMax { suffix = String(suffix.suffix(nameMax)) }
            let cut = min(stem.count, max(0, stem.count + suffix.count - nameMax))
            n = dropDots(String(stem.dropFirst(cut)) + suffix)
            if n.isEmpty { n = "file-\(k)" }
            k += 1
        }
        taken.insert(n)
        return n
    }

    /// `<scheme>://<host[:port]>/luch-files/`, next to the DSN's GlitchTip.
    public static func base(_ dsn: Sentry.DSN) -> URL {
        var c = URLComponents()
        let u = URLComponents(url: dsn.url, resolvingAgainstBaseURL: false)
        c.scheme = u?.scheme
        c.host = u?.host
        c.port = u?.port
        c.path = "/luch-files/"
        return c.url ?? dsn.url
    }

    /// What to do after one answer.
    public enum Step: Equatable, Sendable {
        case done
        /// Send it again after this many seconds.
        case again(Int)
        /// It did not go; `stopRest`: the files after it are left out too.
        case failed(stopRest: Bool)
    }

    /// After `retries` retries so far, one answer: `status` 0 for a network error, `error` its code, `retryAfter` the
    /// header, `sameSHA` whether a 409's sha256 is the file's.
    public static func next(retries: Int, status: Int, error: String?, retryAfter: String?, sameSHA: Bool) -> Step {
        if status == 200 || status == 201 { return .done }
        if status == 409, error == "exists" { return sameSHA ? .done : .failed(stopRest: false) }
        let waitForQueue = status == 403 && error == "event_unknown"
        let retry = status == 0 || (status == 400 && error == "incomplete") || status == 429 || status == 503
        if waitForQueue || retry {
            guard retries < again.count else { return .failed(stopRest: waitForQueue) }
            var pause = (waitForQueue ? queue : again)[retries]
            if !waitForQueue, let s = retryAfter.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
                pause = max(0, min(retryAfterMax, s))
            }
            return .again(pause)
        }
        return .failed(stopRest: error.map(stopRest.contains) ?? false)
    }

    /// Why a file did not go, for the person.
    static func why(status: Int, error: String?) -> String {
        switch (status, error) {
        case (0, _): return "the developers' file server could not be reached"
        case (_, "file_too_large"?): return "too big for the developers' file server"
        case (_, "event_too_large"?), (_, "too_many_files"?): return "the report already has as many files as it can"
        case (_, "type_not_allowed"?): return "the developers' file server takes no files of this kind"
        case (_, "storage_full"?): return "the developers' file server is full"
        case (_, "event_expired"?): return "too late for this report"
        case (_, "event_unknown"?): return "the developers' file server did not get the report in time"
        case let (s, e?): return "the developers' file server answered HTTP \(s) \(e)"
        case let (s, nil): return "the developers' file server answered HTTP \(s)"
        }
    }

    /// The file's SHA-256 in lower-case hex, read in pieces; nil when it cannot be read.
    public static func sha256(of url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var sha = SHA256()
        while let chunk = try? h.read(upToCount: 1 << 20), !chunk.isEmpty { sha.update(data: chunk) }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
