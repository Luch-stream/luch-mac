// Videos and photos by link on an AirPlay TV, as luchd's airplay/play.rs and still.rs do it:
//
// - a device with feature 49 gets the play queue: the session `SETUP` (NTP timing, the events connection), `RECORD`,
//   a remote-control stream (`SETUP` type 130), then `POST /command`s on it: `insertPlayQueueItem` with the link,
//   `actionAtItemEnd` paused, `setRate`; seeks, rates and `stop` later; the TV says its states on the events
//   connection (`playbackState`, the answer to `playbackInfo`);
// - one that refuses the queue but has feature 0 gets AirPlay 1's `POST /play`;
// - one of the old way, keyed by FairPlay (XGIMI's projectors), gets `POST /play` on its `_airplay._tcp` port (AirPlay
//   1's web server), unpaired (luch-win 4697b0f). Its `/playback-info` says only `readyToPlay` 0, so what plays is told
//   from what it was asked (pause, seek, rate), and its end is not seen: it plays until stopped;
// - a JPEG photo goes by `PUT /photo` (feature 1); any other picture, or a TV without `/photo`, is shown as a still:
//   one H.264 IDR made here of `I_PCM` macroblocks (the samples as they are, no encoder), carried by a mirroring
//   session with heartbeats between, sent again when the TV asks for a keyframe and every 10 s.
//
// HLS renditions (choosing sound and subtitle tracks) and tvOS's `unhandledURL` requests are luchd's only for now.
// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import ImageIO
import LuchProto

public enum AirPlayPlay {
    static let clientType = "A6B27562-B43A-4F2D-B75F-82391E250194"
    public static let noPhoto = "it shows no photos by link"
    static let noTracks = "this AirPlay TV lets a sender choose subtitles and sound tracks only in an HLS stream: "
        + "choose them with the TV's remote"

    /// How the app reaches an AirPlay device for a link: paired (asking for a code when it must) as this Mac. Set by
    /// the app; the default pairs only on its own (a kept or transient pairing).
    public static var connect: @Sendable (Device, AirPlayInfo) throws -> AirPlayLink {
        get { hook.withLock { $0 } }
        set { hook.withLock { $0 = newValue } }
    }

    private static let hook = Locked<@Sendable (Device, AirPlayInfo) throws -> AirPlayLink> { d, info in
        let t = AirPlayTarget(d, info: info, senderID: "luch", ourName: "Luch")
        return try airPlayLink(t, id: d.id, pairings: AirPlayPairings()) { _ in nil }
    }

    /// A CMTime of `secs`, as the play queue takes times.
    static func cmtime(_ secs: Double) -> [String: Any] {
        ["flags": 1, "value": UInt64(max(0, secs) * 1e9), "epoch": 0, "timescale": 1_000_000_000]
    }

    /// Seconds of a CMTime (valid when bit 0 of `flags` is set) or of a plain number.
    static func seconds(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue.isFinite ? n.doubleValue : nil }
        guard let d = v as? [String: Any], let value = PL.double(d["value"]), let scale = PL.double(d["timescale"]),
              scale > 0 else { return nil }
        if let f = PL.u64(d["flags"]), f & 1 == 0 { return nil }
        return value / scale
    }

    static func hls(_ m: Media) -> Bool {
        let path = (m.url.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? "").lowercased()
        return path.hasSuffix(".m3u8") || path.hasSuffix(".m3u") || m.mime.contains("mpegurl")
    }

    /// The play queue's item for `m`.
    static func queueItem(_ uuid: String, _ m: Media) -> [String: Any] {
        var d: [String: Any] = [
            "uuid": uuid, "Content-Location": m.url, "playbackRestrictions": 0, "referenceRestrictions": 3,
            "supportsIntegratedTimeline": false, "allowedCommonMediaClientDataKeys": 0,
            "snapTimeToPausePlayback": false, "clientBundleID": "org.luch.sender",
        ]
        if hls(m) {
            // A live playlist sent as `file` never starts.
            let invalid: [String: Any] = ["flags": 0, "value": 0, "epoch": 0, "timescale": 0]
            d["mediaType"] = "streaming"
            d["timeToPausePlayback"] = invalid
            d["timeToPauseBuffering"] = invalid
            if m.start > 0 { d["Start-Position"] = cmtime(m.start) }
        } else {
            d["mediaType"] = "file"
            d["Start-Position"] = cmtime(m.start)
        }
        if !m.title.isEmpty { d["title"] = m.title }
        return d
    }

    static func uuid() -> String { UUID().uuidString.uppercased() }

    /// Plays `m` on `d`; returns once the TV took it.
    static func play(_ d: Device, _ m: Media, info: AirPlayInfo, onState: StateSink?) throws -> TVSession {
        let link = info.oldWayVideo && !m.photo ? try AirPlayLink.plain(AirPlayTarget(d, info: info, senderID: "luch",
                                                                                        ourName: "Luch"))
            : try connect(d, info)
        do {
            return try play(d, m, link: link, onState: onState)
        } catch {
            link.close()
            throw error
        }
    }

    static func play(_ d: Device, _ m: Media, link: AirPlayLink, onState: StateSink?) throws -> TVSession {
        let f = link.features
        if m.photo {
            let bytes = try fetch(m.url)
            if AirPlayDNS.has(f, AirPlayDNS.photo), bytes.starts(with: [0xff, 0xd8]) {
                let r = try link.rtsp.request("PUT", "/photo", headers: [("X-Apple-AssetKey", uuid()),
                                                                          ("X-Apple-Transition", "Dissolve")],
                                              type: "image/jpeg", body: bytes)
                if r.code == 200 {
                    let p = Player(d, link: link, way: .photo, onState: onState)
                    return p.begin(m)
                }
            }
            guard AirPlayDNS.has(f, AirPlayDNS.screenBit) else { throw AirPlayFail.other(noPhoto) }
            return try AirPlayStill.show(d, link: link, picture: bytes, onState: onState)
        }
        let queue = AirPlayDNS.has(f, AirPlayDNS.videoV2), v1 = AirPlayDNS.has(f, AirPlayDNS.videoV1)
        guard queue || v1 else { throw AirPlayFail.other("it plays no videos by link, only sound") }
        let p = Player(d, link: link, way: .v1, onState: onState)
        if queue {
            do {
                try p.queue(m)
                return p.begin(m)
            } catch where v1 {
                // A device that also has `/play` and refuses the queue (an older tvOS) gets the link the old way.
                log("airplay: \(d.name): the play queue: \(error.localizedDescription); trying /play")
            }
        }
        let body = AirPlayRTSP.plist(["Content-Location": m.url, "Start-Position-Seconds": m.start, "uuid": p.item,
                                      "rate": m.paused ? 0.0 : 1.0])
        let r = try link.rtsp.request("POST", "/play", type: AirPlayRTSP.bplist, body: body)
        guard r.code == 200 else { throw AirPlayFail.other("it answered /play with \(r.code)") }
        p.way = .v1
        return p.begin(m)
    }

    /// The picture's bytes: a link this Mac serves, or a site's.
    static func fetch(_ url: String) throws -> [UInt8] {
        guard let u = URL(string: url) else { throw TVError("not a link: \(url)") }
        if u.isFileURL { return Array(try Data(contentsOf: u)) }
        let done = DispatchSemaphore(value: 0)
        let got = Locked<Result<Data, Error>?>(nil)
        var req = URLRequest(url: u, timeoutInterval: 20)
        req.setValue("Luch", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, error in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            got.withLock {
                $0 = data.flatMap { code == 200 ? .success($0) : nil }
                    ?? .failure(error ?? TVError("the picture's link answered \(code)"))
            }
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + 25) == .success, let r = got.withLock({ $0 }) else {
            throw TVError("the picture did not come")
        }
        let d = try r.get()
        guard d.count <= 64 << 20 else { throw TVError("a picture over 64 MB") }
        return Array(d)
    }

    final class Player: @unchecked Sendable {
        enum Way { case queue(Int), v1, photo }
        let device: Device
        let link: AirPlayLink
        var way: Way
        let session: TVSession
        let item = AirPlayPlay.uuid()
        var events: AirPlayEvents?
        var timing: UDPSocket?
        var rate = 1.0
        var seekID = 1
        var messageID = 1
        var askedInfo: Int?
        var last = (state: "", pos: 0.0, at: now())
        var dur: Double?
        var detail = ""
        /// AirPlay 1 on an old way's web server (XGIMI's APS): its `/playback-info` says nothing (`readyToPlay` 0
        /// throughout), so what plays is told from what it was asked, until stopped.
        let silent: Bool

        init(_ d: Device, link: AirPlayLink, way: Way, onState: StateSink?) {
            device = d
            self.link = link
            silent = link.how == AirPlayLink.plainHow
            self.way = way
            session = TVSession(device: d, onState: onState)
        }

        /// The session, the remote-control stream and the item.
        func queue(_ m: Media) throws {
            let c = link.rtsp
            let t = link.target
            let timing = try UDPSocket(host: c.local.host, tos: 48 << 2, interface: t.interface)
            self.timing = timing
            let body: [String: Any] = [
                "deviceID": t.ourID, "macAddress": t.ourID, "sessionUUID": AirPlayPlay.uuid(),
                "sessionCorrelationUUID": AirPlayPlay.uuid(), "timingPort": Int(timing.local?.port ?? 0),
                "timingProtocol": "NTP", "name": t.ourName, "model": "Luch", "osName": "macOS",
                "sourceVersion": "870.14.1",
            ]
            var r = try c.request("SETUP", type: AirPlayRTSP.bplist, body: AirPlayRTSP.plist(body))
            guard r.code == 200 else { throw codeFail(r.code, "SETUP", homeOnly: t.homeOnly) }
            if let ep = PL.port(r.plist?["eventPort"]) { events = AirPlayEvents.connect(link, port: ep) }
            startClock(timing)
            r = try c.request("RECORD")
            guard r.code == 200 else { throw codeFail(r.code, "RECORD", homeOnly: t.homeOnly) }
            let deviceID = (PL.string(link.info["deviceID"]) ?? Self.colons(device.id)).uppercased()
            let stream: [String: Any] = ["streams": [[
                "type": 130, "controlType": 1, "channelID": "\(deviceID)-RCS-2", "clientUUID": AirPlayPlay.uuid(),
                "clientTypeUUID": AirPlayPlay.clientType,
            ] as [String: Any]]]
            r = try c.request("SETUP", type: AirPlayRTSP.bplist, body: AirPlayRTSP.plist(stream))
            guard r.code == 200, let id = PL.int(PL.dict(PL.array(r.plist?["streams"])?.first)?["streamID"]) else {
                throw AirPlayFail.other("the remote-control SETUP: \(r.code == 200 ? "no stream id" : "\(r.code)")")
            }
            way = .queue(id)
            var code = try command(["type": "insertPlayQueueItem", "item": AirPlayPlay.queueItem(item, m)])
            guard code == 200 else { throw AirPlayFail.other("it refused the link (\(code))") }
            // Pause at the end rather than go on to nothing, as iOS and macOS do; then play (or stay paused).
            _ = try? command(["type": "setProperty", "property": "actionAtItemEnd", "value": 1])
            code = try command(["type": "setRate", "rate": m.paused ? 0.0 : 1.0])
            guard code == 200 else { throw AirPlayFail.other("it answered setRate with \(code)") }
        }

        /// "airplay:a28cc9004060" as "A2:8C:C9:00:40:60".
        static func colons(_ row: String) -> String {
            let hex = Array(row.replacingOccurrences(of: "airplay:", with: "").uppercased())
            return stride(from: 0, to: hex.count - 1, by: 2).map { String(hex[$0...($0 + 1)]) }.joined(separator: ":")
        }

        /// The device follows our clock while the queue plays (it asks it, as for sound).
        func startClock(_ timing: UDPSocket) {
            let clock = AirPlayRTP.Clock()
            Thread.detachNewThread { [weak self] in
                while let s = self?.session, !s.ended {
                    guard let (req, from) = timing.recvFrom(timeout: 0.3) else { continue }
                    if let reply = AirPlayRTP.timingReply(req, received: clock.now(), now: clock.now()) {
                        timing.send(reply, to: from)
                    }
                }
            }
        }

        func command(_ cmd: [String: Any]) throws -> Int {
            guard case .queue(let id) = way else { throw TVError("no remote-control stream") }
            let body = AirPlayRTSP.plist(["params": ["data": Data(AirPlayRTSP.plist(cmd))]])
            return try link.rtsp.request("POST", "/command", headers: [("X-Apple-StreamID", "\(id)")],
                                         type: AirPlayRTSP.bplist, body: body).code
        }

        /// Tells the first state and runs the session on its own thread.
        func begin(_ m: Media) -> TVSession {
            rate = m.paused ? 0 : 1
            session.tell.asked()
            if case .photo = way {
                tell("playing", pos: 0, dur: nil, rate: 0)
            } else {
                tell("loading", pos: m.start, dur: nil, rate: rate)
            }
            Thread.detachNewThread { self.run() }
            return session
        }

        var posNow: Double { last.state == "playing" ? last.pos + (now() - last.at) * max(0, rate) : last.pos }

        func tell(_ state: String, pos: Double?, dur d: Double?, rate r: Double?) {
            if let d, d > 0 { dur = d }
            if let r { rate = r }
            let p = pos ?? posNow
            last = (state, p, now())
            session.tell.tell(state, pos: p, dur: dur, rate: state == "playing" ? rate : 0)
        }

        func run() {
            var nextFeedback = now() + 2
            var nextInfo = now() + 3
            var idle = 0
            let why: String = {
                while true {
                    if let (a, reply) = session.asks.take(until: now() + (events == nil ? 0.5 : 0.05)) {
                        switch a {
                        case .leave:
                            reply.send(.success(nil))
                            return "replaced"
                        case .stop:
                            stop()
                            reply.send(.success(nil))
                            return "sender"
                        case .cmd(let c):
                            session.tell.asked()
                            reply.send(cmd(c))
                        case .volume(let v):
                            reply.send(volume(v))
                        }
                        continue
                    }
                    if let ev = events {
                        switch ev.next(timeout: 0.15) {
                        case .message(let msg):
                            if let body = AirPlayEvents.body(msg), let end = event(body) { return end }
                        case .closed:
                            events = nil
                        case .timeout: break
                        }
                    }
                    let t = now()
                    if t >= nextFeedback {
                        nextFeedback = t + 2
                        do {
                            if case .queue = way { _ = try link.rtsp.request("POST", "/feedback") }
                        } catch {
                            detail = "the TV went away: \((error as? TVError)?.message ?? "\(error)")"
                            return "gone"
                        }
                        if case .v1 = way, let end = pollV1(&idle) { return end }
                    }
                    if case .queue = way, t >= nextInfo {
                        nextInfo = t + 5
                        askInfo()
                    }
                }
            }()
            events?.close()
            link.close()
            if !detail.isEmpty { log("airplay: \(device.name): \(detail)") }
            session.finish(why)
        }

        func cmd(_ c: MediaCmdPayload) -> Result<VolumePayload?, TVError> {
            let target = rate > 0 ? rate : 1
            var newRate: Double?
            switch c.do ?? "" {
            case "play": newRate = target
            case "pause": newRate = 0
            case "toggle": newRate = last.state == "playing" ? 0 : target
            case "rate":
                guard let r = c.rate else { return .failure(TVError("rate needs rate")) }
                newRate = r
            case "seek", "skip": break
            case "state":
                askInfo()
                return .success(nil)
            case "sub", "audio": return .failure(TVError(AirPlayPlay.noTracks))
            case let d: return .failure(TVError("unknown media command \(d)"))
            }
            var pos: Double?
            if c.do == "seek" {
                guard let p = c.pos else { return .failure(TVError("seek needs pos")) }
                pos = max(0, p)
            } else if c.do == "skip" {
                guard let by = c.by else { return .failure(TVError("skip needs by")) }
                pos = max(0, posNow + by)
            }
            func ok(_ code: Int) -> Result<VolumePayload?, TVError> {
                code == 200 ? .success(nil) : .failure(TVError("the TV answered \(code)"))
            }
            do {
                switch way {
                case .queue:
                    if let pos {
                        let id = seekID
                        seekID += 1
                        let code = try command(["type": "seek", "time": AirPlayPlay.cmtime(pos), "item": ["uuid": item],
                                                "SeekID": id])
                        guard code == 200 else { return ok(code) }
                        last.pos = pos
                        last.at = now()
                        // Without the rate again a TV's player stays "loading" after a seek.
                        if last.state != "playing" { return .success(nil) }
                    }
                    let r = newRate ?? max(0, rate)
                    let code = try command(["type": "setRate", "rate": r])
                    if r > 0 { rate = r }
                    return ok(code)
                case .v1:
                    let path: String
                    if let pos { path = String(format: "/scrub?position=%.6f", pos) }
                    else if let r = newRate { path = String(format: "/rate?value=%.6f", r) }
                    else { return .success(nil) }
                    let code = try link.rtsp.request("POST", path).code
                    if code == 200 && silent {
                        // What it was asked is what it does now (it says nothing itself).
                        let at = now()
                        if let pos {
                            last = (last.state, pos, at)
                        } else if let r = newRate, r > 0 {
                            last = ("playing", posNow, at)
                            rate = r
                        } else if newRate != nil {
                            last = ("paused", posNow, at)
                        }
                        tell(last.state, pos: last.pos, dur: nil, rate: nil)
                    }
                    return ok(code)
                case .photo:
                    return .failure(TVError("a photo has nothing to play"))
                }
            } catch {
                return .failure((error as? TVError) ?? TVError(error.localizedDescription))
            }
        }

        func volume(_ v: VolumePayload) -> Result<VolumePayload?, TVError> {
            // The TV's own volume while it plays a link is its own (its remote); AirPlay's volume is for its sound.
            .failure(TVError("the TV keeps its volume to itself while it plays a link: use its remote"))
        }

        func askInfo() {
            guard case .queue = way else { return }
            let id = messageID
            messageID += 1
            askedInfo = id
            _ = try? command(["type": "playbackInfo", "kind": "request", "messageID": id])
        }

        /// What a `playbackState`, a notification or the answer to `playbackInfo` says; the reason when it ends.
        func event(_ p: [String: Any]) -> String? {
            let params = PL.dict(p["params"])
            func get(_ k: String) -> Any? { params?[k] ?? p[k] }
            switch (PL.string(p["type"]), PL.string(p["name"]), PL.string(p["kind"])) {
            case ("notification", "itemPlayedToEnd", _):
                tell("ended", pos: dur, dur: dur, rate: nil)
                return "ended"
            case ("notification", "itemFailedToPlayToEnd", _):
                let why = ["error", "errorDescription", "reason", "localizedDescription"].lazy
                    .compactMap { k in PL.string(get(k)) ?? PL.string(PL.dict(get(k))?["description"]) }.first
                detail = why.map { "the TV could not play it: \($0)" } ?? "the TV could not play it"
                session.tell.error(detail)
                return "receiver"
            case ("playbackState", let name, _):
                return state(name ?? PL.string(get("playbackState")) ?? "", get, reason: PL.string(p["reason"]))
            case (_, _, "response"):
                guard let id = PL.int(p["messageID"]), id == askedInfo else { return nil }
                let info = PL.dict(p["info"]) ?? PL.dict(p["response"]) ?? p
                return state(PL.string(info["playbackState"]) ?? "", { info[$0] }, reason: nil)
            default:
                return nil
            }
        }

        func state(_ name: String, _ get: (String) -> Any?, reason: String?) -> String? {
            let pos = AirPlayPlay.seconds(get("position")) ?? AirPlayPlay.seconds(get("currentTime"))
            let d = AirPlayPlay.seconds(get("duration"))
            let r = PL.double(get("rate"))
            switch name {
            case "playing": tell("playing", pos: pos, dur: d, rate: r.flatMap { $0 > 0 ? $0 : nil })
            case "paused": tell("paused", pos: pos, dur: d, rate: nil)
            case "loading", "waiting", "buffering": tell("loading", pos: pos, dur: d, rate: nil)
            case "stopped", "ended":
                if reason == "ended" || name == "ended" {
                    tell("ended", pos: dur, dur: dur, rate: nil)
                    return "ended"
                }
                detail = reason.flatMap { $0.isEmpty ? nil : "the TV stopped it (\($0))" }
                    ?? "the TV stopped it (on its remote, or another device took it over)"
                return "receiver"
            default: break
            }
            return nil
        }

        /// AirPlay 1's `/playback-info`: the state now; the reason once nothing plays any more.
        func pollV1(_ idle: inout Int) -> String? {
            guard let r = try? link.rtsp.request("GET", "/playback-info") else {
                detail = "the TV went away"
                return "gone"
            }
            guard let p = r.plist ?? (silent ? [:] : nil) else { return nil }
            let d = AirPlayPlay.seconds(p["duration"])
            let pos = AirPlayPlay.seconds(p["position"])
            let rt = PL.double(p["rate"]) ?? 0
            if let d, d > 0 {
                idle = 0
                tell(rt > 0 ? "playing" : "paused", pos: pos, dur: d, rate: rt > 0 ? rt : nil)
                if rt == 0, let pos, pos >= d - 0.5 {
                    tell("ended", pos: d, dur: d, rate: nil)
                    return "ended"
                }
                return nil
            }
            if silent && dur == nil && r.code == 200 {
                // It says nothing: told from what it was asked (`cmd`), as long as it answers.
                tell(last.state == "paused" || rate == 0 ? "paused" : "playing", pos: posNow, dur: nil, rate: nil)
                return nil
            }
            idle += 1
            let gone = idle > 5 && last.state != "loading" || idle > 30
            if gone { detail = "nothing plays on the TV any more" }
            return gone ? "receiver" : nil
        }

        func stop() {
            switch way {
            case .queue:
                _ = try? command(["type": "stop"])
                _ = try? link.rtsp.request("TEARDOWN", type: AirPlayRTSP.bplist, body: AirPlayRTSP.plist([:]))
            case .v1, .photo:
                _ = try? link.rtsp.request("POST", "/stop")
            }
        }
    }
}

/// A value behind a lock.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ v: T) { value = v }

    func withLock<R>(_ f: (inout T) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try f(&value)
    }
}

/// A photo on an AirPlay TV that shows none by link: the picture, upright and fitted into its screen with bars, as one
/// H.264 IDR of `I_PCM` macroblocks (ITU-T H.264 7.3.5): exact, no encoder needed, every decoder takes it. It is large
/// (384 bytes a macroblock, about 3 MB at 1080p), so the picture is at most 1920x1080.
public enum AirPlayStill {
    /// A picture in planes: Y (`w`x`h`), then U and V (each `w/2`x`h/2`); `w` and `h` even.
    struct I420: Equatable {
        var w: Int
        var h: Int
        var data: [UInt8]

        static func filled(_ w: Int, _ h: Int, _ yuv: (UInt8, UInt8, UInt8)) -> I420 {
            I420(w: w, h: h, data: [UInt8](repeating: yuv.0, count: w * h) + [UInt8](repeating: yuv.1, count: w * h / 4)
                    + [UInt8](repeating: yuv.2, count: w * h / 4))
        }

        func at(_ plane: Int, _ x: Int, _ y: Int) -> UInt8 {
            let (pw, ph, off) = plane == 0 ? (w, h, 0) : (w / 2, h / 2, plane == 1 ? w * h : w * h + w * h / 4)
            // Beyond the picture (the macroblocks' padding, cropped away): its last row or column again.
            return data[off + min(y, ph - 1) * pw + min(x, pw - 1)]
        }
    }

    struct Bits {
        var out: [UInt8] = []
        var acc: UInt8 = 0
        var n = 0

        mutating func bit(_ b: Bool) {
            acc = acc << 1 | (b ? 1 : 0)
            n += 1
            if n == 8 {
                out.append(acc)
                (acc, n) = (0, 0)
            }
        }

        mutating func u(_ v: UInt32, _ bits: Int) {
            for i in stride(from: bits - 1, through: 0, by: -1) { bit(v >> UInt32(i) & 1 == 1) }
        }

        mutating func ue(_ v: UInt32) {
            let x = UInt64(v) + 1
            let len = 64 - x.leadingZeroBitCount
            u(0, len - 1)
            for i in stride(from: len - 1, through: 0, by: -1) { bit(x >> UInt64(i) & 1 == 1) }
        }

        mutating func se(_ v: Int32) { ue(v > 0 ? UInt32(2 * v - 1) : UInt32(-2 * v)) }

        mutating func alignZero() { while n != 0 { bit(false) } }

        /// `rbsp_trailing_bits`: a one, then zeros to the byte.
        mutating func trailing() -> [UInt8] {
            bit(true)
            alignZero()
            return out
        }
    }

    /// A NAL unit with its start code, its payload escaped (00 00 0x becomes 00 00 03 0x).
    static func nal(_ header: UInt8, _ rbsp: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0, 0, 0, 1, header]
        out.reserveCapacity(rbsp.count + rbsp.count / 64 + 8)
        var zeros = 0
        for b in rbsp {
            if zeros >= 2 && b <= 3 {
                out.append(3)
                zeros = 0
            }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// One access unit (Annex B): SPS, PPS and an IDR slice of `img`, all `I_PCM` macroblocks. Constrained Baseline,
    /// level 4.2; `idrID` must differ from the previous IDR's.
    static func pcmIDR(_ img: I420, idrID: UInt32) -> [UInt8] {
        let (mbw, mbh) = ((img.w + 15) / 16, (img.h + 15) / 16)
        var sps = Bits()
        sps.u(66, 8) // Baseline
        sps.u(0b1100_0000, 8) // constraint_set0 and 1: Constrained Baseline
        sps.u(42, 8) // level 4.2
        sps.ue(0); sps.ue(0) // sps id, log2_max_frame_num_minus4
        sps.ue(2) // pic_order_cnt_type: output order is decoding order
        sps.ue(1) // max_num_ref_frames
        sps.bit(false)
        sps.ue(UInt32(mbw - 1)); sps.ue(UInt32(mbh - 1))
        sps.bit(true); sps.bit(true) // frame_mbs_only, direct_8x8_inference
        let (cr, cb) = (UInt32((mbw * 16 - img.w) / 2), UInt32((mbh * 16 - img.h) / 2))
        sps.bit(cr > 0 || cb > 0) // frame cropping, in 2-sample units for 4:2:0
        if cr > 0 || cb > 0 { sps.ue(0); sps.ue(cr); sps.ue(0); sps.ue(cb) }
        sps.bit(false) // no VUI
        var pps = Bits()
        pps.ue(0); pps.ue(0)
        pps.bit(false); pps.bit(false) // CAVLC, no field order
        pps.ue(0); pps.ue(0); pps.ue(0)
        pps.bit(false); pps.u(0, 2)
        pps.se(0); pps.se(0); pps.se(0)
        pps.bit(true); pps.bit(false); pps.bit(false) // deblocking control present
        var sl = Bits()
        sl.out.reserveCapacity(mbw * mbh * 386)
        sl.ue(0); sl.ue(7); sl.ue(0) // first mb, slice type I (all), pps id
        sl.u(0, 4) // frame_num
        sl.ue(idrID)
        sl.bit(false); sl.bit(false)
        sl.se(0)
        sl.ue(1) // deblocking off
        // Sample value 0 was not allowed in I_PCM before H.264's 2005 edition: 1 is as black.
        func s(_ v: UInt8) -> UInt8 { max(v, 1) }
        for my in 0..<mbh {
            for mx in 0..<mbw {
                sl.ue(25) // I_PCM
                sl.alignZero()
                for y in 0..<16 { for x in 0..<16 { sl.out.append(s(img.at(0, mx * 16 + x, my * 16 + y))) } }
                for plane in [1, 2] {
                    for y in 0..<8 { for x in 0..<8 { sl.out.append(s(img.at(plane, mx * 8 + x, my * 8 + y))) } }
                }
            }
        }
        return nal(0x67, sps.trailing()) + nal(0x68, pps.trailing()) + nal(0x65, sl.trailing())
    }

    /// The picture upright (its EXIF orientation applied by ImageIO), fitted into `w`x`h` with black bars, as I420
    /// (BT.601, limited range).
    static func decode(_ bytes: [UInt8], into w: Int, _ h: Int) throws -> I420 {
        guard let src = CGImageSourceCreateWithData(Data(bytes) as CFData, nil) else { throw TVError("not a picture") }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h) * 2,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw TVError("a picture that does not open")
        }
        let k = min(Double(w) / Double(img.width), Double(h) / Double(img.height))
        let (dw, dh) = (Double(img.width) * k, Double(img.height) * k)
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: (Double(w) - dw) / 2, y: (Double(h) - dh) / 2, width: dw, height: dh))
            return true
        }
        guard ok else { throw TVError("no room to draw the picture") }
        return i420(rgba, w, h)
    }

    static func i420(_ rgba: [UInt8], _ w: Int, _ h: Int) -> I420 {
        var out = [UInt8](repeating: 0, count: w * h * 3 / 2)
        func px(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let i = (y * w + x) * 4
            return (Double(rgba[i]), Double(rgba[i + 1]), Double(rgba[i + 2]))
        }
        for y in 0..<h {
            for x in 0..<w {
                let (r, g, b) = px(x, y)
                out[y * w + x] = UInt8(min(235, max(16, (16 + 0.257 * r + 0.504 * g + 0.098 * b).rounded())))
            }
        }
        let (cw, ch) = (w / 2, h / 2)
        for y in 0..<ch {
            for x in 0..<cw {
                var (r, g, b) = (0.0, 0.0, 0.0)
                for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                    let p = px(2 * x + dx, 2 * y + dy)
                    r += p.0 / 4
                    g += p.1 / 4
                    b += p.2 / 4
                }
                out[w * h + y * cw + x] = UInt8(min(240, max(16, (128 - 0.148 * r - 0.291 * g + 0.439 * b).rounded())))
                out[w * h + cw * ch + y * cw + x] = UInt8(min(240, max(16, (128 + 0.439 * r - 0.368 * g - 0.071 * b).rounded())))
            }
        }
        return I420(w: w, h: h, data: out)
    }

    static let again = 10.0

    /// Shows `picture` on the TV `link` is paired with, until stopped.
    static func show(_ d: Device, link: AirPlayLink, picture: [UInt8], onState: StateSink?) throws -> TVSession {
        let mirror = try AirPlayMirror.start(link, options: .init(size: (1920, 1080), audio: false, fps: 1))
        let img: I420
        do {
            img = try decode(picture, into: mirror.size.0, mirror.size.1)
        } catch {
            mirror.stop()
            throw error
        }
        let session = TVSession(device: d, onState: onState)
        let wanted = Locked(false)
        let ended = Locked<String?>(nil)
        mirror.onKeyframe = { wanted.withLock { $0 = true } }
        mirror.onEnd = { why in ended.withLock { $0 = why } }
        session.tell.asked()
        session.tell.tell("playing", pos: 0, dur: nil, rate: 0)
        Thread.detachNewThread {
            var idr: UInt32 = 0
            var next = 0.0
            let why: String = {
                while true {
                    if let e = ended.withLock({ $0 }) { return e == "gone" ? "gone" : "receiver" }
                    if wanted.withLock({ let w = $0; $0 = false; return w }) || now() >= next {
                        idr = (idr + 1) % 2
                        mirror.video(Data(pcmIDR(img, idrID: idr)), key: true, ptsUS: hostMicros())
                        next = now() + again
                    }
                    guard let (a, reply) = session.asks.take(until: now() + 0.2) else { continue }
                    switch a {
                    case .stop, .leave:
                        mirror.stop()
                        reply.send(.success(nil))
                        if case .leave = a { return "replaced" }
                        return "sender"
                    case .cmd(let c) where c.do == "state":
                        session.tell.asked()
                        session.tell.tell("playing", pos: 0, dur: nil, rate: 0)
                        reply.send(.success(nil))
                    case .cmd:
                        reply.send(.failure(TVError("a photo has nothing to play")))
                    case .volume:
                        reply.send(.failure(TVError("a photo has no sound")))
                    }
                }
            }()
            session.finish(why)
        }
        return session
    }
}
