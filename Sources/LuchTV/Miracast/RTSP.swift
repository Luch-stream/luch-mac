// The WFD source's RTSP session (WFD Technical Specification v2.1, section 6.4): we are the RTSP server the sink
// connects to, yet we speak first. M1 (our OPTIONS), M2 (theirs), M3 (what the sink takes), M4 (what we chose), M5
// (trigger SETUP), M6 SETUP and M7 PLAY from the sink; then M16 keep-alives from us, and from the sink: keyframe
// requests (M13), its own keep-alives, PAUSE and TEARDOWN. Our end is an M5 trigger of TEARDOWN. The same as
// luchd/src/tv/wfd/rtsp.rs.
//
// A sink's request may come at any moment, even while we wait for the answer to ours (its M2 often comes before the
// answer to our M1): every read answers the sink's requests as they come and keeps what they mean for later.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// One RTSP connection with a sink: framing, our CSeq, and the session's answers to the sink's requests. Driven by one
/// thread at a time (the session's).
final class RTSPConn: @unchecked Sendable {
    /// What we tell the sink our methods are (M2).
    static let publicMethods = "org.wfa.wfd1.0, GET_PARAMETER, SET_PARAMETER, SETUP, PLAY, PAUSE, TEARDOWN"
    /// The keep-alive timeout we announce in M6 (s); M16 goes out well within it.
    static let timeout = 30
    /// How long a sink has for each answer, and for SETUP and PLAY after M5.
    static let answerWait = 5.0
    static let setupPlayWait = 10.0
    static let uri = "rtsp://localhost/wfd1.0"

    /// M3: what every sink must answer (section 6.4.3), and what R2 and Microsoft's sinks add. A sink that refuses the
    /// longer list (an R1 sink may answer 451 to a name it does not know) is asked the short one again.
    static let m3R1 = ["wfd_video_formats", "wfd_audio_codecs", "wfd_client_rtp_ports", "wfd_content_protection",
                       "wfd_uibc_capability", "wfd_display_edid"]
    static let m3More = ["wfd2_video_formats", "wfd2_audio_codecs", "microsoft_latency_management_capability"]

    /// What a sink's request meant, kept for the session to act on.
    enum Heard: Equatable {
        case setup(clientPort: UInt16?)
        case play, pause, teardown
        /// M13: a keyframe, at once.
        case idr
        /// A parameter the sink set (a Samsung's `wfd_sec_view_mode`, say), for the log.
        case set(WFD.Params)
    }

    let conn: TCPConn
    private var dec = WFD.Decoder()
    private var cseq = 0
    /// The sink's User-Agent, from its first request.
    private(set) var agent = ""
    let peer: SockAddr
    /// The session id from M6 on.
    let session = String(format: "%08X", UInt32.random(in: 0...UInt32.max))
    /// Our RTP port, said in the answer to SETUP.
    var serverPort: UInt16 = 0
    private var setup = false
    private(set) var playing = false
    /// What the sink's requests meant, oldest first.
    var heard: [Heard] = []
    /// The sink sent a `wfd_sec_*` parameter: it speaks Samsung's extensions.
    private(set) var secSeen = false
    private var optionsSeen = false
    /// Answers to our requests read by `readable`.
    private var answers: [WFD.Message] = []

    init(_ conn: TCPConn) throws {
        guard let peer = conn.peer else { throw TVError("the sink's RTSP connection has no peer") }
        self.conn = conn
        self.peer = peer
    }

    /// The `Session` header: the id with its timeout, in every message after SETUP. Samsung answers 454 to an M16
    /// whose Session has no timeout (fluxcast #179).
    var sessionHeader: String { "\(session);timeout=\(Self.timeout)" }

    private func write(_ m: WFD.Message) throws {
        guard conn.write(m.bytes) else { throw TVError("the sink's RTSP connection broke") }
    }

    /// Sends a request of ours; its CSeq, to match the answer by.
    @discardableResult
    func send(_ m: WFD.Message) throws -> Int {
        cseq += 1
        var m = m
        m.headers.insert(("CSeq", String(cseq)), at: 0)
        if setup { m = m.header("Session", sessionHeader) }
        try write(m)
        return cseq
    }

    /// Reads once, waiting at most `timeout`; false when nothing came. Throws when the sink closed the connection or
    /// sent no RTSP.
    private func fill(timeout: Double) throws -> Bool {
        switch conn.read(timeout: timeout) {
        case .data(let d):
            dec.feed(d)
            return true
        case .timeout: return false
        case .closed: throw TVError("the sink closed the connection")
        }
    }

    /// The next message, a request of the sink's already answered; nil once `until` passed or the sink tore the
    /// session down.
    func next(until: Date) throws -> WFD.Message? {
        while true {
            if let m = try dec.next() {
                if m.code == nil {
                    try answer(m)
                    if heard.last == .teardown { return nil }
                }
                return m
            }
            let left = until.timeIntervalSinceNow
            if left <= 0 { return nil }
            _ = try fill(timeout: left)
        }
    }

    /// Our request and its answer (the sink's requests meanwhile answered too).
    func request(_ m: WFD.Message) throws -> WFD.Message {
        let what = m.method ?? "?"
        let id = try send(m)
        let until = Date().addingTimeInterval(Self.answerWait)
        while true {
            guard let r = try next(until: until) else {
                if heard.last == .teardown { throw TVError("the sink ended the session") }
                throw TVError("the sink did not answer \(what)")
            }
            // Else the sink's request, or a late answer to an earlier one of ours.
            if r.code != nil && r.cseq == id { return r }
        }
    }

    /// Answers a request of the sink as the spec says, strict on the order (SETUP before PLAY), and notes what it
    /// meant.
    private func answer(_ req: WFD.Message) throws {
        if agent.isEmpty, let a = req.get("User-Agent") ?? req.get("Server") { agent = a }
        let cseq = req.get("CSeq") ?? "0"
        let ok = WFD.Message.response(200, "OK").header("CSeq", cseq)
        func inSession(_ m: WFD.Message) -> WFD.Message { setup ? m.header("Session", sessionHeader) : m }
        let reply: WFD.Message
        switch req.method ?? "" {
        case "OPTIONS":
            optionsSeen = true
            reply = ok.header("Public", Self.publicMethods)
        case "SETUP":
            let tr = req.get("Transport") ?? ""
            if !tr.uppercased().contains("RTP/AVP") || tr.uppercased().contains("TCP") {
                reply = .response(461, "Unsupported Transport").header("CSeq", cseq)
            } else {
                let port = tr.split(separator: ";").lazy.map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { $0.hasPrefix("client_port=") }
                    .flatMap { UInt16($0.dropFirst("client_port=".count).split(separator: "-").first ?? "") }
                setup = true
                heard.append(.setup(clientPort: port))
                reply = ok.header("Session", sessionHeader)
                    .header("Transport", "\(tr);server_port=\(serverPort)-\(serverPort + 1)")
            }
        case "PLAY" where !setup:
            reply = .response(455, "Method Not Valid in This State").header("CSeq", cseq)
        case "PLAY":
            playing = true
            heard.append(.play)
            reply = inSession(ok).header("Range", "npt=now-")
        case "PAUSE":
            playing = false
            heard.append(.pause)
            reply = inSession(ok)
        case "TEARDOWN":
            playing = false
            heard.append(.teardown)
            reply = inSession(ok).header("Connection", "close")
        case "GET_PARAMETER", "SET_PARAMETER":
            let p = WFD.Params.parse(req.body)
            if p.names.contains(where: { $0.hasPrefix("wfd_sec_") }) { secSeen = true }
            if p.has("wfd_idr_request") {
                heard.append(.idr)
            } else if !p.items.isEmpty {
                heard.append(.set(p))
            }
            // An empty GET_PARAMETER is the sink's own keep-alive.
            reply = inSession(ok)
        default:
            reply = .response(501, "Not Implemented").header("CSeq", cseq)
        }
        try write(reply)
    }

    func takeHeard() -> [Heard] {
        defer { heard = [] }
        return heard
    }

    func takeAnswers() -> [WFD.Message] {
        defer { answers = [] }
        return answers
    }

    /// Reads (and answers) whatever the sink sends within `timeout`; for the session's loop.
    func readable(timeout: Double) throws {
        guard try fill(timeout: timeout) else { return }
        while let m = try dec.next() {
            if m.code == nil { try answer(m) } else { answers.append(m) }
        }
    }

    /// What both sides agreed on, up to PLAY.
    struct Negotiated {
        var video: WFD.Choice
        /// LPCM 48 kHz stereo goes to the sink (it plays it).
        var audio: Bool
        /// Where the RTP goes.
        var rtp: SockAddr
        var quirks: WFDQuirks.Quirks
        /// The quirk rules that matched.
        var rules: [String]
        var agent: String
        var caps: WFD.Params
    }

    /// M1 to M5: the sink's capabilities and our choice. `name` is the sink's name (for the quirks), `local` our
    /// address on its link (the presentation URL).
    func negotiate(_ ours: WFD.Ours, name: String, local: String,
                   env: [String: String] = ProcessInfo.processInfo.environment) throws -> Negotiated {
        // M1, then the sink's M2 (answered by `next`).
        let m1 = try request(.request("OPTIONS", "*").header("Require", "org.wfa.wfd1.0"))
        guard m1.code == 200 else { throw TVError("the sink refused OPTIONS (M1): \(m1.code ?? 0)") }
        let until = Date().addingTimeInterval(Self.answerWait)
        while !optionsSeen {
            guard try next(until: until) != nil else { throw TVError("the sink sent no OPTIONS (M2)") }
        }
        // M3: the long list first, the short one if the sink refuses it.
        func ask(_ names: [String]) -> WFD.Message { .request("GET_PARAMETER", Self.uri).body(WFD.namesBody(names)) }
        var m3 = try request(ask(Self.m3R1 + Self.m3More))
        if m3.code != 200 { m3 = try request(ask(Self.m3R1)) }
        guard m3.code == 200 else { throw TVError("the sink refused GET_PARAMETER (M3): \(m3.code ?? 0)") }
        let caps = WFD.Params.parse(m3.body)
        let (q, rules) = WFDQuirks.of(WFDQuirks.Sink(agent: agent, name: name, caps: caps), env: env)
        let r1 = caps.get("wfd_video_formats").flatMap(WFD.videoFormats)
        let r2 = caps.get("wfd2_video_formats").flatMap(WFD.wfd2VideoFormats)
        var ours = ours
        ours.baselineOnly = ours.baselineOnly || q.baselineOnly
        guard let video = WFD.choose(r1, r2, ours) else {
            throw TVError("no picture both sides have (the sink: \(caps.get("wfd_video_formats") ?? "none"))")
        }
        guard let rtpPorts = caps.get("wfd_client_rtp_ports") else {
            throw TVError("the sink gave no RTP port (wfd_client_rtp_ports)")
        }
        guard let rtpPort = WFD.rtpPort(rtpPorts) else { throw TVError("no UDP port for RTP in \(rtpPorts)") }
        // The sink's sound list in the format that answered: R2's when we speak R2 to it.
        let soundList = video.r2 ? caps.get("wfd2_audio_codecs") ?? caps.get("wfd_audio_codecs")
            : caps.get("wfd_audio_codecs")
        let audio = soundList.map { WFD.playsLPCM(WFD.audioCodecs($0)) } ?? false

        // M4: one choice of each. A Samsung ends the session after SETUP without wfd_content_protection and a sound
        // codec.
        let sound = audio ? WFD.lpcm48k : WFD.noSound
        var m4 = video.r2 ? WFD.Params().set("wfd2_video_formats", video.m4).set("wfd2_audio_codecs", sound)
            : WFD.Params().set("wfd_video_formats", video.m4).set("wfd_audio_codecs", sound)
        m4 = m4.set("wfd_presentation_URL", "rtsp://\(local)/wfd1.0/streamid=0 none")
            .set("wfd_client_rtp_ports", rtpPorts).set("wfd_content_protection", "none")
        if q.msLowLatency && caps.has("microsoft_latency_management_capability") {
            m4 = m4.set("microsoft_latency_management_capability", "low")
        }
        let r4 = try request(.request("SET_PARAMETER", Self.uri).body(m4.body))
        guard r4.code == 200 else { throw TVError("the sink refused our choice (M4: \(video.mode)): \(r4.code ?? 0)") }
        // M5: the sink is to send SETUP now.
        let r5 = try request(.request("SET_PARAMETER", Self.uri).body("wfd_trigger_method: SETUP\r\n"))
        guard r5.code == 200 else { throw TVError("the sink refused the SETUP trigger (M5): \(r5.code ?? 0)") }
        return Negotiated(video: video, audio: audio, rtp: SockAddr(host: peer.host, port: rtpPort), quirks: q,
                          rules: rules, agent: agent, caps: caps)
    }

    /// Waits for the sink's SETUP (M6); its client port, when it names one, is where RTP goes.
    func awaitSetup() throws -> UInt16? {
        let until = Date().addingTimeInterval(Self.setupPlayWait)
        while true {
            if let i = heard.firstIndex(where: { if case .setup = $0 { return true }; return false }),
               case let .setup(port) = heard.remove(at: i) {
                return port
            }
            if try next(until: until) == nil && !setup { throw TVError("the sink sent no SETUP (M6)") }
        }
    }

    /// Waits for the sink's PLAY (M7).
    func awaitPlay() throws {
        let until = Date().addingTimeInterval(Self.setupPlayWait)
        while !playing {
            if heard.contains(.teardown) { throw TVError("the sink ended the session") }
            if try next(until: until) == nil && !playing { throw TVError("the sink sent no PLAY (M7)") }
        }
        heard.removeAll { $0 == .play }
    }
}
