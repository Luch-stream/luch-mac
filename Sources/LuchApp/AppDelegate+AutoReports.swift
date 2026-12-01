// "Send Crash Reports Automatically" (Settings, `luchctl reports auto on|off`): in a build with a report address,
// crashes and the failures that end a session or a feature go to the developers on their own (LuchCrash's
// AutoReports), without logs, names or addresses. On until the person turns it off; a test instance (LUCH_HOME)
// sends nothing unless LUCH_REPORT_DSN is set for it.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchCrash
import LuchEngine
import LuchNet
import LuchProto
import LuchReceiveUI
import SystemConfiguration

extension Preferences {
    /// "Send Crash Reports Automatically"; on until turned off.
    var sendCrashReports: Bool {
        get { (UserDefaults.standard.object(forKey: "sendCrashReports") as? NSNumber)?.boolValue ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "sendCrashReports") }
    }
}

/// The app's one AutoReports, nil in a build that sends reports nowhere.
/// `nonisolated(unsafe)`: the main thread only — made once at launch, read by the menu, the local API (which hops to
/// main) and AppKit's exception report, which is on the main thread.
nonisolated(unsafe) private(set) var autoReports: AutoReports?

/// This Mac's and its user's names, read at launch (SystemConfiguration's, which never waits for the network as
/// Host.current() may).
/// `nonisolated(unsafe)`, as are `knownNames` and `namesRead`: written once at launch and in `updateHiddenNames`,
/// which the menu calls on the main thread.
nonisolated(unsafe) private var ownNames: [String] = []
/// The receivers paired and met before, read at most once a minute.
nonisolated(unsafe) private var knownNames: [String] = []
nonisolated(unsafe) private var namesRead = Date.distantPast

extension AppDelegate {
    static let autoReportCommands: Set<String> = ["auto_reports"]

    /// Before anything else at launch: a crash from here on is caught.
    func startAutoReports() {
        let env = ProcessInfo.processInfo.environment
        guard let dsn = Sentry.configured(), !Home.isolated || env["LUCH_REPORT_DSN"] != nil else { return }
        let info = Bundle.main.infoDictionary ?? [:]
        let config = AutoReports.Config(
            dsn: dsn, version: info["CFBundleShortVersionString"] as? String ?? "dev",
            build: info["CFBundleVersion"] as? String ?? "",
            directory: Home.support.appendingPathComponent("crashes", isDirectory: true),
            diagnosticReports: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
            processName: ProcessInfo.processInfo.processName, bundleID: Bundle.main.bundleIdentifier,
            enabled: { Preferences.shared.sendCrashReports })
        let reports = AutoReports(config)
        autoReports = reports
        if !reports.installCatcher() { log("auto reports: crash handlers not installed: \(errnoString())") }
        let full = NSFullUserName()
        ownNames = [SCDynamicStoreCopyComputerName(nil, nil) as String?, SCDynamicStoreCopyLocalHostName(nil) as String?,
                    NSUserName(), full].compactMap { $0 } + full.split(separator: " ").map(String.init)
        reports.hide(names: ownNames)
        reports.listen()
        // macOS writes its report of a crash a few seconds after it: the first look a little later, the last after
        // the record's wait (AutoReports.Config.ipsGrace).
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) { reports.scan() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + config.ipsGrace + 30) { reports.scan(final: true) }
        log("auto reports: \(Preferences.shared.sendCrashReports ? "on" : "off")")
    }

    /// The names a report must not carry: the receivers' (seen now, paired, known), this Mac's and its user's.
    /// On the main thread, whenever the receivers change.
    func updateHiddenNames() {
        guard let autoReports else { return }
        if Date().timeIntervalSince(namesRead) > 60 {
            namesRead = Date()
            knownNames = finding.finder.known.load().values.compactMap { $0["name"] as? String }
                + Connector.shared.paired().compactMap { $0["name"] as? String }
        }
        let sender = MainActor.assumeIsolated { receiving.sender }
        autoReports.hide(names: ownNames + knownNames + receivers.map(\.name) + (sender.map { [$0] } ?? []))
    }

    /// The Settings item; none in a build that sends reports nowhere.
    func autoReportsItem() -> NSMenuItem? {
        guard autoReports != nil else { return nil }
        let item = NSMenuItem.run("Send Crash Reports Automatically") { [weak self] in
            Preferences.shared.sendCrashReports.toggle()
            log("app: menu auto reports -> \(Preferences.shared.sendCrashReports)")
            self?.rebuildMenu()
        }
        item.state = Preferences.shared.sendCrashReports ? .on : .off
        item.toolTip = "When Luch crashes or a session fails, the developers get what failed and where in the code, "
            + "with the macOS version and the Mac's model: no logs, names or addresses"
        return item
    }

    /// `luchctl reports auto [on|off]`.
    func handleAutoReports(_ request: [String: Any]) -> [String: Any] {
        if let on = request["on"] as? Bool, on != Preferences.shared.sendCrashReports {
            Preferences.shared.sendCrashReports = on
            log("app: luchctl auto reports -> \(on)")
            rebuildMenu()
        }
        return ["ok": true, "auto_reports": Preferences.shared.sendCrashReports, "can_send": autoReports != nil]
    }
}

/// AppKit catches an exception thrown on the main thread and goes on; the developers hear of it.
final class LuchApplication: NSApplication {
    override func reportException(_ exception: NSException) {
        autoReports?.exception(exception)
        super.reportException(exception)
    }
}

/// The failures the menu shows the person, as automatic reports take them: not the ones that are their own doing or
/// a TV's answer to them (a cancel, a refusal, a wrong code, a busy TV), which say nothing about Luch.
enum ShownFailure {
    static let theirs: Set<String> = ["cancelled", "refused", "busy", "wrongCode", "codeDigits", "codeLate", "already",
                                      "playingHere", "sleepOff", "sleepOld"]

    /// A refusal or error told in the menu.
    static func report(_ component: String, _ text: String) {
        guard !theirs.contains(Plain.kind(text)) else { return }
        Failures.report(component, text)
    }

    /// Why a session ended, when neither the person here nor the one at the TV ended it.
    static func stopped(_ component: String, _ reason: String) {
        guard Plain.stopped(reason) != nil, reason != "receiver stopped", reason != "the last receiver left",
              !reason.hasPrefix("timer "), !reason.hasSuffix(" stopped"),
              !(reason.range(of: "user", options: .caseInsensitive) != nil && reason.contains("stop")) else { return }
        report(component, "stopped: " + reason)
    }
}
