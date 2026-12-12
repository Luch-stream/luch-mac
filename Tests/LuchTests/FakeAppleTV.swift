// A fake AirPlay 2 device for the tests, a port of luchd's airplay/fake.rs and strict where real ones are: it answers
// `/info`, pairs the HomeKit way (transient; with a code it "shows" after `/pair-pin-start`; refusing as a Mac does for
// other people's devices), seals RTSP after pairing, takes `SETUP` of a session and of the streams (checking the keys a
// real one needs), opens the sound with the stream's key, asks the sender's clock, takes syncs, asks for a lost packet
// again, sends a `forceKeyFrame` on its events connection, and as a TV takes the picture on its TCP port: each 128-byte
// header checked, codec packets kept, frames opened with the key from the pairing and the header as AAD, heartbeats
// counted. As a "media first" TV it answers 455 to a mirroring SETUP without streams and to RECORD before the picture.
// The play queue (type 130, `/command`s) and `/photo` are taken too. As an "old way" receiver (XGIMI's APS, AirPlay
// 1 on its `_airplay._tcp` port, keyed by FairPlay) it takes `/play`, `/rate`, `/scrub` and `/stop` unpaired, answers
// anything else there with a bare 200 (no CSeq) as XGIMI's web server does, and its `/playback-info` says only
// `readyToPlay` 0; on a second port, its `_raop._tcp` one (`raopPort`), it is the old way's RTSP as luch-win's fake.rs
// has it: `/info`, the raw pair-setup and pair-verify (`X-Apple-PD: 1` checked; feature 27, `rawPairing`), FairPlay's
// `/fp-setup` (m1 checked, m2 of its own SAP, m3's exchange value checked, m4), the session's SETUP with `ekey`, `eiv`
// and `et` 32 (the key unwrapped and its HMAC checked), no `shk` anywhere, the picture opened with the stream's
// AES-CTR, the events plain; `endsAtOnce` mirroring sessions it ends after their first frame (a TV behind its
// screensaver). Everything it got is in its `Log`.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import LuchTV

final class FakeAppleTV: @unchecked Sendable {
    enum Pairing: Equatable {
        case transient
        /// Shows this code after `/pair-pin-start`; refuses a transient pairing with 470.
        case code(String)
        /// Refuses this sender: 403 to any pairing.
        case refuse
    }

    struct Config {
        var pairing: Pairing = .transient
        /// A TV (screen, links, photos, sound) or a speaker (sound only).
        var tv = true
        var mediaFirst = false
        /// An LG TV: answers the sound's SETUP only once its timing request is answered.
        var clockFirst = false
        /// Drop this sound packet (by its index) once and ask for it again.
        var lose: Int? = 5
        /// Takes `PUT /photo` (feature 1).
        var photo = true
        /// XGIMI's projector receiver: AirPlay 1's web server, no HomeKit pairing (its screen needs FairPlay).
        var oldWay = false
        /// The old way with the raw pairing (feature 27); without it, the key from `ekey` is used as it is.
        var rawPairing = true
        /// The FairPlay mode its m2 picks.
        var fpMode: UInt8 = 3
        /// The first this many mirroring sessions end after their first frame.
        var endsAtOnce = 0
        /// A TV that locks pair-setup out after a wrong code (HomeKit's backoff): every pair-setup M1 for this many
        /// seconds after it is answered with error 3 and this retry delay.
        var lockAfterWrong: UInt8?
        /// A code TV that says so in its `/info` (status flag 3); without it, as an LG says it: "pair once" (flag 9),
        /// a transient pairing refused with 470, the code shown after `/pair-pin-start`.
        var pinInInfo = true
        /// Locked out like that from its start for this many seconds (wrong codes before).
        var lockedAtStart: UInt8?
        /// The `statusFlags` its `/info` says instead of the pairing's own (an LG: 0x244, "pair once", no PIN bit).
        var flags: UInt64?
        /// A transient pair-setup is checked against its code, not refused with 470: its M3 with the fixed code is a
        /// wrong code, counted (and locking out) as one.
        var transientIsATry = false
        /// HomeKit's throttle as an LG keeps it (the 0.7.3 field log): each code shown (`/pair-pin-start`) and each
        /// wrong code is a try; after the nth try since the last pairing, pair-setup M1 is answered with a backoff for
        /// 2^(n-1) seconds (1, 2, 4, 8...). A pairing done starts it over.
        var throttle = false
        /// Another maker's TV (LG): feature bits 26 and 51 in `/info` and its announcement, and its `manufacturer`.
        var maker: String?
        /// A pairing step it gets wrong (AirPlayDevice.Fault): `/pair-pin-start`, M2, M4, M6, pair-verify's M2 or M4.
        var fault: AirPlayDevice.Fault?

        /// An LG webOS TV with AirPlay 2 (a 50UK6550PLD, as the field reports show it; luchd's `Config::lg`): "pair
        /// once" in its status flags and no PIN bit, a code shown on `/pair-pin-start`, a transient try taken as a
        /// wrong code, and HomeKit's doubling throttle. `locked`: it refuses tries that long from the start.
        static func lg(_ code: String, locked: UInt8? = nil) -> Config {
            var c = Config(pairing: .code(code), clockFirst: true)
            c.flags = 0x244
            c.transientIsATry = true
            c.throttle = true
            c.lockedAtStart = locked
            c.maker = "LG Electronics"
            return c
        }
    }

    final class Log: @unchecked Sendable {
        let lock = NSLock()
        var requests: [String] = []
        var pinShown = false
        /// Each `/pair-pin-start` (each a new code on the screen), each pair-setup M1 (and the transient ones), each
        /// wrong code at M3, and until when it refuses pair-setup (`Config.lockAfterWrong`).
        var pinStarts = 0
        var setupM1s = 0
        var transientM1s = 0
        var wrongCodes = 0
        /// Tries counted since the last pairing (`Config.throttle`).
        var tries = 0
        var lockedUntil: Double?

        /// A try counted by a throttling TV (`Config.throttle`): M1 waits 2^(n-1) s after the nth.
        func throttled() {
            tries += 1
            let until = Date().timeIntervalSince1970 + Double(1 << min(tries - 1, 16))
            lockedUntil = max(lockedUntil ?? until, until)
        }
        var paired: [AirPlayDevice.Controller] = []
        var setupSession: [String: Any]?
        var setupStream: [String: Any]?
        var setupVideo: [String: Any]?
        var audio: [UInt16: (UInt32, [UInt8])] = [:]
        var marked: [UInt16] = []
        var badPackets = 0
        var syncs: [[UInt8]] = []
        var resent: [UInt16] = []
        var timingAnswered = 0
        var volumes: [String] = []
        var eventAnswered = false
        var teardown = false
        var codecPackets: [([UInt8], [UInt8])] = []
        var frames: [([UInt8], [UInt8])] = []
        var heartbeats = 0
        var badFrames: [String] = []
        var commands: [[String: Any]] = []
        var photos: [[UInt8]] = []
        var plays: [[String: Any]] = []
        /// The old way: what came on its RTSP (RAOP) port, the raw pairing done, the media's key and IV.
        var rtspRequests: [String] = []
        var rawPaired = false
        var fair: (key: [UInt8], iv: [UInt8])?
        var fpSetups = 0
        /// Mirroring sessions (picture connections) so far, and the frames of each.
        var mirrorSessions = 0
        var sessionFrames: [Int] = []

        func framesOf(session n: Int) -> Int { n >= 1 && n <= sessionFrames.count ? sessionFrames[n - 1] : 0 }

        func with<T>(_ f: (Log) -> T) -> T { lock.withLock { f(self) } }
    }

    let cfg: Config
    let log = Log()
    let port: UInt16
    /// The old way's RTSP port (its `_raop._tcp` one); 0 otherwise.
    let raopPort: UInt16
    let id = Array("AA:BB:CC:00:11:22".utf8)
    private let seed = HAP.random(32)
    private let listener: TCPListener
    private let raopListener: TCPListener?
    private var stopped = false
    private var sockets: [AnyObject] = []
    private let lock = NSLock()

    var features: UInt64 {
        // As the MoGo announces it: "0x527FFFF7,0x1E".
        if cfg.oldWay { return 0x1E_527F_FFF7 }
        let other: UInt64 = cfg.maker == nil ? 0 : 1 << 26 | 1 << 51
        return other | (cfg.tv ? 1 | (cfg.photo ? 1 << 1 : 0) | 1 << 7 | 1 << 9 | 1 << 48 | 1 << 49 : 1 << 9 | 1 << 48)
    }

    init(_ cfg: Config = Config()) throws {
        self.cfg = cfg
        if let secs = cfg.lockedAtStart { log.lockedUntil = Date().timeIntervalSince1970 + Double(secs) }
        listener = try TCPListener(host: "127.0.0.1")
        port = listener.port
        raopListener = cfg.oldWay ? try TCPListener(host: "127.0.0.1") : nil
        raopPort = raopListener?.port ?? 0
        for (l, raop) in [(listener, false)] + (raopListener.map { [($0, true)] } ?? []) {
            Thread.detachNewThread { [weak self] in
                while let self, !self.isStopped {
                    guard let c = l.accept(timeout: 0.2) else { continue }
                    self.keep(c)
                    Thread.detachNewThread { Conn(fake: self, raop: raop).serve(c) }
                }
            }
        }
    }

    var isStopped: Bool { lock.withLock { stopped } }

    func keep(_ o: AnyObject) { lock.withLock { sockets.append(o) } }

    func stop() {
        let all = lock.withLock { () -> [AnyObject] in
            stopped = true
            return sockets
        }
        for s in all { (s as? TCPConn)?.close() }
    }

    func target(name: String = "Living room TV") -> AirPlayTarget {
        AirPlayTarget(name: name, host: "127.0.0.1", port: port, features: features, ourID: "02:11:22:33:44:55",
                      ourName: "Test Mac")
    }

    /// Waits up to `seconds` for `cond` on the log.
    func wait(_ seconds: Double = 5, _ cond: (Log) -> Bool) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if log.with(cond) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return log.with(cond)
    }

    /// The PCM of the sound packets opened, in order from the first.
    var pcm: [UInt8] {
        log.with { l in
            guard let first = l.audio.keys.first(where: { l.audio[$0 &- 1] == nil }) else { return [] }
            var out: [UInt8] = []
            var s = first
            while let (_, p) = l.audio[s] {
                out += p
                s &+= 1
            }
            return out
        }
    }

    /// Reads exactly `n` bytes (nil once closed).
    static func readExact(_ c: TCPConn, _ buf: inout [UInt8], _ n: Int) -> [UInt8]? {
        while buf.count < n {
            switch c.read(timeout: 5) {
            case .data(let d): buf += d
            case .timeout: continue
            case .closed: return nil
            }
        }
        let out = Array(buf[0..<n])
        buf.removeFirst(n)
        return out
    }

    final class Conn {
        let fake: FakeAppleTV
        var cfg: Config { fake.cfg }
        var log: Log { fake.log }
        let setup: AirPlayDevice.SetupServer
        let verify: AirPlayDevice.VerifyServer
        var chan: HAP.Channel?
        var secret: [UInt8]?
        var theirTiming: UInt16 = 0
        var theirControl: UInt16 = 0
        var events: TCPConn?
        var eventsChan: HAP.Channel?
        /// The old way's RTSP port; its raw pairing, its FairPlay SAP, the media's key and IV once `ekey` came.
        let raop: Bool
        let raw: AirPlayRawPairing.Server
        let fp: FairPlay.DeviceSap
        var fair: (key: [UInt8], iv: [UInt8])?
        /// AirPlay 1's web server (the old way's `_airplay._tcp` port).
        var web: Bool { cfg.oldWay && !raop }

        init(fake: FakeAppleTV, raop: Bool = false) {
            self.fake = fake
            self.raop = raop
            raw = AirPlayRawPairing.Server(seed: fake.seed)
            fp = FairPlay.DeviceSap(mode: fake.cfg.fpMode)
            var code = Array("0000".utf8)
            if case .code(let c) = fake.cfg.pairing { code = Array(c.utf8) }
            setup = AirPlayDevice.SetupServer(code: code, id: fake.id, seed: fake.seed)
            verify = AirPlayDevice.VerifyServer(id: fake.id, seed: fake.seed)
            setup.fault = fake.cfg.fault
            verify.fault = fake.cfg.fault
        }

        func serve(_ s: TCPConn) {
            var plain: [UInt8] = []
            while true {
                switch s.read(timeout: 0.5) {
                case .timeout:
                    if fake.isStopped { return }
                    continue
                case .closed: return
                case .data(let d):
                    if let c = chan {
                        guard let o = try? c.open(Array(d)) else { return }
                        plain += o
                    } else {
                        plain += d
                    }
                }
                while let (m, used) = (try? AirPlayRTSP.parse(plain)) ?? nil {
                    plain.removeFirst(used)
                    let (method, target) = m.method
                    log.with {
                        if raop { $0.rtspRequests.append("\(method) \(target)") } else { $0.requests.append("\(method) \(target)") }
                    }
                    let (code, body, sealAfter) = answer(m, method, target, s)
                    let reason = code == 200 ? "OK" : "Error"
                    // XGIMI's web server answers as HTTP, without CSeq.
                    let out = web ? AirPlayRTSP.write("HTTP/1.1 \(code) \(reason)", [("Server", "AirTunes/fake")], body)
                        : AirPlayRTSP.write("RTSP/1.0 \(code) \(reason)",
                                            [("CSeq", m.header("CSeq") ?? "0"), ("Server", "AirTunes/fake")], body)
                    guard s.write(Data(chan.map { $0.seal(out) } ?? out)) else { return }
                    if let k = sealAfter {
                        chan = HAP.Channel(secret: k, device: true)
                        secret = k
                    }
                    if method == "TEARDOWN" { log.with { $0.teardown = true } }
                }
            }
        }

        func plist(_ d: [String: Any]) -> [UInt8] { AirPlayRTSP.plist(d) }

        func answer(_ m: AirPlayRTSP.Message, _ method: String, _ target: String,
                    _ s: TCPConn) -> (Int, [UInt8], [UInt8]?) {
            if raop { return oldWayRTSP(m, method, target, s) }
            if cfg.oldWay { return oldWay(m, method, target) }
            switch (method, target) {
            case ("GET", "/info"):
                var flags: UInt64 = 0
                switch cfg.pairing {
                case .code: flags |= cfg.pinInInfo ? 1 << 3 : 1 << 9
                case .refuse: flags |= 1 << 9
                case .transient: break
                }
                if let f = cfg.flags { flags = f }
                if cfg.tv {
                    return (200, plist([
                        "statusFlags": flags, "name": "Living room TV", "model": "AppleTV14,1",
                        "manufacturer": cfg.maker ?? "Apple Inc.", "deviceID": "AA:BB:CC:00:11:22", "features": fake.features,
                        "initialVolume": -15.0,
                        "displays": [["widthPixels": 1280, "heightPixels": 720, "widthPixelsMax": 3840,
                                      "heightPixelsMax": 2160, "maxFPS": 60]],
                    ]), nil)
                }
                return (200, plist(["statusFlags": flags, "name": "Fake speaker", "model": "AudioAccessory5,1"]), nil)
            case ("POST", "/pair-pin-start") where cfg.fault == .pinStart:
                return (500, [], nil)
            case ("POST", "/pair-pin-start"):
                guard case .code = cfg.pairing else { return (403, [], nil) }
                log.with {
                    $0.pinShown = true
                    $0.pinStarts += 1
                    if cfg.throttle { $0.throttled() }
                }
                return (200, [], nil)
            case ("POST", "/pair-setup"):
                if cfg.pairing == .refuse { return (403, [], nil) }
                let items = (try? TLV8.read(m.body)) ?? []
                let transient = TLV8.get(items, TLV8.flags) == [0x10]
                if TLV8.get(items, TLV8.state) == [1] {
                    let until = log.with { l -> Double? in
                        l.setupM1s += 1
                        if transient { l.transientM1s += 1 }
                        return l.lockedUntil
                    }
                    let now = Date().timeIntervalSince1970
                    if let until, now < until {
                        // Its retry delay: what is left of the lockout, in whole seconds.
                        let left = UInt8(min(255, max(1, (until - now).rounded(.up))))
                        return (200, TLV8.write([(TLV8.state, [2]), (TLV8.error, [TLV8.errBackoff]), (0x08, [left])]), nil)
                    }
                }
                if transient && cfg.pairing != .transient && !cfg.transientIsATry { return (470, [], nil) }
                // A TV that takes a transient try as one with its code: the flag is not heard, the code is its own.
                let body = transient && cfg.transientIsATry
                    ? TLV8.write(items.filter { $0.type != TLV8.flags }.map { ($0.type, $0.value) }) : m.body
                let (out, controller) = setup.step(body)
                let o = (try? TLV8.read(out)) ?? []
                if TLV8.get(o, TLV8.state) == [4] && TLV8.get(o, TLV8.error) != nil {
                    log.with { l in
                        l.wrongCodes += 1
                        if cfg.throttle { l.throttled() }
                        if let secs = cfg.lockAfterWrong { l.lockedUntil = Date().timeIntervalSince1970 + Double(secs) }
                    }
                }
                if let c = controller {
                    log.with {
                        $0.paired.append(c)
                        $0.tries = 0
                    }
                }
                let done = TLV8.get(o, TLV8.state) == [4] && TLV8.get(o, TLV8.error) == nil && setup.transient
                return (200, out, done ? setup.key : nil)
            case ("POST", "/pair-verify"):
                let known = log.with { $0.paired }
                let out = verify.step(m.body, known: known)
                let k = verify.secret
                verify.secret = nil
                return (200, out, k)
            case ("SETUP", _):
                precondition(chan != nil, "SETUP before pairing sealed the connection")
                let p = m.plist ?? [:]
                let st = PL.dict(PL.array(p["streams"])?.first)
                switch PL.int(st?["type"]) {
                case 110: return (200, video(p), nil)
                case 130:
                    precondition(PL.int(st?["controlType"]) == 1)
                    precondition(PL.string(st?["channelID"])?.hasSuffix("-RCS-2") == true)
                    precondition(st?["clientUUID"] != nil && st?["clientTypeUUID"] != nil)
                    return (200, plist(["streams": [["type": 130, "streamID": 7]]]), nil)
                case 96:
                    for k in ["type", "ct", "shk", "spf", "sr", "audioFormat"] {
                        precondition(st?[k] != nil, "a stream without \(k)")
                    }
                    let shk = PL.data(st?["shk"])!
                    theirControl = UInt16(PL.int(st?["controlPort"])
                        ?? PL.int(PL.dict(PL.dict(st?["streamConnections"])?["streamConnectionTypeRTCP"])?["streamConnectionKeyPort"])
                        ?? 0)
                    log.with { $0.setupStream = p }
                    if cfg.clockFirst {
                        let ask = try! UDPSocket(host: "127.0.0.1")
                        ask.send([0x80, 0xd2] + [UInt8](repeating: 0, count: 30), to: SockAddr(host: "127.0.0.1", port: theirTiming))
                        if ask.recvFrom(timeout: 2) == nil { return (500, [], nil) }
                    }
                    var answer: [String: Any] = [:]
                    if let tp = PL.int(p["timingPort"]) {
                        for k in ["deviceID", "sessionUUID", "timingProtocol", "isScreenMirroringSession"] {
                            precondition(p[k] != nil, "a media-first SETUP without \(k)")
                        }
                        theirTiming = UInt16(tp)
                        log.with { $0.setupSession = p }
                        answer["eventPort"] = Int(openEvents())
                    }
                    let (data, control) = media(s.peer!.host, key: shk)
                    answer["streams"] = [["type": 96, "dataPort": Int(data), "controlPort": Int(control)]]
                    return (200, plist(answer), nil)
                default:
                    for k in ["deviceID", "sessionUUID", "timingPort", "timingProtocol"] {
                        precondition(p[k] != nil, "a session SETUP without \(k)")
                    }
                    if PL.bool(p["isScreenMirroringSession"]) == true {
                        if cfg.mediaFirst { return (455, [], nil) }
                        for k in ["sourceVersion", "macAddress", "osBuildVersion", "name"] {
                            precondition(p[k] != nil, "a mirroring SETUP without \(k)")
                        }
                    }
                    precondition(PL.string(p["timingProtocol"]) == "NTP")
                    theirTiming = UInt16(PL.int(p["timingPort"])!)
                    log.with { $0.setupSession = p }
                    return (200, plist(["eventPort": Int(openEvents()), "timingPort": 0]), nil)
                }
            case ("RECORD", _):
                if cfg.mediaFirst && log.with({ $0.setupVideo == nil }) { return (455, [], nil) }
                return (200, [], nil)
            case ("SET_PARAMETER", _):
                let v = String(decoding: m.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                log.with { $0.volumes.append(v) }
                return (200, [], nil)
            case ("POST", "/command"):
                precondition(m.header("X-Apple-StreamID") == "7", "a command off the remote-control stream")
                let inner = PL.data(PL.dict(m.plist?["params"])?["data"])!
                let c = AirPlayRTSP.unplist(inner)!
                command(c)
                log.with { $0.commands.append(c) }
                return (200, [], nil)
            case ("PUT", "/photo"):
                guard cfg.photo else { return (404, [], nil) }
                log.with { $0.photos.append(m.body) }
                return (200, [], nil)
            case ("POST", "/play"):
                log.with { $0.plays.append(m.plist ?? [:]) }
                return (200, [], nil)
            case ("POST", "/feedback"), ("TEARDOWN", _), ("POST", "/stop"):
                return (200, [], nil)
            case ("POST", let t) where t.hasPrefix("/rate?") || t.hasPrefix("/scrub?"):
                return (200, [], nil)
            default:
                return (404, [], nil)
            }
        }

        /// XGIMI's AirPlay 1 (APS, 2026-12-06): `/play` with a binary plist plays, `/rate`, `/scrub` and `/stop` are
        /// taken, `/playback-info` says only `readyToPlay` 0 throughout, as an XML plist; no pairing of any kind.
        func oldWay(_ m: AirPlayRTSP.Message, _ method: String, _ target: String) -> (Int, [UInt8], [UInt8]?) {
            switch (method, target) {
            case ("POST", "/play"):
                guard m.header("Content-Type") == AirPlayRTSP.bplist, let p = m.plist else { return (400, [], nil) }
                log.with { $0.plays.append(p) }
                return (200, [], nil)
            case ("GET", "/playback-info"):
                let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">\n<dict>\n"
                    + "<key>readyToPlay</key>\n<integer>0</integer>\n<key>uuid</key>\n<string>(null)</string>\n"
                    + "</dict>\n</plist>\n"
                return (200, Array(xml.utf8), nil)
            case ("POST", "/stop"):
                return (200, [], nil)
            case ("POST", let t) where t.hasPrefix("/rate?") || t.hasPrefix("/scrub?"):
                return (200, [], nil)
            default:
                // Its pairing is FairPlay's, on its RAOP port: nothing here pairs; anything else gets a bare 200.
                return (200, [], nil)
            }
        }

        /// The old way's RTSP (luch-win's fake.rs, UxPlay's handlers): plain throughout, keyed by FairPlay.
        func oldWayRTSP(_ m: AirPlayRTSP.Message, _ method: String, _ target: String,
                        _ s: TCPConn) -> (Int, [UInt8], [UInt8]?) {
            switch (method, target) {
            case ("GET", "/info"):
                return (200, plist([
                    "statusFlags": 4, "name": "Projector", "model": "AppleTV3,2", "sourceVersion": "220.68",
                    "features": cfg.rawPairing ? 0x1E_5A7F_FFF7 : 0x1E_527F_FFF7,
                    "displays": [["widthPixels": 1280, "heightPixels": 720, "maxFPS": 30]],
                ]), nil)
            case ("POST", "/pair-setup"):
                guard cfg.rawPairing else { return (404, [], nil) }
                guard let out = try? raw.setup(m.body) else { return (400, [], nil) }
                return (200, out, nil)
            case ("POST", "/pair-verify"):
                precondition(m.header("X-Apple-PD") == "1", "a raw pair-verify without X-Apple-PD")
                guard let out = try? raw.verify(m.body) else { return (470, [], nil) }
                if raw.secret != nil { log.with { $0.rawPaired = true } }
                return (200, out, nil)
            case ("POST", "/fp-setup"):
                precondition(m.header("X-Apple-ET") == "32", "fp-setup without X-Apple-ET: 32")
                do {
                    switch m.body.count {
                    case 16: return (200, try fp.m2(m.body), nil)
                    case 164:
                        let m4 = try fp.m4(m.body)
                        log.with { $0.fpSetups += 1 }
                        return (200, m4, nil)
                    default: return (400, [], nil)
                    }
                } catch {
                    preconditionFailure("fp-setup: \(error)")
                }
            case ("SETUP", _):
                let p = m.plist ?? [:]
                let st = PL.dict(PL.array(p["streams"])?.first)
                switch PL.int(st?["type"]) {
                case 110: return (200, video(p), nil)
                case 96:
                    precondition(st?["shk"] == nil, "the old way's sound has no key of its own on the plain connection")
                    let data = try! UDPSocket(host: "127.0.0.1")
                    let control = try! UDPSocket(host: "127.0.0.1")
                    fake.keep(data)
                    fake.keep(control)
                    log.with { $0.setupStream = p }
                    return (200, plist(["streams": [["type": 96, "dataPort": Int(data.local!.port),
                                                     "controlPort": Int(control.local!.port)]]]), nil)
                default:
                    for k in ["deviceID", "sessionUUID", "timingPort", "timingProtocol", "ekey", "eiv", "et"] {
                        precondition(p[k] != nil, "an old way's session SETUP without \(k)")
                    }
                    precondition(PL.int(p["et"]) == 32)
                    let ekey = PL.data(p["ekey"])!, eiv = PL.data(p["eiv"])!
                    precondition(eiv.count == 16)
                    let raw = try! fp.unwrap(ekey)
                    let f = (key: FairPlay.streamKey(raw, secret: self.raw.secret), iv: eiv)
                    fair = f
                    theirTiming = UInt16(PL.int(p["timingPort"])!)
                    log.with {
                        $0.setupSession = p
                        $0.fair = f
                    }
                    return (200, plist(["eventPort": Int(openEvents()), "timingPort": 0]), nil)
                }
            case ("RECORD", _), ("POST", "/feedback"), ("TEARDOWN", _), ("GET_PARAMETER", _):
                return (200, [], nil)
            case ("SET_PARAMETER", _):
                let v = String(decoding: m.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                log.with { $0.volumes.append(v) }
                return (200, [], nil)
            default:
                return (404, [], nil)
            }
        }

        /// The events port: once the sender connects, a `forceKeyFrame` (a TV), then what `tell` sends.
        func openEvents() -> UInt16 {
            let l = try! TCPListener(host: "127.0.0.1")
            let port = l.port
            // The old way's events come plain.
            let ch = raop ? nil : HAP.Channel.events(secret: secret!, device: true)
            Thread.detachNewThread { [self] in
                guard let c = l.accept(timeout: 5) else { return }
                fake.keep(c)
                events = c
                eventsChan = ch
                let first = cfg.tv ? plist(["type": "forceKeyFrame"]) : []
                let out = AirPlayRTSP.write("POST /command RTSP/1.0", [("CSeq", "1")], first)
                _ = c.write(Data(ch?.seal(out) ?? out))
                var plain: [UInt8] = []
                while true {
                    switch c.read(timeout: 0.5) {
                    case .timeout:
                        if fake.isStopped { return }
                    case .closed: return
                    case .data(let d):
                        guard let o = ch == nil ? Array(d) : try? ch?.open(Array(d)) else { return }
                        plain += o
                        while let (m, used) = (try? AirPlayRTSP.parse(plain)) ?? nil {
                            plain.removeFirst(used)
                            if m.code == 200 { log.with { $0.eventAnswered = true } }
                        }
                    }
                }
            }
            return port
        }

        private var cseq = 1

        /// Sends `e` on the events connection as the play queue's (inside `params.data`).
        func tell(_ e: [String: Any]) {
            guard let c = events, let ch = eventsChan else { return }
            cseq += 1
            let body = plist(["params": ["data": Data(plist(e))]])
            _ = c.write(Data(ch.seal(AirPlayRTSP.write("POST /command RTSP/1.0", [("CSeq", "\(cseq)"),
                ("Content-Type", AirPlayRTSP.bplist)], body))))
        }

        func command(_ c: [String: Any]) {
            func state(_ name: String, _ pos: Double) -> [String: Any] {
                ["type": "playbackState", "name": name, "params": ["position": pos, "duration": 10.0, "rate": 1.0]]
            }
            switch PL.string(c["type"]) {
            case "insertPlayQueueItem":
                let item = PL.dict(c["item"])!
                for k in ["uuid", "Content-Location", "mediaType", "clientBundleID"] {
                    precondition(item[k] != nil, "an item without \(k)")
                }
                tell(["type": "playbackState", "name": "loading"])
            case "setRate":
                tell(state((PL.double(c["rate"]) ?? 0) > 0 ? "playing" : "paused", 1))
            case "seek":
                precondition(PL.int(PL.dict(c["time"])?["timescale"]) == 1_000_000_000)
            case "stop":
                tell(state("stopped", 0))
            case "playbackInfo":
                tell(["kind": "response", "messageID": c["messageID"] ?? 0,
                      "info": ["playbackState": "playing", "position": 4.0, "duration": 10.0, "rate": 1.0]])
            default: break
            }
        }

        /// The picture's SETUP: checked as a TV checks it, and a TCP port where the picture is read and checked.
        func video(_ p: [String: Any]) -> [UInt8] {
            let st = PL.dict(PL.array(p["streams"])?.first)!
            for k in ["streamConnectionID", "latencyMs", "timestampInfo"] {
                precondition(st[k] != nil, "a picture SETUP without \(k)")
            }
            let id = PL.u64(st["streamConnectionID"])!
            log.with { $0.setupVideo = p }
            // The old way: no shk on the plain connection, eiv as shiv, one AES-CTR keystream of the session's key.
            var ctr: FairPlay.Ctr?
            var key: [UInt8] = []
            if let f = fair {
                precondition(st["shk"] == nil, "no shk on the old way's plain connection")
                precondition(PL.data(st["shiv"]) == f.iv, "the old way's shiv is eiv")
                let (k, iv) = FairPlay.videoKeys(f.key, id: id)
                ctr = FairPlay.Ctr(key: k, iv: iv)
            } else {
                for k in ["shk", "shiv"] { precondition(PL.data(st[k])?.count == 16, "\(k) is 16 bytes") }
                key = AirPlayScreen.pictureKey(secret!, streamID: id)
            }
            let l = try! TCPListener(host: "127.0.0.1")
            let port = l.port
            let endsAtOnce = cfg.endsAtOnce
            let (ctr0, key0) = (ctr, key)
            Thread.detachNewThread { [fake, log] in
                var ctr = ctr0
                let key = key0
                guard let c = l.accept(timeout: 5) else { return }
                fake.keep(c)
                let session = log.with { l -> Int in
                    l.mirrorSessions += 1
                    l.sessionFrames.append(0)
                    return l.mirrorSessions
                }
                var buf: [UInt8] = []
                var n: UInt64 = 0
                while let h = FakeAppleTV.readExact(c, &buf, 128) {
                    let len = Int(h[0]) | Int(h[1]) << 8 | Int(h[2]) << 16 | Int(h[3]) << 24
                    guard let body = FakeAppleTV.readExact(c, &buf, len) else { return }
                    log.with { l in
                        switch h[4] {
                        case 0:
                            if h[6] != 0 || h[7] != 0 || h[40..<48].contains(where: { $0 != 0 }) {
                                l.badFrames.append("a frame header")
                            }
                            if var c = ctr {
                                var au = body
                                c.apply(&au)
                                ctr = c
                                // A frame that opened: AVCC units whose lengths add up.
                                var at = 0
                                while at + 4 <= au.count { at += 4 + Int(AirPlayRTP.u32(au, at)) }
                                if at == au.count { l.frames.append((h, au)) } else { l.badFrames.append("frame \(n) does not open") }
                            } else if let au = try? HAP.open(key, HAP.le(n), aad: h, body) {
                                l.frames.append((h, au))
                            } else {
                                l.badFrames.append("frame \(n) does not open")
                            }
                            l.sessionFrames[session - 1] += 1
                            n += 1
                        case 1:
                            if ![0x16, 0x1e].contains(h[6]) || h[7] != 1 { l.badFrames.append("a codec header") }
                            l.codecPackets.append((h, body))
                        case 2 where len == 0 && h[6] == 0x1e:
                            l.heartbeats += 1
                        default:
                            l.badFrames.append("a packet of type \(h[4])")
                        }
                    }
                    // A TV behind its screensaver ends the picture at once.
                    if session <= endsAtOnce, log.with({ $0.framesOf(session: session) }) >= 1 {
                        c.close()
                        return
                    }
                }
            }
            return plist(["streams": [["type": 110, "dataPort": Int(port)]]])
        }

        /// Data and control sockets; what comes is checked and logged. The sender's clock is asked a few times.
        func media(_ peer: String, key: [UInt8]) -> (UInt16, UInt16) {
            let data = try! UDPSocket(host: "127.0.0.1")
            let control = try! UDPSocket(host: "127.0.0.1")
            let timing = try! UDPSocket(host: "127.0.0.1")
            fake.keep(data)
            fake.keep(control)
            fake.keep(timing)
            let theirControl = SockAddr(host: peer, port: theirControl)
            let lose = cfg.lose
            Thread.detachNewThread { [fake, log] in
                var first: UInt16?
                var lost = false
                while !fake.isStopped {
                    guard let p = data.recv(timeout: 0.3) else { continue }
                    let seq = AirPlayRTP.u16(p, 2)
                    let f = first ?? seq
                    first = f
                    if let lose, Int(seq &- f) == lose, !lost {
                        lost = true
                        control.send([0x80, 0xd5, 0, 1] + AirPlayRTP.be16(seq) + AirPlayRTP.be16(1), to: theirControl)
                        continue
                    }
                    FakeAppleTV.takeAudio(log, p, key)
                }
            }
            Thread.detachNewThread { [fake, log] in
                while !fake.isStopped {
                    guard let (p, _) = control.recvFrom(timeout: 0.3), p.count >= 4 else { continue }
                    switch p[1] & 0x7f {
                    case 0x54: log.with { $0.syncs.append(p) }
                    case 0x56:
                        let inner = Array(p[4...])
                        log.with { $0.resent.append(AirPlayRTP.u16(inner, 2)) }
                        FakeAppleTV.takeAudio(log, inner, key)
                    default: break
                    }
                }
            }
            let to = SockAddr(host: peer, port: theirTiming)
            Thread.detachNewThread { [log] in
                for i in 0..<5 {
                    var req = [UInt8](repeating: 0, count: 32)
                    req[0] = 0x80
                    req[1] = 0xd2
                    req.replaceSubrange(2..<4, with: AirPlayRTP.be16(UInt16(i + 7)))
                    req.replaceSubrange(24..<32, with: [UInt8](repeating: UInt8(i), count: 8))
                    timing.send(req, to: to)
                    if let (b, _) = timing.recvFrom(timeout: 2), b.count == 32, b[1] == 0xd3,
                       Array(b[8..<16]) == [UInt8](repeating: UInt8(i), count: 8) {
                        log.with { $0.timingAnswered += 1 }
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            return (data.local!.port, control.local!.port)
        }
    }

    static func takeAudio(_ log: Log, _ p: [UInt8], _ key: [UInt8]) {
        let seq = AirPlayRTP.u16(p, 2)
        let time = AirPlayRTP.u32(p, 4)
        let pcm = try? AirPlayRTP.open(p, key: key)
        log.with { l in
            if p[1] == 0xe0 { l.marked.append(seq) }
            if let pcm { l.audio[seq] = (time, pcm) } else { l.badPackets += 1 }
        }
    }
}
