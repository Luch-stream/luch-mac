// "Report a Problem…" in the menu and `luchctl report`: a short form (what happened, files to attach, hide addresses
// and names) with one button, Send: pressing Report and then Send is the consent. Send collects everything (this
// Mac's log, the logs of the TVs paired with it, the crash reports kept here) and sends it at once, then thanks with
// the report's number (ProblemReport.swift, ReportSender.swift and ReportFiles.swift in LuchReport; luch-parity
// spec/report_send.json). Only a build that sends nowhere (LUCH_REPORT_DSN empty) makes a zip in Downloads for the
// person to pass on. The same form joins a TV's report (PROTOCOL.md 6d): its report id, so both are under one number.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchEngine
import LuchNet
import LuchProto
import LuchReport
import LuchTV

/// The queue's timer (startReportQueue); the main thread sets it once.
nonisolated(unsafe) private var reportQueueTimer: DispatchSourceTimer?

/// A report is being made: the menu item waits for it.
/// `nonisolated(unsafe)`: the main thread only — the menu action sets it, its completion on the main queue clears it.
nonisolated(unsafe) private var reporting = false

extension AppDelegate {
    static let reportCommands: Set<String> = ["make_report"]

    func reportMenuItem() -> NSMenuItem {
        .run(reporting ? "Making the Report…" : "Report a Problem…", enabled: !reporting,
             symbol: "exclamationmark.bubble") { [weak self] in self?.askForReport() }
    }

    /// What the report needs from the app; on the main thread.
    func reportInput(what: String, hide: Bool, reportID: String? = nil, files: [URL] = [],
                     into folder: URL? = nil) -> ProblemReport.Input {
        let inUse = Set(receivers.map(\.id).filter { $0 == currentReceiverID || caster.existing($0) != nil })
        let luch = receivers.filter { TVKind.of($0.id) == .luch && $0.service != "web" }
            .sorted { inUse.contains($0.id) && !inUse.contains($1.id) }
        // TVs without Luch and browsers are not asked, but their names are hidden too.
        let others = receivers.filter { TVKind.of($0.id) != .luch || $0.service == "web" }.map(\.name)
            + finding.finder.known.load().values.compactMap { $0["name"] as? String }
            + Connector.shared.paired().compactMap { $0["name"] as? String }
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let me = senderIdentity()
        let downloads = folder ?? Self.downloads
        var input = ProblemReport.Input(what: what, hide: hide, receivers: luch, inUse: inUse, otherNames: others, me: me,
                                        app: "Luch for macOS \(version) (\(build)), \(Proto.app)", logPath: logFile,
                                        downloads: downloads)
        input.version = version
        if let reportID { input.reportID = reportID }
        input.files = files
        return input
    }

    static var downloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    /// Where reports go (ReportSender.configured), but never from a test instance (LUCH_HOME) unless told where:
    /// such an instance sends nothing, as its crash reports.
    static func reportDSN() -> ReportSender.DSN? {
        guard !Home.isolated || ProcessInfo.processInfo.environment["LUCH_REPORT_DSN"] != nil else { return nil }
        return ReportSender.configured()
    }

    /// Where a report to be sent is made: not Downloads, as it goes from here and is deleted once in.
    static var outbox: URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("luch-report-outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// `luchctl report [--send]`: answered on the socket's thread, as the receivers (and the sending) take a while.
    func handleReport(_ request: [String: Any]) -> [String: Any] {
        // The socket's thread asks the main one for what the report needs; the dictionary itself is not Sendable, so
        // only the two words read from it are taken across.
        let what = request["what"] as? String ?? ""
        let hide = request["keep_names"] as? Bool != true
        let join = request["join"] as? String
        if let join, !ReportFiles.isID(join) { return ["error": "not a report id (32 lowercase hex digits): \(join)"] }
        let files = (request["files"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
        if let missing = files.first(where: { ReportFiles.File($0, title: "") == nil }) {
            return ["error": "cannot read \(missing.path)"]
        }
        let asked = Handoff<ProblemReport.Input>()
        DispatchQueue.main.sync { asked.set(reportInput(what: what, hide: hide, reportID: join, files: files)) }
        do {
            guard let input = asked.value else { return ["error": "the report's input did not arrive"] }
            let r = try runBlocking { try await ProblemReport.make(input) }
            log("report: \(r.file.path)")
            let dsn = Self.reportDSN()
            var out: [String: Any] = ["ok": true, "file": r.file.path, "description": r.description, "issue": r.issueURL,
                                      "notes": r.notes, "can_send": dsn != nil, "report": r.reportID]
            guard request["send"] as? Bool == true else { return out }
            guard let dsn else {
                out["send_error"] = "this build sends reports nowhere (REPORT_DSN when building it, or LUCH_REPORT_DSN)"
                return out
            }
            switch ReportSender.send(r, to: dsn) {
            case let .success(s):
                log("report sent: \(s.number)")
                out["number"] = s.number
                out["event_id"] = s.eventID
                out["attached"] = s.notSent.isEmpty
                if !s.notSent.isEmpty { out["not_sent"] = s.notSent }
            case let .failure(e) where e.later && (try? ReportQueue.keep(r, in: Self.reportQueue)) != nil:
                log("report kept to send later: \(e.localizedDescription)")
                out["send_error"] = e.localizedDescription
                out["queued"] = true
            case let .failure(e):
                out["send_error"] = e.localizedDescription
            }
            return out
        } catch {
            return ["error": error.localizedDescription]
        }
    }

    /// The ask port (PROTOCOL.md 4n), where a paired TV asks for this screen (AppDelegate+ScreenAsk.swift) or says
    /// it started a report (6d), opened off the main thread; the announcement says it (`ask=`) once it is up. A build
    /// without a report address has nothing to join a TV's report with: a report_started is only logged there.
    func startAskPort() {
        ReportNotices.shared.onJoinReport = { [weak self] report, tv in self?.askForReport(joining: (report, tv)) }
        openAskPort(after: 0)
    }

    /// Opens the port; a failure, then or later, takes `ask=` out of the announcement and tries again as
    /// `AskPortRetry` says: later each time, every half hour after five failures in a row.
    private func openAskPort(after delay: Double) {
        let screen = ScreenAskHost(self)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            let port: AskPort?
            do {
                port = try AskPort(identity: SenderCertificate.shared().identity, screen: screen,
                                   me: senderIdentity().name, onReportStarted: { r in
                    guard Self.reportDSN() != nil else {
                        return log("ask: \(r.name) is reporting a problem; this build sends no reports")
                    }
                    ReportNotices.shared.tellReportStarted(tv: r.name, report: r.report)
                }, onFailed: { [weak self] in
                    DispatchQueue.main.async { self?.askPortGone(opened: true) }
                })
            } catch {
                log("ask: no ask port: \(error.localizedDescription)")
                port = nil
            }
            DispatchQueue.main.async {
                guard let self else { return }
                // A port that failed before this is not announced: its onFailed, run or queued, reopens it.
                if let port, port.failed { return port.stop() }
                guard let port else { return self.askPortGone(opened: false) }
                self.askPort = port
                self.askPortUp = Date()
                self.discovery.setAsk(port.port, screen: true)
            }
        }
    }

    /// `opened`: the port had opened (its onFailed); else it did not open at all.
    private func askPortGone(opened: Bool) {
        let upFor = opened ? askPortUp.map { Date().timeIntervalSince($0) } ?? 0 : nil
        askPort = nil
        askPortUp = nil
        discovery.setAsk(nil)
        let wait = askRetry.failed(upFor: upFor)
        log("ask: the ask port opens again in \(Int(wait)) s")
        openAskPort(after: wait)
    }

    // MARK: - the form

    /// The form; `joining`: a TV's report this one joins (6d), its id and the TV's name.
    func askForReport(joining: (report: String, tv: String)? = nil) {
        guard !reporting else {
            return log("report: a form is open already\(joining.map { ": report \($0.report.prefix(8)) not joined" } ?? "")")
        }
        let dsn = Self.reportDSN()
        let what = "this Mac's log, the logs of the TVs paired with it and the crash reports kept here"
        let alert = NSAlert()
        if let joining {
            alert.messageText = "\(oneLine(joining.tv)) is reporting a problem"
            alert.informativeText = dsn != nil
                ? "Describe it here and attach what shows it: it goes to the Luch developers with the TV's report, "
                    + "with \(what)."
                : ReportWords.cannotSend + " Luch puts \(what) and what you write into one file in Downloads."
        } else {
            alert.messageText = "Report a Problem"
            alert.informativeText = dsn != nil
                ? "What you write goes to the Luch developers with \(what)."
                : ReportWords.cannotSend + " Luch puts \(what) and what you write into one file in Downloads."
        }
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 180))
        let label = NSTextField(labelWithString: "What happened?")
        label.frame = NSRect(x: 0, y: 160, width: 340, height: 18)
        box.addSubview(label)
        let attach = AttachFiles(frame: NSRect(x: 0, y: 26, width: 340, height: 26))
        box.addSubview(attach)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 58, width: 340, height: 96))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.contentView.bounds)
        text.autoresizingMask = [.width]
        text.isRichText = false
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        scroll.documentView = text
        box.addSubview(scroll)
        let hide = NSButton(checkboxWithTitle: "Hide addresses and names", target: nil, action: nil)
        hide.state = .on
        hide.frame = NSRect(x: 0, y: 2, width: 340, height: 20)
        box.addSubview(hide)
        alert.accessoryView = box
        alert.addButton(withTitle: dsn != nil ? ReportWords.send : "Make Report")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = text
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let input = reportInput(what: text.string.trimmingCharacters(in: .whitespacesAndNewlines), hide: hide.state == .on,
                                reportID: joining?.report, files: attach.files, into: dsn != nil ? Self.outbox : nil)
        reporting = true
        refreshReceivers()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let made = Handoff<Result<ProblemReport.Result, Error>>()
            do {
                made.set(.success(try runBlocking { try await ProblemReport.make(input) }))
            } catch {
                made.set(.failure(error))
            }
            DispatchQueue.main.async {
                // The menu waits until the form's last alert is closed: no second form meanwhile.
                guard let self else {
                    reporting = false
                    return
                }
                defer {
                    reporting = false
                    self.refreshReceivers()
                }
                guard let value = made.value else { return }
                if let dsn { self.sendReport(value, to: dsn) } else { self.showReport(value) }
            }
        }
    }

    /// The report made, or why not (said, and nil).
    private func made(_ made: Result<ProblemReport.Result, Error>) -> ProblemReport.Result? {
        switch made {
        case let .success(r):
            log("report: \(r.file.path)")
            return r
        case let .failure(error):
            let alert = NSAlert()
            alert.messageText = "Could not make the report"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return nil
        }
    }

    /// Send pressed: kept in the queue first (so that nothing is lost if the app goes meanwhile) and the kept copy
    /// sent at once; then thanks with its number. Not taken for now (no network, the server busy or failing): it
    /// stays in the queue to go by itself, and thanks all the same. Refused or stopped: why, and the file.
    private func sendReport(_ result: Result<ProblemReport.Result, Error>, to dsn: ReportSender.DSN) {
        guard let made = made(result) else { return }
        let queue = Self.reportQueue
        let kept: ReportQueue.Kept
        do {
            kept = try ReportQueue.keep(made, in: queue)
            try? FileManager.default.removeItem(at: made.file)
        } catch {
            // Not kept (a full disk): sent as it is, and nothing waits if it does not go.
            log("report: not kept before sending: \(error.localizedDescription)")
            let sent = send(made, to: dsn)
            if case let .success(s) = sent {
                try? FileManager.default.removeItem(at: made.file)
                return showThanks(number: s.number, notSent: s.notSent)
            }
            return notSent(failure(sent), file: made.file) { try? FileManager.default.removeItem(at: made.file) }
        }
        let sent = ReportQueue.send(kept, in: queue) { self.send($0, to: dsn) }
        switch sent {
        case let .success(s):
            showThanks(number: s.number, notSent: s.notSent)
        case let .failure(e) where e.later:
            log("report kept to send later: \(e.localizedDescription)")
            showThanks(number: nil, notSent: kept.left)
        case .failure:
            notSent(failure(sent), file: kept.report.file) { ReportQueue.remove(kept.report.reportID, in: queue) }
        }
    }

    /// Why a send did not go, as the person is told.
    private func failure(_ r: Result<ReportSender.Sent, ReportError>) -> String {
        switch ReportSendFlow.next(r) {
        case let .failed(why): return why
        default: return "Stopped: the report is not sent."
        }
    }

    /// "Could not send the report", why, and Save the File (into Downloads, under a name not taken there); `done`
    /// once the person has chosen.
    private func notSent(_ why: String, file: URL, done: () -> Void) {
        defer { done() }
        log("report not sent: \(why)")
        let alert = NSAlert()
        alert.messageText = "Could not send the report"
        alert.informativeText = why + "\n\nSave the file and send it to us yourself."
        alert.addButton(withTitle: "Save the File")
        alert.addButton(withTitle: ReportWords.close)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let to = Self.free(file.lastPathComponent, in: Self.downloads)
        do {
            try FileManager.default.moveItem(at: file, to: to)
            NSWorkspace.shared.activateFileViewerSelecting([to])
        } catch {
            let a = NSAlert()
            a.messageText = "Could not save the file"
            a.informativeText = "\(to.path): \(error.localizedDescription)"
            a.runModal()
        }
    }

    /// `name` in `dir`, or "name 2", "name 3"… before its extension when taken.
    static func free(_ name: String, in dir: URL) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = dir.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        return url
    }

    /// Reports kept to go later (ReportQueue), in Application Support.
    static var reportQueue: URL { Home.support.appendingPathComponent("reports-queue", isDirectory: true) }

    /// The queue is sent at launch (after a short wait) and every five minutes; each report waits its own pause.
    /// One delivered, or given up, is told in a notification.
    func startReportQueue() {
        let queue = Self.reportQueue
        guard reportQueueTimer == nil, let dsn = Self.reportDSN() else {
            // Nothing sends here: what waits is still given up after a week.
            return DispatchQueue.global(qos: .utility).async { Self.tell(ReportQueue.purge(queue)) }
        }
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 20, repeating: 300, leeway: .seconds(30))
        t.setEventHandler {
            Self.tell(ReportQueue.flush(queue, send: { ReportSender.send($0, to: dsn) }))
        }
        t.resume()
        reportQueueTimer = t
    }

    /// What came of reports that waited, in the log and a notification each.
    static func tell(_ outcomes: [ReportQueue.Outcome]) {
        for o in outcomes {
            switch o {
            case let .delivered(s):
                let left = s.notSent.isEmpty ? "" : "\nThese files did not go: " + s.notSent.joined(separator: "; ")
                log("report delivered later: \(s.number)" + (s.notSent.isEmpty ? "" : ", not sent: \(s.notSent)"))
                ReportNotices.shared.tellReport("Report \(s.number) delivered", body: ReportWords.thanks + left)
            case let .gaveUp(number, why):
                log("report \(number) given up: \(why)")
                ReportNotices.shared.tellReport("Report \(number) could not be delivered", body: why)
            }
        }
    }

    /// A build that sends nowhere: the zip in Downloads, shown in Finder, for the person to pass on.
    private func showReport(_ result: Result<ProblemReport.Result, Error>) {
        guard let r = made(result) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([r.file])
        var copied = false
        while true {
            let alert = NSAlert()
            alert.messageText = "The report is in Downloads"
            alert.informativeText = ReportWords.cannotSend
                + "\n\n\(r.file.lastPathComponent) is shown in Finder: drag it into a chat or an issue."
                + (r.notes.isEmpty ? "" : "\n\n" + r.notes.joined(separator: "\n"))
                + (copied ? "\n\nThe description is copied." : "")
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "Copy Description")
            alert.addButton(withTitle: "Open an Issue")
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertSecondButtonReturn:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(r.description, forType: .string)
                copied = true
            case .alertThirdButtonReturn:
                if let url = URL(string: r.issueURL) { NSWorkspace.shared.open(url) }
                return
            default:
                return
            }
        }
    }
    // MARK: - sending

    /// Sends the report with a progress bar and Stop; the number, or why not (`ReportSender.stopped`: stopped before
    /// the event went in). Stop only asks the upload to stop: the alert stays ("Stopping…") until it says how it
    /// ended, so a report already in is shown as sent (ReportSendFlow).
    private func send(_ r: ProblemReport.Result, to dsn: ReportSender.DSN) -> Result<ReportSender.Sent, ReportError> {
        let alert = NSAlert()
        alert.messageText = "Sending the Report…"
        alert.informativeText = "\(r.file.lastPathComponent) goes to the developers' server."
        let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 300, height: 20))
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        alert.accessoryView = bar
        let stop = alert.addButton(withTitle: "Stop")
        // Written by the upload's callback on the main thread and read here after the alert: a handoff, not a shared var.
        let out = Handoff<Result<ReportSender.Sent, ReportError>>()
        let flow = ReportSendFlow(ReportSender.Upload(r, to: dsn),
                                  progress: { p in DispatchQueue.main.async { bar.doubleValue = p } }) { result in
            DispatchQueue.main.async {
                out.set(result)
                // Only this alert's modal ends: one not yet running sees the answer before it starts.
                if NSApp.modalWindow === alert.window { NSApp.abortModal() }
            }
        }
        // The button does not end the alert: only the upload's end does.
        let stopper = ButtonAction {
            flow.stop()
            stop.title = "Stopping…"
            stop.isEnabled = false
            alert.informativeText = "Stopping: a file under way is broken off."
        }
        stop.target = stopper
        stop.action = #selector(ButtonAction.run)
        NSApp.activate(ignoringOtherApps: true)
        while out.value == nil { _ = alert.runModal() }
        withExtendedLifetime(stopper) {}
        return out.value ?? .failure(ReportError(ReportSender.stopped))
    }

    /// Thanks and Close: with the number (to tell in a chat) and the files that did not go once the report is in;
    /// without a number when it is kept to go later.
    private func showThanks(number: String?, notSent: [String]) {
        if let number { log("report sent: \(number)") }
        let alert = NSAlert()
        alert.messageText = ReportWords.thanks
        alert.informativeText = (number.map(ReportWords.number) ?? ReportWords.thanksLater)
            + (notSent.isEmpty ? "" : "\n\nThese files did not go (send them if we ask):\n"
                + notSent.map { "• " + $0 }.joined(separator: "\n"))
        alert.addButton(withTitle: ReportWords.close)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

/// "Attach Files…" in the report form and the names of those attached; the open panel picks any files.
final class AttachFiles: NSView {
    private(set) var files: [URL] = []
    private let button = NSButton(title: "Attach Files…", target: nil, action: nil)
    private let names = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(pick)
        button.frame = NSRect(x: 0, y: 0, width: 120, height: frame.height)
        names.frame = NSRect(x: 126, y: 4, width: frame.width - 126, height: 18)
        names.lineBreakMode = .byTruncatingMiddle
        names.textColor = .secondaryLabelColor
        addSubview(button)
        addSubview(names)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func pick() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Files that show the problem: screenshots, a screen recording, a video"
        guard panel.runModal() == .OK else { return }
        files += panel.urls.filter { !files.contains($0) }
        names.stringValue = files.map(\.lastPathComponent).joined(separator: ", ")
        names.toolTip = names.stringValue
    }
}

/// A TV's name as said to the person: one line of at most 200 characters (PROTOCOL.md 4n).
func oneLine(_ s: String) -> String {
    String(s.split(whereSeparator: { $0.isNewline || $0.isWhitespace }).joined(separator: " ").prefix(200))
}

/// A button's action as a closure: the button does what it says and the alert it is in stays.
final class ButtonAction: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func run() { action() }
}
