// This Mac asking another device for its screen (PROTOCOL.md 4n), as luch-android's ScreenAsk does: TLS to the sender's
// ask port with the certificate of this Mac's receiver, the sender's checked against the pin of its pairing, then
// `screen_request` and the sender's answers. On a yes the sender starts its usual mirror, which comes to the receiver
// as any other; `came` says when it did.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import Security

/// One request. `@unchecked Sendable`: the link and `cancelled` are touched under `lock`, the rest does not change.
public final class ScreenAsker: @unchecked Sendable {
    /// The question waits 60 s on the sender; a little more here before giving up on it.
    public static let answerSeconds: TimeInterval = 70
    /// After a yes, the sender's mirror should come within this.
    public static let startSeconds: TimeInterval = 20

    public enum State: Equatable, Sendable {
        case connecting
        /// The sender's person is being asked.
        case asking
        /// Yes: the sender starts its mirror.
        case starting
        /// Its mirror came.
        case showing
        /// It said yes, and no mirror came.
        case notStarted
        case no(reason: String, retryS: Int?, detail: String)
        /// No answer: the connection failed or broke.
        case failed(String)

        /// Nothing more comes after it.
        public var last: Bool {
            switch self {
            case .connecting, .asking, .starting: return false
            case .showing, .notStarted, .no, .failed: return true
            }
        }
    }

    /// The senders that take requests for their screen, by name, each id once, without this Mac's own sender (`me`).
    public static func listed(_ found: [Receiver], me: String) -> [Receiver] {
        var seen: Set<String> = [me]
        return found.filter { $0.askPort != 0 && seen.insert($0.id).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private let sender: Receiver
    private let pin: Fingerprint
    private let identity: SecIdentity
    let request: [String: Any]
    private let lock = NSLock()
    private var link: TLSLink?
    private var cancelled = false

    /// `pin`: the certificate `sender` paired with this Mac's receiver under its id (Gate keeps one an id);
    /// `identity`, `id`, `name`: the receiver's own.
    public init(_ sender: Receiver, pin: Fingerprint, identity: SecIdentity, id: String, name: String) {
        self.sender = sender
        self.pin = pin
        self.identity = identity
        let clean = AskPort.cleanName(name)
        request = ["t": "screen_request", "id": id, "name": clean.isEmpty ? "Mac" : clean, "app": Proto.app]
    }

    /// Withdraws the request: the sender takes its question away. No state is said after it.
    public func cancel() {
        lock.lock()
        cancelled = true
        let link = self.link
        lock.unlock()
        link?.close()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// The whole request; returns once it is over, so not for the main thread. `came`: the sender's mirror is here.
    public func run(answerFor: TimeInterval = answerSeconds, startFor: TimeInterval = startSeconds,
                    came: () -> Bool, say: @escaping (State) -> Void) {
        let tell = { (s: State) in if !self.isCancelled { say(s) } }
        tell(.connecting)
        let answer = ask(answerFor, tell)
        tell(answer)
        guard answer == .starting else { return }
        let until = Date() + startFor
        while !isCancelled {
            if came() { return tell(.showing) }
            if Date() >= until { return tell(.notStarted) }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// Until the sender's answer: `.starting`, `.no` or `.failed`.
    private func ask(_ answerFor: TimeInterval, _ tell: (State) -> Void) -> State {
        let link: TLSLink
        do {
            // Another certificate than the pinned one ends the handshake: nothing was said to it.
            link = try TLSLink.race(sender.tries, port: sender.askPort, identity: identity, pinned: pin, timeout: 4).link
        } catch TLSError.pinMismatch {
            return .no(reason: "not_paired", retryS: nil, detail: "")
        } catch {
            return .failed(error.localizedDescription)
        }
        defer { link.close() }
        lock.lock()
        self.link = link
        let gone = cancelled
        lock.unlock()
        guard !gone, var line = try? JSONSerialization.data(withJSONObject: request) else { return .failed("cancelled") }
        line.append(0x0A)
        guard link.write(line) else { return .failed("not sent") }
        let giveUp = DispatchWorkItem { link.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + answerFor, execute: giveUp)
        defer { giveUp.cancel() }
        var got = Data()
        while got.count < AskPort.maxLine, let more = try? link.read(), !more.isEmpty {
            got.append(more)
            while let end = got.firstIndex(of: 0x0A) {
                let state = Self.read(got[got.startIndex..<end])
                got = Data(got[got.index(after: end)...])
                guard let state else { continue }
                if state != .asking { return state }
                tell(state)
            }
        }
        return .failed("closed without an answer")
    }

    /// A sender's line as a state: a `screen_answer`; an `error` (it takes no requests) as `unavailable`; else nil.
    static func read(_ line: Data) -> State? {
        guard let m = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        let detail = AskPort.cleanName(m["detail"] as? String ?? "")
        switch (m["t"] as? String, m["answer"] as? String) {
        case ("error", _): return .no(reason: "unavailable", retryS: nil, detail: detail)
        case ("screen_answer", "asking"): return .asking
        case ("screen_answer", "yes"): return .starting
        case ("screen_answer", _):
            return .no(reason: m["reason"] as? String ?? "unavailable",
                       retryS: (m["retry_s"] as? NSNumber).map { max(0, $0.intValue) }, detail: detail)
        default: return nil
        }
    }
}
