// luchctl report [--keep-names] [--send] [--attach FILE]… [--join REPORT_ID] [what happened…]: the app's "Report a
// Problem…" from a terminal, and with --send its "Send to the Developers". --attach adds a file to send with it
// (PROTOCOL.md 6b); --join sends it under a TV's report id (6d: the TV's notification, LUCH-<its start>).
// `report <n>` (a number) stays the receivers' crash report it was.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchLocal

enum ReportCommand {
    static let usage = "usage: luchctl report [--keep-names] [--send] [--attach FILE]… [--join REPORT_ID] [what happened…]"

    static func handles(_ args: [String]) -> Bool {
        args.first == "report" && !(args.count >= 2 && Int(args[1]) != nil)
    }

    /// Runs the command; the exit code.
    static func run(_ args: [String]) -> Int32 {
        var keep = false
        var send = false
        var words: [String] = []
        var files: [String] = []
        var join: String?
        var rest = Array(args.dropFirst())[...]
        while let a = rest.popFirst() {
            switch a {
            case "--keep-names": keep = true
            case "--send": send = true
            case "--attach", "--join":
                guard let v = rest.popFirst() else {
                    print(usage)
                    return 2
                }
                if a == "--join" {
                    join = v.lowercased()
                } else {
                    files.append(URL(fileURLWithPath: v).resolvingSymlinksInPath().path)
                }
            case "-h", "--help":
                print(usage)
                return 0
            default:
                if a.hasPrefix("--") {
                    print(usage)
                    return 2
                }
                words.append(a)
            }
        }
        var what = words.joined(separator: " ")
        if what.isEmpty, isatty(0) != 0 {
            print("What happened? ", terminator: "")
            what = readLine() ?? ""
        }
        print("collecting the logs of this Mac and of its receivers…")
        let r: [String: Any]
        do {
            // Every receiver may take its 10 s, and they are asked at once; sending, a minute for each of its two parts.
            var ask: [String: Any] = ["cmd": "make_report", "what": what, "keep_names": keep, "send": send]
            if !files.isEmpty { ask["files"] = files }
            if let join { ask["join"] = join }
            // A send's files may be large: up to 400 MB with their retries.
            r = try LocalClient.request(ask, timeout: send ? (files.isEmpty ? 240 : 3600) : 120)
        } catch {
            print("error: \(error.localizedDescription)")
            return 1
        }
        if let e = r["error"] as? String {
            print("error: \(e)")
            return 1
        }
        print(lines(r, kept: keep).joined(separator: "\n"))
        guard send else { return 0 }
        let out = sent(r)
        print(out.joined(separator: "\n"))
        return out.first?.hasPrefix("sent:") == true ? 0 : 1
    }

    /// The send's answer, as luchctl on Linux says it: the number to tell, or why not.
    static func sent(_ r: [String: Any]) -> [String] {
        if let e = r["send_error"] as? String {
            if r["queued"] as? Bool == true {
                return ["not sent yet: \(e); kept, and Luch sends it by itself as soon as the server can be reached"]
            }
            return ["not sent: \(e)"]
        }
        var out = ["sent: report number \(r["number"] as? String ?? "?") (tell it to us if you write in the chat)"]
        let notSent = r["not_sent"] as? [String] ?? []
        if !notSent.isEmpty {
            out.append("  these files did not go (hand them over if we ask):")
            out += notSent.map { "    " + $0 }
        }
        return out
    }

    static func lines(_ r: [String: Any], kept: Bool) -> [String] {
        var out = ["report: \(r["file"] as? String ?? "?")"]
        out += (r["notes"] as? [String] ?? []).map { "  " + $0 }
        out.append(kept ? "addresses and names kept as they are" : "addresses and names hidden (--keep-names keeps them)")
        out += ["", "for a chat:", (r["description"] as? String ?? "").trimmingCharacters(in: .newlines), "",
                "an issue (attach the file): \(r["issue"] as? String ?? "")"]
        return out
    }
}
