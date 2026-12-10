// This screen on a TV with Google Cast and no Luch app (Chromecast, Google TV, Android TV): Cast Streaming, the way
// Chrome mirrors a tab, as luchd's cast_stream/mod.rs does it. Over CASTV2 we launch the mirroring receiver (app
// `0F5096E8`; `85CDB22F` for sound only), OFFER the streams this Mac can encode and read the ANSWER (the UDP port,
// the streams taken, the receiver's limits); the media then goes as RTP over UDP, each frame encrypted, with RTCP both
// ways (CastSender). The sound is Opus when the TV takes it, else AAC-LC with ADTS headers, encoded here from PCM.
//
// References: Open Screen's `cast/streaming` (Chromium, BSD-3-Clause) for the wire formats and the sender's rules,
// and castctl (MIT) for what real Google TV and Sony receivers took: payload types 96/127, `supportedAppTypes` in the
// LAUNCH, "Playing" within about a second at a playout delay of 100 ms.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto
import Security

public final class CastMirror: MirrorLink, @unchecked Sendable {
    public static let mirroringApp = "0F5096E8"
    public static let audioApp = "85CDB22F"
    /// Where a session's playout delay starts: what castctl found Google TV and BRAVIA receivers keep up with.
    public static let defaultDelayMs = 100
    /// Packets per burst before a short pause, so a big key frame does not overflow the Wi-Fi queue.
    static let burst = 16
    static let burstGapUS: UInt32 = 250

    /// The playout delay a session starts at (ms): `LUCH_CAST_DELAY_MS`, else `preferred` (the app's setting), else
    /// the default; 1...5000.
    public static func startDelay(preferred: Int? = nil,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> Int {
        let ms = environment["LUCH_CAST_DELAY_MS"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            ?? preferred.flatMap { $0 > 0 ? $0 : nil } ?? defaultDelayMs
        return min(max(ms, 1), CastOffer.maxDelayMs)
    }

    /// The sound's codecs offered, best first: Opus, then AAC. `LUCH_CAST_SOUND` (`aac` or `opus`) offers one alone,
    /// to try the other on a TV that takes both.
    static func soundOffer(audio: Bool, aac: Bool,
                           environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        guard audio else { return [] }
        switch environment["LUCH_CAST_SOUND"] {
        case "aac" where aac: return [CastOffer.aac]
        case "opus": return [CastOffer.opus]
        default: return aac ? [CastOffer.opus, CastOffer.aac] : [CastOffer.opus]
        }
    }

    public let device: Device
    public let picture: MirrorPicture?
    public let sound: MirrorSound?
    public var onKeyframe: (() -> Void)? {
        get { lock.withLock { keyframe } }
        set { lock.withLock { keyframe = newValue } }
    }
    public var onEnd: ((String) -> Void)? {
        get { lock.withLock { end } }
        set { lock.withLock { end = newValue } }
    }

    let video: CastSender?
    let audio: CastSender?
    private let aac: AACEncoder?
    private let ch: CastV2.Channel
    private let app: String
    private let appSession: String
    private let transport: String
    private let udp: UDPLink
    private let lock = NSLock()
    private var keyframe: (() -> Void)?
    private var end: ((String) -> Void)?
    private var ended: String?
    private let aacLock = NSLock()

    /// Launches the mirroring receiver on `d`, offers `want` with playout delay `delayMs`, and opens what the TV
    /// takes. `aac`: offer AAC after Opus for a TV without Opus.
    public static func start(_ d: Device, want: MirrorWant, delayMs: Int = startDelay(), aac: Bool = true,
                             step: (MirrorStep) -> Void = { _ in }) throws -> CastMirror {
        let soundOnly = want.codecs.isEmpty
        let app = soundOnly ? audioApp : mirroringApp
        step(.launching)
        let l = try CastV2.launch(d, app: app, extra: ["supportedAppTypes": ["WEB"]])
        do {
            step(.offering)
            return try CastMirror(d, launched: l, app: app, want: want, delayMs: delayMs, aac: aac)
        } catch {
            close(l.ch, appSession: l.appSession, transport: l.transport)
            throw error
        }
    }

    private init(_ d: Device, launched l: CastV2.Launched, app: String, want: MirrorWant, delayMs: Int, aac: Bool) throws {
        device = d
        ch = l.ch
        self.app = app
        appSession = l.appSession
        transport = l.transport
        var streams: [CastOffer.Stream] = []
        let mimes = want.codecs.filter { CastOffer.codecName($0) != nil } + Self.soundOffer(audio: want.audio, aac: aac)
        for mime in mimes {
            // 31 bits, as Chrome's: some receivers read SSRCs as signed.
            streams.append(CastOffer.Stream(index: streams.count, mime: mime, ssrc: Self.random32() >> 1,
                                            key: Self.random(16), mask: Self.random(16)))
        }
        let offered = MirrorPicture(codec: want.codecs.first ?? "", width: want.width, height: want.height, fps: want.fps,
                                    kbps: want.kbps)
        let seq = Int(Self.random32() >> 1)
        guard ch.send(l.transport, CastOffer.namespace,
                      CastOffer.offer(seq: seq, streams: streams, picture: offered, delayMs: delayMs)) else {
            throw TVError("the Chromecast went away")
        }
        let until = now() + 10
        var reply: Result<CastOffer.Answer, TVError>?
        while reply == nil {
            guard now() < until else { throw TVError("the TV did not answer the stream offer") }
            reply = CastOffer.answer(try ch.message(within: until - now()), seq: seq)
        }
        let answer = try reply!.get()
        // Of what it took, ours in the order offered: the best first.
        func taken(_ video: Bool) -> CastOffer.Stream? {
            streams.first { s in s.video == video && answer.taken.contains { $0.index == s.index } }
        }
        let (v, a) = (taken(true), taken(false))
        if !want.codecs.isEmpty && v == nil {
            throw TVError("the TV took none of the pictures offered (\(want.codecs.joined(separator: ", ")))")
        }
        if want.codecs.isEmpty && a == nil { throw TVError("the TV did not take the sound (Opus or AAC)", code: "NO_SOUND") }
        let size = fitPicture(want.width, want.height, into: answer.maxSize)
        let kbps = answer.maxBps.map { min(want.kbps, $0 / 1000) } ?? want.kbps
        // At least 1 ms whatever the TV said: a sender's delay goes into unsigned times.
        let delay = max(1, answer.maxDelayMs.map { min(delayMs, $0) } ?? delayMs)
        picture = v.map { MirrorPicture(codec: $0.mime, width: size.0, height: size.1, fps: want.fps, kbps: kbps) }

        let udp = try UDPLink(host: d.address, port: answer.udpPort, interface: d.interface)
        self.udp = udp
        let transmit: ([[UInt8]]) -> Void = { packets in
            for (i, p) in packets.enumerated() {
                if i > 0 && i % Self.burst == 0 { usleep(Self.burstGapUS) }
                udp.send(p)
            }
        }
        video = v.map { CastSender(.init($0, delayMs: delay), rtpBase: Self.random32(), transmit: transmit) }
        let isAAC = a?.mime == CastOffer.aac
        let encoder = isAAC ? AACEncoder() : nil
        audio = (isAAC && encoder == nil) ? nil
            : a.map { CastSender(.init($0, delayMs: delay), rtpBase: Self.random32(), transmit: transmit) }
        self.aac = encoder
        sound = audio == nil ? nil : isAAC ? .pcm(frameMs: 5) : .opus(frameMs: 5)
        video?.onKeyframe = { [weak self] in self?.onKeyframe?() }
        log("cast-stream: \(d.name) on UDP \(answer.udpPort): \(picture.map { "\($0.codec) \($0.width)x\($0.height) at \($0.kbps) kbit/s" } ?? "no picture"), "
            + "\(sound == nil ? "no sound" : isAAC ? "AAC" : "Opus"), playout delay \(delay) ms")
        startThreads()
    }

    static func random(_ n: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return b
    }

    static func random32() -> UInt32 { random(4).reduce(0) { $0 << 8 | UInt32($1) } }

    // MARK: - media

    public func video(_ annexB: Data, key: Bool, ptsUS: UInt64) {
        video?.send([UInt8](annexB), key: key, atUS: ptsUS)
    }

    public func audio(_ frame: Data, ptsUS: UInt64) {
        guard let audio else { return }
        guard let aac else {
            audio.send([UInt8](frame), key: true, atUS: ptsUS)
            return
        }
        let frames = aacLock.withLock { aac.push(frame, ptsUS: ptsUS) }
        for f in frames { audio.send(f.frame, key: true, atUS: f.ptsUS) }
    }

    /// Plays every stream `ms` after capture from its next frame on.
    public func setDelay(_ ms: Int) {
        video?.setDelay(ms)
        audio?.setDelay(ms)
    }

    public var delayMs: Int { (video ?? audio)?.delay ?? 0 }

    /// The receiver's side of `Stats` for this way, the picture's numbers at the top.
    public func stats() -> [String: Any] {
        var v: [String: Any] = ["way": "cast-stream", "delay_ms": delayMs]
        if let video { v["video"] = video.stats() }
        if let audio { v["audio"] = audio.stats() }
        let main = (video ?? audio)?.stats() ?? [:]
        for k in ["rtt_ms", "receiver_delay_ms", "retransmits", "ack_lag_ms", "dropped"] { v[k] = main[k] }
        return v
    }

    // MARK: - the session

    private var live: Bool { lock.withLock { ended == nil } }

    private func startThreads() {
        // The receiver's RTCP and the streams' clocks.
        Thread.detachNewThread { [weak self] in
            while let self, self.live {
                if let b = self.udp.receive() {
                    let items = CastRTCP.parse(b)
                    let t = hostMicros()
                    self.video?.onRTCP(items, nowUS: t)
                    self.audio?.onRTCP(items, nowUS: t)
                }
                let t = hostMicros()
                self.video?.tick(nowUS: t)
                self.audio?.tick(nowUS: t)
            }
        }
        // CASTV2: the heartbeat, and the TV closing the app or another taking it.
        Thread.detachNewThread { [weak self] in
            guard let ch = self?.ch else { return }
            var nextPing = now() + CastV2.pingEvery
            while let self, self.live {
                guard let e = ch.next(until: min(nextPing, now() + 0.5)) else {
                    if now() - ch.lastIn > CastV2.deadAfter { self.finish("gone") }
                    if now() >= nextPing {
                        if !ch.send(CastV2.platform, CastV2.nsHeartbeat, ["type": "PING"]) { self.finish("gone") }
                        nextPing = now() + CastV2.pingEvery
                    }
                    continue
                }
                switch e {
                case .closed: self.finish("gone")
                case .ask(_, let r): r.send(.failure(TVError("the TV shows this screen")))
                case .message(let m):
                    let v = m.body
                    switch v["type"] as? String {
                    case "RECEIVER_STATUS":
                        // Closed on the TV (Home, Back), or another app or phone took it.
                        if CastV2.app(self.app, in: v)?.0 != self.appSession {
                            let others = ((v["status"] as? [String: Any])?["applications"] as? [Any])?.isEmpty == false
                            self.finish(others ? "replaced" : "receiver")
                        }
                    case "CLOSE" where m.namespace == CastV2.nsConnection: self.finish("receiver")
                    default: break
                    }
                }
            }
        }
    }

    /// The end, once: the TV is let go and whoever listens told why.
    private func finish(_ why: String, closeApp: Bool = false) {
        let tell: ((String) -> Void)? = lock.withLock {
            guard ended == nil else { return nil }
            ended = why
            return end ?? { _ in }
        }
        guard let tell else { return }
        if closeApp {
            Self.close(ch, appSession: appSession, transport: transport)
        } else {
            ch.stream.close()
        }
        log("cast-stream: \(device.name) ended: \(why)")
        if why != "sender" { tell(why) }
    }

    public func stop() {
        finish("sender", closeApp: true)
    }

    /// Closes the app on the TV (it goes back to its home screen) and our connections.
    static func close(_ ch: CastV2.Channel, appSession: String, transport: String) {
        if let id = ch.request(CastV2.platform, CastV2.nsReceiver, ["type": "STOP", "sessionId": appSession]) {
            _ = try? ch.answer(id, within: 3)
        }
        ch.send(transport, CastV2.nsConnection, ["type": "CLOSE"])
        ch.send(CastV2.platform, CastV2.nsConnection, ["type": "CLOSE"])
        ch.stream.close()
    }
}
