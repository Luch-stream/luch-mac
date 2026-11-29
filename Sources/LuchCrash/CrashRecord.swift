// The app's own record of a crash, as luch_crash.c (and, for an uncaught exception, CrashCatcher) wrote it: one
// thing per line. Read on the next launch, when macOS's report of the same crash is not there to say more.
//
//   luch-crash 1                 version 0.1           build 1          pid 4242         launched 1767323045
//   exception NSRangeException   reason index 3 beyond bounds
//   xframe<TAB>0x…<TAB>0x…<TAB>image<TAB>symbol      (the exception's frames, resolved when it was thrown)
//   signal 11 SIGSEGV            code 2                address 0x0      time 1767323099  thread main
//   frame 0x… <image index>      image <index> <UUID> <base> <size> main|- <name>      end
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum CrashRecord {
    /// The incident a record tells, nil when it tells none (an empty file: that launch did not crash).
    public static func parse(_ text: String) -> Incident? {
        var fields: [String: String] = [:]
        var frames: [(UInt64, Int)] = []
        var xframes: [Frame] = []
        var images: [Int: Image] = [:]
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            if line.hasPrefix("xframe\t") {
                let p = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard p.count >= 5, let addr = hex(p[1]) else { continue }
                xframes.append(Frame(image: p[3], address: addr, offset: hex(p[2]), symbol: p[4].isEmpty ? nil : p[4]))
                continue
            }
            let p = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard let key = p.first else { continue }
            let rest = p.count > 1 ? p[1] : ""
            switch key {
            case "frame":
                let q = rest.split(separator: " ").map(String.init)
                if let a = q.first.flatMap(hex) { frames.append((a, q.count > 1 ? Int(q[1]) ?? -1 : -1)) }
            case "image":
                let q = rest.split(separator: " ", maxSplits: 5).map(String.init)
                guard q.count == 6, let i = Int(q[0]), let base = hex(q[2]), let size = hex(q[3]) else { continue }
                images[i] = Image(name: q[5], uuid: q[1], base: base, size: size, main: q[4] == "main")
            default:
                if fields[key] == nil { fields[key] = rest }
            }
        }
        let signal = fields["signal"].flatMap { s -> (Int, String)? in
            let q = s.split(separator: " ").map(String.init)
            guard let n = q.first.flatMap({ Int($0) }) else { return nil }
            return (n, q.count > 1 ? q[1] : "SIG\(n)")
        }
        let exception = fields["exception"]
        guard signal != nil || exception != nil else { return nil }

        let time = (fields["time"] ?? fields["launched"]).flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
            ?? Date()
        let type: String
        let message: String
        let mechanism: String
        if let exception {
            type = exception
            message = fields["reason"] ?? ""
            mechanism = "nsexception"
        } else {
            type = signal!.1
            message = describe(signal!.1, code: Int(fields["code"] ?? ""), address: fields["address"] ?? "")
            mechanism = "signal"
        }
        var i = Incident(kind: .crash, component: "app", type: type, message: message, mechanism: mechanism, time: time,
                         version: fields["version"] ?? "", build: fields["build"] ?? "")
        if let signal { i.signal = (signal.0, signal.1) }
        i.pid = fields["pid"].flatMap { Int32($0) }
        i.thread = fields["thread"]
        i.source = "record"
        i.images = images.keys.sorted().map { images[$0]! }
        let signalFrames = frames.map { a, index -> Frame in
            guard let im = images[index] else { return Frame(image: "", address: a) }
            return Frame(image: im.name, address: a, offset: a &- im.base, inApp: im.main)
        }
        // The exception's own frames say where it was thrown; the signal's only that abort() was called.
        let main = images.values.first(where: \.main)?.name
        i.frames = xframes.isEmpty ? signalFrames : xframes.map { f in
            var f = f
            f.inApp = f.image == main
            return f
        }
        return i
    }

    /// The first lines of a record: what the handler writes before the crash's own lines.
    public static func header(version: String, build: String, pid: Int32, launched: Date) -> String {
        "luch-crash 1\nversion \(oneLine(version))\nbuild \(oneLine(build))\npid \(pid)\nlaunched \(Int(launched.timeIntervalSince1970))\n"
    }

    /// An uncaught exception's lines.
    public static func exceptionLines(name: String, reason: String, frames: [Frame]) -> String {
        var out = "exception \(oneLine(name))\nreason \(oneLine(String(reason.prefix(2000))))\n"
        for f in frames {
            out += "xframe\t0x\(String(f.address, radix: 16))\t0x\(String(f.offset ?? 0, radix: 16))\t"
                + "\(tabless(f.image))\t\(tabless(f.symbol ?? ""))\n"
        }
        return out
    }

    static func describe(_ signal: String, code: Int?, address: String) -> String {
        switch signal {
        case "SIGSEGV", "SIGBUS": return "bad memory access at \(address)"
        case "SIGTRAP": return "trap (a Swift runtime check failed)"
        case "SIGILL": return "illegal instruction"
        case "SIGFPE": return "arithmetic exception"
        case "SIGABRT": return "abort"
        default: return signal + (code.map { " code \($0)" } ?? "")
        }
    }

    static func hex(_ s: String) -> UInt64? {
        let t = s.hasPrefix("0x") ? String(s.dropFirst(2)) : s
        return UInt64(t, radix: 16)
    }

    private static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private static func tabless(_ s: String) -> String {
        oneLine(s).replacingOccurrences(of: "\t", with: " ")
    }
}
