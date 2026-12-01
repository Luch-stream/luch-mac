// The first minutes with Luch. Opened where the zip was unpacked (Downloads), it offers to move itself to
// Applications: macOS runs such an app from a hidden read-only copy (App Translocation), where it cannot update
// itself and its luchctl link would point nowhere after it quits. The very first launch then says where Luch is (the
// ray in the menu bar), what macOS asks next (Local Network), and offers Start at Login. And a plain sentence before
// macOS's own request for Screen Recording and, for the remote's media keys, Accessibility.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchEngine
import LuchProto
import LuchUpdate
import ServiceManagement

enum FirstLaunch {
    /// Whether this is the very first launch (main.swift). `nonisolated(unsafe)`: set once in main.swift, before the app
    /// runs, and only read after.
    nonisolated(unsafe) static var first = false

    /// Left by a first launch that moved itself, for the copy in Applications to welcome the person.
    private static var pending: URL { Home.support.appendingPathComponent("welcome-pending") }

    /// Whether nothing of Luch's state is there yet: read first thing at launch, before anything is written.
    static func isFirst() -> Bool {
        if (try? FileManager.default.removeItem(at: pending)) != nil { return true }
        return ((try? FileManager.default.contentsOfDirectory(atPath: Home.support.path)) ?? []).isEmpty
    }

    // MARK: - move to Applications

    /// Offers the move when the app runs from outside Applications. True when it moves: it then quits and the copy in
    /// Applications starts.
    static func offerToMove() -> Bool {
        let bundle = Bundle.main.bundleURL
        guard !Home.isolated, bundle.pathExtension == "app" else { return false }
        let original = Install.original(bundle)
        // A developer's own build is left where it is built.
        guard !Install.inApplications(original), !original.path.contains("/.build/"),
              !UserDefaults.standard.bool(forKey: "dontAskToMove") else { return false }
        let fm = FileManager.default
        let system = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let dir = fm.isWritableFile(atPath: system.path) ? system
            : fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let dest = dir.appendingPathComponent("Luch.app")
        let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first { $0.processIdentifier != getpid() && $0.bundleURL?.standardizedFileURL == dest.standardizedFileURL }

        let alert = NSAlert()
        alert.messageText = "Move Luch to the Applications folder?"
        let folder = fm.displayName(atPath: original.deletingLastPathComponent().path)
        alert.informativeText = "Luch is open from \(folder). From Applications it opens like any other app, "
            + "can start when you log in and updates itself."
            + (other != nil ? "\n\nThe Luch already in Applications quits and this one takes its place." : "")
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        NSApp.activate(ignoringOtherApps: true)
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: "dontAskToMove") }
        guard answer == .alertFirstButtonReturn else { return false }

        do {
            if let other {
                other.terminate()
                let until = Date().addingTimeInterval(10)
                while !other.isTerminated, Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
            }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let staging = try Install.staging(beside: dest)
            let copy = staging.appendingPathComponent("Luch.app")
            do {
                try fm.copyItem(at: original, to: copy)
                // Opened once already, so let through by Gatekeeper: the copy is not asked about again.
                Install.dequarantine(copy)
                try Install.swap(copy, into: dest)
            } catch {
                try? fm.removeItem(at: staging)
                throw error
            }
            // The copy that was opened goes to the Trash (a disk image's cannot, and stays).
            try? fm.trashItem(at: original, resultingItemURL: nil)
            log("app: moved to \(dest.path)")
            if first { FileManager.default.createFile(atPath: pending.path, contents: nil) }
            relaunch(dest, removing: staging)
            return true
        } catch {
            logFailure("app", "move to Applications failed: \(error.localizedDescription)")
            Finding.alert("Luch could not move itself",
                          "\(error.localizedDescription)\n\nDrag Luch to the Applications folder in Finder, then open it from there.",
                          buttons: ["OK"])
            return false
        }
    }

    // MARK: - welcome

    /// The very first launch: where Luch is and what macOS asks next; Start at Login on unless unticked.
    static func welcome() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let alert = NSAlert()
        alert.messageText = "Luch is in the menu bar"
        var words = "Click the ray at the top of the screen, then pick your TV. The TV shows up there once Luch is "
            + "open on it, on the same Wi-Fi."
        if #available(macOS 15, *) {
            words += "\n\nmacOS now asks to let Luch find devices on your local network: click Allow."
        }
        alert.informativeText = words
        if let ray = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: "Luch")?
            .withSymbolConfiguration(.init(pointSize: 48, weight: .regular)) {
            alert.icon = ray
        }
        alert.addButton(withTitle: "OK")
        // A login item from a translocated copy would point at nothing after it quits.
        let canStartAtLogin = !Install.translocated(Bundle.main.bundleURL)
        if canStartAtLogin {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Start Luch when I log in"
            alert.suppressionButton?.state = .on
        }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        guard canStartAtLogin, alert.suppressionButton?.state == .on, SMAppService.mainApp.status != .enabled else { return }
        // The same dialog in a test instance, which leaves the login item to the installed app.
        if Home.isolated { return log("app: a test instance adds no login item") }
        do { try SMAppService.mainApp.register() } catch { log("app: login item not added: \(error.localizedDescription)") }
    }

    // MARK: - before macOS asks

    /// Before the first request for Screen Recording: what it is for and what to click. False when the person
    /// would rather not.
    static func explainScreenRecording(for receiver: String) -> Bool {
        var words = "To show this Mac's screen on \(receiver), macOS must allow Luch to record it."
        if #available(macOS 15, *) {
            words += " In the next window click Open System Settings, turn on Luch, then click Quit & Reopen. "
                + "After that, choose Mirror Screen again."
        } else {
            words += " In the next window click Open System Settings and turn on Luch, then quit Luch and open it again."
        }
        return Finding.alert("Let Luch show this screen", words, buttons: ["Continue", "Cancel"])
    }

    /// Before the first request for Accessibility for the TV remote's media keys (MediaKeys.explain).
    static func explainMediaKeys(_ go: @escaping @Sendable () -> Void) {
        DispatchQueue.main.async {
            let words = "The TV remote's play, pause and skip keys can control the player on this Mac. For that macOS "
                + "must allow Luch to control this computer: in the next window click Open System Settings and turn on Luch."
            if Finding.alert("Use the TV remote here?", words, buttons: ["Continue", "Not Now"]) { go() }
        }
    }
}
