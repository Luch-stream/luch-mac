// The link of every AirPlay 2 session, as luchd's session.rs `link`: `GET /info` for the device's status flags, then
// a pairing (pair-verify with a kept pairing; the code it shows when its flags say PIN, or "pair once" on another
// maker's TV; its password; else transient pair-setup, then its code if refused), the
// RTSP connection sealed from then on. A device asking for a code or a password is told to the person, and the
// pairing made then is kept (AirPlayPairings). Also the events connection on which the device sends its own requests
// (a keyframe wanted, the play queue's states), sealed with the "Events" keys and answered 200 at once.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

/// The device to play to and what its announcement said.
public struct AirPlayTarget: Sendable {
    public var name: String
    public var host: String
    public var port: UInt16
    /// The interface it was found on: every socket of the session goes out there (never through a VPN).
    public var interface: UInt32
    public var flags: UInt64
    /// Its feature bits as announced: what it plays and how it pairs.
    public var features: UInt64
    /// TXT `acl` 1: the Home app lets only the people of its home use it.
    public var homeOnly: Bool
    /// Who we are to it: a MAC-like id and a name.
    public var ourID: String
    public var ourName: String
    /// It showed a code before (AirPlayGate): asked for one straight away, whatever its flags say.
    var pinFirst = false

    public init(name: String, host: String, port: UInt16, interface: UInt32 = 0, flags: UInt64 = 0,
                features: UInt64 = 0, homeOnly: Bool = false, ourID: String, ourName: String) {
        self.name = name
        self.host = host
        self.port = port
        self.interface = interface
        self.flags = flags
        self.features = features
        self.homeOnly = homeOnly
        self.ourID = ourID
        self.ourName = ourName
    }

    /// The target of a device found, as this Mac (its sender id and name) reaches it.
    public init(_ d: Device, info: AirPlayInfo, senderID: String, ourName: String) {
        self.init(name: d.name, host: d.address, port: d.port, interface: d.interface, flags: info.flags,
                  features: info.features, homeOnly: info.homeOnly, ourID: AirPlayDNS.macLike(senderID), ourName: ourName)
    }
}

/// The step of HomeKit's pair-setup or pair-verify a pairing failed at, as every sender names it in its words and its
/// log (luch-parity pair_codes.json, its `pair_step` rows): the device's answer that said no, or never came.
public enum AirPlayStep: String, CaseIterable, Sendable {
    /// `/pair-pin-start`: the request to show a code.
    case pinStart = "pin-start"
    /// Pair-setup M1/M2: the start (the TV's salt and key, or its backoff, busy, unavailable).
    case m2 = "M2"
    /// M3/M4: the code (wrong, or the TV's proof of it).
    case m4 = "M4"
    /// M5/M6: the identities (the TV's sealed one).
    case m6 = "M6"
    /// Pair-verify V1/V2: the TV proves it is the one paired with.
    case v2 = "V2"
    /// V3/V4: the TV takes our proof.
    case v4 = "V4"

    /// The step a failure's words name ("(M6)", "(pin-start)"), as front-ends read it: the last one named (the words
    /// put it after themselves; a TV's own name comes first).
    public static func named(in words: String) -> AirPlayStep? {
        allCases.compactMap { s in words.range(of: "(\(s.rawValue))", options: .backwards).map { ($0.lowerBound, s) } }
            .max { $0.0 < $1.0 }?.1
    }
}

/// The pairing's log lines: to the log, and the last ones kept for the tests and luch-parity's driver to read.
public enum AirPlayPairLog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lines: [String] = []

    static func say(_ name: String, _ what: String) {
        let line = "airplay: \(name): pairing: \(what)"
        log(line)
        lock.withLock {
            lines.append(line)
            if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        }
    }

    /// The last 200 pairing lines.
    public static var last: [String] { lock.withLock { lines } }
}

/// Why a session could not start, as a person should hear it.
public enum AirPlayFail: Error, LocalizedError {
    /// The device shows a code now; `finish` the pending pairing with it.
    case code(AirPlayPendingCode)
    /// It wants its AirPlay password.
    case password
    /// A kept pairing it no longer takes.
    case unpaired(String)
    /// It is busy playing for another device (RTSP 453), at the pairing step named when it said so there. HomeKit's
    /// error 7 (busy pairing with another device) is `.other` in its own words.
    case busy(AirPlayStep?)
    case refused(String)
    case other(String)
    /// It refuses new tries for this many seconds after wrong codes (HomeKit's backoff): nothing is sent meanwhile.
    /// The step that said so, when one did (none for a lockout kept from before).
    case locked(Double, AirPlayStep?)
    /// Its code is on its screen, waiting to be typed in the window open for it: no new try meanwhile.
    case codeWaits

    public var errorDescription: String? {
        switch self {
        case .code: return "it shows a code on its screen to type here"
        case .password: return "it asks for its AirPlay password"
        case .unpaired(let why): return "it no longer knows this Mac: \(why); pair again"
        case .busy(nil): return "it is busy playing for another device"
        case .busy(let step?): return "it is busy playing for another device (\(step.rawValue))"
        case .refused(let why): return "it refused this Mac: \(why)"
        case .other(let why): return why
        case .locked(let secs, let step):
            return "it refuses new tries for a while after wrong codes\(step.map { " (\($0.rawValue))" } ?? ""): "
                + "try again in \(AirPlayGate.wait(secs))"
        case .codeWaits: return "it shows its code now: type the code it shows in the window open for it"
        }
    }

    /// A code typed while the TV refuses tries for `secs` (HomeKit's backoff): kept, to be typed again then.
    public static func codeLater(_ name: String, _ secs: Double) -> String {
        "\(name) refuses tries for \(AirPlayGate.wait(secs)): then type the code on its screen again"
    }

    static func from(_ e: Error) -> AirPlayFail {
        (e as? AirPlayFail) ?? .other((e as? TVError)?.message ?? e.localizedDescription)
    }

    /// The same failure with the pairing step it happened at in its words ("... (M6)"); one that names a step
    /// already, and the questions (a code, a password), stay as they are.
    func at(_ step: AirPlayStep) -> AirPlayFail {
        func named(_ w: String) -> String { AirPlayStep.named(in: w) == nil ? "\(w) (\(step.rawValue))" : w }
        switch self {
        case .other(let w): return .other(named(w))
        case .refused(let w): return .refused(named(w))
        case .unpaired(let w): return .unpaired(named(w))
        case .locked(let d, nil): return .locked(d, step)
        case .busy(nil): return .busy(step)
        default: return self
        }
    }

    /// Any error at `step`, logged for `name` with it.
    static func at(_ step: AirPlayStep, _ e: Error, name: String, prefix: String = "") -> AirPlayFail {
        let f = from(e).at(step)
        AirPlayPairLog.say(name, prefix + (f.errorDescription ?? ""))
        return f
    }
}

/// Status flags (`/info` statusFlags, TXT `flags`), as OwnTone's `airplay_status_flags` lists them.
enum AirPlayFlags {
    static let pin: UInt64 = 1 << 3
    static let password: UInt64 = 1 << 7
    static let oneTimePairing: UInt64 = 1 << 9
    static let busy: UInt64 = 1 << 17
}

/// What a refusal means on a device that pairs the HomeKit way.
let refusedWords = "on a Mac, set System Settings > General > AirDrop & Handoff > AirPlay Receiver > \"Allow AirPlay "
    + "for\" to \"Anyone on the Same Network\" or \"Everyone\"; on a TV or speaker, allow AirPlay from everyone in its "
    + "AirPlay settings (or in the Home app)"

/// A device whose Home allows only the people of the home (TXT `acl` 1): it answers 403 to everyone else.
let homeOnlyWords = "it lets only the people of its Apple Home use it: allow everyone on the same network (in the Home "
    + "app, its \"Allow Speaker & TV Access\" set to \"Everyone\" or \"Anyone on the Same Network\"; on a TV, its "
    + "AirPlay settings)"

func codeFail(_ code: Int, _ what: String, homeOnly: Bool = false) -> AirPlayFail {
    switch code {
    case 453: return .busy(nil)
    case 401: return .password
    case 403: return .refused(homeOnly ? homeOnlyWords : refusedWords)
    default: return .other("it answered \(what) with \(code)")
    }
}

/// An AirPlay 2 connection ready for a session: paired, sealed from now on, with what the device said of itself.
public final class AirPlayLink: @unchecked Sendable {
    let rtsp: AirPlayRTSP.Client
    /// The shared secret of the pairing: the keys of everything after it come from it.
    let secret: [UInt8]
    /// The device's `/info`, asked before pairing (empty when it had none).
    let info: [String: Any]
    /// "paired", "transient", "plain" (unpaired, the old way's AirPlay 1), or the old way's "fairplay" (with its raw
    /// pairing, "fairplay+pairing").
    public let how: String
    let target: AirPlayTarget
    /// The old way's keys: the RTSP is not sealed then, and the media are keyed by these.
    let fair: Fair?
    /// When it was made: a link left idle too long is made again (a device may close it).
    let madeAt = now()

    init(rtsp: AirPlayRTSP.Client, secret: [UInt8], info: [String: Any], how: String, target: AirPlayTarget,
         fair: Fair? = nil) {
        self.rtsp = rtsp
        self.secret = secret
        self.info = info
        self.how = how
        self.target = target
        self.fair = fair
    }

    /// What FairPlay's setup gave a session of the old way: `ekey` and `eiv` for the session's `SETUP`, and the key
    /// the device decrypts with (ours, or hashed with the raw pairing's secret).
    struct Fair {
        let ekey: [UInt8]
        let eiv: [UInt8]
        let key: [UInt8]

        /// The session root's keys of the old way.
        var root: [String: Any] { ["ekey": Data(ekey), "eiv": Data(eiv), "et": 32] }
    }

    /// The device's feature bits: its `/info`, else what it announced.
    var features: UInt64 { PL.u64(info["features"]) ?? target.features }

    static let hkp = "X-Apple-HKP"

    static func connect(_ t: AirPlayTarget) throws -> AirPlayRTSP.Client {
        do {
            return try AirPlayRTSP.Client(try TCPConn.connect(SockAddr(host: t.host, port: t.port), timeout: 5,
                                                              interface: t.interface))
        } catch {
            throw AirPlayFail.other("it does not answer (switched off, or on another network): "
                                    + ((error as? TVError)?.message ?? error.localizedDescription))
        }
    }

    static func postTLV(_ c: AirPlayRTSP.Client, _ path: String, _ body: [UInt8], hkp: String,
                        homeOnly: Bool = false) throws -> [UInt8] {
        let r = try c.request("POST", path, headers: [(Self.hkp, hkp)], type: "application/octet-stream", body: body)
        switch r.code {
        case 200: return r.body
        case 470: throw AirPlayFail.refused("it asks for a code first")
        default: throw codeFail(r.code, path, homeOnly: homeOnly)
        }
    }

    /// Connects and pairs as the device asks: a kept pairing (pair-verify); its code when its flags say PIN, or "pair
    /// once" on another maker's TV (`AirPlayFail.code`); its password (`.password`); else transient, then its code.
    public static func open(_ t: AirPlayTarget, pairing: HAPPairing?) throws -> AirPlayLink {
        let c = try connect(t)
        do {
            let r = try c.request("GET", "/info")
            let info = r.plist ?? [:]
            // The code flag from the caller too: a TV that showed a code before is asked for one again (AirPlayGate).
            let flags = (PL.u64(info["statusFlags"]) ?? t.flags) | (t.pinFirst ? AirPlayFlags.pin : 0)
            if flags & AirPlayFlags.busy != 0 { throw AirPlayFail.busy(nil) }
            let secret: [UInt8]
            let how: String
            if let p = pairing {
                secret = try verify(c, p.pairing, name: t.name)
                how = "paired"
            } else if t.homeOnly {
                throw AirPlayFail.refused(homeOnlyWords)
            } else if flags & AirPlayFlags.password != 0 {
                throw AirPlayFail.password
            } else if flags & AirPlayFlags.pin != 0 {
                c.close()
                throw AirPlayFail.code(try AirPlayPendingCode.start(t))
            } else if flags & AirPlayFlags.oneTimePairing != 0,
                      AirPlayDNS.thirdParty(PL.u64(info["features"]) ?? t.features) {
                // "Pair once" on another maker's TV (an LG): pairing is needed, as OwnTone and pyatv read the flag, so
                // its code straight away. A transient try first is checked against the code by such a TV and counted
                // as a wrong one: HomeKit's backoff then refused the code it showed next (LG field report, luchd
                // 0.7.3). An Apple device saying it (a Mac's 0x204) takes transient when it allows anyone: below.
                c.close()
                // A 403 to the request for a code: everyone not allowed. Anything else keeps its own words.
                throw AirPlayFail.code(try AirPlayPendingCode.start(t))
            } else {
                do {
                    secret = try transient(c, t)
                    how = "transient"
                } catch AirPlayFail.refused(_) where flags & AirPlayFlags.oneTimePairing != 0 {
                    // An Apple device that wants to be paired once (an Apple TV, a Mac for its own user) may show a code.
                    c.close()
                    do {
                        throw AirPlayFail.code(try AirPlayPendingCode.start(t))
                    } catch AirPlayFail.refused(_) {
                        throw AirPlayFail.refused(refusedWords).at(.pinStart)
                    } catch AirPlayFail.other(_) {
                        throw AirPlayFail.refused(refusedWords).at(.pinStart)
                    }
                }
            }
            c.seal(secret)
            return AirPlayLink(rtsp: c, secret: secret, info: info, how: how, target: t)
        } catch {
            c.close()
            throw AirPlayFail.from(error)
        }
    }

    static let plainHow = "plain"

    /// A plain connection to an old way's `_airplay._tcp` port (AirPlay 1's web server: `/play`, `/rate`, `/scrub`,
    /// `/stop`), unpaired: XGIMI's takes its videos there (luch-win's `session::web_link`).
    static func plain(_ t: AirPlayTarget) throws -> AirPlayLink {
        AirPlayLink(rtsp: try connect(t), secret: [], info: [:], how: plainHow, target: t)
    }

    static let fairPlayHow = "fairplay"

    /// The link of the old way (luch-win's `session::legacy_link`): `/info`, the raw pairing where the device has it
    /// (feature 27, AirPlayRawPairing), FairPlay's setup (`/fp-setup` m1-m4) and our key wrapped for it. The
    /// connection stays plain. `t.port` is the device's RTSP: its `_raop._tcp` port (a projector's `_airplay._tcp`
    /// one is AirPlay 1's web server; an Apple TV 3 has one port for both).
    static func fairPlay(_ t: AirPlayTarget) throws -> AirPlayLink {
        let c = try connect(t)
        do {
            let r = try c.request("GET", "/info")
            let info = r.plist
            if info == nil && r.header("CSeq") == nil {
                // XGIMI's port 7000 (its `_airplay._tcp` one) is AirPlay 1's web server: a bare 200 to everything.
                throw AirPlayFail.other("its port \(t.port) answers as AirPlay 1's web server, not as AirPlay's RTSP; its "
                                        + "_raop._tcp announcement (with the right port) has not been heard yet: try "
                                        + "again in a moment")
            }
            let flags = PL.u64(info?["statusFlags"]) ?? t.flags
            if flags & AirPlayFlags.busy != 0 { throw AirPlayFail.busy(nil) }
            if flags & (AirPlayFlags.password | AirPlayFlags.pin) != 0 {
                throw AirPlayFail.refused("it asks for a code or a password, which Luch does not send the old "
                                          + "(FairPlay) way yet: turn it off in its AirPlay settings")
            }
            let features = (PL.u64(info?["features"]) ?? 0) | t.features
            var how = fairPlayHow
            var secret: [UInt8] = []
            if AirPlayDNS.has(features, AirPlayDNS.legacyPairing), let s = try rawPair(c) {
                secret = s
                how += "+pairing"
            }
            let sap = FairPlay.Sap()
            let et = [("X-Apple-ET", "32")]
            let octets = "application/octet-stream"
            func fp<T>(_ f: () throws -> T) throws -> T {
                do { return try f() } catch { throw AirPlayFail.other("FairPlay: \(AirPlayFail.from(error).localizedDescription)") }
            }
            var r2 = try c.request("POST", "/fp-setup", headers: et, type: octets, body: sap.m1)
            guard r2.code == 200 else { throw codeFail(r2.code, "FairPlay's setup") }
            let m3 = try fp { try sap.m3(r2.body) }
            r2 = try c.request("POST", "/fp-setup", headers: et, type: octets, body: m3)
            guard r2.code == 200 else { throw codeFail(r2.code, "FairPlay's setup") }
            try fp { try sap.m4(r2.body) }
            let raw = HAP.random(16)
            let fair = Fair(ekey: try fp { try sap.wrap(raw) }, eiv: HAP.random(16),
                            key: FairPlay.streamKey(raw, secret: secret))
            return AirPlayLink(rtsp: c, secret: secret, info: info ?? [:], how: how, target: t, fair: fair)
        } catch {
            c.close()
            throw AirPlayFail.from(error)
        }
    }

    /// The raw pairing with a key of this session: the X25519 secret, or nil when the device takes no pair-setup
    /// (its key is then used as it is).
    ///
    /// Not an authentication: the device's Ed25519 key is taken as its pair-setup gives it, unpinned and unchecked
    /// (the old way has no code to prove it, as in luch-win's and UxPlay's), so someone in between on the network at
    /// that moment can pose as the TV and see the picture. It only keeps a listener who joins later out, as FairPlay
    /// alone would too. Nothing of this Mac's goes over it but the screen asked for.
    static func rawPair(_ c: AirPlayRTSP.Client) throws -> [UInt8]? {
        let seed = HAP.random(32)
        let octets = "application/octet-stream"
        var r = try c.request("POST", "/pair-setup", type: octets, body: AirPlayRawPairing.publicKey(seed: seed))
        guard r.code == 200, r.body.count == 32 else { return nil }
        let theirs = r.body
        // Apple's senders ask for the key's mixture with X-Apple-PD: 1 (doubletake), which the device then does.
        let h = [("X-Apple-PD", "1"), ("X-Apple-ProtocolVersion", "1")]
        let v = AirPlayRawPairing.Verify(seed: seed)
        r = try c.request("POST", "/pair-verify", headers: h, type: octets, body: v.m1)
        guard r.code == 200 else { throw codeFail(r.code, "the raw pair-verify") }
        let (m3, shared) = try v.m3(r.body, theirKey: theirs)
        r = try c.request("POST", "/pair-verify", headers: h, type: octets, body: m3)
        guard r.code == 200 else { throw codeFail(r.code, "the raw pair-verify") }
        return shared
    }

    /// Transient pair-setup: the session's secret. `X-Apple-HKP` 4 as Apple's senders use with Apple devices; a TV of
    /// another maker (feature 26 or 51) takes only 3 (tvpipe's spec, appendix A).
    static func transient(_ c: AirPlayRTSP.Client, _ t: AirPlayTarget) throws -> [UInt8] {
        let hkp = AirPlayDNS.thirdParty(t.features) ? "3" : "4"
        func classify(_ e: Error) -> Error {
            guard let e = e as? TVError else { return e }
            if e.message.contains("code or password is wrong") {
                return AirPlayFail.refused("it does not take the fixed code of a pairing for one session")
            }
            return AirPlayFail.other(e.message)
        }
        func step<T>(_ s: AirPlayStep, _ f: () throws -> T) throws -> T {
            do { return try f() } catch {
                throw AirPlayFail.at(s, classify(error), name: t.name, prefix: "for this session: ")
            }
        }
        let m2 = try step(.m2) { try postTLV(c, "/pair-setup", HAP.setupM1(transient: true), hkp: hkp, homeOnly: t.homeOnly) }
        let setup = try step(.m2) { () throws -> HAP.Setup in
            if let secs = AirPlayGate.lockout(in: m2) { throw AirPlayFail.locked(secs, nil) }
            return try HAP.Setup(m2: m2, code: HAP.transientCode)
        }
        return try step(.m4) {
            let m4 = try postTLV(c, "/pair-setup", setup.m3, hkp: hkp, homeOnly: t.homeOnly)
            if let secs = AirPlayGate.lockout(in: m4) { throw AirPlayFail.locked(secs, nil) }
            return try setup.m4(m4)
        }
    }

    /// Pair-verify with a kept pairing: V1 to V4, a failure with its step (strict: pyatv's `verify1` checks the TV's
    /// signature too).
    static func verify(_ c: AirPlayRTSP.Client, _ p: HAP.Pairing, name: String) throws -> [UInt8] {
        let v = HAP.Verify()
        func step<T>(_ s: AirPlayStep, _ f: () throws -> T) throws -> T {
            do { return try f() } catch let e as TVError {
                throw AirPlayFail.at(s, AirPlayFail.unpaired(e.message), name: name, prefix: "pair-verify: ")
            } catch {
                throw AirPlayFail.at(s, error, name: name, prefix: "pair-verify: ")
            }
        }
        let m2 = try step(.v2) { try postTLV(c, "/pair-verify", v.m1, hkp: "3") }
        let (m3, shared) = try step(.v2) { try v.m3(m2, pairing: p) }
        let m4 = try step(.v4) { try postTLV(c, "/pair-verify", m3, hkp: "3") }
        try step(.v4) { try HAP.Verify.m4(m4) }
        return shared
    }

    /// Pairs with a device's AirPlay password (no code shown): the pairing to keep.
    public static func pair(_ t: AirPlayTarget, password: String) throws -> HAPPairing {
        let c = try connect(t)
        defer { c.close() }
        log("airplay: \(t.name): pairing with its password (pair-setup M1)")
        let m2: [UInt8]
        do {
            m2 = try postTLV(c, "/pair-setup", HAP.setupM1(transient: false), hkp: "3")
        } catch {
            throw AirPlayFail.at(.m2, error, name: t.name)
        }
        return HAPPairing(try finishSetup(c, m2: m2, code: Array(password.utf8), name: t.name))
    }

    /// M3-M6 with the code typed; each step logged (never the code: only how many characters it has), each failure
    /// with its step. A signature in M6 that does not match the TV's key is a warning, the pairing kept
    /// (HAP.Setup.checkedM6).
    static func finishSetup(_ c: AirPlayRTSP.Client, m2: [UInt8], code: [UInt8], name: String) throws -> HAP.Pairing {
        let say = { (what: String) in AirPlayPairLog.say(name, what) }
        func step<T>(_ s: AirPlayStep, _ f: () throws -> T) throws -> T {
            do { return try f() } catch { throw AirPlayFail.at(s, error, name: name) }
        }
        func refused(_ body: [UInt8]) throws {
            if let secs = AirPlayGate.lockout(in: body) { throw AirPlayFail.locked(secs, nil) }
            if let items = try? TLV8.read(body), let e = HAP.deviceError(items) { throw AirPlayFail.other(e) }
        }
        let setup = try step(.m2) { () throws -> HAP.Setup in
            try refused(m2)
            return try HAP.Setup(m2: m2, code: code)
        }
        say("code typed (\(code.count) characters), sending M3")
        try step(.m4) {
            let m4 = try postTLV(c, "/pair-setup", setup.m3, hkp: "3")
            try refused(m4)
            _ = try setup.m4(m4)
        }
        say("M4: the code is right, sending our identity (M5)")
        let (id, seed) = HAP.newIdentity()
        let (p, warning) = try step(.m6) { () throws -> (pairing: HAP.Pairing, warning: String?) in
            let m6 = try postTLV(c, "/pair-setup", setup.m5(ourID: id, seed: seed), hkp: "3")
            try refused(m6)
            return try setup.checkedM6(m6, ourID: id, seed: seed)
        }
        if let warning {
            say("M6: warning: \(warning); paired all the same, as pyatv pairs with LG's AirPlay SDK (pair-verify checks "
                + "the TV with this key next time)")
        } else {
            say("M6: paired")
        }
        return p
    }

    /// Ends the connection; a session's TEARDOWN is the session's.
    func close() { rtsp.close() }
}

/// A kept pairing, as the app holds it (the type is the HAP one, behind a public name).
public struct HAPPairing: Equatable, Codable, Sendable {
    var pairing: HAP.Pairing
    init(_ p: HAP.Pairing) { pairing = p }
}

extension HAP.Pairing: @unchecked Sendable {}

/// A pairing with the code a device shows, waiting for the code. Only `/pair-pin-start` has been sent: pair-setup
/// (M1 to M6) goes when the code is typed, all at once, as Apple's senders and pyatv (`start_pairing`,
/// `finish_pairing`) do. An LG counts each code it shows as a try and throttles M1 after it (HomeKit's backoff: 1 s,
/// then 2, 4, 8... until a pairing succeeds); M1 sent at once after `/pair-pin-start` met that backoff every time and
/// the code was thrown away while still on the screen (luchd 0.7.3's field log: 1, 2, 4, 8, 16, 32, 64 s, 3 min).
public final class AirPlayPendingCode: @unchecked Sendable {
    private let c: AirPlayRTSP.Client
    /// The device's name, for the log of each step.
    private let name: String
    private let lock = NSLock()
    /// When a TV that answered M1 with HomeKit's backoff takes M1 again (its retry delay): pair-setup starts again on
    /// the same connection then, without a new `/pair-pin-start`, so the code on its screen stays the one to type.
    private var retryAt_: Double?

    /// The longest backoff `finish` waits out by itself before M1 again; a longer one gives the code back.
    public static let finishWaits: Double = 15
    /// The longest backoff a code on the TV's screen is kept through (typed again after the wait, pair-setup on the
    /// same connection); a longer one is the lockout (`AirPlayFail.locked`).
    static let keepCodeFor: Double = 120

    private init(c: AirPlayRTSP.Client, name: String) {
        self.c = c
        self.name = name
    }

    private static func clock() -> Double { Date().timeIntervalSince1970 }

    /// Whether the TV closed pair-setup's connection: it took its code away.
    var closed: Bool { c.conn.peerClosed }

    /// How long the TV still refuses tries before the code on its screen can be checked; nil when it takes it now.
    public var waitLeft: Double? {
        let at = lock.withLock { retryAt_ }
        guard let at else { return nil }
        let left = at - Self.clock()
        return left > 0 ? left : nil
    }

    /// Asks the device to show a code (`/pair-pin-start`), keeping the connection for pair-setup once it is typed.
    static func start(_ t: AirPlayTarget) throws -> AirPlayPendingCode {
        let c = try AirPlayLink.connect(t)
        do {
            log("airplay: \(t.name): pairing: asking it to show a code")
            do {
                let r = try c.request("POST", "/pair-pin-start", headers: [(AirPlayLink.hkp, "3")])
                guard r.code == 200 else { throw codeFail(r.code, "the request to show a code") }
            } catch {
                var f = AirPlayFail.from(error)
                // A question, not a failure: its password, asked for as before.
                if case .password = f { throw f }
                if case .other(let w) = f { f = .other("the TV did not show a code: \(w)") }
                throw AirPlayFail.at(.pinStart, f, name: t.name)
            }
            log("airplay: \(t.name): pairing: it shows a code, waiting for it to be typed (pair-setup then)")
            return AirPlayPendingCode(c: c, name: t.name)
        } catch {
            c.close()
            throw AirPlayFail.from(error)
        }
    }

    /// The code typed: pair-setup M1 to M6, and the pairing to keep. A backoff at M2 (HomeKit's, with its retry delay)
    /// up to `finishWaits` is waited out and M1 goes again on the same connection; up to `keepCodeFor` the code is
    /// given back (`AirPlayFail.code` with this, its `waitLeft` set, the connection kept) for the person to type it
    /// after the wait; longer, or the connection gone, it is the lockout (`AirPlayFail.locked`).
    public func finish(_ code: String) throws -> HAPPairing {
        let digits = code.filter { !$0.isWhitespace }
        let say = { [name] (what: String) in AirPlayPairLog.say(name, what) }
        var keep = false
        defer { if !keep { c.close() } }
        do {
            var waited = false
            while true {
                if let at = lock.withLock({ () -> Double? in defer { retryAt_ = nil }; return retryAt_ }) {
                    let d = at - Self.clock()
                    if d > 0 {
                        // Some of the backoff waited before M1: that was the one wait (within finishWaits in all).
                        Thread.sleep(forTimeInterval: d)
                        waited = true
                    }
                }
                say("pair-setup M1 for the code typed")
                let m2: [UInt8]
                do {
                    m2 = try AirPlayLink.postTLV(c, "/pair-setup", HAP.setupM1(transient: false), hkp: "3")
                } catch {
                    throw AirPlayFail.at(.m2, error, name: name)
                }
                guard let d = AirPlayGate.lockout(in: m2) else {
                    return HAPPairing(try AirPlayLink.finishSetup(c, m2: m2, code: Array(digits.utf8), name: name))
                }
                if !waited, d <= Self.finishWaits, !closed {
                    say("M2: it refuses tries for \(AirPlayGate.wait(d)): M1 again after that, same code")
                    waited = true
                    lock.withLock { retryAt_ = Self.clock() + d }
                } else if d <= Self.keepCodeFor, !closed {
                    say("M2: it refuses tries for \(AirPlayGate.wait(d)): the code is kept for then")
                    lock.withLock { retryAt_ = Self.clock() + d }
                    keep = true
                    throw AirPlayFail.code(self)
                } else {
                    throw AirPlayFail.at(.m2, AirPlayFail.locked(d, nil), name: name, prefix: "it refused pair-setup: ")
                }
            }
        } catch {
            throw AirPlayFail.from(error)
        }
    }

    /// The person gave up: the device stops showing its code.
    public func cancel() { c.close() }
}

/// The events connection: the device's own requests to us (`POST /command` with a property list), sealed with the
/// "Events" keys. Every request is answered 200 at once, as Apple's senders do; what it said is the caller's.
final class AirPlayEvents: @unchecked Sendable {
    private let conn: TCPConn
    /// Nil the old way: its events come plain.
    private let ch: HAP.Channel?
    private var plain: [UInt8] = []

    private init(conn: TCPConn, ch: HAP.Channel?) {
        self.conn = conn
        self.ch = ch
    }

    /// Connects to the device's `eventPort` (a few tries: it may open it a moment after answering).
    static func connect(_ link: AirPlayLink, port: UInt16) -> AirPlayEvents? {
        for _ in 0..<3 {
            if let c = try? TCPConn.connect(SockAddr(host: link.rtsp.peer.host, port: port), timeout: 2,
                                            interface: link.target.interface) {
                return AirPlayEvents(conn: c, ch: link.fair == nil ? HAP.Channel.events(secret: link.secret, device: false)
                                     : nil)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return nil
    }

    /// The device's next request, answered; nil once it closed the connection (or sent what does not open),
    /// `.timeout` while nothing came within `timeout` seconds.
    enum Next {
        case message(AirPlayRTSP.Message)
        case timeout
        case closed
    }

    func next(timeout: Double) -> Next {
        let until = now() + timeout
        while true {
            if let (m, used) = (try? AirPlayRTSP.parse(plain)) ?? nil {
                plain.removeFirst(used)
                let ok = AirPlayRTSP.write("RTSP/1.0 200 OK", [("CSeq", m.header("CSeq") ?? "0")], [])
                guard conn.write(Data(ch?.seal(ok) ?? ok)) else { return .closed }
                return .message(m)
            }
            switch conn.read(timeout: max(0, until - now())) {
            case .timeout: return .timeout
            case .closed: return .closed
            case .data(let d):
                guard let opened = ch == nil ? Array(d) : try? ch?.open(Array(d)) else { return .closed }
                plain += opened
            }
        }
    }

    /// What a `POST /command` says: inside `params.data` the command of a media stream, else the list itself
    /// (`{type, value}` of a mirroring session).
    static func body(_ m: AirPlayRTSP.Message) -> [String: Any]? {
        guard let outer = m.plist else { return nil }
        if let inner = PL.data(PL.dict(outer["params"])?["data"]) { return AirPlayRTSP.unplist(inner) }
        return outer
    }

    func close() { conn.close() }
}

/// What is kept of AirPlay devices: per device id, a pairing made with its code or password, with its name and when.
/// `airplay.json` in Luch's support folder, readable by its owner only (as luchd's `~/.config/luch/airplay.json`).
public struct AirPlayPairings: Sendable {
    public let file: URL

    public init(dir: URL = Home.support) {
        file = dir.appendingPathComponent("airplay.json")
    }

    struct Entry: Codable {
        var name: String
        var paired: Double
        var ourID: String
        var ourSeed: String
        var theirID: String
        var theirKey: String
    }

    private func load() -> [String: Entry] {
        guard let d = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: d)) ?? [:]
    }

    private func store(_ all: [String: Entry]) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let d = try enc.encode(all)
        let tmp = file.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: d, attributes: [.posixPermissions: 0o600])
        _ = try FileManager.default.replaceItemAt(file, withItemAt: tmp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private static func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
    private static func unhex(_ s: String) -> [UInt8]? {
        guard s.count % 2 == 0, s.allSatisfy(\.isHexDigit) else { return nil }
        var out: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return out
    }

    public func save(_ p: HAPPairing, id: String, name: String) throws {
        var all = load()
        all[id] = Entry(name: name, paired: Date().timeIntervalSince1970, ourID: p.pairing.ourID,
                        ourSeed: Self.hex(p.pairing.ourSeed), theirID: Self.hex(p.pairing.theirID),
                        theirKey: Self.hex(p.pairing.theirKey))
        try store(all)
    }

    public func pairing(_ id: String) -> HAPPairing? {
        guard let e = load()[id], let seed = Self.unhex(e.ourSeed), let tid = Self.unhex(e.theirID),
              let key = Self.unhex(e.theirKey), seed.count == 32, key.count == 32 else { return nil }
        return HAPPairing(HAP.Pairing(ourID: e.ourID, ourSeed: seed, theirID: tid, theirKey: key))
    }

    @discardableResult
    public func forget(_ id: String) -> Bool {
        var all = load()
        guard all.removeValue(forKey: id) != nil else { return false }
        try? store(all)
        return true
    }

    /// The devices paired with: id and name.
    public var paired: [(id: String, name: String)] {
        load().map { ($0.key, $0.value.name) }.sorted { $0.0 < $1.0 }
    }
}

/// Connects (pairing as needed) to `t`, asking the person for a code or a password when the device wants one, keeping
/// the pairing made; a kept pairing the device forgot is dropped and the device asked as a stranger once more.
/// `ask(password)` returns what was typed, or nil when the person cancelled. Every way in to a TV comes here, through
/// `gate` (AirPlayGate): one try at a time, none while its code waits or while it is locked out.
public func airPlayLink(_ t: AirPlayTarget, id: String, pairings: AirPlayPairings, gate: AirPlayGate = .shared,
                        ask: (_ password: Bool) -> String?) throws -> AirPlayLink {
    try gate.enter(id, name: t.name)
    defer { gate.leave(id) }
    var t = t
    // A TV that showed a code in this run is asked for its code straight away: a transient pairing tried first would
    // fail there anyway, and a TV may count it as a wrong code.
    t.pinFirst = gate.showedCode(id)
    var kept = pairings.pairing(id)
    for _ in 0..<3 {
        do {
            return try AirPlayLink.open(t, pairing: kept)
        } catch AirPlayFail.unpaired(let why) {
            log("airplay: \(t.name) no longer takes our pairing (\(why)): asking as a stranger")
            pairings.forget(id)
            kept = nil
        } catch AirPlayFail.code(let pending) {
            gate.shows(id, pending)
            var made: HAPPairing?
            while made == nil {
                let typed = ask(false)
                // Typed while the TV refuses tries longer than finish waits: not sent, the code kept, asked again
                // (the window counts the wait down and says so itself).
                if typed != nil, let w = gate.waitLeft(id), w > AirPlayPendingCode.finishWaits, gate.codeWaits(id) {
                    log("airplay: \(t.name): pairing: a code typed while the TV refuses tries: not sent yet")
                    Thread.sleep(forTimeInterval: 0.5) // an ask that answers at once is not spun on
                    continue
                }
                guard let p = gate.take(id) else {
                    // Its time was up, or the TV took the code away (its window closed by itself then).
                    log("airplay: \(t.name): pairing: " + (typed == nil ? "the code waits no more"
                        : "a code typed with none waiting: not sent"))
                    throw AirPlayFail.other("it no longer shows that code: start showing on it again for a new one")
                }
                guard let code = typed else {
                    // Given up while the TV refuses tries: its lockout stands (a new show is another try).
                    if let left = p.waitLeft { gate.lockOut(id, left) }
                    p.cancel()
                    log("airplay: \(t.name): pairing given up")
                    throw AirPlayFail.other("pairing cancelled")
                }
                log("airplay: \(t.name): pairing: the code typed goes to the TV")
                do {
                    made = try p.finish(code)
                } catch AirPlayFail.code(let again) {
                    // The TV refuses tries longer than finish waits: the code on its screen is asked for again with the
                    // wait (its connection kept, no new code shown); the question stays that much longer.
                    gate.shows(id, again, extra: again.waitLeft ?? 0)
                } catch AirPlayFail.locked(let secs, let step) {
                    gate.lockOut(id, secs)
                    throw AirPlayFail.locked(secs, step)
                }
            }
            try? pairings.save(made!, id: id, name: t.name)
            kept = made
        } catch AirPlayFail.password {
            gate.asksPassword(id)
            t.pinFirst = false
            guard let pw = ask(true) else { throw AirPlayFail.other("pairing cancelled") }
            let p: HAPPairing
            do {
                p = try AirPlayLink.pair(t, password: pw)
            } catch AirPlayFail.locked(let secs, let step) {
                gate.lockOut(id, secs)
                throw AirPlayFail.locked(secs, step)
            }
            try? pairings.save(p, id: id, name: t.name)
            kept = p
        } catch AirPlayFail.locked(let secs, let step) {
            gate.lockOut(id, secs)
            throw AirPlayFail.locked(secs, step)
        }
    }
    throw AirPlayFail.other("it would not pair")
}
