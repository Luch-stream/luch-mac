// Miracast over MS-MICE from this Mac (luch-linux docs/miracast.md): the sink on the network is invited on its 7250
// port, connects to our RTSP port, agrees on a picture and a sound (M1-M7), and then takes MPEG-TS over RTP from the
// Mac's capture and encoder. The same session as luchd/src/tv/wfd/mod.rs, on threads instead of tasks.
//
// macOS has no Wi-Fi Direct API, so MS-MICE is the only Miracast this Mac speaks: a sink that is not on the network
// (most TVs, which do Miracast over Wi-Fi Direct only) is not found at all.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

/// `@unchecked Sendable`: what the session's threads share is under `lock`; the RTSP connection is the serve
/// thread's alone once open returned.
public final class MiracastLink: MirrorLink, @unchecked Sendable {
    /// How long a sink has to connect to our RTSP port once invited (MS-MICE's session establishment timer).
    public static let connectWait = 30.0
    /// M16 every this many seconds (well within the 30 s timeout said in M6).
    public static let keepaliveEvery = 20.0

    /// Why a session ended, when it ended as people end it: from here, or from the TV.
    public static let stopped = "stopped"
    public static let sinkEnded = "the sink ended the session"
    public static let sinkStopped = "the sink stopped the projection"

    public let picture: MirrorPicture?
    public let sound: MirrorSound?
    /// The sink's name, as it was found.
    public let name: String
    let rtsp: RTSPConn
    let mice: MiceLink
    let sender: WFDSender
    let neg: RTSPConn.Negotiated
    private let sourceName: String
    private let id: [UInt8]
    /// M16's period; shorter in the tests.
    var keepaliveEvery: Double

    private let lock = NSLock()
    private var keyframe: (() -> Void)?
    private var end: ((String) -> Void)?
    private var stopAsked = false
    private var miceGone: String?
    private var idrRequests = 0
    private var secOn = false
    private var last: (bytes: Int, at: Double) = (0, ProcessInfo.processInfo.systemUptime)
    private let finished = DispatchSemaphore(value: 0)
    private var why: String?

    public var onKeyframe: (() -> Void)? {
        get { lock.withLock { keyframe } }
        set { lock.withLock { keyframe = newValue } }
    }

    public var onEnd: ((String) -> Void)? {
        get { lock.withLock { end } }
        set { lock.withLock { end = newValue } }
    }

    private init(name: String, sourceName: String, id: [UInt8], rtsp: RTSPConn, mice: MiceLink, sender: WFDSender,
                 neg: RTSPConn.Negotiated, want: MirrorWant, keepaliveEvery: Double) {
        self.name = name
        self.sourceName = sourceName
        self.id = id
        self.rtsp = rtsp
        self.mice = mice
        self.sender = sender
        self.neg = neg
        self.keepaliveEvery = keepaliveEvery
        let v = neg.video
        // The profile promised in M4 is what the encoder keeps to: Constrained Baseline for most TVs.
        picture = MirrorPicture(codec: v.codec == .h264 ? MirrorCodec.avc : MirrorCodec.hevc, width: v.mode.width,
                                height: v.mode.height, fps: v.mode.fps, kbps: want.kbps,
                                profile: v.codec == .h264 ? (v.profile == WFD.cbp ? "baseline" : "high") : nil)
        sound = neg.audio && want.audio ? .pcm(frameMs: 10) : nil
    }

    /// A sink plays at the rate agreed in M4 and stalls on a still screen without new pictures.
    public var wantsConstantRate: Bool { true }

    /// The H.264 profile promised in M4: the encoder must keep to it (Constrained Baseline for most TVs).
    public var baseline: Bool { neg.video.codec == .h264 && neg.video.profile == WFD.cbp }

    /// What this Mac offers a sink: the codecs it encodes, 1080p (4K when it encodes HEVC), 60 pictures a second (or the
    /// sink's lower rate where that gives a bigger picture: `WFD.choose`).
    static func ours(_ want: MirrorWant) -> WFD.Ours {
        let codecs = want.codecs.compactMap { c -> WFD.Codec? in
            c == MirrorCodec.avc ? .h264 : c == MirrorCodec.hevc ? .h265 : nil
        }
        return WFD.Ours(codecs: codecs, max: codecs.contains(.h265) ? (3840, 2160) : (1920, 1080), fps: 60)
    }

    /// Asks the person for the PIN the sink `name` shows now (8 digits); nil when they cancel. Called on the opening
    /// thread, which waits for it.
    public typealias AskPIN = (_ name: String) -> String?

    /// The sinks found to ask for a PIN, until the app quits: their next Mirror takes the secure way at once.
    private static let pinSinks = PinSinks()

    /// Invites the sink `d` (found as `_display._tcp`), takes its RTSP connection and agrees on the stream up to PLAY.
    /// `sourceName` is how the TV names this Mac. A sink that turns a plain invitation down may want a PIN: with
    /// `askPIN` the secure way follows (`secure`). However it fails, the sink is told to stop (STOP_PROJECTION).
    public static func open(_ d: Device, want: MirrorWant, sourceName: String, askPIN: AskPIN? = nil,
                            connectWait: Double = connectWait, keepaliveEvery: Double = keepaliveEvery,
                            env: [String: String] = ProcessInfo.processInfo.environment) throws -> MiracastLink {
        guard let local = localAddress(for: d.address) else {
            throw TVError("\(d.name) cannot be reached over MS-MICE (no route to \(d.address))")
        }
        let go = { (mice: MiceLink, id: [UInt8]) in
            try session(d, mice: mice, id: id, local: local, want: want, sourceName: sourceName,
                        connectWait: connectWait, keepaliveEvery: keepaliveEvery, env: env)
        }
        if let askPIN, pinSinks.has(d.id) {
            return try secure(d, sourceName: sourceName, askPIN: askPIN, then: go)
        }
        do {
            return try go(MiceLink(try connect(d)), Mice.newID())
        } catch let e as TVError where e.message.contains(refused) && askPIN != nil {
            // A sink set to ask for a PIN closes a plain invitation: the secure way, with the PIN it shows now.
            log("miracast \(d.name): \(e.message): asking for its PIN")
            pinSinks.add(d.id)
            return try secure(d, sourceName: sourceName, askPIN: askPIN!, then: go)
        }
    }

    /// What a sink that closed a plain invitation is said to have done (Deny, or a PIN it wants).
    public static let refused = "refused the invitation"

    static func connect(_ d: Device) throws -> TCPConn {
        do {
            return try TCPConn.connect(SockAddr(host: d.address, port: d.port), timeout: 5)
        } catch {
            throw TVError("\(d.name) cannot be reached over MS-MICE (\(error.localizedDescription))")
        }
    }

    /// How long each step of the secure way may take on the sink's side.
    static let handshakeStep = 10.0

    /// The secure way (MS-MICE 3.2.5.4): SESSION_REQUEST asking for a PIN (the sink shows it now), the DTLS handshake
    /// in SECURITY_HANDSHAKE messages, the PIN typed by the person proved to the sink and the sink's proof checked,
    /// then the session as ever with every MICE message sealed. A wrong PIN ends this connection: the sink shows a new
    /// one on the next Mirror.
    static func secure(_ d: Device, sourceName: String, askPIN: AskPIN,
                       then go: (MiceLink, [UInt8]) throws -> MiracastLink) throws -> MiracastLink {
        let conn = try connect(d)
        let mice = MiceLink(conn)
        let id = Mice.newID()
        do {
            try handshake(mice, name: sourceName, id: id, sink: d.name)
            guard let typed = askPIN(d.name) else { throw TVError("no PIN was entered for \(d.name)") }
            guard let pin = Mice.cleanPin(typed) else {
                throw TVError("the PIN is \(Mice.pinDigits) digits, as shown on \(d.name)")
            }
            try prove(mice, pin: pin, id: id, sink: d.name)
        } catch {
            conn.close()
            throw error
        }
        return try go(mice, id)
    }

    /// SESSION_REQUEST with both security options, then the DTLS handshake; `mice` is sealed after it.
    static func handshake(_ mice: MiceLink, name: String, id: [UInt8], sink: String) throws {
        guard mice.send(Mice.sessionRequest(name: name, id: id, options: Mice.optDTLS | Mice.optPIN)) else {
            throw TVError("\(sink) closed the Miracast connection")
        }
        let client = DTLS.Client(name: name)
        _ = mice.send(Mice.securityHandshake(token: client.start(), id: id))
        while true {
            let m = try expect(mice, Mice.securityHandshake, sink: sink)
            guard let token = m.tlv(Mice.tlvSecurityToken) else {
                throw TVError("\(sink): a SECURITY_HANDSHAKE without its token")
            }
            let (out, done) = try client.handle(token)
            for d in out { _ = mice.send(Mice.securityHandshake(token: d, id: id)) }
            if let done {
                mice.dtls = done
                return
            }
        }
    }

    /// PIN_CHALLENGE with the PIN and our address, and the sink's PIN_RESPONSE: accepted, and its own proof right.
    static func prove(_ mice: MiceLink, pin: String, id: [UInt8], sink: String) throws {
        let (local, peer) = (mice.conn.local?.host ?? "", mice.conn.peer?.host ?? "")
        _ = mice.send(Mice.pinChallenge(hash: Mice.pinHash(pin, sender: local), id: id))
        let r = try expect(mice, Mice.pinResponse, sink: sink)
        switch r.tlv(Mice.tlvPinResponseReason)?.first {
        case Mice.pinAccepted where r.tlv(Mice.tlvPinChallenge) == Mice.pinHash(pin, sender: peer):
            return
        case Mice.pinAccepted:
            throw TVError("\(sink) took the PIN but could not prove it knew it: not trusted")
        case Mice.pinWrong:
            throw TVError("wrong PIN for \(sink): mirror again for a new one")
        case let other:
            throw TVError("\(sink) refused the PIN (\(other.map(String.init) ?? "no reason"))")
        }
    }

    static func expect(_ mice: MiceLink, _ want: UInt8, sink: String) throws -> Mice.Msg {
        switch mice.recv(timeout: handshakeStep) {
        case .msg(let m) where m.command == want: return m
        case .msg(let m): throw TVError("\(sink) sent MICE \(m.command) instead of \(want)")
        case .timeout: throw TVError("\(sink) did not answer in time (MICE \(want))")
        case .closed: throw TVError("\(sink) closed the Miracast connection")
        }
    }

    /// SOURCE_READY on `mice` (sealed when it is secure), the sink's RTSP connection, and the stream agreed up to PLAY.
    static func session(_ d: Device, mice: MiceLink, id: [UInt8], local: String, want: MirrorWant, sourceName: String,
                        connectWait: Double, keepaliveEvery: Double, env: [String: String]) throws -> MiracastLink {
        let conn = mice.conn
        func fail(_ e: Error) -> Error {
            _ = mice.send(Mice.stopProjection(name: sourceName, id: id))
            conn.close()
            return e
        }
        do {
            let listener = try TCPListener(host: local)
            guard mice.send(Mice.sourceReady(name: sourceName, rtspPort: listener.port, id: id)) else {
                throw TVError("\(d.name) closed the Miracast connection")
            }
            let rtspConn = try accept(listener, from: d, mice: mice, wait: connectWait)
            let rtp = try UDPSocket(host: local)
            let rtsp = try RTSPConn(rtspConn)
            rtsp.serverPort = rtp.local?.port ?? 0
            var neg = try rtsp.negotiate(ours(want), name: d.name, local: local, env: env)
            if let port = try rtsp.awaitSetup() { neg.rtp.port = port }
            try rtsp.awaitPlay()
            let v = neg.video
            let knobs = WFDSender.Knobs(video: TS.VideoInfo(codec: v.codec, profile: v.profile, level: v.level),
                                        audio: neg.audio && want.audio, leadUS: UInt64(neg.quirks.leadMs) * 1000,
                                        floorKbps: neg.quirks.floorKbps)
            let sender = try WFDSender(sock: rtp, to: neg.rtp, knobs: knobs)
            log("miracast \(d.name) (\(neg.agent)): \(v.mode) \(v.codec) level \(v.level), sound "
                + "\(knobs.audio ? "LPCM" : "none"), quirks \(neg.rules)")
            // The sink's whole M3 answer: what a new golden test or quirk is made from.
            log("miracast \(d.name): M3 \(neg.caps.items)")
            let link = MiracastLink(name: d.name, sourceName: sourceName, id: id, rtsp: rtsp, mice: mice,
                                    sender: sender, neg: neg, want: want, keepaliveEvery: keepaliveEvery)
            link.run()
            return link
        } catch {
            throw fail(error)
        }
    }

    /// The sink's RTSP connection, taken only from its address. A sink that closes the 7250 connection meanwhile
    /// turned the invitation down: Deny on the TV, or a sink that asks for a PIN (`secure`).
    static func accept(_ l: TCPListener, from d: Device, mice: MiceLink, wait: Double) throws -> TCPConn {
        let until = Date().addingTimeInterval(wait)
        while Date() < until {
            if let c = l.accept(timeout: min(0.25, max(0, until.timeIntervalSinceNow))) {
                if c.peer?.host == d.address { return c }
                log("miracast: a connection from \(c.peer?.host ?? "?") is not \(d.name)'s")
                c.close()
            }
            switch mice.recv(timeout: 0) {
            case .closed:
                throw TVError("\(d.name) \(refused) (Deny on the TV, or it asks for a PIN)")
            case .msg(let m) where m.command == Mice.stopProjection:
                throw TVError("\(d.name) refused the invitation (Deny on the TV)")
            default: break
            }
        }
        throw TVError("\(d.name) did not connect (allowed on the TV? the TV asks once for a new source)")
    }

    // MARK: - the media

    public func video(_ annexB: Data, key: Bool, ptsUS: UInt64) {
        sender.video([UInt8](annexB), idr: key, ptsUS: ptsUS)
    }

    public func audio(_ frame: Data, ptsUS: UInt64) {
        sender.audio([UInt8](frame), ptsUS: ptsUS)
    }

    // MARK: - the session

    private func run() {
        Thread.detachNewThread { [self] in watchMice() }
        Thread.detachNewThread { [self] in serve() }
    }

    /// STOP_PROJECTION from the sink ends the show. Its closing the 7250 connection alone ends nothing: the RTSP
    /// connection is what tells a sink that is gone.
    private func watchMice() {
        while true {
            switch mice.recv(timeout: 0.5) {
            case .msg(let m) where m.command == Mice.stopProjection:
                lock.withLock { miceGone = Self.sinkStopped }
                return
            case .closed: return
            default:
                if lock.withLock({ why != nil }) { return }
            }
        }
    }

    private func serve() {
        var nextKeepalive = Date().addingTimeInterval(keepaliveEvery)
        var keepaliveOn = neg.quirks.keepalive
        var pending: [(Int, String)] = []
        var fullAsks = 0
        var bySink = true
        let why: String = {
            while true {
                if lock.withLock({ stopAsked }) {
                    bySink = false
                    return Self.stopped
                }
                if let g = lock.withLock({ miceGone }) { return g }
                do {
                    try rtsp.readable(timeout: 0.1)
                    var ended: String?
                    for h in rtsp.takeHeard() {
                        switch h {
                        case .idr:
                            lock.withLock { idrRequests += 1 }
                            onKeyframe?()
                        case .teardown:
                            ended = Self.sinkEnded
                        case .set(let p):
                            log("miracast \(name): the sink set \(p.items)")
                            // A Samsung in Multi View shows us in a corner until asked for the whole screen.
                            if neg.quirks.secFullView && p.get("wfd_sec_view_mode") == "multi" && fullAsks < 2 {
                                fullAsks += 1
                                let m = WFD.Message.request("SET_PARAMETER", RTSPConn.uri)
                                    .body("wfd_sec_view_mode: full\r\n")
                                pending.append((try rtsp.send(m), "full view"))
                            }
                        case .pause:
                            log("miracast \(name): paused by the sink")
                            sender.pause()
                        case .play where sender.paused:
                            // On again, from a keyframe with its SPS/PPS.
                            log("miracast \(name): playing again")
                            sender.resume()
                            onKeyframe?()
                        case .play, .setup:
                            break
                        }
                    }
                    if let ended { return ended }
                    for a in rtsp.takeAnswers() {
                        let i = pending.firstIndex { $0.0 == a.cseq }
                        let what = i.map { pending.remove(at: $0).1 }
                        if a.code != 200 {
                            log("miracast \(name): \(what ?? "?") answered \(a.code ?? 0)")
                            // A sink that refuses our keep-alive keeps the session without it (LG, fluxcast).
                            if what == "M16" { keepaliveOn = false }
                        }
                    }
                    // Samsung's low latency mode, once the TV has shown it speaks its extensions, or at once for a
                    // Samsung by its agent.
                    if neg.quirks.secLowLatency && (rtsp.secSeen || neg.quirks.secUnasked)
                        && !lock.withLock({ secOn }) {
                        lock.withLock { secOn = true }
                        let m = WFD.Message.request("SET_PARAMETER", RTSPConn.uri)
                            .body("wfd_sec_low_latency_mode: on\r\n")
                        pending.append((try rtsp.send(m), "low latency"))
                    }
                    if keepaliveOn && Date() >= nextKeepalive {
                        pending.append((try rtsp.send(.request("GET_PARAMETER", RTSPConn.uri)), "M16"))
                        nextKeepalive = Date().addingTimeInterval(keepaliveEvery)
                    }
                } catch {
                    return error.localizedDescription
                }
            }
        }()
        // Our end: the TEARDOWN trigger, then the sink's TEARDOWN (a moment at most), then the projection.
        if !bySink {
            let m = WFD.Message.request("SET_PARAMETER", RTSPConn.uri).body("wfd_trigger_method: TEARDOWN\r\n")
            if (try? rtsp.send(m)) != nil {
                let until = Date().addingTimeInterval(2)
                while !rtsp.heard.contains(.teardown) {
                    guard (try? rtsp.next(until: until)) != nil else { break }
                }
            }
        }
        _ = mice.send(Mice.stopProjection(name: sourceName, id: id))
        mice.conn.close()
        rtsp.conn.close()
        log("miracast \(name): \(why)")
        let tell = lock.withLock { () -> ((String) -> Void)? in
            self.why = why
            return bySink ? end : nil
        }
        tell?(why)
        finished.signal()
    }

    /// Ends the show from this side: the TEARDOWN trigger, the sink's TEARDOWN, STOP_PROJECTION.
    public func stop() {
        let running = lock.withLock { () -> Bool in
            stopAsked = true
            return why == nil
        }
        if running { _ = finished.wait(timeout: .now() + 4) }
    }

    /// Why the session ended; nil while it runs.
    public var ended: String? { lock.withLock { why } }

    /// The numbers of this way, as luchd's `Stats` gives them under `receiver`.
    public func stats() -> [String: Any] {
        let stream = sender.stats()
        let bytes = stream["bytes"] as? Int ?? 0
        let now = ProcessInfo.processInfo.systemUptime
        let (mbps, idr, sec) = lock.withLock { () -> (Double, Int, Bool) in
            let dt = max(0.001, now - last.at)
            let mbps = Double(bytes - last.bytes) * 8 / 1e6 / dt
            last = (bytes, now)
            return (mbps, idrRequests, secOn)
        }
        let v = neg.video
        let latency = sec ? "wfd_sec_low_latency_mode on"
            : neg.quirks.msLowLatency && neg.caps.has("microsoft_latency_management_capability") ? "microsoft low"
            : "default"
        return [
            "way": "miracast", "sink": name, "agent": neg.agent, "mode": v.mode.description,
            "codec": "\(v.codec == .h264 ? "H264" : "H265") \(v.profile == WFD.cbp ? "CBP" : "CHP") level "
                + "\(v.level / 10).\(v.level % 10)",
            "sound": neg.audio ? "lpcm" : "none", "latency_mode": latency, "idr_requests": idr,
            "paused": sender.paused, "mbps": (mbps * 10).rounded() / 10, "quirks": neg.rules, "stream": stream,
            // What the sink offers that we do not do (docs/miracast.md): shown so a missing remote or a refused
            // stream can be told apart.
            "hdcp_offered": neg.caps.get("wfd_content_protection").map(WFD.hasHDCP) ?? false,
            "uibc_offered": neg.caps.get("wfd_uibc_capability").map(WFD.uibcCategories) ?? [],
        ]
    }
}

/// The ids of the sinks that asked for a PIN, behind a lock: Mirror may start from any thread.
final class PinSinks: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []

    func has(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
    func add(_ id: String) { _ = lock.withLock { ids.insert(id) } }
}
