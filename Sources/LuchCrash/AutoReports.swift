// "Send Crash Reports Automatically": every crash of the app and every failure that ends a session or a feature
// goes to the developers' GlitchTip on its own, as one Sentry event without logs, names or addresses. A crash is
// sent on the next launch: macOS's own report of it (symbolized) when there is one, else the record CrashCatcher
// left. Failures (Failures in LuchProto) go as they happen. At most one event a signature an hour and 30 a day
// (RateLimit); everything runs on one background queue and nothing waits for the network but that queue.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

public final class AutoReports {
    public struct Config {
        public var dsn: Sentry.DSN
        public var version: String
        public var build: String
        /// `crashes` in the app's Application Support: the records and state.json.
        public var directory: URL
        /// macOS's reports (~/Library/Logs/DiagnosticReports), nil where there are none to read (iOS, the tests).
        public var diagnosticReports: URL?
        /// The app's executable and bundle, which macOS's reports name.
        public var processName: String
        public var bundleID: String?
        /// Whether the person lets reports go, asked each time.
        public var enabled: () -> Bool
        public var environment: Environment
        /// A request at most; a send that takes longer is given up.
        public var timeout: TimeInterval = 15
        /// A record younger than this waits for macOS's report of the same crash (written a few seconds after it).
        public var ipsGrace: TimeInterval = 300
        /// Records not sent for this long go.
        public var keepFor: TimeInterval = 7 * 86_400
        /// The release's and the client's name: `luch-mac@0.1`, `luch-mac/0.1`.
        public var app = "luch-mac"
        /// The events' `environment` (Sentry.deployment).
        public var deployment = Sentry.deployment()

        public init(dsn: Sentry.DSN, version: String, build: String, directory: URL, diagnosticReports: URL?,
                    processName: String, bundleID: String?, enabled: @escaping () -> Bool,
                    environment: Environment = .current) {
            self.dsn = dsn
            self.version = version
            self.build = build
            self.directory = directory
            self.diagnosticReports = diagnosticReports
            self.processName = processName
            self.bundleID = bundleID
            self.enabled = enabled
            self.environment = environment
        }

        public var client: String { "\(app)/\(version)" }
    }

    /// What the server made of one event.
    public enum Outcome: Equatable {
        case accepted
        /// It will not take it, now or later (a bad key, a bad event): not tried again.
        case refused(Int)
        /// Not now (no network, too many, the server down): a crash is tried again on the next launch.
        case later
    }

    public let config: Config
    private let queue = DispatchQueue(label: "luch.auto-reports", qos: .utility)
    private let session: URLSession
    private var limit: RateLimit
    private var names: [String] = []
    /// The record this launch writes if it crashes, which a scan leaves alone.
    private var ownRecord: URL?
    /// Every event handed to the server, with its outcome (the tests).
    public var onSent: ((Incident, Outcome) -> Void)?

    public init(_ config: Config) {
        self.config = config
        try? FileManager.default.createDirectory(at: config.directory, withIntermediateDirectories: true)
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = config.timeout
        c.timeoutIntervalForResource = config.timeout * 2
        c.waitsForConnectivity = false
        c.httpCookieStorage = nil
        c.urlCache = nil
        session = URLSession(configuration: c)
        if let saved = RateLimit.load(config.directory.appendingPathComponent("state.json")) {
            limit = saved
        } else {
            // The first launch with this: crashes from before it are not sent.
            limit = RateLimit()
            limit.ipsChecked = Date().timeIntervalSince1970
            limit.save(config.directory.appendingPathComponent("state.json"))
        }
    }

    deinit { session.finishTasksAndInvalidate() }

    private var stateFile: URL { config.directory.appendingPathComponent("state.json") }

    // MARK: - catching

    /// The crash handlers, writing this launch's record (`<pid>-<launch time>.crash`, empty unless it crashes).
    @discardableResult
    public func installCatcher(exitCode: Int32 = 0, now: Date = Date()) -> Bool {
        let pid = getpid()
        let file = config.directory.appendingPathComponent("\(pid)-\(Int(now.timeIntervalSince1970)).crash")
        ownRecord = file
        return CrashCatcher.install(file: file, header: CrashRecord.header(version: config.version, build: config.build,
                                                                        pid: pid, launched: now),
                                    exitCode: exitCode)
    }

    /// Failures (LuchProto) come here from now on.
    public func listen() {
        Failures.listen { [weak self] component, message in self?.error(component, message) }
    }

    /// The names to hide: this computer's, its user's, the receivers'. Replaces the ones before.
    public func hide(names: [String]) {
        queue.async { self.names = names }
    }

    // MARK: - reporting

    /// A failure that ended a session or a feature; it goes now, unless one like it went within the hour.
    public func error(_ component: String, _ message: String, now: Date = Date()) {
        guard config.enabled() else { return }
        queue.async {
            let i = Incident(kind: .error, component: component, type: component, message: message, mechanism: "log",
                             time: now, version: self.config.version, build: self.config.build)
            self.sendIfAllowed(i, now: now)
        }
    }

    /// An exception AppKit caught: the app goes on, the developers hear of it.
    public func exception(_ e: NSException, now: Date = Date()) {
        guard config.enabled() else { return }
        let frames = CrashCatcher.frames(e.callStackReturnAddresses.map(\.uintValue))
        let images = CrashCatcher.images(for: frames)
        queue.async {
            var i = Incident(kind: .exception, component: "app", type: e.name.rawValue, message: e.reason ?? "",
                             mechanism: "nsexception", time: now, version: self.config.version, build: self.config.build)
            i.frames = frames
            i.images = images
            i.thread = Thread.isMainThread ? "main" : nil
            self.sendIfAllowed(i, now: now)
        }
    }

    /// Looks for crashes of earlier launches and sends them; `final`: a record with no macOS report waits no more.
    /// `done` runs on the queue when all are handled.
    public func scan(final: Bool = false, now: Date = Date(), done: (() -> Void)? = nil) {
        queue.async {
            self.scanNow(final: final, now: now)
            done?()
        }
    }

    /// Runs `f` on the queue after what is queued (the tests).
    public func sync<T>(_ f: () -> T) -> T { queue.sync(execute: f) }

    // MARK: - the queue's side

    @discardableResult
    private func sendIfAllowed(_ i: Incident, now: Date) -> Outcome? {
        let names = self.names
        guard limit.allow(i.signature(names: names), now: now) else { return nil }
        limit.save(stateFile)
        let outcome = post(i, names: names, now: now)
        onSent?(i, outcome)
        return outcome
    }

    private struct Record {
        let url: URL
        let incident: Incident
        let modified: Date
    }

    private func scanNow(final: Bool, now: Date) {
        let fm = FileManager.default
        let on = config.enabled()
        // This app's records of earlier launches; an empty one is a launch that did not crash.
        var records: [Record] = []
        let files = (try? fm.contentsOfDirectory(at: config.directory, includingPropertiesForKeys: [.contentModificationDateKey]))
            ?? []
        for url in files where url.pathExtension == "crash" && url.standardizedFileURL != ownRecord?.standardizedFileURL {
            let pid = Int32(url.deletingPathExtension().lastPathComponent.split(separator: "-").first ?? "") ?? 0
            if pid > 0, pid != getpid(), kill(pid, 0) == 0 || errno == EPERM { continue } // still running
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            guard let text = try? String(contentsOf: url, encoding: .utf8), let incident = CrashRecord.parse(text),
                  on, now.timeIntervalSince(modified) < config.keepFor else {
                try? fm.removeItem(at: url)
                continue
            }
            records.append(Record(url: url, incident: incident, modified: modified))
        }

        // macOS's reports of this app since the last look, the oldest first.
        var reports: [(URL, Date)] = []
        if let dir = config.diagnosticReports {
            let since = limit.ipsChecked ?? now.timeIntervalSince1970
            for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                where url.pathExtension == "ips" && url.lastPathComponent.hasPrefix(config.processName) {
                guard let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      m.timeIntervalSince1970 > since else { continue }
                reports.append((url, m))
            }
            reports.sort { $0.1 < $1.1 }
        }
        for (url, modified) in reports {
            guard on else {
                limit.ipsChecked = modified.timeIntervalSince1970
                continue
            }
            // The app's own bundle, with a version: a build run from the checkout (no bundle id, no version) has
            // the same process name and is not a release anyone runs (LUCH-M).
            guard let data = readHead(url), let head = IPS.header(data), head.app == config.processName,
                  let ours = config.bundleID, !ours.isEmpty, head.bundleID == ours, !head.version.isEmpty,
                  let incident = IPS.parse(data) else {
                limit.ipsChecked = modified.timeIntervalSince1970
                continue
            }
            // The app's own record of the same crash says less: it goes with it.
            let same = records.filter { $0.incident.pid != nil && $0.incident.pid == incident.pid }
            let outcome = sendIfAllowed(incident, now: now)
            if outcome == .later { break }
            limit.ipsChecked = modified.timeIntervalSince1970
            for r in same { try? fm.removeItem(at: r.url) }
            records.removeAll { r in same.contains { $0.url == r.url } }
        }
        limit.save(stateFile)

        // The records macOS wrote no report for (or that could not be read): sent as they are.
        for r in records where final || now.timeIntervalSince(r.modified) >= config.ipsGrace {
            let outcome = sendIfAllowed(r.incident, now: now)
            if outcome != .later { try? fm.removeItem(at: r.url) }
        }
    }

    /// An .ips is read whole, but not a huge one (thousands of threads): 16 MB at most.
    private func readHead(_ url: URL) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let d = h.readData(ofLength: 16 << 20)
        return d.isEmpty ? nil : d
    }

    /// One envelope with the event, waited for here on the queue.
    private func post(_ i: Incident, names: [String], now: Date) -> Outcome {
        let id = Sentry.newID()
        let event = i.event(id: id, environment: config.environment, names: names, app: config.app,
                              deployment: config.deployment)
        let body = Sentry.envelope(header: ["event_id": id, "sent_at": Sentry.utc(now)],
                                   items: [(["type": "event"], Sentry.json(event))])
        var r = URLRequest(url: config.dsn.url, timeoutInterval: config.timeout)
        r.httpMethod = "POST"
        r.setValue(Sentry.auth(config.dsn, client: config.client), forHTTPHeaderField: "X-Sentry-Auth")
        r.setValue("application/x-sentry-envelope", forHTTPHeaderField: "Content-Type")
        r.setValue(config.client, forHTTPHeaderField: "User-Agent")
        let done = DispatchSemaphore(value: 0)
        var outcome = Outcome.later
        session.uploadTask(with: r, from: body) { _, response, error in
            if error == nil, let status = (response as? HTTPURLResponse)?.statusCode {
                outcome = AutoReports.outcome(status)
            }
            done.signal()
        }.resume()
        if done.wait(timeout: .now() + config.timeout * 2 + 1) == .timedOut { return .later }
        if case .accepted = outcome {} else {
            log("auto reports: \(i.kind.rawValue) not sent (\(outcome))")
        }
        return outcome
    }

    static func outcome(_ status: Int) -> Outcome {
        switch status {
        case 200..<300: return .accepted
        case 429, 500...: return .later
        default: return .refused(status)
        }
    }
}
