// DLNA/UPnP AV MediaRenderer: SOAP to its AVTransport (SetAVTransportURI, Play, Pause, Seek, Stop, and
// GetTransportInfo/GetPositionInfo polled once a second for the state) and RenderingControl (volume). Subtitles go
// the ways TVs read them: a second `res`, Samsung's `sec:CaptionInfoEx` (with the `CaptionInfo.sec` header on the
// video, see `prepare`) and `pv:subtitleFileUri`. The same as luchd/src/tv/dlna.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCast
import LuchProto

public enum DLNA {
    static let pollEvery = 1.0
    /// How long a TV may take from Play to playing before it counts as failed.
    static let startWithin = 25.0
    /// PLAYING without a duration for this long: a live stream.
    static let liveAfter = 4.0
    /// One press of a volume key, in the 0..100 of RenderingControl.
    static let volumeStep = 5

    /// The SOAP request for `action` of service type `type`, as UDA 1.1 section 3.2.1 spells it.
    public static func envelope(_ type: String, _ action: String, _ args: [(String, String)]) -> String {
        let a = args.map { "<\($0.0)>\(XML.escape($0.1))</\($0.0)>" }.joined()
        return "<?xml version=\"1.0\" encoding=\"utf-8\"?>\r\n<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
            + "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(type)\">\(a)</u:\(action)>"
            + "</s:Body></s:Envelope>\r\n"
    }

    /// A SOAP endpoint of one service.
    struct Soap {
        let url: String
        let type: String

        /// Calls `action`: the response body, or the UPnP error (code and description) as text.
        func call(_ action: String, _ args: [(String, String)], timeout: Double = 5) -> Result<String, TVError> {
            let r = HTTP.call(url, method: "POST",
                              headers: ["Content-Type": "text/xml; charset=\"utf-8\"", "SOAPAction": "\"\(type)#\(action)\""],
                              body: Data(envelope(type, action, args).utf8), timeout: timeout)
            switch r {
            case .failure(let e): return .failure(TVError("\(action): \(e.message)"))
            case .success(let a):
                if (200..<300).contains(a.status) { return .success(a.text) }
                switch (XML.text(a.text, "errorCode"), XML.text(a.text, "errorDescription")) {
                case let (c?, d?): return .failure(TVError("\(action): UPnP error \(c) (\(d))"))
                case let (c?, nil): return .failure(TVError("\(action): UPnP error \(c)"))
                default: return .failure(TVError("\(action): HTTP \(a.status)"))
                }
            }
        }
    }

    /// The DIDL-Lite that describes `m` in SetAVTransportURI: title, class, the protocolInfo TVs check before playing,
    /// and the subtitles.
    public static func didl(_ m: Media) -> String {
        let mime = m.mimeOrDefault
        let cls = m.photo ? "object.item.imageItem.photo"
            : mime.hasPrefix("audio/") ? "object.item.audioItem.musicTrack" : "object.item.videoItem"
        // A playlist converted here (PROTOCOL.md 4b): no byte seeks in it.
        let features = m.photo ? FileServer.dlnaPhoto : m.fmp4 ? FileServer.dlnaMade
            : m.ours ? FileServer.dlnaStream : "*"
        let e = XML.escape
        var item = "<dc:title>\(e(m.title.isEmpty ? "Luch" : m.title))</dc:title><upnp:class>\(cls)</upnp:class>"
            + "<res protocolInfo=\"http-get:*:\(e(mime)):\(features)\">\(e(m.url))</res>"
        if let p = m.poster { item += "<upnp:albumArtURI>\(e(p))</upnp:albumArtURI>" }
        if let s = m.subs.first {
            let ty = subType(s)
            let u = e(s.url)
            item += "<res protocolInfo=\"http-get:*:\(e(s.mime.isEmpty ? "text/srt" : s.mime)):*\">\(u)</res>"
                + "<sec:CaptionInfoEx sec:type=\"\(ty)\">\(u)</sec:CaptionInfoEx>"
                + "<pv:subtitleFileUri>\(u)</pv:subtitleFileUri><pv:subtitleFileType>\(ty)</pv:subtitleFileType>"
        }
        return "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" "
            + "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\" xmlns:dlna=\"urn:schemas-dlna-org:metadata-1-0/\" "
            + "xmlns:sec=\"http://www.sec.co.kr/\" xmlns:pv=\"http://www.pv.com/pvns/\"><item id=\"luch\" parentID=\"0\" "
            + "restricted=\"1\">\(item)</item></DIDL-Lite>"
    }

    /// The DIDL-Lite of a live stream of this Mac's sound: a music track, its DLNA profile, no seeking.
    public static func didlLive(_ m: Media, format: LiveSound.Format) -> String {
        let e = XML.escape
        let item = "<dc:title>\(e(m.title.isEmpty ? "Luch" : m.title))</dc:title>"
            + "<upnp:class>object.item.audioItem.musicTrack</upnp:class>"
            + "<res protocolInfo=\"http-get:*:\(e(format.mime)):\(e(format.dlnaFeatures))\">\(e(m.url))</res>"
        return "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" "
            + "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\" xmlns:dlna=\"urn:schemas-dlna-org:metadata-1-0/\">"
            + "<item id=\"luch\" parentID=\"0\" restricted=\"1\">\(item)</item></DIDL-Lite>"
    }

    static func subType(_ s: Sub) -> String {
        if s.mime.contains("vtt") { return "vtt" }
        if s.url.lowercased().hasSuffix(".ass") { return "ass" }
        return "srt"
    }

    /// How a DLNA sink names HLS among its `http-get` entries, in its own spelling folded to lower case: Apple's name
    /// first, then application/x-mpegurl, then any other x-mpegurl; an audio/ one only for a playlist without a
    /// picture (`video` false), since a TV takes an audio/ item for music. luchd's tv::dlna::hls_name.
    public static func hlsName(_ sink: [String], video: Bool) -> String? {
        let names = sink.compactMap { e -> String? in
            let f = e.split(separator: ":", omittingEmptySubsequences: false)
            guard f.count > 2, f[0] == "http-get" else { return nil }
            return f[2].lowercased()
        }.filter { $0.hasSuffix("mpegurl") && !(video && $0.hasPrefix("audio/")) }
        return ["application/vnd.apple.mpegurl", "application/x-mpegurl"].first { names.contains($0) } ?? names.first
    }

    /// What the file server has to add for a DLNA TV: Samsung asks the video's response for `CaptionInfo.sec`, the
    /// subtitles' link.
    public static func prepare(_ server: FileServer, _ m: Media) {
        if let s = m.subs.first { server.addHeader(url: m.url, name: "CaptionInfo.sec", value: s.url) }
    }

    /// Starts `m` on the renderer; returns once it has taken the link and been told to play.
    static func play(_ d: Device, _ m: Media, onState: StateSink?) throws -> TVSession {
        try play(d, m, meta: didl(m), onState: onState)
    }

    /// Has the renderer play the live stream `m` of this Mac's sound in `format`.
    public static func playLive(_ d: Device, _ m: Media, format: LiveSound.Format, onState: StateSink?) throws -> TVSession {
        try play(d, m, meta: didlLive(m, format: format), onState: onState)
    }

    static func play(_ d: Device, _ m: Media, meta: String, onState: StateSink?) throws -> TVSession {
        guard case let .dlna(avURL, avType, rendering) = d.control else { throw TVError("not a DLNA renderer") }
        let av = Soap(url: avURL, type: avType)
        let rc = rendering.map { Soap(url: $0.url, type: $0.type) }
        // Some TVs take a new link only when stopped; when nothing plays they answer 701, which is fine.
        _ = av.call("Stop", [("InstanceID", "0")])
        _ = try av.call("SetAVTransportURI", [("InstanceID", "0"), ("CurrentURI", m.url), ("CurrentURIMetaData", meta)]).get()
        _ = try av.call("Play", [("InstanceID", "0"), ("Speed", "1")]).get()
        let s = TVSession(device: d, onState: onState)
        let player = Player(av: av, rc: rc, session: s, media: m)
        Thread.detachNewThread { player.run() }
        return s
    }

    /// Every how often a renderer showing pictures is asked whether it is still there and still ours.
    static let picturePoll = 2.0

    /// How a picture is named in the log, as every sender names it: "photo 2/5 on dlna (model)"; never its name or link.
    static func label(_ n: Int, of count: Int, model: String) -> String {
        "photo \(n + 1)/\(count) on dlna (\(model))"
    }

    /// A refusal as the log keeps it: the TV's UPnP error, else only that it was not reached (a transport error may
    /// name the TV's address or the link).
    static func whyRefused(_ e: String) -> String {
        e.contains("UPnP error") ? e : "the TV did not answer"
    }

    /// One picture, logged as the phone, luchd and luch-win log it: which picture, how it went, how long it took.
    static func show(_ av: Soap, _ m: Media, in album: Album, model: String) throws {
        let n = album.items.firstIndex { $0.url == m.url } ?? album.index
        let what = label(n, of: album.count, model: model)
        let t0 = now()
        do {
            try show(av, m)
            log("\(what): \(m.mime.isEmpty ? "a picture" : m.mime), taken in \(Int((now() - t0) * 1000)) ms")
        } catch let e as TVError {
            log("\(what): refused, \(whyRefused(e.message))")
            throw e
        }
    }

    /// One picture: its link, then Play. A TV that takes no new link while it shows one is stopped first.
    static func show(_ av: Soap, _ m: Media) throws {
        let set = { av.call("SetAVTransportURI", [("InstanceID", "0"), ("CurrentURI", m.url), ("CurrentURIMetaData", didl(m))]) }
        if case .failure = set() {
            _ = av.call("Stop", [("InstanceID", "0")])
            _ = try set().get()
        }
        _ = try av.call("Play", [("InstanceID", "0"), ("Speed", "1")]).get()
    }

    /// Shows the pictures of `m` (an album, a PDF's pages, a slideshow) one at a time, as luch-win's dlna.rs
    /// `show_photos`; returns once the TV shows the first. The session ends when the TV is gone or shows something
    /// else; a TV says STOPPED or PLAYING of a picture as it likes (many stop once it is on the screen), so neither ends
    /// it.
    static func showAlbum(_ d: Device, _ m: Media, onState: StateSink?) throws -> TVSession {
        guard case let .dlna(avURL, avType, rendering) = d.control else { throw TVError("not a DLNA renderer") }
        let av = Soap(url: avURL, type: avType)
        let rc = rendering.map { Soap(url: $0.url, type: $0.type) }
        let album = Album(m)
        try album.ready(album.index)
        _ = av.call("Stop", [("InstanceID", "0")])
        try show(av, album.shown, in: album, model: d.model)
        let s = TVSession(device: d, onState: onState)
        s.tell.asked()
        album.say(s.tell)
        let player = Player(av: av, rc: rc, session: s, media: m)
        Thread.detachNewThread {
            var failures = 0
            var nextPoll = now() + picturePoll
            let tell = s.tell
            let why: String = {
                while true {
                    album.tick(tell: tell) { try show(av, $0, in: album, model: d.model) }
                    let until = min(nextPoll, album.deadline ?? nextPoll)
                    if let (a, reply) = s.asks.take(until: until) {
                        switch a {
                        case .leave:
                            reply.send(.success(nil))
                            return "replaced"
                        case .stop:
                            reply.send(av.call("Stop", [("InstanceID", "0")]).map { _ in nil })
                            return "sender"
                        case .cmd(let c):
                            tell.asked()
                            reply.send(album.answer(c, tell: tell) { try show(av, $0, in: album, model: d.model) }
                                ?? .failure(TVError("pictures turn with next, prev and photo_index")))
                        case .volume(let v):
                            reply.send(rc.map { player.volume($0, v) } ?? .failure(TVError("the TV keeps its volume to itself")))
                        }
                        continue
                    }
                    guard now() >= nextPoll else { continue }
                    nextPoll = now() + picturePoll
                    switch DLNA.poll(av) {
                    case .success(let seen):
                        failures = 0
                        if !seen.uri.isEmpty, !album.holds(seen.uri) { return "replaced" }
                    case .failure(let e):
                        failures += 1
                        if failures >= 3 {
                            log("dlna: \(e.message)")
                            return "gone"
                        }
                    }
                }
            }()
            s.finish(why)
        }
        return s
    }

    /// Sets (or reads) the volume of renderer `d` over RenderingControl, nothing playing for us: a speaker playing
    /// this Mac's sound.
    public static func setVolume(_ d: Device, _ v: VolumePayload) throws -> VolumePayload {
        guard case let .dlna(avURL, avType, rendering) = d.control, let r = rendering else {
            throw TVError("\(d.name) has no volume to set from here")
        }
        let rc = Soap(url: r.url, type: r.type)
        let p = Player(av: Soap(url: avURL, type: avType), rc: rc, session: TVSession(device: d, onState: nil),
                       media: Media())
        guard let out = try p.volume(rc, v).get() else { throw TVError("the TV said nothing about its volume") }
        return out
    }

    /// What the TV said last.
    struct Seen {
        var state = ""
        var pos = 0.0
        var dur: Double?
        var uri = ""
        var at: Double?

        /// Where it is by now: a playing TV moves on between polls.
        var posNow: Double {
            if state == "PLAYING", let at { return pos + (now() - at) }
            return pos
        }
    }

    static func poll(_ av: Soap) -> Result<Seen, TVError> {
        let id = [("InstanceID", "0")]
        switch (av.call("GetTransportInfo", id), av.call("GetPositionInfo", id)) {
        case let (.success(t), .success(p)):
            var state = XML.text(t, "CurrentTransportState") ?? ""
            if XML.text(t, "CurrentTransportStatus") == "ERROR_OCCURRED" { state = "ERROR" }
            return .success(Seen(state: state, pos: XML.text(p, "RelTime").flatMap(parseHMS) ?? 0,
                                 dur: XML.text(p, "TrackDuration").flatMap(parseHMS).flatMap { $0 > 0 ? $0 : nil },
                                 uri: XML.text(p, "TrackURI") ?? "", at: now()))
        case let (.failure(e), _), let (_, .failure(e)):
            return .failure(e)
        }
    }

    /// Links are equal for a TV that echoes them back percent-decoded or with its own escaping.
    static func sameLink(_ a: String, _ b: String) -> Bool {
        let norm = { (s: String) in XML.unescape(s).replacingOccurrences(of: "%20", with: " ") }
        return norm(a) == norm(b)
    }

    final class Player {
        let av: Soap
        let rc: Soap?
        let session: TVSession
        let media: Media

        init(av: Soap, rc: Soap?, session: TVSession, media: Media) {
            self.av = av
            self.rc = rc
            self.session = session
            self.media = media
        }

        /// The session: polls the TV, tells its state, does what it is asked, until it ends.
        func run() {
            let started = now()
            var seen = Seen()
            var played = false
            var playingSince: Double?
            var failures = 0
            // A start position and a paused start can only be set once the TV plays.
            var startAt: Double? = media.start > 0 ? media.start : nil
            var pauseOnce = media.paused
            var nextPoll = now()
            let tell = session.tell
            let why: String = {
                while true {
                    if let (a, reply) = session.asks.take(until: nextPoll) {
                        switch a {
                        case .leave:
                            reply.send(.success(nil))
                            return "replaced"
                        case .stop:
                            reply.send(av.call("Stop", [("InstanceID", "0")]).map { _ in nil })
                            return "sender"
                        case .cmd(let c):
                            tell.asked()
                            reply.send(command(c, seen))
                            nextPoll = now()
                        case .volume(let v):
                            reply.send(rc.map { volume($0, v) } ?? .failure(TVError("the TV keeps its volume to itself")))
                        }
                        continue
                    }
                    nextPoll = now() + DLNA.pollEvery
                    let current: Seen
                    switch DLNA.poll(av) {
                    case .success(let s):
                        failures = 0
                        current = s
                    case .failure(let e):
                        failures += 1
                        if failures >= 3 {
                            log("dlna: \(e.message)")
                            return "gone"
                        }
                        continue
                    }
                    if played, !current.uri.isEmpty, !sameLink(current.uri, media.url) { return "replaced" }
                    if current.state == "PLAYING", playingSince == nil { playingSince = now() }
                    let state: String
                    switch current.state {
                    // Many renderers say PLAYING as soon as they are told to, and play once they know the file: until
                    // then (or for a while, for a live stream) it is still loading.
                    case "PLAYING" where current.dur == nil && now() - (playingSince ?? now()) < liveAfter:
                        state = "loading"
                    case "PLAYING":
                        played = true
                        if let t = startAt {
                            startAt = nil
                            _ = av.call("Seek", [("InstanceID", "0"), ("Unit", "REL_TIME"), ("Target", hms(t))])
                        }
                        if pauseOnce {
                            pauseOnce = false
                            _ = av.call("Pause", [("InstanceID", "0")])
                        }
                        state = "playing"
                    case "PAUSED_PLAYBACK", "PAUSED_RECORDING":
                        played = true
                        state = "paused"
                    case "ERROR":
                        tell.error("the TV could not play it")
                        return "receiver"
                    case "STOPPED" where played, "NO_MEDIA_PRESENT" where played:
                        // Stopped near the end: played out. Anywhere else: stopped on the TV.
                        if let d = seen.dur, seen.posNow >= d - 3 {
                            tell.tell("ended", pos: d, dur: d, rate: 1)
                            return "ended"
                        }
                        return "receiver"
                    case _ where now() - started > startWithin:
                        tell.error("the TV did not start playing it (it may not know this kind of file)")
                        return "receiver"
                    default:
                        state = "loading"
                    }
                    tell.tell(state, pos: current.pos, dur: current.dur, rate: 1)
                    seen = current
                }
            }()
            session.finish(why)
        }

        func command(_ c: MediaCmdPayload, _ seen: Seen) -> Result<VolumePayload?, TVError> {
            let id = [("InstanceID", "0")]
            let play = [("InstanceID", "0"), ("Speed", "1")]
            func seek(_ target: Double) -> Result<String, TVError> {
                let to = seen.dur.map { min(max(0, target), max(0, $0 - 1)) } ?? max(0, target)
                return av.call("Seek", [("InstanceID", "0"), ("Unit", "REL_TIME"), ("Target", hms(to))])
            }
            let r: Result<String, TVError>
            switch c.do ?? "" {
            case "play": r = av.call("Play", play)
            case "pause": r = av.call("Pause", id)
            case "toggle": r = seen.state == "PLAYING" ? av.call("Pause", id) : av.call("Play", play)
            case "seek":
                guard let p = c.pos else { return .failure(TVError("seek needs pos")) }
                r = seek(p)
            case "skip":
                guard let by = c.by else { return .failure(TVError("skip needs by")) }
                r = seek(seen.posNow + by)
            case "rate" where c.rate == 1: r = av.call("Play", play)
            case "rate": return .failure(TVError("this TV plays at one speed only"))
            case "sub", "audio": return .failure(TVError("choose subtitles and sound tracks with the TV's remote"))
            case "state": r = .success("")
            case let d: return .failure(TVError("unknown media command \(d)"))
            }
            return r.map { _ in nil }
        }

        /// A Luch `volume` message ({"level"}, {"step"}, {"muted"}) done over RenderingControl; the volume after it.
        func volume(_ rc: Soap, _ v: VolumePayload) -> Result<VolumePayload?, TVError> {
            let master = [("InstanceID", "0"), ("Channel", "Master")]
            func get() -> Result<(Int, Bool), TVError> {
                rc.call("GetVolume", master).map { body in
                    let level = XML.text(body, "CurrentVolume").flatMap { Int($0) } ?? 0
                    // Not every TV can tell its mute.
                    let muted = (try? rc.call("GetMute", master).get()).map { ["1", "true", "True"].contains(XML.text($0, "CurrentMute") ?? "") } ?? false
                    return (level, muted)
                }
            }
            func set(_ level: Int) -> Result<String, TVError> {
                rc.call("SetVolume", master + [("DesiredVolume", String(min(100, max(0, level))))])
            }
            do {
                if let l = v.level.map({ Int($0) }) {
                    _ = try set(l).get()
                } else if let s = v.step {
                    let (l, _) = try get().get()
                    _ = try set(l + s.signum() * volumeStep).get()
                } else if let m = v.muted {
                    _ = try rc.call("SetMute", master + [("DesiredMute", m ? "1" : "0")]).get()
                }
                let (level, muted) = try get().get()
                return .success(VolumePayload(level: Double(level), muted: muted))
            } catch {
                return .failure(error)
            }
        }
    }
}
