// AirPlay screen mirroring from this Mac, Luch's own sender (docs/other-tvs.md, "AirPlay"): this screen and its sound
// on an Apple TV or an AirPlay 2 TV that pairs the HomeKit way, ported from luchd's airplay/screen.rs (tvpipe's sender
// spec, the "HAP profile"):
//
// 1. the link (AirPlayLink: `/info`, a pairing, the RTSP sealed);
// 2. `SETUP` of the session (`isScreenMirroringSession`, NTP timing with our timing port), the events connection,
//    `GET /info` again for the screen (`displays`), `RECORD` (after the streams when it answers 455); a device that
//    refuses this order (400, 405, 406, 415, 455, 501) gets the session's keys with the sound's `SETUP`;
// 3. `SETUP` of the sound (type 96, verbatim ALAC, our ChaCha20 key in `shk`) and of the picture (type 110), which
//    answers a TCP port;
// 4. on that connection each frame behind a 128-byte header: a codec packet before each new SPS/PPS, then every access
//    unit sealed under a key from the pairing's secret, the header as AAD; a heartbeat each second, `POST /feedback`
//    every 2 s; a frame the network cannot take yet is dropped and a keyframe asked for;
// 5. the sound as RTP to the device's data port with a sync each second (AirPlaySound);
// 6. the end: `TEARDOWN` with an empty dictionary (an LG restarts its AirPlay service on one without a body).
//
// A device of the old way (XGIMI's projectors: no HomeKit pairing, FairPlay SAP) gets the same session on a link
// FairPlay keyed (AirPlayLink.fairPlay, luch-win's screen.rs): the RTSP and the events plain, `ekey`, `eiv` and `et` 32
// at the session's root, no `shk` in the sound's descriptor and no sound sent, `eiv` as the picture's `shiv`, the frames
// under one AES-128-CTR keystream (FairPlay.Ctr). Luch sends it stills this way (AirPlayStill.showOldWay); its screen
// is still macOS's to mirror.
//
// It is a MirrorLink, so LuchEngine's TVMirror feeds it from the same capture and VideoToolbox encoder as a Cast or
// Miracast TV: H.264 at the device's canvas, HEVC only when asked (Settings) and the device takes it (feature 42).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import SystemConfiguration

public final class AirPlayMirror: MirrorLink, @unchecked Sendable {
    public struct Options: Sendable {
        /// The latency profile: "" for the automatic one, "low", "normal", "wireless" or a number of ms.
        public var latency: String
        /// HEVC when the device takes it (feature 42) and this Mac encodes it.
        public var hevc: Bool
        /// A size asked for (the screen's shape), else the device's canvas.
        public var size: (Int, Int)?
        /// With this Mac's sound.
        public var audio: Bool
        /// The frame rate to capture at (at most the device's).
        public var fps: Int

        public init(latency: String = "", hevc: Bool = false, size: (Int, Int)? = nil, audio: Bool = true, fps: Int = 60) {
            self.latency = latency
            self.hevc = hevc
            self.size = size
            self.audio = audio
            self.fps = fps
        }

        /// `LUCH_AIRPLAY_LATENCY` and `LUCH_AIRPLAY_HEVC=1`, as on Linux, over what the app chose.
        public func withEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Options {
            var o = self
            if let l = env["LUCH_AIRPLAY_LATENCY"] { o.latency = l }
            if env["LUCH_AIRPLAY_HEVC"] == "1" { o.hevc = true }
            return o
        }
    }

    public let picture: MirrorPicture?
    public let sound: MirrorSound?
    /// A keyframe the TV asked for before anyone listened (its events come as soon as the session is set up, before
    /// `start` returns) is asked for again of the first listener, once.
    public var onKeyframe: (() -> Void)? {
        get { lock.withLock { keyframe } }
        set {
            let missed = lock.withLock { () -> Bool in
                keyframe = newValue
                defer { if newValue != nil { keyframeMissed = false } }
                return newValue != nil && keyframeMissed
            }
            if missed { newValue?() }
        }
    }
    public var onEnd: ((String) -> Void)? {
        get { lock.withLock { end } }
        set { lock.withLock { end = newValue } }
    }
    /// "paired", "transient", or the old way's "fairplay" ("fairplay+pairing").
    public let how: String
    public let canvasLabel: String
    let latency: AirPlayScreen.Latency
    let codec: AirPlayScreen.Codec
    let size: (Int, Int)

    private let link: AirPlayLink
    private let name: String
    private let audioURI: String
    private var events: AirPlayEvents?
    private let data: TCPConn
    private let timing: UDPSocket
    private let control: UDPSocket?
    private let soundData: UDPSocket?
    private let theirControl: SockAddr?
    private let clock: AirPlayRTP.Clock
    private let soundFormat: AirPlayScreen.Sound?
    private let soundKey: [UInt8]

    private let lock = NSLock()
    private var keyframe: (() -> Void)?
    private var keyframeMissed = false
    private var end: ((String) -> Void)?
    private var ended: (reason: String, detail: String)?
    private var packer: AirPlayScreen.Packer
    private var seal: AirPlayScreen.Sealer
    private var lastTime: UInt64 = 0
    private var started = false
    private var soundOut: AirPlaySoundOut?
    private var lastEvent: String?
    private var level = 50.0
    private var muted = false
    private let queue = WriteQueue(limit: 6)
    private var n = Numbers()

    struct Numbers {
        var frames = 0, idrs = 0, bytes = 0, dropped = 0, askedIDR = 0, feedback = 0, feedbackFailed = 0
        var timingAsks = 0
        var counted = (at: now(), frames: 0, bytes: 0)
        var fps = 0.0, mbps = 0.0
    }

    /// Codes that mean "the other order of SETUPs" (tvpipe §4.1, §4.6).
    static func wantsOtherOrder(_ code: Int) -> Bool { [400, 405, 406, 415, 455, 501].contains(code) }

    static func refused(_ code: Int, _ what: String, _ t: AirPlayTarget) -> AirPlayFail {
        if code == 401 {
            return .refused("it asks for its AirPlay password once more for the session, which Luch does not send: "
                            + "turn the password off for this Mac")
        }
        return codeFail(code, what, homeOnly: t.homeOnly)
    }

    /// Whether the interface is Wi-Fi (the latency profile follows it).
    public static func isWireless(_ interface: UInt32) -> Bool {
        #if os(macOS)
        var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard interface != 0, if_indextoname(interface, &buf) != nil else { return false }
        let bsd = String(cString: buf)
        let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return all.contains {
            SCNetworkInterfaceGetBSDName($0) as String? == bsd
                && SCNetworkInterfaceGetInterfaceType($0) == kSCNetworkInterfaceTypeIEEE80211
        }
        #else
        // iOS has no SCNetworkInterface; AirPlay mirroring is not done by this app anyway.
        return false
        #endif
    }

    static func randomID() -> UInt64 { HAP.random(8).reduce(0) { $0 << 8 | UInt64($1) } >> 1 }

    /// Sets the session up on a paired `link`: everything up to the picture's TCP connection. `step` says how far.
    public static func start(_ link: AirPlayLink, options o: Options,
                             step: (MirrorStep) -> Void = { _ in }) throws -> AirPlayMirror {
        do {
            return try AirPlayMirror(link, options: o, step: step)
        } catch {
            link.close()
            throw AirPlayFail.from(error)
        }
    }

    private init(_ link: AirPlayLink, options o: Options, step: (MirrorStep) -> Void) throws {
        let t = link.target
        let c = link.rtsp
        let info = link.info
        let features = link.features
        guard AirPlayDNS.has(features, AirPlayDNS.screenBit) else {
            throw AirPlayFail.other("it takes no screen mirroring, only sound")
        }
        let model = PL.string(info["model"]) ?? ""
        let maker = PL.string(info["manufacturer"]) ?? ""
        let lg = maker.lowercased() == "lg" || maker.lowercased().hasPrefix("lg ")
        let local = c.local.host
        let timing = try UDPSocket(host: local, tos: 48 << 2, interface: t.interface)
        let timingPort = timing.local?.port ?? 0
        let clock = AirPlayRTP.Clock()
        // An LG TV asks our time during the setup and answers no SETUP until it has it.
        let early = AirPlayEarlyClock(timing, clock)
        defer { early.stop() }
        let (audioID, videoID) = (Self.randomID(), Self.randomID())
        let audioURI = "rtsp://\(c.peer.host):\(c.peer.port)/\(audioID)"
        let videoURI = "rtsp://\(c.peer.host):\(c.peer.port)/\(videoID)"
        let sessionUUID = UUID().uuidString.lowercased()
        let bplist = AirPlayRTSP.bplist
        func sessionKeys(mediaFirst: Bool) -> [String: Any] {
            var d: [String: Any] = [
                "deviceID": t.ourID, "macAddress": t.ourID, "sessionUUID": sessionUUID, "sourceVersion": "980.71.1",
                "isScreenMirroringSession": true, "timingProtocol": "NTP", "timingPort": Int(timingPort),
                "osBuildVersion": "13F69", "model": "Mac", "name": t.ourName,
            ]
            if !mediaFirst {
                d["updateSessionRequest"] = false
                d["combinedGetInfoWithControlSetup"] = true
            }
            // The old way: our key, wrapped by FairPlay, at the root of the SETUP that makes the session.
            if let f = link.fair { d.merge(f.root) { _, new in new } }
            return d
        }
        step(.offering)
        // 1. The session (control first; a device that refuses it wants it with the sound's SETUP).
        var r = try c.request("SETUP", audioURI, type: bplist, body: AirPlayRTSP.plist(sessionKeys(mediaFirst: false)))
        var mediaFirst = false
        var first: [String: Any]?
        if r.code == 200 {
            first = r.plist ?? [:]
        } else if Self.wantsOtherOrder(r.code) {
            mediaFirst = true
        } else {
            throw Self.refused(r.code, "the mirroring SETUP", t)
        }
        var said = SessionAnswer(first ?? [:])
        var events = said.events.flatMap { AirPlayEvents.connect(link, port: $0) }
        // 2. The screen: in the SETUP's answer, else from /info now that a session exists.
        var screenInfo = PL.dict(first?["info"]).flatMap { AirPlayScreen.Canvas.known($0) ? $0 : nil }
        if screenInfo == nil && !mediaFirst { screenInfo = try Self.refreshInfo(c, t) }
        // 3. RECORD early, unless the device wants it after the streams (455).
        var recordPending = !said.skipRecord && mediaFirst
        if !said.skipRecord && !mediaFirst {
            let code = try Self.record(c, audioURI, sessionUUID)
            if code == 455 { recordPending = true } else if code != 200 { throw Self.refused(code, "RECORD", t) }
        }
        let codec: AirPlayScreen.Codec = o.hevc && AirPlayDNS.has(features, AirPlayDNS.hevc) ? .hevc : .h264
        let latency = AirPlayScreen.Latency.pick(o.latency, wireless: Self.isWireless(t.interface), lg: lg, audio: o.audio)
        // 4. The sound, set up even without sound (the picture's session wants it), in the layout the device has.
        let format = AirPlayScreen.Sound.of(screenInfo ?? info, features: features)
        let control = try UDPSocket(host: local, tos: 48 << 2, interface: t.interface)
        let controlPort = control.local?.port ?? 0
        let akey = HAP.random(32)
        let lead = Int(latency.audioSamples)
        func descriptor(_ layoutS: Bool) -> [String: Any] {
            let s = format ?? .alac
            var d: [String: Any] = [
                "type": 96, "streamConnectionID": Int(audioID), "ct": s.ct, "spf": AirPlayRTP.frames,
                "sr": Int(AirPlayRTP.rate), "audioFormat": Int(s.format), "audioMode": "default", "usingScreen": true,
                "latencyMin": latency.fixedAudio ? lead : 0, "latencyMax": lead, "redundantAudio": 2,
            ]
            // The old way keys the sound with the session's key (`ekey`): no key of its own on the plain connection.
            if link.fair == nil { d["shk"] = Data(akey) }
            if layoutS {
                d["isMedia"] = false
                d["supportsDynamicStreamID"] = true
                d["streamConnections"] = [
                    "streamConnectionTypeRTP": ["streamConnectionKeyUseStreamEncryptionKey": true],
                    "streamConnectionTypeRTCP": ["streamConnectionKeyPort": Int(controlPort)],
                ]
            } else {
                d["controlPort"] = Int(controlPort)
            }
            return d
        }
        func audioSetup(_ layoutS: Bool) -> [UInt8] {
            var body = mediaFirst ? sessionKeys(mediaFirst: true) : [:]
            body["streams"] = [descriptor(layoutS)]
            return AirPlayRTSP.plist(body)
        }
        var layoutS = AirPlayDNS.has(features, 59)
        r = try c.request("SETUP", audioURI, type: bplist, body: audioSetup(layoutS))
        if Self.wantsOtherOrder(r.code) {
            layoutS.toggle()
            r = try c.request("SETUP", audioURI, type: bplist, body: audioSetup(layoutS))
        }
        guard r.code == 200 else { throw Self.refused(r.code, "the sound's SETUP", t) }
        let answer = r.plist ?? [:]
        if mediaFirst {
            said = SessionAnswer(answer)
            recordPending = !said.skipRecord
            if events == nil { events = said.events.flatMap { AirPlayEvents.connect(link, port: $0) } }
            screenInfo = try Self.refreshInfo(c, t)
        }
        let st = PL.dict(PL.array(answer["streams"])?.first)
        func port(_ kind: String, _ flat: String) -> UInt16? {
            PL.port(PL.dict(PL.dict(st?["streamConnections"])?[kind])?["streamConnectionKeyPort"])
                ?? PL.port(st?[flat])
        }
        var soundData: UDPSocket?
        var theirControl: SockAddr?
        if link.fair != nil && o.audio {
            // Its sound would go under AES-CBC (luch-win's screen.rs): not done here, macOS mirrors its screen.
            log("airplay: \(t.name) is keyed the old way: the picture goes without sound")
        }
        if o.audio, link.fair == nil, format != nil, let dp = port("streamConnectionTypeRTP", "dataPort") {
            let s = try UDPSocket(host: local, tos: 48 << 2, interface: t.interface)
            try s.connect(SockAddr(host: c.peer.host, port: dp))
            soundData = s
            // Without a control port of its own, the one after the data port (none after 65535).
            guard let cp = port("streamConnectionTypeRTCP", "controlPort") ?? (dp < .max ? dp + 1 : nil) else {
                throw AirPlayFail.other("the sound's SETUP: no control port")
            }
            theirControl = SockAddr(host: c.peer.host, port: cp)
        } else if o.audio && format == nil {
            log("airplay: \(t.name) takes AAC sound only: the picture goes without sound")
        }
        // 5. The picture: its placeholders `shk` and `shiv` are the control keys' first bytes (nothing is keyed by
        // them without FairPlay); its key comes from the pairing. The old way: `eiv` as `shiv`, no `shk` (it would
        // show the key on the plain connection); the key comes from the session's.
        func ck(_ info: String) -> Data { Data(HAP.derive(salt: "Control-Salt", info: info, link.secret).prefix(16)) }
        var vd: [String: Any] = [
            "type": 110, "streamConnectionID": Int(videoID), "latencyMs": latency.videoMs,
            "timestampInfo": ["SubSu", "BePxT", "AfPxT", "BefEn", "EmEnc"].map { ["name": $0] },
        ]
        if let f = link.fair {
            vd["shiv"] = Data(f.eiv)
        } else {
            vd["shk"] = ck("Control-Write-Encryption-Key")
            vd["shiv"] = ck("Control-Read-Encryption-Key")
        }
        let video: [String: Any] = ["streams": [vd]]
        r = try c.request("SETUP", videoURI, type: bplist, body: AirPlayRTSP.plist(video))
        guard r.code == 200 else { throw Self.refused(r.code, "the picture's SETUP", t) }
        let va = r.plist ?? [:]
        guard let dataPort = PL.port(PL.dict(PL.array(va["streams"])?.first)?["dataPort"]) else {
            throw AirPlayFail.other("the picture's SETUP: no data port")
        }
        if events == nil, let ep = PL.port(va["eventPort"]) {
            events = AirPlayEvents.connect(link, port: ep)
        }
        step(.connecting)
        let data: TCPConn
        do {
            data = try TCPConn.connect(SockAddr(host: c.peer.host, port: dataPort), timeout: 5,
                                       interface: t.interface)
        } catch {
            throw AirPlayFail.other("it does not open the picture's connection")
        }
        // A small send buffer keeps the queue (and so the delay) short on a slow network.
        var buf: Int32 = 64 * 1024
        setsockopt(data.fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        if recordPending {
            let code = try Self.record(c, audioURI, sessionUUID)
            guard code == 200 else { throw Self.refused(code, "RECORD", t) }
        }
        let canvas = AirPlayScreen.Canvas.known(screenInfo) ? AirPlayScreen.Canvas.of(screenInfo!, features: features)
            : AirPlayScreen.Canvas.of(info, features: features)
        let size = canvas.size(asked: o.size)

        self.link = link
        name = t.name
        self.audioURI = audioURI
        self.events = events
        self.data = data
        self.timing = timing
        self.clock = clock
        self.control = soundData == nil ? nil : control
        self.soundData = soundData
        self.theirControl = theirControl
        soundFormat = soundData == nil ? nil : format
        soundKey = akey
        self.latency = latency
        self.codec = codec
        self.size = size
        how = link.how
        canvasLabel = "\(canvas.width)x\(canvas.height)"
        packer = AirPlayScreen.Packer(codec: codec, size: size)
        if let f = link.fair {
            let (key, iv) = FairPlay.videoKeys(f.key, id: videoID)
            seal = .fairPlay(FairPlay.Ctr(key: key, iv: iv))
        } else {
            seal = .pairing(AirPlayScreen.FrameSeal(key: AirPlayScreen.pictureKey(link.secret, streamID: videoID)))
        }
        let fps = min(o.fps, max(canvas.maxFPS, 30))
        picture = MirrorPicture(codec: codec.mime, width: size.0, height: size.1, fps: fps,
                                kbps: min(AirPlayMirror.kbps(size.0, size.1, fps), 20_000))
        sound = soundData == nil ? nil : .pcm(frameMs: 5)
        if let tp = said.timing { askTheirClock(tp) }
        if soundData != nil, let db = AirPlayScreen.startVolume(model: model, maker: maker, features: features,
                                                                 initial: PL.double(info["initialVolume"])) {
            level = AirPlayScreen.level(db: db)
            muted = db <= -144
            _ = try? c.request("SET_PARAMETER", audioURI, type: "text/parameters",
                               body: Array(String(format: "volume: %.6f\r\n", db).utf8))
        }
        log("airplay: mirroring to \(t.name) (\(how), \(size.0)x\(size.1) on a \(canvasLabel) screen, \(codec.mime), "
            + "\(latency.name) \(latency.videoMs)/\(latency.audioMs) ms, sound \(soundFormat?.rawValue ?? "none"))")
        startThreads()
    }

    /// About as many bits as the screen needs at this size (H.264 at Luch's quality), the TV's Wi-Fi in mind.
    static func kbps(_ w: Int, _ h: Int, _ fps: Int) -> Int {
        max(4_000, Int(Double(w * h) * Double(fps) * 0.1 / 1000))
    }

    struct SessionAnswer {
        var events: UInt16?
        /// The device's timing port: it wants the sender to start the clock exchange.
        var timing: UInt16?
        var skipRecord = false

        init(_ p: [String: Any]) {
            func port(_ k: String) -> UInt16? { PL.port(p[k]) }
            events = port("eventPort")
            timing = port("timingPort")
            skipRecord = PL.bool(p["skipRecord"]) ?? false
        }
    }

    static func refreshInfo(_ c: AirPlayRTSP.Client, _ t: AirPlayTarget) throws -> [String: Any]? {
        let r = try c.request("GET", "/info")
        if r.code == 401 { throw refused(401, "/info", t) }
        return r.code == 200 ? r.plist : nil
    }

    static func record(_ c: AirPlayRTSP.Client, _ uri: String, _ session: String) throws -> Int {
        try c.request("RECORD", uri, headers: [("Session", session), ("Range", "npt=0-"),
                                               ("RTP-Info", "seq=0;rtptime=0")]).code
    }

    /// Receivers of the AirServer kind want the sender to start the clock exchange: three requests to their port.
    private func askTheirClock(_ port: UInt16) {
        let to = SockAddr(host: link.rtsp.peer.host, port: port)
        for seq in 1...3 {
            var req = [UInt8](repeating: 0, count: 32)
            req[0] = 0x80
            req[1] = 0xd2
            req.replaceSubrange(2..<4, with: AirPlayRTP.be16(UInt16(seq)))
            req.replaceSubrange(24..<32, with: AirPlayRTP.be64(clock.now()))
            timing.send(req, to: to)
        }
    }

    // MARK: - media

    public func video(_ annexB: Data, key: Bool, ptsUS: UInt64) {
        let ask: (() -> Void)? = lock.withLock {
            guard ended == nil, let p = packer.pack(Array(annexB)) else { return nil }
            var time = AirPlayScreen.pictureTime(clock, us: ptsUS, leadMs: latency.videoMs)
            if time <= lastTime { time = lastTime + 1 }
            lastTime = time
            // A full queue: the network is slower than the picture; this frame goes, and an IDR repairs it.
            if queue.count + (p.config == nil ? 1 : 2) > queue.limit {
                n.dropped += 1
                return keyframe
            }
            if let cfg = p.config {
                queue.put(AirPlayScreen.codecHeader(payload: cfg.count, time: time, size: size, codec: codec) + cfg)
            }
            let pkt = seal.frame(idr: p.idr, time: time, p.unit)
            n.bytes += pkt.count
            n.frames += 1
            if p.idr { n.idrs += 1 }
            queue.put(pkt)
            if !started {
                started = true
                log("airplay: the first picture went to \(name)")
            }
            return nil
        }
        ask?()
    }

    public func audio(_ frame: Data, ptsUS: UInt64) {
        lock.withLock {
            guard ended == nil, started, let s = soundOut else { return }
            s.take(Array(frame), us: ptsUS)
        }
    }

    // MARK: - the session's threads

    private var live: Bool { lock.withLock { ended == nil } }

    private func startThreads() {
        if let d = soundData, let f = soundFormat, let tc = theirControl, let control {
            soundOut = AirPlaySoundOut(kind: .mirror(format: f, leadMs: latency.audioMs), key: soundKey, clock: clock,
                                       send: { d.send($0) }, sendSync: { control.send($0, to: tc) })
            // Resend requests come to our control port from the device.
            Thread.detachNewThread { [weak self] in
                while let self, self.live {
                    guard let (req, from) = control.recvFrom(timeout: 0.3), from.host == self.link.rtsp.peer.host else {
                        continue
                    }
                    for a in self.lock.withLock({ self.soundOut?.answer(req) ?? [] }) { control.send(a, to: from) }
                }
            }
        }
        // One writer for the picture's connection, whole packets in order.
        Thread.detachNewThread { [weak self] in
            guard let q = self?.queue, let data = self?.data else { return }
            while let p = q.take() {
                guard data.write(Data(p)) else {
                    self?.finish("error", "the device stopped taking the picture (the network or the device stalled)")
                    return
                }
            }
        }
        // The device sends nothing on it; its end is the session's end.
        Thread.detachNewThread { [weak self] in
            guard let data = self?.data else { return }
            while true {
                switch data.read(timeout: 0.5) {
                case .data: continue
                case .timeout:
                    guard self?.live == true else { return }
                case .closed:
                    guard let self else { return }
                    let detail = self.lock.withLock { self.lastEvent }.map { "the device ended the mirroring (it said \($0))" }
                    self.finish("receiver", detail ?? "the device ended the mirroring (on its remote, or another device took it over)")
                    return
                }
            }
        }
        // The device asks our clock.
        Thread.detachNewThread { [weak self] in
            guard let timing = self?.timing, let clock = self?.clock else { return }
            while let self, self.live {
                guard let (req, from) = timing.recvFrom(timeout: 0.3) else { continue }
                if let reply = AirPlayRTP.timingReply(req, received: clock.now(), now: clock.now()) {
                    timing.send(reply, to: from)
                    self.lock.withLock { self.n.timingAsks += 1 }
                }
            }
        }
        // Its requests: a keyframe wanted, what it says before it ends.
        if let ev = events {
            Thread.detachNewThread { [weak self] in
                while let self, self.live {
                    switch ev.next(timeout: 0.5) {
                    case .timeout: continue
                    case .closed: return
                    case .message(let m):
                        guard let kind = AirPlayEvents.body(m).flatMap({ PL.string($0["type"]) }) else { continue }
                        if kind == "forceKeyFrame" {
                            let k = self.lock.withLock { () -> (() -> Void)? in
                                self.n.askedIDR += 1
                                if self.keyframe == nil { self.keyframeMissed = true }
                                return self.keyframe
                            }
                            k?()
                        } else {
                            log("airplay: \(self.name) said \(kind)")
                            self.lock.withLock { self.lastEvent = kind }
                        }
                    }
                }
            }
        }
        // Each second a heartbeat (once the picture runs), a sync and the numbers; `/feedback` every 2 s.
        Thread.detachNewThread { [weak self] in
            var tick = 0
            while let self, self.live {
                Thread.sleep(forTimeInterval: 1)
                tick += 1
                let running = self.lock.withLock { () -> Bool in
                    self.soundOut?.sync()
                    self.count()
                    return self.started
                }
                if running { self.queue.put(AirPlayScreen.heartbeat()) }
                if tick % 2 == 0 {
                    do {
                        let r = try self.link.rtsp.request("POST", "/feedback")
                        self.lock.withLock {
                            if r.code == 200 { self.n.feedback += 1 } else { self.n.feedbackFailed += 1 }
                        }
                    } catch {
                        guard self.live else { return }
                        self.finish("gone", "the device went away: \((error as? TVError)?.message ?? "\(error)")")
                        return
                    }
                }
            }
        }
    }

    /// Frames and bits a second since the last count. Under the lock.
    private func count() {
        let secs = max(0.001, now() - n.counted.at)
        n.fps = Double(n.frames - n.counted.frames) / secs
        n.mbps = Double(n.bytes - n.counted.bytes) * 8 / secs / 1e6
        n.counted = (now(), n.frames, n.bytes)
    }

    /// The end, once: why, as a receiver's `stop` says it ("sender", "receiver", "gone" or "error") and in words.
    private func finish(_ reason: String, _ detail: String) {
        let (tell, said) = lock.withLock { () -> (((String) -> Void)?, String?) in
            guard ended == nil else { return (nil, nil) }
            ended = (reason, detail)
            return (end ?? { _ in }, lastEvent)
        }
        guard let tell else { return }
        queue.close()
        if reason == "sender" {
            // One TEARDOWN with an empty dictionary; an Apple TV may close the connection instead of answering.
            _ = try? link.rtsp.request("TEARDOWN", audioURI, type: AirPlayRTSP.bplist, body: AirPlayRTSP.plist([:]))
        }
        events?.close()
        data.close()
        link.close()
        log("airplay: mirroring to \(name) ended (\(reason)): \(detail)")
        if reason != "sender" { tell(reason == "receiver" && said == nil ? "receiver" : detail) }
    }

    public func stop() {
        finish("sender", "stopped")
    }

    /// The volume: a level 0-100, a step of 5, or muted; the device's answer.
    public func setVolume(level l: Double? = nil, step: Double? = nil, muted m: Bool? = nil) throws -> (Double, Bool) {
        let (db, out) = lock.withLock { () -> (Double, (Double, Bool)) in
            if let l { (level, muted) = (min(100, max(0, l)), false) }
            if let step { (level, muted) = (min(100, max(0, level + 5 * step)), false) }
            if let m { muted = m }
            return (AirPlayScreen.db(level: level, muted: muted), (level, muted))
        }
        let r = try link.rtsp.request("SET_PARAMETER", audioURI, type: "text/parameters",
                                      body: Array(String(format: "volume: %.6f\r\n", db).utf8))
        guard r.code == 200 else { throw TVError("it answered the volume with \(r.code)") }
        return out
    }

    public func stats() -> [String: Any] {
        lock.withLock {
            var v: [String: Any] = [
                "way": "airplay-mirror", "pairing": how, "codec": codec == .h264 ? "h264" : "hevc",
                "res": "\(size.0)x\(size.1)", "canvas": canvasLabel, "latency": latency.name,
                "video_lead_ms": latency.videoMs, "audio_lead_ms": latency.audioMs, "delay_ms": latency.videoMs,
                "fps": (n.fps * 10).rounded() / 10, "mbps": (n.mbps * 10).rounded() / 10, "frames": n.frames,
                "idrs": n.idrs, "dropped": n.dropped, "keyframes_asked": n.askedIDR, "feedback": n.feedback,
                "feedback_failed": n.feedbackFailed, "timing_asks": n.timingAsks,
                "sound": soundFormat?.rawValue ?? NSNull(), "sound_packets": Int(soundOut?.packets ?? 0),
                "sound_stale": soundOut?.stale ?? 0, "retransmits": soundOut?.resent ?? 0,
                "volume": ["level": Int(level.rounded()), "muted": muted],
            ]
            if let e = ended { v["ended"] = ["reason": e.reason, "detail": e.detail] }
            return v
        }
    }
}

/// Whole packets for one writer thread, at most `limit` waiting.
final class WriteQueue: @unchecked Sendable {
    let limit: Int
    private let cond = NSCondition()
    private var items: [[UInt8]] = []
    private var closed = false

    init(limit: Int) { self.limit = limit }

    var count: Int { cond.withLock { items.count } }

    /// Queued even past the limit (a heartbeat, a codec packet with its frame): the caller checks `count` first.
    func put(_ p: [UInt8]) {
        cond.withLock {
            guard !closed else { return }
            items.append(p)
            cond.signal()
        }
    }

    /// The next packet; nil once closed.
    func take() -> [UInt8]? {
        cond.lock()
        defer { cond.unlock() }
        while items.isEmpty && !closed { cond.wait() }
        return closed ? nil : items.removeFirst()
    }

    func close() {
        cond.withLock {
            closed = true
            cond.broadcast()
        }
    }
}
