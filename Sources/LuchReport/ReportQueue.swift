// Reports kept to be sure they go: in Application Support/Luch/reports-queue, one folder per report (named by its
// id) with what its event needs (report.json, its event id among it, so that a retry is never a second event), its
// zip and copies of the files the person attached, since theirs may change or go. Send keeps the report here first
// and sends the kept copy (`send`); one the server did not take because of the network or because it was busy or
// failing (ReportError.later) stays, and the app sends it again at its start and every few minutes (`flush`), each
// after a growing pause (at least what a 429 asked); one delivered is told in a notification, one refused or older
// than a week is given up. At most `max` reports wait, the oldest going first, each with at most `maxBytes` of
// attached files. A folder is made under a temporary name and moved into place whole. As luch-win's report/queue.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum ReportQueue {
    /// Reports waiting at most.
    public static let max = 10
    /// The attached files kept with one report at most; a file past it does not go (said when it is delivered).
    public static let maxBytes = 200 * 1024 * 1024
    /// A report waiting longer is given up.
    public static let giveUp: TimeInterval = 7 * 86_400
    /// The pause before the first retry, doubled after each, up to `longest`.
    static let first: TimeInterval = 60
    static let longest: TimeInterval = 6 * 3600
    /// A folder still under its temporary name this long after it was begun was left by a keep that died.
    static let staleTemp: TimeInterval = 3600

    /// What came of a waiting report.
    public enum Outcome {
        case delivered(ReportSender.Sent)
        /// Refused, or waited too long: its number and why.
        case gaveUp(number: String, why: String)
    }

    /// A report kept: the copy to send, and "name: why" for each attached file not kept with it.
    public struct Kept: Sendable {
        public var report: ProblemReport.Result
        public var left: [String]
    }

    /// The pause after `tries` failed tries.
    public static func pause(after tries: Int) -> TimeInterval {
        Swift.min(longest, first * Double(1 << Swift.min(tries, 16)))
    }

    /// The reports being sent now (by `send` or `flush`), by id: never replaced, trimmed or sent twice meanwhile.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var busy: Set<String> = []

    private static func take(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy.insert(id).inserted
    }

    private static func release(_ id: String) {
        lock.lock()
        busy.remove(id)
        lock.unlock()
    }

    /// Keeps `r` in `queue`, to go in `first` seconds unless sent before; the oldest beyond `max` go.
    @discardableResult
    public static func keep(_ r: ProblemReport.Result, in queue: URL, now: Date = Date()) throws -> Kept {
        guard ReportFiles.isID(r.reportID) else { throw ReportError("not a report id") }
        let fm = FileManager.default
        try fm.createDirectory(at: queue, withIntermediateDirectories: true)
        let tmp = queue.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp.appendingPathComponent("files"), withIntermediateDirectories: true)
        try fm.copyItem(at: r.file, to: tmp.appendingPathComponent(r.file.lastPathComponent))
        var files: [[String: Any]] = []
        var total = 0
        for (i, url) in r.attachments.enumerated() {
            var problem: String?
            if let f = ReportFiles.File(url, title: "") {
                if total + f.bytes > maxBytes {
                    problem = "too big to keep for later"
                } else {
                    let to = tmp.appendingPathComponent("files/\(i)", isDirectory: true)
                    do {
                        try fm.createDirectory(at: to, withIntermediateDirectories: true)
                        try fm.copyItem(at: url, to: to.appendingPathComponent(url.lastPathComponent))
                        total += f.bytes
                    } catch {
                        problem = "cannot be read"
                    }
                }
            } else {
                problem = "cannot be read"
            }
            files.append(["name": url.lastPathComponent, "problem": problem ?? NSNull()])
        }
        let f = r.facts
        let json: [String: Any] = [
            "what": f.what, "texts": f.texts.map { [$0.0, $0.1] }, "app": f.app, "version": f.version, "os": f.os,
            "model": f.model, "receivers": f.receivers, "codec": f.codec, "zip": r.file.lastPathComponent,
            "event": r.eventID, "files": files, "first": now.timeIntervalSince1970,
            "next": now.timeIntervalSince1970 + first, "tries": 0,
        ]
        try write(json, in: tmp)
        let d = queue.appendingPathComponent(r.reportID, isDirectory: true)
        guard take(r.reportID) else { throw ReportError("this report is being sent now") }
        defer { release(r.reportID) }
        try? fm.removeItem(at: d)
        try fm.moveItem(at: tmp, to: d)
        // Another report being sent now is neither counted nor taken away.
        var all = list(queue).map(\.0).filter { $0.lastPathComponent == r.reportID || !isBusy($0.lastPathComponent) }
        while all.count > max {
            let old = all.removeFirst()
            if old.lastPathComponent != r.reportID { try? fm.removeItem(at: old) }
        }
        guard let kept = report(d, json) else { throw ReportError("the kept report cannot be read") }
        return Kept(report: kept.0, left: kept.1)
    }

    private static func isBusy(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy.contains(id)
    }

    /// How many reports wait.
    public static func waiting(_ queue: URL) -> Int { list(queue).count }

    /// Sends a report just kept (`keep`) at once: delivered, it goes; not taken for now, it waits as any other.
    /// Refused or stopped, it stays (for the person to save its file) until `remove`, and no flush takes it meanwhile.
    public static func send(_ k: Kept, in queue: URL, now: Date = Date(),
                            send: (ProblemReport.Result) -> Swift.Result<ReportSender.Sent, ReportError>)
        -> Swift.Result<ReportSender.Sent, ReportError> {
        let id = k.report.reportID
        let d = queue.appendingPathComponent(id, isDirectory: true)
        guard take(id) else { return .failure(ReportError("this report is being sent now", later: true)) }
        let r = send(k.report)
        switch r {
        case let .success(s):
            try? FileManager.default.removeItem(at: d)
            release(id)
            return .success(ReportSender.Sent(number: s.number, eventID: s.eventID, reportID: s.reportID,
                                              notSent: k.left + s.notSent))
        case let .failure(e) where e.later:
            later(d, now: now, error: e)
            release(id)
        case .failure:
            break   // kept busy: `remove` ends it
        }
        return r
    }

    /// A report given up by the person (refused or stopped, its file saved or not): its folder goes.
    public static func remove(_ id: String, in queue: URL) {
        try? FileManager.default.removeItem(at: queue.appendingPathComponent(id, isDirectory: true))
        release(id)
    }

    /// One flush at a time: the app's start and its timer may meet.
    private static let flushing = NSLock()

    /// Gives up the reports older than a week, and takes away what a keep that died left: also in a build that
    /// sends nothing.
    public static func purge(_ queue: URL, now: Date = Date()) -> [Outcome] {
        let fm = FileManager.default
        let t = now.timeIntervalSince1970
        for d in (try? fm.contentsOfDirectory(at: queue, includingPropertiesForKeys: [.creationDateKey])) ?? []
            where d.lastPathComponent.hasPrefix(".tmp-") {
            let made = (try? d.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if t - made.timeIntervalSince1970 > staleTemp { try? fm.removeItem(at: d) }
        }
        var out: [Outcome] = []
        for (d, json) in list(queue) where !isBusy(d.lastPathComponent) {
            if t - (json["first"] as? Double ?? 0) > giveUp {
                try? fm.removeItem(at: d)
                out.append(.gaveUp(number: ReportSender.number(d.lastPathComponent), why: "not delivered in a week"))
            }
        }
        return out
    }

    /// Sends the reports whose pause is over with `send`; returns what came of those that are done with (delivered
    /// or given up). One the server still cannot take waits again, for longer.
    public static func flush(_ queue: URL, now: Date = Date(),
                             send: (ProblemReport.Result) -> Swift.Result<ReportSender.Sent, ReportError>) -> [Outcome] {
        guard flushing.try() else { return [] }
        defer { flushing.unlock() }
        var out = purge(queue, now: now)
        let t = now.timeIntervalSince1970
        for (d, json) in list(queue) {
            let id = d.lastPathComponent
            guard t >= json["next"] as? Double ?? 0, take(id) else { continue }
            defer { release(id) }
            guard let (r, left) = report(d, json) else {
                try? FileManager.default.removeItem(at: d)   // not one of ours
                continue
            }
            switch send(r) {
            case let .success(s):
                try? FileManager.default.removeItem(at: d)
                out.append(.delivered(ReportSender.Sent(number: s.number, eventID: s.eventID, reportID: s.reportID,
                                                        notSent: left + s.notSent)))
            case let .failure(e) where e.later:
                later(d, now: now, error: e)
            case let .failure(e):
                try? FileManager.default.removeItem(at: d)
                out.append(.gaveUp(number: ReportSender.number(id), why: e.localizedDescription))
            }
        }
        return out
    }

    /// Not taken for now: one more try, after a longer pause (at least what the server asked).
    private static func later(_ d: URL, now: Date, error: ReportError) {
        let data = (try? Data(contentsOf: d.appendingPathComponent("report.json"))) ?? Data()
        guard var j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let tries = (j["tries"] as? Int ?? 0) + 1
        j["tries"] = tries
        j["next"] = now.timeIntervalSince1970 + Swift.max(pause(after: tries), error.retryAfter ?? 0)
        try? write(j, in: d)
    }

    /// report.json, written whole under another name and moved over.
    private static func write(_ json: [String: Any], in d: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let tmp = d.appendingPathComponent("report.json.tmp")
        try data.write(to: tmp)
        _ = try FileManager.default.replaceItemAt(d.appendingPathComponent("report.json"), withItemAt: tmp)
    }

    /// The reports waiting, oldest first: each folder (a report id, never a temporary one) and its report.json
    /// (empty when it cannot be read).
    private static func list(_ queue: URL) -> [(URL, [String: Any])] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil)) ?? []
        return dirs.filter { ReportFiles.isID($0.lastPathComponent) }.map { d -> (URL, [String: Any]) in
            let data = (try? Data(contentsOf: d.appendingPathComponent("report.json"))) ?? Data()
            return (d, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
        }.sorted { ($0.1["first"] as? Double ?? 0) < ($1.1["first"] as? Double ?? 0) }
    }

    /// The report kept in `d` as the sender takes it, and "name: why" for each attached file not kept.
    private static func report(_ d: URL, _ j: [String: Any]) -> (ProblemReport.Result, [String])? {
        let id = d.lastPathComponent
        guard ReportFiles.isID(id), let zip = j["zip"] as? String, let texts = j["texts"] as? [[String]],
              let files = j["files"] as? [[String: Any]] else { return nil }
        let s = { (k: String) in j[k] as? String ?? "" }
        let facts = ProblemReport.Facts(what: s("what"), texts: texts.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil },
                                        app: s("app"), version: s("version"), os: s("os"), model: s("model"),
                                        receivers: j["receivers"] as? [String] ?? [], codec: s("codec"))
        var r = ProblemReport.Result(file: d.appendingPathComponent(zip), description: "", issueURL: "", notes: [],
                                     facts: facts)
        r.reportID = id
        if ReportFiles.isID(s("event")) { r.eventID = s("event") }
        var left: [String] = []
        for (i, f) in files.enumerated() {
            let name = f["name"] as? String ?? "file"
            if let problem = f["problem"] as? String {
                left.append("\(name): \(problem)")
            } else {
                r.attachments.append(d.appendingPathComponent("files/\(i)/\(name)"))
            }
        }
        return (r, left)
    }
}
