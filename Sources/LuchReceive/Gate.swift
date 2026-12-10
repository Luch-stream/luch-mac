// Who may use this receiver (PROTOCOL.md 3a), decided as the TV's Gate and luch-recv's gate.rs decide it: the paired
// senders, known by their certificate, and what an unknown one gets instead: a question on this device, or nothing
// while it is banned or questions are coming too often. A sender chooses its own id and key, so refusals count against
// its key and its address both. Plain logic with the time passed in (milliseconds): the tests go through hours at once.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public final class Gate: @unchecked Sendable {
    public static let maxPaired = 20
    /// Refusals (Deny, a wrong code) after which a sender is not asked about again for `banMs`.
    public static let strikes = 3
    public static let banMs: UInt64 = 60 * 60_000
    /// At most `prompts` questions in `promptWindowMs`, whoever asks: a flood of new keys and addresses stays quiet.
    public static let prompts = 5
    public static let promptWindowMs: UInt64 = 10 * 60_000
    /// What a sender is told to wait while another question is up.
    public static let busyRetryMs: UInt64 = 30_000

    public enum Verdict: Equatable, Sendable {
        /// Paired: in without a question.
        case paired
        /// Unknown: ask the person; `promptEnded` must follow.
        case prompt
        /// Refused too often lately: not asked about.
        case banned
        /// Another question is up, or too many came lately.
        case busy
    }

    public struct Sender: Equatable, Sendable {
        public let fp: String
        public let id: String
        public let name: String
        public let paired: UInt64
        public var used: UInt64
    }

    private struct Strikes {
        var count = 0
        var since: UInt64 = 0
        var bannedUntil: UInt64 = 0
    }

    /// The pins on disk; nil keeps them in memory only (tests).
    private let file: URL?
    private let lock = NSLock()
    private var pinned: [String: Sender] = [:]
    private var struck: [String: Strikes] = [:]
    private var asked: [UInt64] = []
    private var prompting = false

    public init(file: URL?) {
        self.file = file
        guard let file, let data = try? Data(contentsOf: file),
            let v = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let list = v["paired"] as? [[String: Any]]
        else { return }
        for p in list {
            // A damaged list pairs everyone again rather than trusting part of it.
            guard let fp = p["fp"] as? String, fp.count == 64 else {
                pinned = [:]
                break
            }
            pinned[fp] = Sender(
                fp: fp, id: p["id"] as? String ?? "", name: p["name"] as? String ?? "",
                paired: (p["paired"] as? NSNumber)?.uint64Value ?? 0,
                used: (p["used"] as? NSNumber)?.uint64Value ?? 0)
        }
    }

    /// Milliseconds since the Unix epoch.
    public static func now() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    private func keys(_ fp: String?, _ address: String) -> [String] {
        // An IPv6 peer by its /64: it changes addresses within it (HostAddress.peerKey).
        (fp.map { ["key:\($0)"] } ?? []) + ["ip:\(HostAddress(address)?.peerKey ?? address)"]
    }

    /// What to do with a sender whose certificate has fingerprint `fp` (hex; nil: an older sender without TLS).
    /// `repair`: the sender has no pin for this receiver ("pair" in its hello) and pairs even if it is known here.
    public func check(fp: String?, address: String, now: UInt64, repair: Bool = false) -> Verdict {
        lock.lock()
        defer { lock.unlock() }
        if let fp, !repair, var s = pinned[fp] {
            s.used = now
            pinned[fp] = s
            save()
            return .paired
        }
        if banLeft(fp, address, now) > 0 { return .banned }
        if prompting { return .busy }
        asked.removeAll { now &- $0 >= Self.promptWindowMs }
        if asked.count >= Self.prompts { return .busy }
        prompting = true
        asked.append(now)
        return .prompt
    }

    /// The question that `check` allowed is gone (answered, closed or timed out).
    public func promptEnded() {
        lock.lock()
        prompting = false
        lock.unlock()
    }

    /// How long a refused sender should wait before asking again, in ms (0: it may ask now).
    public func retryMs(fp: String?, address: String, now: UInt64) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let ban = banLeft(fp, address, now)
        if ban > 0 { return ban }
        if prompting { return Self.busyRetryMs }
        if asked.count >= Self.prompts, let first = asked.first {
            return (first + Self.promptWindowMs) > now ? first + Self.promptWindowMs - now : 0
        }
        return 0
    }

    /// The person said no, or the code was wrong: counts against the key and the address.
    public func strike(fp: String?, address: String, now: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        for k in keys(fp, address) {
            var s = struck[k] ?? Strikes()
            if s.count == 0 || now &- s.since >= Self.banMs {
                s.count = 0
                s.since = now
            }
            s.count += 1
            if s.count >= Self.strikes {
                s.bannedUntil = now + Self.banMs
                s.count = 0
                s.since = now
            }
            struck[k] = s
        }
    }

    /// Remembers a sender after its code was right: one key per sender id, the least recently used dropped past 20.
    public func pair(fp: String, id: String, name: String, now: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if !id.isEmpty { pinned = pinned.filter { $0.value.id != id } }
        pinned[fp] = Sender(fp: fp, id: id, name: name, paired: now, used: now)
        while pinned.count > Self.maxPaired, let oldest = pinned.values.min(by: { $0.used < $1.used }) {
            pinned[oldest.fp] = nil
        }
        save()
    }

    public func isPaired(_ fp: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pinned[fp] != nil
    }

    /// The paired senders, the most recently used first.
    public var paired: [Sender] {
        lock.lock()
        defer { lock.unlock() }
        return pinned.values.sorted { $0.used > $1.used }
    }

    /// Forgets one sender by its fingerprint, id or name; all with nil. How many went.
    @discardableResult
    public func forget(_ who: String?) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let before = pinned.count
        if let who {
            pinned = pinned.filter { $0.key != who && $0.value.id != who && $0.value.name != who }
        } else {
            pinned = [:]
        }
        save()
        return before - pinned.count
    }

    private func banLeft(_ fp: String?, _ address: String, _ now: UInt64) -> UInt64 {
        keys(fp, address).compactMap { struck[$0] }.map { $0.bannedUntil > now ? $0.bannedUntil - now : 0 }
            .max() ?? 0
    }

    /// Called with the lock held.
    private func save() {
        guard let file else { return }
        let list = pinned.values.sorted { $0.used > $1.used }.map {
            ["fp": $0.fp, "id": $0.id, "name": $0.name, "paired": $0.paired, "used": $0.used] as [String: Any]
        }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(
                withJSONObject: ["paired": list], options: [.prettyPrinted, .sortedKeys])
            try data.write(to: file, options: .atomic)
        } catch {
            logFailure("viewer", "cannot keep the pairing: \(error.localizedDescription)")
        }
    }
}
