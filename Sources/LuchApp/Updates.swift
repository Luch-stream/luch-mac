// "Update to 0.5.1…": the app checks GitHub's latest release at launch and once a day (Settings › Check for Updates
// Automatically, on until turned off), says so once in a notification and then in the menu, and on the person's yes
// downloads it, checks its SHA-256 and signature (LuchUpdate), puts it in place of itself and starts again. Never
// while something is shown: then it waits until the TV is done. `luchctl update [check|install|auto on|off]` does
// the same from a terminal. LUCH_UPDATE_URL points it at another feed (a fake release for testing); a test instance
// (LUCH_HOME) checks nothing on its own without one.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchProto
import LuchUpdate
import ServiceManagement
import UserNotifications

/// `@unchecked Sendable`: its state is touched on the main thread; the updater's work runs on a global queue and
/// hops back with `DispatchQueue.main`.
final class AppUpdates: @unchecked Sendable {
    static let commands: Set<String> = ["update"]

    /// Nil when the app runs outside its bundle (`swift run`) or has no version to compare.
    let updater: Updater?
    private(set) var settings: UpdateSettings
    private let settingsFile = Home.support.appendingPathComponent("update.json")
    private let feedOverride = ProcessInfo.processInfo.environment["LUCH_UPDATE_URL"].flatMap { $0.isEmpty ? nil : URL(string: $0) }
    /// Whether something is shown now (set by the app); an update waits until it is not.
    var isBusy: () -> Bool = { false }
    /// The menu follows the updater; on the main thread.
    var onChange: () -> Void = {}
    /// The person said yes: installed as soon as it is ready and nothing is shown.
    private var wanted = false
    /// Why the update the person asked for failed, for the menu.
    private var failure: String?
    private var timer: Timer?
    /// An update is ready and waits for the TV to be done (said once in the log).
    private var waiting = false

    init() {
        settings = UpdateSettings.load(settingsFile)
        let info = Bundle.main.infoDictionary ?? [:]
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app",
              let id = Bundle.main.bundleIdentifier,
              let version = (info["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init) else {
            updater = nil
            return
        }
        let bundle = Bundle.main.bundleURL
        let signer = (try? CodeSignature.signer(of: bundle)) ?? Signer(team: nil, developerID: false, adHoc: false)
        updater = Updater(Updater.Config(feed: feedOverride ?? Updater.gitHub, current: version, bundleID: id,
                                         signer: signer, target: Install.original(bundle)))
        updater?.onChange = { [weak self] _ in DispatchQueue.main.async { self?.onChange() } }
    }

    /// The installed app checks by itself; a test instance only when given a feed of its own.
    private var checksOnItsOwn: Bool { updater != nil && (!Home.isolated || feedOverride != nil) }

    var current: AppVersion? { updater?.config.current }

    func start() {
        guard let updater else { return }
        Install.cleanStaging(beside: updater.config.target)
        afterUpdate()
        // At launch (once the network and the menu are up), then whenever a day has gone by; the tick also installs
        // an update the person said yes to within seconds of the TV being done.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.tick(launch: true) }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.tick(launch: false) }
    }

    private func tick(launch: Bool) {
        if wanted, case .ready = updater?.state { installSoon() }
        guard checksOnItsOwn, settings.automatic, launch || settings.due(now: Date()) else { return }
        check(manual: false)
    }

    private func save() { settings.save(settingsFile) }

    // MARK: - checking

    func check(manual: Bool) {
        guard let updater else {
            if manual { _ = Finding.alert("Check for Updates", "This copy of Luch cannot update itself: it does not run from an app.", buttons: ["OK"]) }
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let state = updater.check()
            DispatchQueue.main.async { self?.checked(state, manual: manual) }
        }
    }

    private func checked(_ state: Updater.State, manual: Bool) {
        settings.lastCheck = Date()
        save()
        onChange()
        switch state {
        case let .available(r):
            log("update: \(r.version) is out (this is \(current?.description ?? "?"))")
            if manual { offer(r) } else { notifyOnce(r) }
        case let .upToDate(latest):
            log("update: up to date (\(latest?.description ?? "no release yet"))")
            if manual {
                _ = Finding.alert("Luch is up to date", "Luch \(current?.description ?? "") is the newest version.", buttons: ["OK"])
            }
        case let .failed(why):
            log("update: check failed: \(why)")
            if manual { _ = Finding.alert("Luch could not check for updates", plainWhy(why) + "\n\nTry again later.", buttons: ["OK"]) }
        case .ready: if manual, let r = release { offer(r) }
        default: break
        }
    }

    /// The release found, being downloaded or ready.
    var release: Release? {
        switch updater?.state {
        case let .available(r), let .downloading(r, _), let .ready(r, _): return r
        default: return nil
        }
    }

    private func notifyOnce(_ r: Release) {
        guard settings.notified != r.version.description, Bundle.main.bundleIdentifier != nil else { return }
        settings.notified = r.version.description
        save()
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return log("update: notifications not allowed; the menu says it") }
            let content = UNMutableNotificationContent()
            content.title = "Luch \(r.version) is available"
            content.body = "Click to update. Luch starts again by itself."
            content.userInfo = ["update": r.version.description]
            center.add(UNNotificationRequest(identifier: "update-\(r.version)", content: content, trigger: nil))
        }
    }

    // MARK: - the person's yes

    /// "Update Luch to 0.5.1?" with what will happen; Update, Later, What's New.
    func offer(_ r: Release? = nil) {
        guard let updater, let r = r ?? release else { return }
        if case .downloading = updater.state { return }
        let alert = NSAlert()
        alert.messageText = "Update Luch to \(r.version)?"
        var words = "Luch downloads the new version, checks it and starts again by itself. It takes a minute."
        if isBusy() { words += "\n\nSomething is on the TV now: Luch updates once it is done." }
        if updater.config.signer.adHoc || updater.config.signer.team == nil {
            words += "\n\nThe next time you show this Mac's screen, macOS asks again to let Luch record it."
        }
        alert.informativeText = words
        let canReplace = Install.canReplace(updater.config.target)
        alert.addButton(withTitle: canReplace ? "Update" : "Open the Download Page")
        alert.addButton(withTitle: "Later")
        if r.page != nil { alert.addButton(withTitle: "What's New") }
        if !canReplace {
            alert.informativeText = "This Mac's user may not change \(updater.config.target.deletingLastPathComponent().path). "
                + "Download Luch \(r.version) from its page and drag it to Applications, over the old one."
        }
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if canReplace { update(r) } else if let page = r.page { NSWorkspace.shared.open(page) }
        case .alertThirdButtonReturn:
            if let page = r.page { NSWorkspace.shared.open(page) }
        default: break
        }
    }

    /// Downloads and checks `r`, then installs it once nothing is shown. No dialog: this is the person's yes.
    func update(_ r: Release) {
        guard let updater else { return }
        wanted = true
        failure = nil
        log("update: getting \(r.version) ready")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let state = updater.prepare(r)
            DispatchQueue.main.async {
                guard let self else { return }
                if case let .failed(why) = state {
                    self.wanted = false
                    self.failure = plainWhy(why)
                    logFailure("update", "\(r.version) not installed: \(why)")
                } else {
                    self.installSoon()
                }
                self.onChange()
            }
        }
    }

    private func installSoon() {
        guard let updater, case let .ready(r, _) = updater.state else { return }
        if isBusy() {
            if !waiting { log("update: \(r.version) is ready, waiting until nothing is shown") }
            waiting = true
            onChange()
            return
        }
        waiting = false
        // The login item is kept by path; told again after the swap in case macOS let go of it.
        settings.loginItem = SMAppService.mainApp.status == .enabled
        settings.updatedFrom = current?.description
        save()
        do {
            let old = try updater.install()
            log("update: \(r.version) installed at \(updater.config.target.path), starting again")
            relaunch(updater.config.target, removing: old)
        } catch {
            settings.updatedFrom = nil
            save()
            wanted = false
            failure = plainWhy(error.localizedDescription)
            logFailure("update", "\(r.version) not swapped in: \(error.localizedDescription)")
            onChange()
        }
    }

    /// The first launch after an update: the login item back if macOS dropped it.
    private func afterUpdate() {
        guard let from = settings.updatedFrom else { return }
        log("update: now \(current?.description ?? "?"), was \(from)")
        if settings.loginItem == true, SMAppService.mainApp.status != .enabled {
            do { try SMAppService.mainApp.register() } catch { log("update: login item not restored: \(error.localizedDescription)") }
        }
        settings.updatedFrom = nil
        settings.loginItem = nil
        save()
    }

    // MARK: - menu

    /// At the top of the menu: the update found, its download, its wait, or why it failed.
    func menuItems() -> [NSMenuItem] {
        guard let updater else { return [] }
        switch updater.state {
        case let .available(r):
            return [.run("Update to \(r.version)…", symbol: "arrow.down.circle") { [weak self] in self?.offer(r) }]
        case let .downloading(r, part):
            return [.label("Downloading Luch \(r.version)… \(Int(part * 100))%")]
        case let .ready(r, _):
            guard wanted else {
                return [.run("Update to \(r.version)…", symbol: "arrow.down.circle") { [weak self] in self?.offer(r) }]
            }
            return [.label("Luch \(r.version) installs when the TV is done")]
        case .failed where failure != nil:
            return [.label("The update failed: \(failure ?? "")"),
                    .run("Try Again", symbol: "arrow.clockwise") { [weak self] in
                        self?.failure = nil
                        self?.check(manual: true)
                    }]
        default:
            return []
        }
    }

    func checkItem() -> NSMenuItem {
        .run("Check for Updates…", enabled: updater != nil, symbol: "arrow.triangle.2.circlepath") { [weak self] in self?.check(manual: true) }
    }

    func automaticItem() -> NSMenuItem {
        let item = NSMenuItem.run("Check for Updates Automatically") { [weak self] in
            guard let self else { return }
            self.settings.automatic.toggle()
            self.save()
            log("app: menu automatic updates -> \(self.settings.automatic)")
            self.onChange()
        }
        item.state = settings.automatic ? .on : .off
        item.toolTip = "At launch and once a day Luch asks GitHub for its newest version; it sends nothing about this Mac"
        return item
    }

    // MARK: - luchctl update

    /// `update`: what is known; `do: check` asks now; `do: install` gets the newest ready and installs it once
    /// nothing is shown; `on`: Check for Updates Automatically. On the socket's thread.
    func handle(_ request: [String: Any]) -> [String: Any] {
        guard let updater else { return ["error": "this Luch does not run from an app: it cannot update itself"] }
        if let on = request["on"] as? Bool {
            DispatchQueue.main.sync {
                settings.automatic = on
                save()
                onChange()
            }
        }
        var state = updater.state
        switch request["do"] as? String {
        case "check":
            let checked = updater.check()
            state = checked
            DispatchQueue.main.async { [weak self] in self?.checked(checked, manual: false) }
        case "install":
            if release == nil { state = updater.check() }
            guard let r = release else { return answer(state, updater) }
            DispatchQueue.main.async { [weak self] in self?.update(r) }
            var out = answer(state, updater)
            out["installing"] = r.version.description
            return out
        default: break
        }
        return answer(state, updater)
    }

    private func answer(_ state: Updater.State, _ updater: Updater) -> [String: Any] {
        var out: [String: Any] = ["ok": true, "current": updater.config.current.description,
                                  "automatic": settings.automatic, "feed": updater.config.feed.absoluteString]
        if let last = settings.lastCheck { out["checked"] = Int(last.timeIntervalSince1970) }
        switch state {
        case .idle: out["state"] = "idle"
        case .checking: out["state"] = "checking"
        case let .upToDate(v):
            out["state"] = "up to date"
            if let v { out["latest"] = v.description }
        case let .available(r):
            out["state"] = "available"
            out["latest"] = r.version.description
        case let .downloading(r, part):
            out["state"] = "downloading \(Int(part * 100))%"
            out["latest"] = r.version.description
        case let .ready(r, _):
            out["state"] = "ready, installs when nothing is shown"
            out["latest"] = r.version.description
        case let .failed(why):
            out["state"] = "failed"
            out["error"] = why
        }
        return out
    }
}

/// The updater's reasons, said for the person: the network's own words are kept, a lowercase start made a sentence.
private func plainWhy(_ why: String) -> String {
    guard let first = why.first else { return why }
    return first.uppercased() + why.dropFirst() + (why.hasSuffix(".") ? "" : ".")
}

/// Quits, and once this process is gone removes `old` and starts `app`: with `open`, or for a test instance (LUCH_HOME)
/// its executable with this environment.
func relaunch(_ app: URL, removing old: URL?) {
    let start = Home.isolated ? "nohup \"$2/Contents/MacOS/LuchApp\" >/dev/null 2>&1 &" : "/usr/bin/open \"$2\""
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; [ -n \"$3\" ] && /bin/rm -rf \"$3\"; \(start)",
                   "luch-relaunch", String(getpid()), app.path, old?.path ?? ""]
    do { try p.run() } catch { log("app: cannot start again: \(error.localizedDescription)") }
    NSApp.terminate(nil)
}
