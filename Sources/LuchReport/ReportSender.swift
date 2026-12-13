// "Send to the Developers": a report made by "Report a Problem…" goes, at the person's press, to the developers'
// GlitchTip (a Sentry-compatible server) as a Sentry envelope with one event (what happened, about.txt and the tails
// of the logs, as hidden as the file). Its files (the logs' zip, files the person attached) go as PROTOCOL.md 6b has
// them: the small ones in the event, the others to luch-files after it (ReportFiles.swift), as GlitchTip drops
// Sentry attachments. No account: the DSN's key is baked into the build (Info.plist LuchReportDSN) and only says
// "this is Luch". As luchd's report_send.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCrash
import LuchProto

public enum ReportSender {
    /// The error of a send the person stopped.
    public static let stopped = "stopped"
    /// Each text in the event at most (its tail), and all of them: GlitchTip takes events up to 1 MB.
    static let each = 64 * 1024
    static let total = 700 * 1024

    /// Where a DSN says events go (LuchCrash's Sentry.DSN).
    public typealias DSN = Sentry.DSN

    /// The DSN to send to: `LUCH_REPORT_DSN` in the environment when set, else the app's Info.plist `LuchReportDSN`;
    /// nil hides the button.
    public static func configured(info: [String: Any]? = Bundle.main.infoDictionary,
                                  env: [String: String] = ProcessInfo.processInfo.environment) -> DSN? {
        Sentry.configured(info: info, env: env)
    }

    /// "LUCH-" and the event id's first 8 hex digits: what the person tells in a chat, and finds the event by.
    public static func number(_ eventID: String) -> String {
        "LUCH-" + eventID.prefix(8).uppercased()
    }

    /// A Sentry envelope: the header line, then each item's header (with its payload's `length`) and payload.
    public static func envelope(header: [String: Any], items: [([String: Any], Data)]) -> Data {
        Sentry.envelope(header: header, items: items)
    }

    /// `2026-01-02T03:04:05Z`.
    public static func utc(_ d: Date) -> String { Sentry.utc(d) }

    /// At most `max` bytes of `s`'s end, from a character's start.
    static func tail(_ s: String, _ max: Int) -> String {
        let u = Array(s.utf8)
        guard u.count > max else { return s }
        var i = u.count - max
        while i < u.count, u[i] & 0xC0 == 0x80 { i += 1 }
        return String(decoding: u[i...], as: UTF8.self)
    }

    /// A tag's value: one line, 200 characters at most (Sentry's limit).
    static func tag(_ s: String) -> String {
        String(s.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200))
    }

    /// A file in the event: its place, what it is, and its bytes (base64 in `extra`) or its luch-files address.
    public struct EventFile {
        public var placed: ReportFiles.Placed
        public var file: ReportFiles.File
        public var data = Data()
        public var url: URL?
    }

    /// The event for a report: its title is what happened's first line, its `extra` the texts of the file (tails),
    /// the inline files (`file:<name>`, listed in `attachments`) and those that go to luch-files (`uploads`).
    public static func event(_ f: ProblemReport.Facts, id: String, now: Date, reportID: String = "",
                             files: [EventFile] = [], environment: String = Sentry.deployment()) -> [String: Any] {
        let what = f.what.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = what.split(separator: "\n").first.map { String($0.trimmingCharacters(in: .whitespaces).prefix(100)) } ?? ""
        var tags: [String: String] = [:]
        for (k, v) in [("app", f.app), ("os", f.os), ("receivers", f.receivers.joined(separator: "; ")), ("codec", f.codec)]
            where !v.isEmpty {
            tags[k] = tag(v)
        }
        if !reportID.isEmpty { tags["report"] = reportID }
        var extra: [String: Any] = [:]
        var left = total
        let inline = files.filter { $0.placed.where == .inline }
        if !inline.isEmpty {
            for e in inline {
                let b64 = e.data.base64EncodedString()
                extra["file:" + e.placed.name] = b64
                left -= b64.utf8.count
            }
            extra["attachments"] = inline.map {
                ["name": $0.placed.name, "mime": $0.file.mime, "bytes": $0.data.count, "title": $0.file.title,
                 "key": "file:" + $0.placed.name, "how": "base64 in extra; tools/report_files.py LUCH-… writes it out"]
                    as [String: Any]
            }
        }
        let uploads = files.filter { $0.placed.where == .upload }
        if !uploads.isEmpty {
            extra["uploads"] = uploads.map {
                ["name": $0.placed.name, "mime": $0.file.mime, "bytes": $0.placed.bytes, "title": $0.file.title,
                 "url": $0.url?.absoluteString ?? ""] as [String: Any]
            }
            tags["uploads"] = String(uploads.count)
        }
        left = max(0, left)
        let w = tail(what, each)
        left -= w.utf8.count
        extra["what happened"] = w
        for (name, text) in f.texts {
            let t = tail(text, max(0, min(each, left)))
            left -= t.utf8.count
            extra[name] = t
        }
        return [
            "event_id": id,
            "timestamp": Int(now.timeIntervalSince1970),
            "level": "info",
            "platform": "other",
            "logger": "luch.report",
            "message": first.isEmpty ? "Problem report" : "Problem report: \(first)",
            "release": "luch-macos@\(f.version)",
            "environment": environment,
            "tags": tags,
            "contexts": ["os": ["name": "macOS", "version": f.os.replacingOccurrences(of: "macOS ", with: "")],
                         "device": ["model": f.model]],
            "extra": extra,
        ]
    }

    /// What the server answered, for the person: nil on a 2xx, else why not.
    public static func refusal(status: Int, body: Data, retryAfter: String?) -> String? {
        if (200..<300).contains(status) { return nil }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let detail = (json?["detail"] as? String) ?? (json?["error"] as? String)
            ?? (json == nil ? tag(String(decoding: body, as: UTF8.self)) : "")
        switch status {
        case 429:
            let wait: String
            switch retryAfter.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
            case let s? where s >= 90: wait = "in \((s + 59) / 60) min"
            case let s?: wait = "in \(s) s"
            case nil: wait = "later"
            }
            return "the developers' server takes no more reports now, try again \(wait)"
        case 401, 403: return "the developers' server did not take this build's key (HTTP \(status))"
        case 413: return "the report is too big for the developers' server"
        default:
            return detail.isEmpty ? "the developers' server answered HTTP \(status)"
                : "the developers' server answered HTTP \(status): \(detail)"
        }
    }

    /// A report sent: the number to tell, and the files that did not go.
    public struct Sent: Sendable {
        /// "LUCH-" and the report id's start.
        public let number: String
        public let eventID: String
        public let reportID: String
        /// "name: why" for each file that did not go (PROTOCOL.md 6b: the person is told which).
        public let notSent: [String]
    }

    /// One send: the event with the small files in it, then each other file to luch-files, with the bytes sent so far
    /// for a progress bar. Cancel stops it: before the event is in nothing is sent, after it the files not yet up
    /// stay out. `@unchecked Sendable`: its counters and task are touched under `lock`; the rest is set before start.
    public final class Upload: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        /// Waits `seconds`, then calls on (a retry's pause): tests take it at once.
        public typealias Pause = (Double, @escaping () -> Void) -> Void
        public static func later(_ seconds: Double, _ then: @escaping () -> Void) {
            nonisolated(unsafe) let then = then
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { then() }
        }

        private let report: ProblemReport.Result
        private let dsn: DSN
        private let client: String
        private let pause: Pause
        private var session: URLSession!
        private var task: URLSessionTask?
        private var done = 0
        private var total = 0
        private var progress: (Double) -> Void = { _ in }
        private let lock = NSLock()
        private var cancelled = false
        /// The retry's pause under way: Stop ends it at once.
        private var resume: (() -> Void)?
        /// luch-files answered the pre-check 405 or 501: no more questions in this report.
        private var noCheck = false
        private var noPreCheck: Bool {
            get { lock.lock(); defer { lock.unlock() }; return noCheck }
            set { lock.lock(); noCheck = newValue; lock.unlock() }
        }

        public init(_ report: ProblemReport.Result, to dsn: DSN, pause: @escaping Pause = Upload.later) {
            self.report = report
            self.dsn = dsn
            self.pause = pause
            client = "luch/\(report.facts.version)"
            super.init()
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 60
            session = URLSession(configuration: c, delegate: self, delegateQueue: nil)
        }

        private var stopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        /// Runs it; `progress` (0…1) and `finished` on a background queue.
        public func start(progress: @escaping (Double) -> Void,
                          finished: @escaping (Swift.Result<Sent, ReportError>) -> Void) {
            self.progress = progress
            // The session holds its delegate until it is let go.
            let finish = { [session] (r: Swift.Result<Sent, ReportError>) in
                session?.finishTasksAndInvalidate()
                finished(r)
            }
            var notSent: [String] = []
            // The logs' zip first: it is what every report needs; then what the person attached, in order.
            guard let logs = ReportFiles.File(report.file, title: "the logs of this Mac and its TVs") else {
                return finish(.failure(ReportError("cannot read \(report.file.lastPathComponent)")))
            }
            var files = [logs]
            for url in report.attachments {
                if let f = ReportFiles.File(url, title: "attached on the Mac") {
                    files.append(f)
                } else {
                    notSent.append("\(url.lastPathComponent): cannot be read")
                }
            }
            let eventID = ReportFiles.isID(report.eventID) ? report.eventID : ReportFiles.newID()
            let reportID = ReportFiles.isID(report.reportID) ? report.reportID : eventID
            let base = ReportFiles.base(dsn).absoluteString + eventID + "/"
            var placed: [EventFile] = []
            for (p, f) in zip(ReportFiles.plan(sizes: files.map { ($0.url.lastPathComponent, $0.bytes) }), files) {
                switch p.where {
                case .inline:
                    guard let data = try? Data(contentsOf: f.url) else {
                        notSent.append("\(p.name): cannot be read")
                        continue
                    }
                    placed.append(EventFile(placed: p, file: f, data: data))
                case .upload:
                    placed.append(EventFile(placed: p, file: f, url: URL(string: base + p.name)))
                case .leftOut:
                    notSent.append("\(p.name): beyond what a report takes (200 MB a file, 12 files and 400 MB)")
                }
            }
            let now = Date()
            let header: [String: Any] = ["event_id": eventID, "sent_at": ReportSender.utc(now)]
            let event = ReportSender.event(report.facts, id: eventID, now: now, reportID: reportID, files: placed)
            let ev = (try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys, .withoutEscapingSlashes]))
                ?? Data()
            let envelope = ReportSender.envelope(header: header, items: [(["type": "event"], ev)])
            let uploads = placed.filter { $0.placed.where == .upload }
            lock.lock()
            total = envelope.count + uploads.reduce(0) { $0 + $1.placed.bytes }
            lock.unlock()
            post(envelope) { [self] error in
                if let error { return finish(.failure(error)) }
                advance(envelope.count)
                putEach(uploads[...], stopRest: false, notSent: notSent) { notSent in
                    progress(1)
                    finish(.success(Sent(number: ReportSender.number(reportID), eventID: eventID,
                                         reportID: reportID, notSent: notSent)))
                }
            }
        }

        public func cancel() {
            lock.lock()
            cancelled = true
            let t = task
            let r = resume
            resume = nil
            lock.unlock()
            t?.cancel()
            r?()
        }

        /// The pause, ended by whichever comes first: its time or Stop; `then` once.
        private func wait(_ seconds: Double, then: @escaping () -> Void) {
            let once = { [self] in
                lock.lock()
                let r = resume
                resume = nil
                lock.unlock()
                r?()
            }
            lock.lock()
            let stop = cancelled
            if !stop { resume = then }
            lock.unlock()
            if stop { return then() }
            pause(seconds, once)
        }

        private func advance(_ bytes: Int) {
            lock.lock()
            done += bytes
            lock.unlock()
        }

        /// Each file in turn, the next once the last is done or failed; `then` with every file that did not go.
        private func putEach(_ left: ArraySlice<EventFile>, stopRest: Bool, notSent: [String],
                             then: @escaping ([String]) -> Void) {
            guard let f = left.first else { return then(notSent) }
            let rest = left.dropFirst()
            if stopRest || stopped {
                advance(f.placed.bytes)
                return putEach(rest, stopRest: stopRest, notSent: notSent
                    + ["\(f.placed.name): \(stopped ? "stopped" : "left out after the one before")"], then: then)
            }
            put(f, retries: 0) { [self] why, stop in
                advance(f.placed.bytes)
                putEach(rest, stopRest: stop, notSent: notSent + (why.map { ["\(f.placed.name): \($0)"] } ?? []),
                        then: then)
            }
        }

        /// One PUT and its retries; `then` with why it did not go (nil: it went) and whether the rest stay out.
        /// `ask`: a file over 1 MiB is asked about first (6b), unless the service has no pre-check or the last
        /// answer was the PUT's own 429 or 503 (its retry goes straight to the PUT).
        private func put(_ f: EventFile, retries: Int, ask: Bool = true, then: @escaping (String?, Bool) -> Void) {
            guard let url = f.url else { return then("no address", false) }
            var r = URLRequest(url: url)
            r.httpMethod = "PUT"
            r.setValue(String(f.placed.bytes), forHTTPHeaderField: "Content-Length")
            r.setValue(f.file.mime, forHTTPHeaderField: "Content-Type")
            r.setValue(client, forHTTPHeaderField: "User-Agent")
            // `fromPut`: the answer is the PUT's, not the pre-check's.
            let answered: (Data?, URLResponse?, Error?, Bool) -> Void = { [self] data, response, error, fromPut in
                let status = error == nil ? (response as? HTTPURLResponse)?.statusCode ?? 0 : 0
                let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let code = json?["error"] as? String
                let same = status == 409 && (json?["sha256"] as? String).map {
                    $0.lowercased() == ReportFiles.sha256(of: f.file.url)
                } == true
                let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
                let step = ReportFiles.next(retries: retries, status: status, error: code, retryAfter: retryAfter,
                                            sameSHA: same)
                // A file the server took counts, even when Stop came as its answer did.
                if step == .done { return then(nil, false) }
                if (error as? URLError)?.code == .cancelled || stopped { return then("stopped", true) }
                switch step {
                case .done:
                    then(nil, false)
                case let .again(s):
                    wait(Double(s)) { [self] in
                        if stopped { return then("stopped", true) }
                        put(f, retries: retries + 1, ask: !(fromPut && (status == 429 || status == 503)), then: then)
                    }
                case let .failed(stopRest):
                    let why = ReportFiles.why(status: status, error: code)
                    log("report: \(f.placed.name) did not go: \(why)")
                    then(why, stopRest)
                }
            }
            let putIt = { [self] in
                if !run({ session.uploadTask(with: r, fromFile: f.file.url) { answered($0, $1, $2, true) } }) {
                    then("stopped", true)
                }
            }
            // Only a file over 1 MiB is ever asked about.
            guard ask, f.placed.bytes > ReportFiles.checkOver, !noPreCheck,
                  let checkURL = URL(string: url.absoluteString + "?size=\(f.placed.bytes)") else { return putIt() }
            // Asked first (6b): any 2xx sends it (a proxy may answer OPTIONS itself: never done by that alone); 405
            // or 501, a service without the pre-check, sends it and asks no more in this report; any other answer
            // is the file's own.
            var q = URLRequest(url: checkURL)
            q.httpMethod = "OPTIONS"
            q.setValue(client, forHTTPHeaderField: "User-Agent")
            let checked: (Data?, URLResponse?, Error?) -> Void = { [self] data, response, error in
                let status = error == nil ? (response as? HTTPURLResponse)?.statusCode ?? 0 : 0
                if (200..<300).contains(status) { return putIt() }
                if status == 405 || status == 501 {
                    noPreCheck = true
                    return putIt()
                }
                answered(data, response, error, false)
            }
            if !run({ session.dataTask(with: q, completionHandler: checked) }) { then("stopped", true) }
        }

        /// Makes the task and starts it, unless Stop was pressed: then none is made and false.
        private func run(_ make: () -> URLSessionTask) -> Bool {
            lock.lock()
            guard !cancelled else {
                lock.unlock()
                return false
            }
            let t = make()
            task = t
            lock.unlock()
            t.resume()
            return true
        }

        /// The event; `then` with why it did not go (nil: it is in), and whether that is worth trying again later.
        private func post(_ body: Data, then: @escaping (ReportError?) -> Void) {
            var r = URLRequest(url: dsn.url)
            r.httpMethod = "POST"
            r.setValue(Sentry.auth(dsn, client: client), forHTTPHeaderField: "X-Sentry-Auth")
            r.setValue("application/x-sentry-envelope", forHTTPHeaderField: "Content-Type")
            let answered: (Data?, URLResponse?, Error?) -> Void = { data, response, error in
                if let error {
                    if (error as? URLError)?.code == .cancelled { return then(ReportError(ReportSender.stopped)) }
                    return then(ReportError("cannot reach the developers' server: \(error.localizedDescription)",
                                            later: true))
                }
                let h = response as? HTTPURLResponse
                let status = h?.statusCode ?? 0
                let retryAfter = h?.value(forHTTPHeaderField: "Retry-After")
                then(ReportSender.refusal(status: status, body: data ?? Data(), retryAfter: retryAfter)
                    .map { ReportError($0, later: status == 429 || status >= 500 || status == 0,
                                       retryAfter: retryAfter.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }) })
            }
            lock.lock()
            guard !cancelled else {
                lock.unlock()
                return then(ReportError(ReportSender.stopped))
            }
            let t = session.uploadTask(with: r, from: body, completionHandler: answered)
            task = t
            lock.unlock()
            t.resume()
        }

        public func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                               totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            lock.lock()
            let (d, t) = (done, total)
            lock.unlock()
            guard t > 0 else { return }
            progress(min(1, Double(d + Int(totalBytesSent)) / Double(t)))
        }
    }

    /// The whole send, waited for (luchctl's `report --send`, answered on the socket's thread).
    public static func send(_ report: ProblemReport.Result, to dsn: DSN,
                            pause: @escaping Upload.Pause = Upload.later) -> Swift.Result<Sent, ReportError> {
        let wait = DispatchSemaphore(value: 0)
        var out: Swift.Result<Sent, ReportError> = .failure(ReportError(ReportSender.stopped))
        let u = Upload(report, to: dsn, pause: pause)
        u.start(progress: { _ in }) { r in
            out = r
            wait.signal()
        }
        wait.wait()
        return out
    }
}
