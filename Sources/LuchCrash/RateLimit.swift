// How often automatic reports may go: one event for the same signature an hour, 30 events a day in all, whatever
// fails. Kept in a file (crashes/state.json) with the last macOS report already read, so a crash loop or a failure
// every frame stays one event across launches too.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct RateLimit: Equatable {
    public static let perSignature: TimeInterval = 3600
    public static let perDay = 30

    /// Signature hash -> when it last went.
    public var sent: [String: Double] = [:]
    /// When each event of the last day went.
    public var times: [Double] = []
    /// The newest macOS report already looked at (its file's modification time); nil before the first launch.
    public var ipsChecked: Double?

    public init() {}

    /// Whether an event of `signature` may go now; if so it is counted as gone.
    public mutating func allow(_ signature: String, now: Date) -> Bool {
        let t = now.timeIntervalSince1970
        times = times.filter { t - $0 < 86_400 && $0 <= t + 60 }
        sent = sent.filter { t - $0.value < RateLimit.perSignature && $0.value <= t + 60 }
        let key = RateLimit.hash(signature)
        guard sent[key] == nil, times.count < RateLimit.perDay else { return false }
        sent[key] = t
        times.append(t)
        return true
    }

    /// FNV-1a, 64 bits: the file keeps no message.
    public static func hash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 {
            h ^= UInt64(b)
            h = h &* 0x100_0000_01b3
        }
        return String(format: "%016llx", h)
    }

    public static func load(_ url: URL) -> RateLimit? {
        guard let d = try? Data(contentsOf: url),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
        var r = RateLimit()
        r.sent = (o["sent"] as? [String: NSNumber] ?? [:]).mapValues(\.doubleValue)
        r.times = (o["times"] as? [NSNumber] ?? []).map(\.doubleValue)
        r.ipsChecked = (o["ips_checked"] as? NSNumber)?.doubleValue
        return r
    }

    public func save(_ url: URL) {
        var o: [String: Any] = ["sent": sent, "times": times]
        if let ipsChecked { o["ips_checked"] = ipsChecked }
        try? Sentry.json(o).write(to: url, options: .atomic)
    }
}
