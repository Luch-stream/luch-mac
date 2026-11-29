// What a terminal and the browsers need of Luch, put in place at every launch, so nobody runs a setup command:
// `luchctl` on the PATH (Homebrew's bin, a link into this bundle), each shell told that luchctl completes its own
// words (the shells ask `luchctl __complete`; this only registers it, as a package manager would), and the browser
// extension's host for every browser here (`luchctl browser install`: a browser installed after Luch, or a new copy
// of the extension the host allows, needs nothing done by hand). Nothing is overwritten that is not ours, and a file
// is written only when it changed. Not from a test instance (LUCH_HOME), whose links would take the installed app's
// place, nor from a translocated copy (Downloads), whose path is gone once it quits.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import LuchUpdate

enum ShellSetup {
    static func run() {
        guard let path = luchctl else { return }
        let luchctl = URL(fileURLWithPath: path)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let brew = ["/opt/homebrew", "/usr/local"].first { FileManager.default.isWritableFile(atPath: $0 + "/bin") }
        if let brew { link(luchctl.path, at: brew + "/bin/luchctl") }

        var places: [(shell: String, file: String)] = []
        if let brew { places.append(("zsh", brew + "/share/zsh/site-functions/_luchctl")) }
        places.append(("bash", home + "/.local/share/bash-completion/completions/luchctl"))
        if FileManager.default.fileExists(atPath: home + "/.config/fish") {
            places.append(("fish", home + "/.config/fish/completions/luchctl.fish"))
        }
        for p in places {
            guard let script = output(luchctl, ["completion", p.shell]) else { continue }
            write(script, to: p.file)
        }
        // The browser extension finds Luch through this; it writes only what changed.
        if let done = output(luchctl, ["browser", "install", "--quiet"]), !done.isEmpty {
            log("shell: browser host: \(done.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// This bundle's luchctl, when it is one terminals may be given (not a test instance's, not a translocated copy's).
    static var luchctl: String? {
        guard let exe = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("luchctl"),
              FileManager.default.isExecutableFile(atPath: exe.path), !Home.isolated,
              !Install.translocated(Bundle.main.bundleURL) else { return nil }
        return exe.path
    }

    /// Whether terminals have this luchctl only with an administrator's password: no Homebrew (whose bin `run()`
    /// links it into at every launch), and not linked in /usr/local/bin yet.
    static var needsPassword: Bool {
        guard let luchctl else { return false }
        if ["/opt/homebrew/bin", "/usr/local/bin"].contains(where: { FileManager.default.isWritableFile(atPath: $0) }) {
            return false
        }
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: "/usr/local/bin/luchctl")) != luchctl
    }

    /// For a Mac without Homebrew: /usr/local/bin/luchctl (on every shell's PATH), which takes an administrator's
    /// password. Nil when done, "" when cancelled, else why not. On the main thread (NSAppleScript).
    static func linkWithPassword() -> String? {
        guard let luchctl else { return "this copy of Luch cannot give its luchctl to terminals" }
        let quoted = "'" + luchctl.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let shell = "mkdir -p /usr/local/bin && ln -sfn \(quoted) /usr/local/bin/luchctl"
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { return "" } // Cancel
            return error[NSAppleScript.errorMessage] as? String ?? "it did not work"
        }
        log("shell: /usr/local/bin/luchctl → \(luchctl)")
        return nil
    }

    /// A link to this bundle's luchctl, unless something else of the same name is there.
    private static func link(_ target: String, at path: String) {
        let fm = FileManager.default
        if let current = try? fm.destinationOfSymbolicLink(atPath: path) {
            guard current != target, current.hasSuffix("Luch.app/Contents/MacOS/luchctl") else { return }
            try? fm.removeItem(atPath: path)
        } else if fm.fileExists(atPath: path) {
            return
        }
        do {
            try fm.createSymbolicLink(atPath: path, withDestinationPath: target)
            log("shell: \(path) → \(target)")
        } catch {
            log("shell: cannot link \(path): \(error.localizedDescription)")
        }
    }

    private static func write(_ text: String, to path: String) {
        let url = URL(fileURLWithPath: path)
        if let old = try? String(contentsOf: url, encoding: .utf8), old == text { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            log("shell: completion written to \(path)")
        } catch {
            log("shell: cannot write \(path): \(error.localizedDescription)")
        }
    }

    private static func output(_ exe: URL, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}
