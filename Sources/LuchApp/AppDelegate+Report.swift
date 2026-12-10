// "Report a Problem…" in the menu and `luchctl report`: a short form (what happened, files to attach, hide addresses
// and names), then one zip in Downloads shown in Finder, with Copy Description, Open an Issue and, in a build with a
// report address, Send to the Developers (ProblemReport.swift, ReportSender.swift and ReportFiles.swift in
// LuchReport). The same form joins a TV's report (PROTOCOL.md 6d): its report id, so both are under one number.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchEngine
import LuchNet
import LuchProto
import LuchReport
import LuchTV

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
    func reportInput(what: String, hide: Bool, reportID: String? = nil, files: [URL] = []) -> ProblemReport.Input {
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
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        var input = ProblemReport.Input(what: what, hide: hide, receivers: luch, inUse: inUse, otherNames: others, me: me,
                                        app: "Luch for macOS \(version) (\(build)), \(Proto.app)", logPath: logFile,
                                        downloads: downloads)
        input.version = version
        if let reportID { input.reportID = reportID }
        input.files = files
        return input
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
            let dsn = ReportSender.configured()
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
                    guard ReportSender.configured() != nil else {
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
        let alert = NSAlert()
        if let joining {
            alert.messageText = "\(oneLine(joining.tv)) is reporting a problem"
            alert.informativeText = "Describe it here and attach what shows it: it goes with the TV's report "
                + "\(ReportSender.number(joining.report)). Luch puts this Mac's log, the logs of the TVs paired with "
                + "it and what you write into one file in Downloads; nothing is sent until you press Send."
        } else {
            alert.messageText = "Report a Problem"
            alert.informativeText = "Luch puts this Mac's log, the logs of the TVs paired with it and what you write "
                + "here into one file in Downloads. Nothing is sent: you choose where the file goes (a chat, an issue)."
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
        alert.addButton(withTitle: "Make Report")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = text
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let input = reportInput(what: text.string.trimmingCharacters(in: .whitespacesAndNewlines), hide: hide.state == .on,
                                reportID: joining?.report, files: attach.files)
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
                reporting = false
                self?.refreshReceivers()
                if let value = made.value { self?.showReport(value) }
            }
        }
    }

    private func showReport(_ made: Result<ProblemReport.Result, Error>) {
        let r: ProblemReport.Result
        switch made {
        case let .success(done): r = done
        case let .failure(error):
            let alert = NSAlert()
            alert.messageText = "Could not make the report"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return
        }
        log("report: \(r.file.path)")
        NSWorkspace.shared.activateFileViewerSelecting([r.file])
        let dsn = ReportSender.configured()
        var copied = false
        while true {
            let alert = NSAlert()
            alert.messageText = "The report is in Downloads"
            alert.informativeText = "\(r.file.lastPathComponent) is shown in Finder: drag it into a chat or an issue."
                + (r.notes.isEmpty ? "" : "\n\n" + r.notes.joined(separator: "\n"))
                + (copied ? "\n\nThe description is copied." : "")
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "Copy Description")
            alert.addButton(withTitle: "Open an Issue")
            if dsn != nil { alert.addButton(withTitle: "Send to the Developers") }
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertSecondButtonReturn:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(r.description, forType: .string)
                copied = true
            case .alertThirdButtonReturn:
                if let url = URL(string: r.issueURL) { NSWorkspace.shared.open(url) }
                return
            case NSApplication.ModalResponse(NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1):
                guard let dsn else { return }
                let result = send(r, to: dsn)
                switch (ReportSendFlow.next(result), result) {
                case let (.sent, .success(s)):
                    showSent(s)
                    return
                case (.backToFile, _), (.sent, _):
                    continue
                case let (.failed(why), _):
                    let e = ReportError(why)
                    let alert = NSAlert()
                    alert.messageText = "Could not send the report"
                    alert.informativeText = e.localizedDescription + "\n\nThe file is still in Downloads: drag it into "
                        + "a chat or an issue."
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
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
                NSApp.abortModal()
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

    private func showSent(_ s: ReportSender.Sent) {
        log("report sent: \(s.number)")
        var copied = false
        while true {
            let alert = NSAlert()
            alert.messageText = "Sent"
            alert.informativeText = "Report number \(s.number) — tell it to us if you write in the chat."
                + (s.notSent.isEmpty ? "" : "\n\nThese files did not go (send them if we ask):\n"
                    + s.notSent.map { "• " + $0 }.joined(separator: "\n"))
                + (copied ? "\n\nThe number is copied." : "")
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "Copy Number")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s.number, forType: .string)
            copied = true
        }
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
