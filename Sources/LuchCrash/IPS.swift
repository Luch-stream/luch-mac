// macOS's own crash report (an .ips in ~/Library/Logs/DiagnosticReports): a JSON header line, then the report as
// JSON. It has the frames symbolized, so it is what a crash is told by when it is there. Only what the event needs
// is taken from it: the exception, the termination, the crashing thread's frames and the images they are in; none
// of the report's identifiers (incident, crash reporter key, device ids), paths or other threads.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum IPS {
    /// The header's facts: whose report it is, before reading the rest.
    public struct Header {
        public var app: String
        public var bundleID: String?
        public var bugType: String
        public var version: String
        public var build: String
    }

    public static func header(_ data: Data) -> Header? {
        guard let nl = data.firstIndex(of: 0x0A),
              let h = (try? JSONSerialization.jsonObject(with: data[data.startIndex..<nl])) as? [String: Any] else { return nil }
        return Header(app: h["app_name"] as? String ?? h["name"] as? String ?? "", bundleID: h["bundleID"] as? String,
                      bugType: h["bug_type"] as? String ?? "", version: h["app_version"] as? String ?? "",
                      build: h["build_version"] as? String ?? "")
    }

    /// The crash a report tells; nil for another kind of report (a hang, a resource report) or one not read.
    public static func parse(_ data: Data) -> Incident? {
        guard let head = header(data), head.bugType == "309", let nl = data.firstIndex(of: 0x0A),
              let body = (try? JSONSerialization.jsonObject(with: data[data.index(after: nl)...])) as? [String: Any]
        else { return nil }
        let exception = body["exception"] as? [String: Any] ?? [:]
        let termination = body["termination"] as? [String: Any] ?? [:]
        let signalName = exception["signal"] as? String
        let type = exception["type"] as? String ?? signalName ?? "crash"

        // The images, by their index in the report.
        let used = body["usedImages"] as? [[String: Any]] ?? []
        let procName = body["procName"] as? String ?? head.app
        let procPath = body["procPath"] as? String
        let images: [Image] = used.map { u in
            let name = u["name"] as? String ?? ((u["path"] as? String).map { ($0 as NSString).lastPathComponent } ?? "")
            let main = (procPath != nil && u["path"] as? String == procPath) || name == procName
            return Image(name: name, uuid: u["uuid"] as? String ?? "", base: number(u["base"]) ?? 0,
                         size: number(u["size"]) ?? 0, main: main)
        }

        // An uncaught exception's own frames say where it was thrown; else the crashing thread's.
        let threads = body["threads"] as? [[String: Any]] ?? []
        let faulting = (body["faultingThread"] as? NSNumber)?.intValue
        let thread = faulting.flatMap { $0 >= 0 && $0 < threads.count ? threads[$0] : nil }
            ?? threads.first { ($0["triggered"] as? Bool) == true }
        let raw = (body["lastExceptionBacktrace"] as? [[String: Any]]).flatMap { $0.isEmpty ? nil : $0 }
            ?? thread?["frames"] as? [[String: Any]] ?? []
        let frames: [Frame] = raw.map { f in
            let index = (f["imageIndex"] as? NSNumber)?.intValue ?? -1
            let im = index >= 0 && index < images.count ? images[index] : nil
            let offset = number(f["imageOffset"])
            let addr = (im?.base ?? 0) &+ (offset ?? 0)
            return Frame(image: im?.name ?? "", address: im == nil ? 0 : addr, offset: offset,
                         symbol: f["symbol"] as? String, file: f["sourceFile"] as? String,
                         line: (f["sourceLine"] as? NSNumber)?.intValue, inApp: im?.main ?? false)
        }

        var i = Incident(kind: .crash, component: "app", type: type, message: message(body, frames: frames,
                         exception: exception, termination: termination),
                         mechanism: "mach", time: date(body["captureTime"] as? String) ?? Date(),
                         version: head.version.isEmpty ? (body["bundleInfo"] as? [String: Any])?["CFBundleShortVersionString"] as? String ?? "" : head.version,
                         build: head.build)
        if let signalName { i.signal = (signalNumber(signalName), signalName) }
        i.frames = frames
        i.images = images
        i.pid = (body["pid"] as? NSNumber)?.int32Value
        i.thread = thread.flatMap { t in
            if let q = t["queue"] as? String, !q.isEmpty { return q == "com.apple.main-thread" ? "main" : q }
            return t["name"] as? String
        }
        i.source = "ips"
        let os = body["osVersion"] as? [String: Any] ?? [:]
        let train = os["train"] as? String ?? ""
        let words = train.split(separator: " ")
        let here = Environment.current
        i.environment = Environment(os: words.first.map(String.init) ?? here.os,
                                    osVersion: words.count > 1 ? String(words[1]) : here.osVersion,
                                    osBuild: os["build"] as? String ?? "",
                                    arch: arch(body["cpuType"] as? String) ?? here.arch,
                                    model: body["modelCode"] as? String ?? here.model)
        return i
    }

    /// What happened in words: the text the crashing library left (a Swift fatal error, the exception's reason),
    /// else the Swift check that failed, else how the process ended.
    static func message(_ body: [String: Any], frames: [Frame], exception: [String: Any],
                        termination: [String: Any]) -> String {
        if let asi = body["asi"] as? [String: Any] {
            let lines = asi.keys.sorted().flatMap { (asi[$0] as? [String]) ?? [] }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if let first = lines.first { return String(first.prefix(1000)) }
        }
        if let check = frames.prefix(3).compactMap(\.symbol).first(where: { $0.hasPrefix("Swift runtime failure") }) {
            return check
        }
        if let subtype = exception["subtype"] as? String, !subtype.isEmpty { return subtype }
        if let reasons = termination["reasons"] as? [String], let first = reasons.first { return first }
        if let indicator = termination["indicator"] as? String { return indicator }
        return exception["signal"] as? String ?? "crash"
    }

    static func number(_ v: Any?) -> UInt64? {
        if let n = v as? NSNumber { return n.uint64Value }
        if let s = v as? String { return CrashRecord.hex(s) }
        return nil
    }

    static func signalNumber(_ name: String) -> Int {
        ["SIGHUP": 1, "SIGINT": 2, "SIGQUIT": 3, "SIGILL": 4, "SIGTRAP": 5, "SIGABRT": 6, "SIGEMT": 7, "SIGFPE": 8,
         "SIGKILL": 9, "SIGBUS": 10, "SIGSEGV": 11, "SIGSYS": 12, "SIGPIPE": 13, "SIGTERM": 15][name] ?? 0
    }

    static func arch(_ cpu: String?) -> String? {
        switch cpu {
        case "ARM-64": return "arm64"
        case "X86-64": return "x86_64"
        default: return nil
        }
    }

    /// `2026-11-29 07:26:48.4878 +0000`.
    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss.SSSS Z", "yyyy-MM-dd HH:mm:ss.SS Z", "yyyy-MM-dd HH:mm:ss Z"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }
}
