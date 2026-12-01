// What makes this device a v1 receiver (PROTOCOL.md 3a): its own certificate for the TLS port, the senders paired with
// it (Gate), and someone to ask: the code to type on the sender, or Allow and Deny for a sender that cannot pair. The
// app supplies the asking (a panel on the Mac); the receiver decides when to ask.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum PromptAnswer: Sendable, Equatable {
    case allow
    case deny
    /// Closed without an answer: not a refusal.
    case dismissed
}

public enum PromptQuestion: Sendable, Equatable {
    /// The code the person types on the sender `sender`, with Deny.
    case code(sender: String, code: String)
    /// Allow or Deny: `what` says what the sender wants ("wants to show its screen here without encryption").
    case allow(sender: String, what: String)
}

public protocol ReceiverPrompt: AnyObject, Sendable {
    /// Puts the question up; `answer` is called once at most, on any thread. Returns what takes the question down
    /// again (called on any thread, also after an answer), or nil when nobody is here to ask.
    func ask(_ question: PromptQuestion, answer: @escaping @Sendable (PromptAnswer) -> Void) -> (@Sendable () -> Void)?
}

public struct ReceiverTrust: @unchecked Sendable {
    public let certificate: OwnCertificate
    public let gate: Gate
    public let prompt: ReceiverPrompt
    /// Lets senders without encryption in without asking (tests; never the app).
    public var allowPlain = false
    /// The TLS port tried first (any free one when taken; 0 for any).
    public var tlsPort = Proto.tlsPort

    public init(certificate: OwnCertificate, gate: Gate, prompt: ReceiverPrompt) {
        self.certificate = certificate
        self.gate = gate
        self.prompt = prompt
    }

    /// The receiver's certificate (receiver-cert.pem, receiver-key.pem) and its paired senders (receiver-paired.json)
    /// in `dir`, made there the first time. Not the sender's files: this device may be both, and each side keeps its
    /// own key and its own pins.
    public static func load(dir: URL, prompt: ReceiverPrompt) throws -> ReceiverTrust {
        let certificate = try OwnCertificate.load(
            dir: dir, cert: "receiver-cert.pem", key: "receiver-key.pem", commonName: "Luch receiver")
        return ReceiverTrust(
            certificate: certificate, gate: Gate(file: dir.appendingPathComponent("receiver-paired.json")),
            prompt: prompt)
    }
}
