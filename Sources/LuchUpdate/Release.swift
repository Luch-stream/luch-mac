// What the newest release is: GitHub's `releases/latest` answer read into a version, the zip for this Mac and the
// SHA-256 published with it (a `<zip>.sha256` asset, and GitHub's own `digest` of the asset when it gives one).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A version as the tags write it: `v0.5.1`, `0.5`, `1.0.0-beta` (what follows `-` or `+` is not compared).
/// `0.5` and `0.5.0` are the same version.
public struct AppVersion: Comparable, Hashable, CustomStringConvertible, Sendable {
    public let parts: [Int]

    public init?(_ text: String) {
        var s = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        if let cut = s.firstIndex(where: { $0 == "-" || $0 == "+" }) { s = s[..<cut] }
        let words = s.split(separator: ".", omittingEmptySubsequences: false)
        guard !words.isEmpty, words.count <= 4 else { return nil }
        var parts: [Int] = []
        for w in words {
            guard !w.isEmpty, w.allSatisfy(\.isASCII), let n = Int(w), n >= 0 else { return nil }
            parts.append(n)
        }
        while parts.count > 1, parts.last == 0 { parts.removeLast() }
        self.parts = parts
    }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        for i in 0..<max(a.parts.count, b.parts.count) {
            let x = i < a.parts.count ? a.parts[i] : 0
            let y = i < b.parts.count ? b.parts[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    /// At least three numbers: `0.5.1`, `1.0.0`.
    public var description: String {
        (parts + Array(repeating: 0, count: max(0, 3 - parts.count))).map(String.init).joined(separator: ".")
    }
}

public struct UpdateError: Error, LocalizedError, Equatable, Sendable {
    public let text: String
    public init(_ text: String) { self.text = text }
    public var errorDescription: String? { text }
}

public struct Release: Equatable, Sendable {
    public var version: AppVersion
    public var tag: String
    /// The release's page, for "What's New".
    public var page: URL?
    public var notes: String
    public var zipName: String
    public var zip: URL
    public var size: Int
    /// The asset holding the zip's SHA-256 (`<zip>.sha256`, or `SHA256SUMS`).
    public var checksum: URL?
    /// GitHub's own SHA-256 of the zip (`"digest": "sha256:…"`), when it gives one.
    public var digest: String?
}

public enum ReleaseFeed {
    /// The architecture word in the zip's name for this Mac.
    public static var arch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    /// Reads GitHub's answer for one release. A draft or a pre-release is not offered, nor a release without a zip
    /// for `arch` or without a SHA-256 to check it by.
    public static func parse(_ data: Data, arch: String = arch) throws -> Release {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw UpdateError("the release feed is not JSON")
        }
        guard let tag = json["tag_name"] as? String, let version = AppVersion(tag) else {
            throw UpdateError("the release has no version")
        }
        if json["draft"] as? Bool == true || json["prerelease"] as? Bool == true {
            throw UpdateError("\(tag) is not a release yet")
        }
        let assets = (json["assets"] as? [[String: Any]] ?? []).compactMap { a -> (String, URL, [String: Any])? in
            guard let name = a["name"] as? String, let link = a["browser_download_url"] as? String,
                  let url = URL(string: link), ["https", "http", "file"].contains(url.scheme ?? "") else { return nil }
            return (name, url, a)
        }
        let suffix = "-\(arch).zip"
        let zips = assets.filter { $0.0.hasPrefix("Luch-macOS-") && $0.0.hasSuffix(suffix) }
        guard let zip = zips.first(where: { $0.0 == "Luch-macOS-\(tag)\(suffix)" }) ?? zips.first else {
            throw UpdateError("\(tag) has no Luch for this Mac (\(arch))")
        }
        let sums = assets.first { $0.0 == zip.0 + ".sha256" } ?? assets.first { $0.0 == "SHA256SUMS" }
        var digest: String?
        if let d = zip.2["digest"] as? String, d.hasPrefix("sha256:") {
            digest = String(d.dropFirst("sha256:".count)).lowercased()
            if !isHex64(digest!) { digest = nil }
        }
        guard sums != nil || digest != nil else { throw UpdateError("\(tag) publishes no SHA-256 for its zip") }
        return Release(version: version, tag: tag, page: (json["html_url"] as? String).flatMap(URL.init(string:)),
                       notes: json["body"] as? String ?? "", zipName: zip.0, zip: zip.1,
                       size: (zip.2["size"] as? NSNumber)?.intValue ?? 0, checksum: sums?.1, digest: digest)
    }

    /// The SHA-256 for `name` in a checksum file: `shasum -a 256`'s lines (`<hex>  <name>`, `<hex> *<name>`), or a
    /// file holding only the hex.
    public static func sha256(in text: String, for name: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }
            .filter { !$0.isEmpty }
        for words in lines {
            let hex = words[0].lowercased()
            guard isHex64(hex) else { continue }
            if words.count == 1, lines.count == 1 { return hex }
            if words.count >= 2 {
                var file = words[1...].joined(separator: " ")
                if file.hasPrefix("*") { file.removeFirst() }
                if (file as NSString).lastPathComponent == name { return hex }
            }
        }
        return nil
    }

    static func isHex64(_ s: String) -> Bool {
        s.count == 64 && s.allSatisfy { $0.isHexDigit && $0.isASCII }
    }
}
