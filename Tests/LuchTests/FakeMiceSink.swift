// A Miracast sink on loopback for the tests, as luchd's fake_sink.rs: it takes SOURCE_READY on its MICE port,
// connects to the source's RTSP port, answers M1-M7 from a real TV's M3 answer and checks M4 as strictly as the spec
// says, then reads the RTP and checks the transport stream. The test drives it to ask for keyframes, pause, play,
// tear down and stop the projection.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import LuchTV

/// Polls `f` until it holds or `timeout` passes.
func soon(_ timeout: Double = 5, _ f: () -> Bool) -> Bool {
    let until = Date().addingTimeInterval(timeout)
    while Date() < until {
        if f() { return true }
        usleep(20_000)
    }
    return f()
}

final class FakeMiceSink: @unchecked Sendable {
    struct Profile {
        var agent: String
        var caps: [(String, String)]
        /// Answers 451 to an M3 that names wfd2_ or microsoft_ parameters (an R1 sink).
        var refusesUnknown = false
        /// Answers our M16 with 406.
        var refusesKeepalive = false
        /// Asks for a PIN: closes the MICE connection after a plain SOURCE_READY, and takes the secure way with
        /// `pinCode` (shown on its screen) after SESSION_REQUEST.
        var pin = false
        var pinCode = "12345678"
        /// Asks for the source's certificate in the DTLS handshake.
        var askCert = false
        /// Takes SOURCE_READY and never connects.
        var silent = false
        /// Sends `wfd_sec_view_mode: multi` after PLAY, as a Samsung in Multi View.
        var multiView = false
    }

    enum Cmd {
        case idr, teardown, stopProjection, pause, play
    }

    let profile: Profile
    let mice: TCPListener
    let rtp: UDPSocket
    private let lock = NSLock()
    private var cmds: [Cmd] = []
    private var miceLink: MiceLink?

    // What the sink saw, read by the tests under `lock`.
    private(set) var sourceReady: Mice.Msg?
    private(set) var miceGot: [UInt8] = []
    /// Plain SOURCE_READYs closed for want of a PIN; each PIN_CHALLENGE checked, right or not.
    private(set) var refusedPlain = 0
    private(set) var pinChecks: [Bool] = []
    /// SOURCE_READY came sealed, after the PIN.
    private(set) var sealed = false
    private(set) var m3Asks: [[String]] = []
    private(set) var m4: WFD.Params?
    private(set) var m4Problems: [String] = []
    private(set) var sets: [WFD.Params] = []
    private(set) var keepalives = 0
    private(set) var keepaliveProblems: [String] = []
    private(set) var teardownTrigger = false
    private(set) var sentTeardown = false
    private(set) var stopProjection = false
    private(set) var rtspClosed = false
    private(set) var setupAnswer: WFD.Message?
    private(set) var problems: [String] = []
    let ts = TSCheck()

    init(_ p: Profile) throws {
        profile = p
        mice = try TCPListener(host: "127.0.0.1")
        rtp = try UDPSocket(host: "127.0.0.1")
        Thread.detachNewThread { [self] in runMice() }
        Thread.detachNewThread { [self] in runRTP() }
    }

    var device: Device {
        Device(id: "miracast:test", kind: .miracast, name: "Living room TV", model: "Miracast", address: "127.0.0.1",
               port: mice.port, control: .mice)
    }

    func read<T>(_ f: (FakeMiceSink) -> T) -> T { lock.withLock { f(self) } }

    func send(_ c: Cmd) { lock.withLock { cmds.append(c) } }

    private func note(_ s: String) { lock.withLock { problems.append(s) } }

    private func runMice() {
        var first: Mice.Msg
        var link: MiceLink
        while true {
            guard let c = mice.accept(timeout: 10) else { return }
            link = MiceLink(c)
            lock.withLock { miceLink = link }
            guard case .msg(let m) = link.recv(timeout: 5) else { return note("no first MICE message") }
            first = m
            guard profile.pin else { break }
            if m.command == Mice.sourceReady {
                lock.withLock { refusedPlain += 1 }
                c.close()
                continue
            }
            guard m.command == Mice.sessionRequest, m.tlv(Mice.tlvSecurityOptions) == [Mice.optDTLS | Mice.optPIN] else {
                return note("no SESSION_REQUEST for a PIN")
            }
            guard secure(link), case .msg(let ready) = link.recv(timeout: 5) else {
                c.close()
                continue
            }
            lock.withLock { sealed = true }
            first = ready
            break
        }
        guard first.command == Mice.sourceReady else { return note("no SOURCE_READY") }
        lock.withLock { sourceReady = first }
        if profile.silent { return }
        guard let pb = first.tlv(Mice.tlvRTSPPort), pb.count == 2 else { return note("no RTSP port") }
        let port = UInt16(pb[0]) << 8 | UInt16(pb[1])
        Thread.detachNewThread { [self] in runRTSP(port) }
        while true {
            switch link.recv(timeout: 0.5) {
            case .msg(let m):
                if m.command == Mice.stopProjection { lock.withLock { stopProjection = true } }
            case .closed: return
            case .timeout: break
            }
        }
    }

    /// The sink's half of the secure way: the DTLS handshake, then the source's PIN_CHALLENGE checked against the PIN
    /// on screen and answered with ours. False when the PIN was wrong (or anything broke).
    private func secure(_ link: MiceLink) -> Bool {
        let server = DTLSServer(askCert: profile.askCert)
        while true {
            guard case .msg(let m) = link.recv(timeout: 5), m.command == Mice.securityHandshake,
                  let token = m.tlv(Mice.tlvSecurityToken) else {
                note("no SECURITY_HANDSHAKE")
                return false
            }
            do {
                let (out, done) = try server.handle(token)
                for d in out { _ = link.send(Mice.securityHandshake(token: d, id: [])) }
                if let done {
                    link.dtls = done
                    break
                }
            } catch {
                note("DTLS: \(error)")
                return false
            }
        }
        guard case .msg(let ch) = link.recv(timeout: 5), ch.command == Mice.pinChallenge else {
            note("no sealed PIN_CHALLENGE")
            return false
        }
        let peer = link.conn.peer?.host ?? "", local = link.conn.local?.host ?? ""
        let ok = ch.tlv(Mice.tlvPinChallenge) == Mice.pinHash(profile.pinCode, sender: peer)
        lock.withLock { pinChecks.append(ok) }
        var tlvs: [(UInt8, [UInt8])] = [(Mice.tlvPinResponseReason, [ok ? Mice.pinAccepted : Mice.pinWrong])]
        if ok { tlvs.insert((Mice.tlvPinChallenge, Mice.pinHash(profile.pinCode, sender: local)), at: 0) }
        _ = link.send(Mice.Msg(command: Mice.pinResponse, tlvs: tlvs))
        return ok
    }

    private func runRTP() {
        while true {
            guard let p = rtp.recv(timeout: 30) else { return }
            ts.rtp(p)
        }
    }

    // MARK: - RTSP, the sink's side

    private var conn: TCPConn!
    private var dec = WFD.Decoder()
    private var cseq = 0
    private var session: String?

    private func next(_ timeout: Double) -> WFD.Message? {
        let until = Date().addingTimeInterval(timeout)
        while true {
            do {
                if let m = try dec.next() { return m }
            } catch {
                note("bad RTSP: \(error)")
                return nil
            }
            let left = until.timeIntervalSinceNow
            if left <= 0 { return nil }
            switch conn.read(timeout: left) {
            case .data(let d): dec.feed(d)
            case .timeout: return nil
            case .closed:
                lock.withLock { rtspClosed = true }
                return nil
            }
        }
    }

    private func request(_ m: WFD.Message) -> WFD.Message? {
        cseq += 1
        var m = m.header("CSeq", String(cseq)).header("User-Agent", profile.agent)
        if let s = session { m = m.header("Session", s) }
        _ = conn.write(m.bytes)
        let id = cseq
        while let r = next(5) {
            if r.code != nil, r.cseq == id { return r }
            if r.code == nil { answer(r) }
        }
        note("no answer to \(m.method ?? "?")")
        return nil
    }

    private func reply(_ req: WFD.Message, _ code: Int = 200, body: String = "", _ extra: [(String, String)] = []) {
        var r = WFD.Message.response(code, code == 200 ? "OK" : "Error").header("CSeq", req.get("CSeq") ?? "0")
        for (k, v) in extra { r = r.header(k, v) }
        _ = conn.write(r.body(body).bytes)
    }

    private func expect(_ method: String) -> WFD.Message? {
        guard let m = next(5), m.method == method else {
            note("expected \(method)")
            return nil
        }
        return m
    }

    private func runRTSP(_ port: UInt16) {
        guard let c = try? TCPConn.connect(SockAddr(host: "127.0.0.1", port: port), timeout: 5) else {
            return note("cannot connect to RTSP")
        }
        conn = c
        // M1
        guard let m1 = expect("OPTIONS") else { return }
        if m1.get("Require") != "org.wfa.wfd1.0" { note("M1 without Require") }
        reply(m1, 200, [("Public", "org.wfa.wfd1.0, SET_PARAMETER, GET_PARAMETER")])
        // M2
        guard let m2 = request(.request("OPTIONS", "*").header("Require", "org.wfa.wfd1.0")) else { return }
        let pub = m2.get("Public") ?? ""
        for w in ["org.wfa.wfd1.0", "SETUP", "PLAY", "TEARDOWN", "GET_PARAMETER", "SET_PARAMETER"] where !pub.contains(w) {
            note("M2 Public without \(w)")
        }
        // M3, maybe twice
        var m3: WFD.Message?
        while true {
            guard let m = expect("GET_PARAMETER") else { return }
            let names = WFD.Params.parse(m.body).names
            lock.withLock { m3Asks.append(names) }
            for n in ["wfd_video_formats", "wfd_audio_codecs", "wfd_client_rtp_ports"] where !names.contains(n) {
                note("M3 without \(n)")
            }
            if profile.refusesUnknown && names.contains(where: { $0.hasPrefix("wfd2_") || $0.hasPrefix("microsoft_") }) {
                reply(m, 451)
                continue
            }
            m3 = m
            break
        }
        let names = WFD.Params.parse(m3!.body).names
        var caps = profile.caps.filter { names.contains($0.0) }
        caps.append(("wfd_client_rtp_ports", "RTP/AVP/UDP;unicast \(rtp.local!.port) 0 mode=play"))
        reply(m3!, body: WFD.Params(caps.filter { names.contains($0.0) }).body)
        // M4
        guard let m4m = expect("SET_PARAMETER") else { return }
        let p4 = WFD.Params.parse(m4m.body)
        lock.withLock {
            m4 = p4
            m4Problems = checkM4(p4)
        }
        reply(m4m)
        // M5
        guard let m5 = expect("SET_PARAMETER") else { return }
        if WFD.Params.parse(m5.body).get("wfd_trigger_method") != "SETUP" { note("M5 is not the SETUP trigger") }
        reply(m5)
        // M6, M7
        guard let r6 = request(.request("SETUP", "rtsp://127.0.0.1/wfd1.0/streamid=0")
            .header("Transport", "RTP/AVP/UDP;unicast;client_port=\(rtp.local!.port)")) else { return }
        lock.withLock { setupAnswer = r6 }
        let s = r6.get("Session") ?? ""
        if !s.contains("timeout=") { note("SETUP answer without a timeout") }
        if !(r6.get("Transport") ?? "").contains("server_port=") { note("SETUP answer without server_port") }
        session = r6.session
        guard let r7 = request(.request("PLAY", "rtsp://127.0.0.1/wfd1.0/streamid=0")), r7.code == 200 else {
            return note("PLAY refused")
        }
        if profile.multiView {
            _ = request(.request("SET_PARAMETER", "rtsp://localhost/wfd1.0").body("wfd_sec_view_mode: multi\r\n"))
        }
        serve()
    }

    private func checkM4(_ p: WFD.Params) -> [String] {
        var bad: [String] = []
        let r1 = p.get("wfd_video_formats"), r2 = p.get("wfd2_video_formats")
        if (r1 == nil) == (r2 == nil) { bad.append("not exactly one of R1 and R2 formats") }
        if let v = r1 ?? r2 {
            if v.contains(",") { bad.append("more than one tuple") }
            let f = v.split(separator: " ").map(String.init)
            let bits = { (s: String) in UInt64(s, radix: 16).map { $0.nonzeroBitCount } ?? -1 }
            let (prof, lvl, tables) = r2 == nil ? (f[2], f[3], [f[4], f[5], f[6]]) : (f[2], f[3], [f[4], f[5], f[6]])
            if bits(prof) != 1 { bad.append("profile bits") }
            if bits(lvl) != 1 { bad.append("level bits") }
            if tables.map(bits).reduce(0, +) != 1 { bad.append("mode bits") }
        }
        if p.get("wfd_audio_codecs") == nil && p.get("wfd2_audio_codecs") == nil { bad.append("no audio codec") }
        if p.get("wfd_content_protection") != "none" { bad.append("content protection") }
        if !(p.get("wfd_presentation_URL") ?? "").hasPrefix("rtsp://") { bad.append("presentation URL") }
        if p.get("wfd_client_rtp_ports").flatMap(WFD.rtpPort) != rtp.local!.port { bad.append("RTP port not echoed") }
        return bad
    }

    private func serve() {
        while true {
            let todo: [Cmd] = lock.withLock {
                defer { cmds = [] }
                return cmds
            }
            for c in todo {
                switch c {
                case .idr: _ = request(.request("SET_PARAMETER", "rtsp://localhost/wfd1.0").body("wfd_idr_request\r\n"))
                case .pause: _ = request(.request("PAUSE", "rtsp://127.0.0.1/wfd1.0/streamid=0"))
                case .play: _ = request(.request("PLAY", "rtsp://127.0.0.1/wfd1.0/streamid=0"))
                case .teardown:
                    lock.withLock { sentTeardown = true }
                    _ = request(.request("TEARDOWN", "rtsp://127.0.0.1/wfd1.0/streamid=0"))
                case .stopProjection:
                    let m = Mice.stopProjection(name: "Living room TV", id: [UInt8](repeating: 7, count: 16))
                    _ = lock.withLock { miceLink }?.send(m)
                }
            }
            guard let m = next(0.05) else {
                if lock.withLock({ rtspClosed }) { return }
                continue
            }
            if m.code == nil { answer(m) }
        }
    }

    /// The source's requests once playing.
    private func answer(_ m: WFD.Message) {
        switch m.method {
        case "GET_PARAMETER" where m.body.isEmpty:
            lock.withLock { keepalives += 1 }
            let s = m.get("Session") ?? ""
            if !s.hasPrefix(session ?? "?") || !s.contains("timeout=") {
                lock.withLock { keepaliveProblems.append(s) }
                return reply(m, 454)
            }
            reply(m, profile.refusesKeepalive ? 406 : 200)
        case "SET_PARAMETER":
            let p = WFD.Params.parse(m.body)
            lock.withLock { sets.append(p) }
            reply(m)
            if p.get("wfd_trigger_method") == "TEARDOWN" {
                lock.withLock { teardownTrigger = true }
                _ = request(.request("TEARDOWN", "rtsp://127.0.0.1/wfd1.0/streamid=0"))
            }
        default:
            reply(m, 501)
        }
    }
}

/// Reads the RTP and the transport stream in it, as a sink's demuxer would, and keeps what was wrong.
final class TSCheck: @unchecked Sendable {
    private let lock = NSLock()
    private var cc: [UInt16: UInt8] = [:]
    private var lastSeq: UInt16?
    private var pes: [UInt16: [UInt8]] = [:]
    private(set) var problems: [String] = []
    private(set) var pcrs = 0
    private(set) var pats = 0
    private(set) var pmts = 0
    private(set) var nulls = 0
    private(set) var videoPES: [[UInt8]] = []
    private(set) var audioPES: [[UInt8]] = []
    private(set) var datagrams = 0

    func read<T>(_ f: (TSCheck) -> T) -> T { lock.withLock { f(self) } }

    func rtp(_ p: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        datagrams += 1
        guard p.count >= 12, p[0] == 0x80, p[1] == 33 else { return problems.append("RTP header") }
        let seq = UInt16(p[2]) << 8 | UInt16(p[3])
        if let l = lastSeq, l &+ 1 != seq { problems.append("RTP seq \(l) -> \(seq)") }
        lastSeq = seq
        let body = Array(p[12...])
        guard body.count % TS.size == 0, body.count <= TS.size * TS.perRTP else { return problems.append("RTP size") }
        for i in stride(from: 0, to: body.count, by: TS.size) { packet(Array(body[i..<i + TS.size])) }
    }

    private func packet(_ p: [UInt8]) {
        guard p[0] == 0x47 else { return problems.append("sync") }
        let pid = UInt16(p[1] & 0x1f) << 8 | UInt16(p[2])
        let pusi = p[1] & 0x40 != 0
        let afc = (p[3] >> 4) & 3
        var at = 4
        if afc & 2 != 0 {
            let len = Int(p[4])
            if len > 0 && p[5] & 0x10 != 0 { pcrs += 1 }
            at = 5 + len
        }
        if pid == TS.nullPID { nulls += 1; return }
        if afc & 1 != 0 {
            let c = p[3] & 0x0f
            if let l = cc[pid], (l + 1) & 0x0f != c { problems.append("CC on \(pid)") }
            cc[pid] = c
        }
        guard afc & 1 != 0, at < TS.size else { return }
        let payload = Array(p[at...])
        switch pid {
        case TS.patPID, TS.pmtPID:
            let sec = Array(payload[(1 + Int(payload[0]))...])
            let len = (Int(sec[1] & 0x0f) << 8 | Int(sec[2])) + 3
            if TS.crc32(sec[0..<len]) != 0 { problems.append("PSI CRC") }
            if (sec[5] >> 1) & 0x1f != TS.psiVersion { problems.append("PSI version") }
            if pid == TS.patPID { pats += 1 } else { pmts += 1 }
        default:
            if pusi, let prev = pes[pid] { done(pid, prev) }
            if pusi { pes[pid] = payload } else { pes[pid, default: []] += payload }
            if pid == TS.audioPID, let a = pes[pid], a.count >= 6, a.count >= 6 + (Int(a[4]) << 8 | Int(a[5])) {
                done(pid, a)
                pes[pid] = nil
            }
        }
    }

    private func done(_ pid: UInt16, _ p: [UInt8]) {
        if pid == TS.videoPID { videoPES.append(p) } else if pid == TS.audioPID { audioPES.append(p) }
    }

    /// NAL unit types of a video PES (H.264).
    static func nals(_ pes: [UInt8]) -> [UInt8] {
        let es = Array(pes[(9 + Int(pes[8]))...])
        var out: [UInt8] = []
        var i = 0
        while i + 3 < es.count {
            if es[i] == 0, es[i + 1] == 0, es[i + 2] == 1 {
                out.append(es[i + 3] & 0x1f)
                i += 3
            }
            i += 1
        }
        return out
    }
}
