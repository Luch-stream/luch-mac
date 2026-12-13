// Reports the developers' server did not take because of the network or because it was busy or failing
// (ReportError.later), kept in Application Support/Luch/reports-queue to go by themselves: one folder per report
// (named by its id) with what its event needs (report.json), its zip and copies of the files the person attached,
// since theirs may change or go. The app sends them again at its start and every few minutes (`flush`), each after
// a growing pause; one delivered is told in a notification, one refused or older than a week is given up. At most
// `max` reports wait, the oldest going first, each with at most `maxBytes` of attached files. As luch-win's
// report/queue.rs.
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

    /// What came of a waiting report.
    public enum Outcome {
        case delivered(ReportSender.Sent)
        /// Refused, or waited too long: its number and why.
        case gaveUp(number: String, why: String)
    }

    /// The pause after `tries` failed tries.
    public static func pause(after tries: Int) -> TimeInterval {
        Swift.min(longest, first * Double(1 << Swift.min(tries, 16)))
    }

    /// Keeps `r` in `queue` to go later (first in `first` seconds); the oldest beyond `max` go.
    public static func keep(_ r: ProblemReport.Result, in queue: URL, now: Date = Date()) throws {
        guard ReportFiles.isID(r.reportID) else { throw ReportError("not a report id") }
        let fm = FileManager.default
        let d = queue.appendingPathComponent(r.reportID, isDirectory: true)
        try? fm.removeItem(at: d)
        try fm.createDirectory(at: d.appendingPathComponent("files"), withIntermediateDirectories: true)
        try fm.copyItem(at: r.file, to: d.appendingPathComponent(r.file.lastPathComponent))
        var files: [[String: Any]] = []
        var total = 0
        for (i, url) in r.attachments.enumerated() {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            var problem: String?
            if total + bytes > maxBytes {
                problem = "too big to keep for later"
            } else {
                let to = d.appendingPathComponent("files/\(i)", isDirectory: true)
                do {
                    try fm.createDirectory(at: to, withIntermediateDirectories: true)
                    try fm.copyItem(at: url, to: to.appendingPathComponent(url.lastPathComponent))
                    total += bytes
                } catch {
                    problem = "cannot be read"
                }
            }
            files.append(["name": url.lastPathComponent, "problem": problem ?? NSNull()])
        }
        let f = r.facts
        let json: [String: Any] = [
            "what": f.what, "texts": f.texts.map { [$0.0, $0.1] }, "app": f.app, "version": f.version, "os": f.os,
            "model": f.model, "receivers": f.receivers, "codec": f.codec, "zip": r.file.lastPathComponent,
            "files": files, "first": now.timeIntervalSince1970, "next": now.timeIntervalSince1970 + first, "tries": 0,
        ]
        try write(json, in: d)
        var all = list(queue)
        while all.count > max { try? fm.removeItem(at: all.removeFirst().0) }
    }

    /// How many reports wait.
    public static func waiting(_ queue: URL) -> Int { list(queue).count }

    /// One flush at a time: the app's start and its timer may meet.
    private static let flushing = NSLock()

    /// Sends the reports whose pause is over with `send`; returns what came of those that are done with (delivered
    /// or given up). One the server still cannot take waits again, for longer.
    public static func flush(_ queue: URL, now: Date = Date(),
                             send: (ProblemReport.Result) -> Swift.Result<ReportSender.Sent, ReportError>) -> [Outcome] {
        guard flushing.try() else { return [] }
        defer { flushing.unlock() }
        let t = now.timeIntervalSince1970
        var out: [Outcome] = []
        for (d, json) in list(queue) {
            guard let (r, left) = report(d, json) else {
                try? FileManager.default.removeItem(at: d)   // half written, or not ours
                continue
            }
            let number = ReportSender.number(r.reportID)
            if t - (json["first"] as? Double ?? 0) > giveUp {
                try? FileManager.default.removeItem(at: d)
                out.append(.gaveUp(number: number, why: "not delivered in a week"))
                continue
            }
            guard t >= json["next"] as? Double ?? 0 else { continue }
            switch send(r) {
            case let .success(s):
                try? FileManager.default.removeItem(at: d)
                out.append(.delivered(ReportSender.Sent(number: s.number, eventID: s.eventID, reportID: s.reportID,
                                                        notSent: left + s.notSent)))
            case let .failure(e) where e.later:
                var j = json
                let tries = (json["tries"] as? Int ?? 0) + 1
                j["tries"] = tries
                j["next"] = t + pause(after: tries)
                try? write(j, in: d)
            case let .failure(e):
                try? FileManager.default.removeItem(at: d)
                out.append(.gaveUp(number: number, why: e.localizedDescription))
            }
        }
        return out
    }

    /// report.json, written whole under another name and moved over.
    private static func write(_ json: [String: Any], in d: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let tmp = d.appendingPathComponent("report.json.tmp")
        try data.write(to: tmp)
        _ = try FileManager.default.replaceItemAt(d.appendingPathComponent("report.json"), withItemAt: tmp)
    }

    /// The reports waiting, oldest first: each folder and its report.json (empty when it cannot be read).
    private static func list(_ queue: URL) -> [(URL, [String: Any])] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil)) ?? []
        return dirs.map { d -> (URL, [String: Any]) in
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
