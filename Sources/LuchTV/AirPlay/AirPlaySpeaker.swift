// This Mac's sound alone on an AirPlay device (a HomePod, an AirPlay 2 speaker, a TV as a speaker), as luchd's
// airplay/session.rs plays it: after the link, `SETUP` of the session (our timing port, NTP timing), the events
// connection, `RECORD`, then `SETUP` of a realtime stream (type 96, 16-bit PCM at 44.1 kHz, our key in `shk`, our
// control port), which answers the device's data and control ports; then packets, a sync each second and
// `POST /feedback` every 2 s; `TEARDOWN` at the end. Each frame plays `delayMs` after it was captured here: the syncs
// say which RTP time plays at which moment of our clock, and the device follows our clock by asking it.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public final class AirPlaySpeaker: MirrorLink, @unchecked Sendable {
    /// How long after its capture each frame plays (`LUCH_AIRPLAY_DELAY_MS` overrides it, as on Linux): the shortest
    /// realtime buffer senders ask for (250 ms) and a margin for the capture and Wi-Fi.
    public static let defaultDelayMs = 500

    public static func delay(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Int {
        env["LUCH_AIRPLAY_DELAY_MS"].flatMap { Int($0) }.map { min(max($0, 50), 5000) } ?? defaultDelayMs
    }

    public let picture: MirrorPicture? = nil
    public let sound: MirrorSound? = .pcm(frameMs: 5)
    public var onKeyframe: (() -> Void)?
    public var onEnd: ((String) -> Void)? {
        get { lock.withLock { end } }
        set { lock.withLock { end = newValue } }
    }
    public let how: String

    private let link: AirPlayLink
    private let name: String
    private let data: UDPSocket
    private let control: UDPSocket
    private let timing: UDPSocket
    private let theirControl: SockAddr
    private var events: AirPlayEvents?
    private let clock: AirPlayRTP.Clock
    private let lock = NSLock()
    private var end: ((String) -> Void)?
    private var ended: (reason: String, detail: String)?
    private var out: AirPlaySoundOut!
    private let delayMs: Int
    private var level = 50.0
    private var muted = false
    private var timingAsks = 0
    private var feedback = 0

    /// Sets the stream up on a paired `link`. `resample`: the sound given is the capture's 48 kHz (else 44.1 kHz,
    /// big endian, as a test gives it).
    public static func start(_ link: AirPlayLink, delayMs: Int = delay(), resample: Bool = true) throws -> AirPlaySpeaker {
        do {
            return try AirPlaySpeaker(link, delayMs: delayMs, resample: resample)
        } catch {
            link.close()
            throw AirPlayFail.from(error)
        }
    }

    private init(_ link: AirPlayLink, delayMs: Int, resample: Bool) throws {
        let t = link.target
        let c = link.rtsp
        guard AirPlayDNS.has(link.features, AirPlayDNS.audio) else { throw AirPlayFail.other("it plays no sound sent to it") }
        let local = c.local.host
        timing = try UDPSocket(host: local, tos: 48 << 2, interface: t.interface)
        clock = AirPlayRTP.Clock()
        // An LG TV asks our time during the setup and answers no SETUP until it has it.
        let early = AirPlayEarlyClock(timing, clock)
        defer { early.stop() }
        control = try UDPSocket(host: local, tos: 48 << 2, interface: t.interface)
        data = try UDPSocket(host: local, tos: 48 << 2, interface: t.interface)
        let shk = HAP.random(32)
        let body: [String: Any] = [
            "deviceID": t.ourID, "macAddress": t.ourID, "sessionUUID": UUID().uuidString,
            "timingPort": Int(timing.local?.port ?? 0), "timingProtocol": "NTP", "name": t.ourName, "model": "Mac",
            "osName": "macOS", "sourceVersion": "550.10", "isMultiSelectAirPlay": true,
            "groupContainsGroupLeader": false, "senderSupportsRelay": false, "statsCollectionEnabled": false,
        ]
        var r = try c.request("SETUP", type: AirPlayRTSP.bplist, body: AirPlayRTSP.plist(body))
        guard r.code == 200 else { throw codeFail(r.code, "SETUP", homeOnly: t.homeOnly) }
        if let ep = PL.port(r.plist?["eventPort"]) { events = AirPlayEvents.connect(link, port: ep) }
        r = try c.request("RECORD")
        guard r.code == 200 else { throw codeFail(r.code, "RECORD", homeOnly: t.homeOnly) }
        let stream: [String: Any] = ["streams": [[
            "audioFormat": Int(AirPlayScreen.fmtPCM), "audioMode": "default", "controlPort": Int(control.local?.port ?? 0),
            "ct": 1, "isMedia": true, "latencyMax": 88200, "latencyMin": 11025, "shk": Data(shk),
            "spf": AirPlayRTP.frames, "sr": Int(AirPlayRTP.rate), "type": 96, "supportsDynamicStreamID": false,
            "streamConnectionID": Int(c.sessionID),
        ] as [String: Any]]]
        r = try c.request("SETUP", type: AirPlayRTSP.bplist, body: AirPlayRTSP.plist(stream))
        guard r.code == 200 else { throw codeFail(r.code, "SETUP of the stream", homeOnly: t.homeOnly) }
        let s = PL.dict(PL.array(r.plist?["streams"])?.first)
        guard let dp = PL.port(s?["dataPort"]) else { throw AirPlayFail.other("SETUP of the stream: no data port") }
        // Without a control port of its own (the syncs go there), the one after the data port, as for mirroring.
        guard let cp = PL.port(s?["controlPort"]) ?? (dp < .max ? dp + 1 : nil) else {
            throw AirPlayFail.other("SETUP of the stream: no control port")
        }
        try data.connect(SockAddr(host: c.peer.host, port: dp))
        theirControl = SockAddr(host: c.peer.host, port: cp)
        self.link = link
        name = t.name
        how = link.how
        self.delayMs = delayMs
        let (data, control, tc) = (data, control, theirControl)
        out = AirPlaySoundOut(kind: .realtime(delayMs: delayMs), key: shk, clock: clock, resample: resample,
                              ssrc: c.sessionID, send: { data.send($0) }, sendSync: { control.send($0, to: tc) })
        log("airplay: playing sound on \(t.name) (\(how), \(delayMs) ms after capture)")
        startThreads()
    }

    public func video(_ annexB: Data, key: Bool, ptsUS: UInt64) {}

    public func audio(_ frame: Data, ptsUS: UInt64) {
        lock.withLock {
            guard ended == nil else { return }
            out.take(Array(frame), us: ptsUS)
        }
    }

    private var live: Bool { lock.withLock { ended == nil } }

    private func startThreads() {
        Thread.detachNewThread { [weak self] in
            guard let timing = self?.timing, let clock = self?.clock else { return }
            while let self, self.live {
                guard let (req, from) = timing.recvFrom(timeout: 0.3) else { continue }
                if let reply = AirPlayRTP.timingReply(req, received: clock.now(), now: clock.now()) {
                    timing.send(reply, to: from)
                    self.lock.withLock { self.timingAsks += 1 }
                }
            }
        }
        Thread.detachNewThread { [weak self] in
            guard let control = self?.control else { return }
            while let self, self.live {
                guard let (req, from) = control.recvFrom(timeout: 0.3) else { continue }
                for a in self.lock.withLock({ self.out.answer(req) }) { control.send(a, to: from) }
            }
        }
        if let ev = events {
            Thread.detachNewThread { [weak self] in
                while let self, self.live {
                    switch ev.next(timeout: 0.5) {
                    case .message(let m): log("airplay: \(self.name): event \(m.start)")
                    case .timeout: continue
                    case .closed: return
                    }
                }
            }
        }
        Thread.detachNewThread { [weak self] in
            var tick = 0
            while let self, self.live {
                Thread.sleep(forTimeInterval: 1)
                tick += 1
                self.lock.withLock { self.out.sync() }
                guard tick % 2 == 0 else { continue }
                do {
                    let r = try self.link.rtsp.request("POST", "/feedback")
                    guard r.code == 200 else {
                        self.finish("receiver", "the device ended the session (\(r.code))")
                        return
                    }
                    self.lock.withLock { self.feedback += 1 }
                } catch {
                    guard self.live else { return }
                    self.finish("gone", "the device went away: \((error as? TVError)?.message ?? "\(error)")")
                    return
                }
            }
        }
    }

    private func finish(_ reason: String, _ detail: String) {
        let tell: ((String) -> Void)? = lock.withLock {
            guard ended == nil else { return nil }
            ended = (reason, detail)
            return end ?? { _ in }
        }
        guard let tell else { return }
        if reason == "sender" { _ = try? link.rtsp.request("TEARDOWN") }
        events?.close()
        link.close()
        log("airplay: sound on \(name) ended (\(reason)): \(detail)")
        if reason != "sender" { tell(reason == "receiver" ? "receiver" : detail) }
    }

    public func stop() { finish("sender", "stopped") }

    /// The volume: a level 0-100, a step of 5, or muted.
    public func setVolume(level l: Double? = nil, step: Double? = nil, muted m: Bool? = nil) throws -> (Double, Bool) {
        let (db, out) = lock.withLock { () -> (Double, (Double, Bool)) in
            if let l { (level, muted) = (min(100, max(0, l)), false) }
            if let step { (level, muted) = (min(100, max(0, level + 5 * step)), false) }
            if let m { muted = m }
            return (AirPlayScreen.db(level: level, muted: muted), (level, muted))
        }
        let r = try link.rtsp.request("SET_PARAMETER", type: "text/parameters",
                                      body: Array(String(format: "volume: %.6f\r\n", db).utf8))
        guard r.code == 200 else { throw TVError("it answered the volume with \(r.code)") }
        return out
    }

    public func stats() -> [String: Any] {
        lock.withLock {
            var v: [String: Any] = [
                "way": "airplay-audio", "pairing": how, "delay_ms": delayMs, "packets": Int(out.packets),
                "retransmits": out.resent, "timing_asks": timingAsks, "feedback": feedback,
                "volume": ["level": Int(level.rounded()), "muted": muted],
            ]
            if let e = ended { v["ended"] = ["reason": e.reason, "detail": e.detail] }
            return v
        }
    }
}
