// Every paired device sees and controls the show (PROTOCOL.md 4o). The short query asks a paired TV over TLS with its
// pin, so that its welcome carries the whole show (the plain port's says only busy or none); an unpaired one is asked
// on the plain port as before. A button of the TV's menu is sent on a connection of its own: hello with want
// ["control"] (let in quietly: no toast, no bench), the media_cmd, a short wait for a refusal, bye.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

extension Connector {
    /// The welcome of the short query of `r` (PROTOCOL.md 4e), in `timeout` all told: the probe hello over TLS with
    /// the pin when this Mac is paired with it and it offers TLS, else on the plain port. Nil when it did not answer.
    public func queryWelcome(_ r: Receiver, timeout: TimeInterval) async -> [String: Any]? {
        let me = senderIdentity()
        guard r.tlsPort > 0, let pinned = Pins.fingerprint(r.id, dir: dir), let cert = try? certificate() else {
            // Blocking sockets: on a thread of their own, never the Swift concurrency pool.
            return await withCheckedContinuation { done in
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let ip = parseIPv4(r.address) else { return done.resume(returning: nil) }
                    let ifindex = r.interfaceIndex != 0 ? r.interfaceIndex : interfaceFor(ip)?.index ?? 0
                    let w = probe(ip, r.port, ifindex: ifindex, me: ProbeIdentity(id: me.id, name: me.name),
                                  connectTimeout: timeout, welcomeTimeout: timeout, within: timeout)
                    done.resume(returning: w?["t"] as? String == "welcome" ? w : nil)
                }
            }
        }
        let start = Date()
        guard let (ctl, _) = try? await AsyncControlChannel.openTLS(ip: r.address, port: r.tlsPort,
                                                                    interfaceIndex: r.interfaceIndex, me: cert,
                                                                    pinned: pinned, timeout: timeout) else { return nil }
        let left = timeout - Date().timeIntervalSince(start)
        var welcome: Message?
        if left > 0 {
            // A probe hello: the TV shows nothing, keeps nothing and runs no bench.
            await ctl.send(.hello(HelloPayload(app: Proto.app, id: me.id, name: me.name, probe: true, v: 1, want: [])))
            welcome = await ctl.waitFor("welcome", timeout: left)
        }
        await ctl.bye()
        await ctl.closeChannel("query done")
        return welcome.map { $0.dictionary.jsonObject }
    }

    /// The same, blocking: for a caller on a dispatch thread of its own (the menu's questions).
    public func queryWelcomeSync(_ r: Receiver, timeout: TimeInterval) -> [String: Any]? {
        let done = DispatchSemaphore(value: 0)
        let got = Box<[String: Any]?>(nil)
        Task {
            got.value = await queryWelcome(r, timeout: timeout)
            done.signal()
        }
        done.wait()
        return got.value
    }
}

public enum ShowControl {
    /// How long a refusal is waited for after the command (the TV says nothing when it did it).
    public static let answerWait: TimeInterval = 1.5

    /// What came of a command: why it was refused (nil: done), and the show_state the TV pushed after it, if any.
    public struct Outcome: Sendable {
        public var refused: String?
        public var show: Message?
    }

    /// Sends `cmd` to `r` on a connection of its own (TLS with the pin when paired): hello want ["control"], the
    /// command, `wait` for a refusal (and the show_state that says it was done), bye.
    public static func send(_ cmd: MediaCmdPayload, to r: Receiver, connector: Connector = .shared,
                            wait: TimeInterval = answerWait) async -> Outcome {
        // Over TLS without a pin the TV would ask for pairing: never for a button.
        if r.tlsPort > 0, !connector.isPaired(r.id) { return Outcome(refused: "\(r.name) is not paired with this Mac") }
        let me = senderIdentity()
        let c: Connection
        do {
            c = try await connector.open(r, hello: HelloPayload(app: Proto.app, id: me.id, name: me.name,
                                                                v: Int(Proto.version), want: ["control"]),
                                         mayPair: false)
        } catch ConnectError.pairingNeeded {
            return Outcome(refused: "\(r.name) asks for pairing again: pair with it first")
        } catch {
            return Outcome(refused: error.localizedDescription)
        }
        let ctl = c.channel
        await ctl.send(.mediaCmd(cmd))
        var out = Outcome()
        let until = Date().addingTimeInterval(wait)
        // The welcome's show_state may come before the command's: the last one heard in the wait is kept.
        while out.refused == nil, until.timeIntervalSinceNow > 0,
              let m = await ctl.waitFor(["error", "show_state"], timeout: until.timeIntervalSinceNow) {
            if case let .error(e) = m, e.for == nil || e.for == "media_cmd" { out.refused = refusal(e.code, tv: r.name) }
            if case .showState = m { out.show = m }
        }
        await ctl.bye()
        return out
    }

    /// A refusal of media_cmd in plain words.
    public static func refusal(_ code: String?, tv: String) -> String {
        switch code {
        case "not_allowed": return "Only a paired device controls another's show on \(tv)"
        case "nothing_shown": return "Nothing is shown on \(tv) now"
        case "cannot": return "\(tv) cannot do that with this show now"
        default: return "\(tv) refused: \(code ?? "error")"
        }
    }
}
