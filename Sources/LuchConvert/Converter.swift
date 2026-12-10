// Converting a file a TV cannot play as it is (luch-android PROTOCOL.md 4b, "What the TV cannot play"): the plan
// (LuchCast's Convert.plan) from what is in the file, then an HLS VOD playlist of fMP4 pieces that CLuchConv (luch-linux's
// conv.c on the FFmpeg Tools/build-ffmpeg.sh makes) makes as the TV asks for them, from any point, served by the
// FileServer as `.made` items. The same design as luch-linux's luchd/src/conv.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import CLuchConv
import CoreMedia
import Foundation
import LuchCast
import LuchProto
import VideoToolbox

public enum Converter {
    public static let hlsMime = Convert.hls
    /// Seconds a re-encoded piece lasts (a copied picture's piece starts at a keyframe at least this far on).
    public static let pieceSeconds = 4.0
    /// Pieces made ahead of the one the TV asked for last.
    static let ahead = 4
    /// Pieces kept in memory at most, and their bytes.
    static let keep = 30
    static let keepBytes = 256 << 20
    /// How long a request waits for its piece.
    public static let wait: TimeInterval = 60

    /// What is in a file, and the stream index of each sound track.
    public struct Probed: Sendable {
        public var probe: Convert.Probe
        public var streams: [Int32]
        /// Each sound track's language and title as the file tags them (empty when not).
        public var names: [(lang: String, title: String)] = []
        /// Each subtitle track's stream index.
        public var subStreams: [Int32] = []
    }

    static func text<T>(_ t: T) -> String {
        withUnsafeBytes(of: t) { raw in
            let b = raw.bindMemory(to: UInt8.self)
            return String(decoding: b.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func err() -> [CChar] { [CChar](repeating: 0, count: 256) }

    // MARK: - a link's reader

    /// A file the Mac fetches itself (a link it relays, PROTOCOL.md 4b): a path "luchio:<url>" (CastSession.mediaLink)
    /// is read by the converter through range requests to the Mac's own relay of it on the loopback, so the link keeps
    /// its headers, cookies and browser gateway and FFmpeg needs no network of its own. luchd's conv::link.
    final class Link {
        let url: URL
        var pos: Int64 = 0
        var size: Int64?
        var buf = Data()
        var bufAt: Int64 = 0
        static let chunk: Int64 = 8 << 20
        static let session: URLSession = {
            let c = URLSessionConfiguration.ephemeral
            c.connectionProxyDictionary = [:]
            c.timeoutIntervalForRequest = 30
            return URLSession(configuration: c)
        }()

        init(url: URL) { self.url = url }

        /// Ends a request whose answer is not a range at its head, before its body comes: an origin that reads no
        /// ranges would send the whole film into memory.
        final class RangesOnly: NSObject, URLSessionDataDelegate {
            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                completionHandler(code == 206 || code == 416 ? .allow : .cancel)
            }
        }

        /// Bytes from `at`, up to a chunk; false when the link did not answer with a range. An origin that reads no
        /// ranges is not converted from, nor a link of unknown length (a live stream: its keyframes would be read
        /// forever). luchd's conv::link.
        func fetch(_ at: Int64) -> Bool {
            var req = URLRequest(url: url)
            req.setValue("bytes=\(at)-\(at + Link.chunk - 1)", forHTTPHeaderField: "Range")
            var got: (Data?, HTTPURLResponse?) = (nil, nil)
            let done = DispatchSemaphore(value: 0)
            let task = Link.session.dataTask(with: req) { d, r, _ in
                got = (d, r as? HTTPURLResponse)
                done.signal()
            }
            task.delegate = RangesOnly()
            task.resume()
            done.wait()
            guard let r = got.1, let d = got.0 else { return false }
            switch r.statusCode {
            case 206:
                guard let total = (r.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last)
                    .flatMap({ Int64($0) }) else { return false }
                size = total
                (buf, bufAt) = (d, at)
            case 416:
                size = size ?? at
                (buf, bufAt) = (Data(), at)
            default:
                return false
            }
            return true
        }

        func read(_ out: UnsafeMutablePointer<UInt8>, _ n: Int) -> Int32 {
            if let size, pos >= size { return 0 }
            if pos < bufAt || pos >= bufAt + Int64(buf.count) {
                guard fetch(pos) else { return -1 }
                if pos >= bufAt + Int64(buf.count) { return 0 }
            }
            let from = Int(pos - bufAt)
            let k = min(n, buf.count - from)
            buf.withUnsafeBytes { raw in
                out.update(from: raw.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: from), count: k)
            }
            pos += Int64(k)
            return Int32(k)
        }

        func seek(_ off: Int64, _ whence: Int32) -> Int64 {
            let to: Int64
            switch whence {
            case 0x10000: return size ?? -1
            case 0: to = off
            case 1: to = pos + off
            case 2:
                guard let size else { return -1 }
                to = size + off
            default: return -1
            }
            guard to >= 0 else { return -1 }
            pos = to
            return pos
        }
    }

    static let readerReady: Void = {
        var r = LuchReader(
            open: { what in
                guard let what, let link = Cast.link(key: String(cString: what)), let url = URL(string: link) else {
                    return nil
                }
                let l = Link(url: url)
                guard l.fetch(0) else { return nil }
                return Unmanaged.passRetained(l).toOpaque()
            },
            read: { h, buf, n in
                guard let h, let buf else { return -1 }
                return Unmanaged<Link>.fromOpaque(h).takeUnretainedValue().read(buf, Int(n))
            },
            seek: { h, off, whence in
                guard let h else { return -1 }
                return Unmanaged<Link>.fromOpaque(h).takeUnretainedValue().seek(off, whence)
            },
            close: { h in
                guard let h else { return }
                Unmanaged<Link>.fromOpaque(h).release()
            })
        luch_conv_set_reader(&r)
    }()

    public static func probe(_ path: String) throws -> Probed {
        _ = readerReady
        var out = LuchProbe()
        var e = err()
        guard luch_conv_probe(path, &out, &e, e.count) >= 0 else { throw CastError.bad(String(cString: e)) }
        let n = max(0, min(Int(out.na), Int(LUCH_MAX_TRACKS)))
        let tracks = withUnsafeBytes(of: out.a) { Array($0.bindMemory(to: LuchTrack.self).prefix(n)) }
        let v: Convert.VideoTrack? = out.vindex < 0 ? nil : Convert.VideoTrack(
            codec: text(out.vcodec), profile: text(out.vprofile), bits: max(8, Int(out.bits)), w: max(0, Int(out.w)),
            h: max(0, Int(out.h)), fps: out.fps, hdr: text(out.hdr))
        let ns = max(0, min(Int(out.ns), Int(LUCH_MAX_SUBS)))
        let subs = withUnsafeBytes(of: out.s) { Array($0.bindMemory(to: LuchSub.self).prefix(ns)) }
        let p = Convert.Probe(container: text(out.container), dur: out.dur, v: v,
                              a: tracks.map { Convert.SoundTrack(codec: text($0.codec), ch: max(0, Int($0.ch))) },
                              s: subs.map {
                                  Convert.SubTrack(codec: text($0.codec), lang: text($0.lang), title: text($0.title),
                                                   isDefault: $0.def != 0, forced: $0.forced != 0)
                              })
        return Probed(probe: p, streams: tracks.map { $0.index }, names: tracks.map { (text($0.lang), text($0.title)) },
                      subStreams: subs.map { $0.index })
    }

    /// The text subtitle tracks of streams `index`, each as one WebVTT file whose cues line up with the pieces' times,
    /// read in one pass over the file; `stop` set non-zero ends it early (an error).
    public static func vtts(_ path: String, index: [Int32], stop: UnsafePointer<Int32>? = nil) throws -> [Data] {
        _ = readerReady
        var out = [UnsafeMutablePointer<CChar>?](repeating: nil, count: index.count)
        var len = [Int](repeating: 0, count: index.count)
        var e = err()
        let r = index.withUnsafeBufferPointer { ix in
            luch_conv_vtt(path, ix.baseAddress, Int32(index.count), stop, &out, &len, &e, e.count)
        }
        guard r >= 0 else { throw CastError.bad(String(cString: e)) }
        return zip(out, len).map { o, n in
            defer { luch_conv_free(o) }
            return o.map { Data(bytes: $0, count: n) } ?? Data()
        }
    }

    /// The picture's keyframe times, from the file's index (or by reading it).
    public static func keys(_ path: String) throws -> [Double] {
        var out = [Double](repeating: 0, count: 200_000)
        var e = err()
        _ = readerReady
        let n = luch_conv_keys(path, &out, Int32(out.count), &e, e.count)
        guard n >= 0 else { throw CastError.bad(String(cString: e)) }
        return Array(out.prefix(Int(n)))
    }

    /// Where each piece starts: a copied picture's at keyframes at least a piece apart (and how far before a boundary a
    /// keyframe still starts the next piece: half the closest keyframes' gap), else every piece's length.
    public static func starts(dur: Double, keys: [Double]?) -> ([Double], Double) {
        var out = [0.0]
        if let k = keys, k.count > 1 {
            for t in k where t - out[out.count - 1] >= pieceSeconds - 1e-6 { out.append(t) }
            let gap = zip(k, k.dropFirst()).map { $1 - $0 }.min() ?? .infinity
            return (out, min(max(gap / 2, 0.001), 0.25))
        }
        var t = pieceSeconds
        while t < dur - 0.5 {
            out.append(t)
            t += pieceSeconds
        }
        return (out, 0.25)
    }

    /// The VOD playlist of `starts`, the last piece to `dur`.
    public static func playlist(starts: [Double], dur: Double) -> String {
        let lens = starts.enumerated().map { i, s in (i + 1 < starts.count ? starts[i + 1] : max(dur, s + 0.1)) - s }
        let target = Int(lens.reduce(1.0, max).rounded(.up))
        var s = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-PLAYLIST-TYPE:VOD\n"
            + "#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"init.mp4\"\n"
        for (i, l) in lens.enumerated() { s += String(format: "#EXTINF:%.3f,\n%d.m4s\n", l, i) }
        return s + "#EXT-X-ENDLIST\n"
    }

    /// The picture encoders this Mac has (VideoToolbox's), by codec; those in 10 bits.
    public struct Tools: Sendable {
        public var hw: [(mime: String, name: String)]
        public var tenBit: [String]
        public init(hw: [(mime: String, name: String)], tenBit: [String]) { (self.hw, self.tenBit) = (hw, tenBit) }

        /// Those built in that this Mac has in hardware (conv.c opens VideoToolbox's without its software fallback:
        /// a Mac without the hardware would fail each cast's first try).
        public static let here: Tools = {
            var list: CFArray?
            VTCopyVideoEncoderList(nil, &list)
            let hardware = Set(((list as? [[String: Any]]) ?? []).compactMap { e -> FourCharCode? in
                guard e[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool == true else { return nil }
                return (e[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value
            })
            var hw: [(String, String)] = []
            for (m, n, t) in [("video/hevc", "hevc_videotoolbox", kCMVideoCodecType_HEVC),
                              ("video/avc", "h264_videotoolbox", kCMVideoCodecType_H264)]
            where luch_conv_has_encoder(n) != 0 && hardware.contains(t) { hw.append((m, n)) }
            return Tools(hw: hw, tenBit: hw.contains { $0.0 == "video/hevc" } ? ["video/hevc"] : [])
        }()

        func name(_ mime: String) -> String? { hw.first { $0.mime == mime }?.name }
    }

    /// Whether this build converts at all (it has FFmpeg).
    public static var available: Bool { luch_conv_has_encoder("aac") != 0 }

    /// The plan for `path` on the receiver of `welcome` and the job that makes it; nil when it plays as it is. An
    /// encoder that will not open is left for the next.
    public static func prepare(path: String, welcome: [String: JSONValue], track: Int = 0, failed: String? = nil,
                               tools: Tools = .here) throws -> (Job, Probed)? {
        let probed = try probe(path)
        var left = tools
        while true {
            let plan = Convert.plan(welcome: welcome, probe: probed.probe, track: track,
                                    encoders: .init(hw: left.hw.map(\.mime), tenBit: left.tenBit), failed: failed)
            if plan.way == .direct { return nil }
            do {
                return (try Job(path: path, probed: probed, plan: plan, track: track, welcome: welcome, tools: left),
                        probed)
            } catch {
                guard let c = plan.video?.codec, left.hw.contains(where: { $0.mime == c }) else { throw error }
                NSLog("[luch] %@: %@; trying the next encoder", path, "\(error)")
                left.hw.removeAll { $0.mime == c }
            }
        }
    }

    /// What a `media` message's `src` says of a conversion: the playlist, its codec and size.
    public static func source(url: String, probed: Probed, plan: Convert.Plan) -> MediaSource {
        var s = MediaSource(url: url, mime: hlsMime)
        let v = plan.video.map { ($0.codec, $0.w, $0.h, $0.fps) } ?? probed.probe.v.map { ($0.codec, $0.w, $0.h, $0.fps) }
        if let (codec, w, h, fps) = v {
            s.codec = codec.replacingOccurrences(of: "video/", with: "").replacingOccurrences(of: "av01", with: "av1")
                .replacingOccurrences(of: "x-vnd.on2.", with: "")
            s.w = w
            s.h = h
            if fps > 0 { s.extra["fps"] = .double((fps * 1000).rounded() / 1000) }
        }
        return s
    }

    /// The picture subtitle tracks sent beside a conversion, as media's `subs` names them (PROTOCOL.md 4b): `p<k>.mks`
    /// at `url` of its name, the track's format, language and name as a rendition's, the one shown first `default`,
    /// and the file's forced mark. luchd's conv::pic_subs.
    public static func picSubs(url: (String) -> String, probed: Probed, plan: Convert.Plan) -> [MediaSubtitle] {
        let shown = Convert.shownSub(probed.probe)
        return plan.pics.compactMap { k in
            guard probed.probe.s.indices.contains(k) else { return nil }
            let s = probed.probe.s[k]
            return MediaSubtitle(id: "p\(k)", url: url("p\(k).mks"), mime: s.codec, lang: s.lang,
                                 label: Convert.subName(title: s.title, lang: s.lang, n: k + 1),
                                 default: shown == k, forced: s.forced)
        }
    }

    // MARK: - serving

    nonisolated(unsafe) private static var jobs: [String: (job: Job, client: String)] = [:]
    nonisolated(unsafe) private static var byClient: [String: (key: String, token: String)] = [:]
    private static let lock = NSLock()

    /// Has `server` answer `.made` items with the jobs shared here. Once, before anything is shared.
    public static func serve(on server: FileServer) {
        server.make = { key, path, head in
            guard let job = lock.withLock({ jobs[key]?.job }) else { return (404, "", Data()) }
            return job.answer(path, head: head)
        }
        server.dropped = { key in
            let job = lock.withLock { () -> Job? in
                guard let (job, client) = jobs.removeValue(forKey: key) else { return nil }
                if byClient[client]?.key == key { byClient[client] = nil }
                return job
            }
            job?.stop()
        }
    }

    /// Shares `job` with `client` (ending the conversion it had: a TV plays one at a time); the playlist's token.
    public static func share(_ job: Job, server: FileServer, client: String) -> String {
        let key = UUID().uuidString
        lock.withLock { jobs[key] = (job, client) }
        let t = server.share(.made(key: key), client: client, mime: hlsMime)
        if let old = lock.withLock({ byClient.updateValue((key, t), forKey: client) }) { server.unshare(old.token) }
        return t
    }

    /// Ends the conversion `client` has (what it plays next goes as it is, or its session ended): the one whose
    /// playlist is at `url` only (a newer one goes on), or with nil whichever it has.
    public static func end(server: FileServer, client: String, url: String? = nil) {
        guard let url else {
            if let old = lock.withLock({ byClient.removeValue(forKey: client) }) { server.unshare(old.token) }
            return
        }
        let parts = url.components(separatedBy: "://").dropFirst().first?.split(separator: "/") ?? []
        guard parts.count > 1 else { return }
        let token = String(parts[1])
        lock.withLock { if byClient[client]?.token == token { byClient[client] = nil } }
        server.unshare(token)
    }

    /// Converts `path` for the receiver of `welcome` if it cannot play it as it is: the `src` to send (via the
    /// sender), or nil when the file goes as it is. The hook LuchApp gives CastSession.convert.
    public static func convert(path: String, welcome: [String: JSONValue], failed: String?, server: FileServer,
                               client: String, me: String, still: @Sendable () -> Bool) -> CastSession.Converted? {
        guard available else { return nil }
        do {
            guard let (job, probed) = try prepare(path: path, welcome: welcome, failed: failed) else { return nil }
            // Another cast came meanwhile: this one is not shared (which would end that one's conversion).
            guard still() else {
                job.stop()
                return nil
            }
            let t = share(job, server: server, client: client)
            NSLog("[luch] %@: converted (%@: %@)", (path as NSString).lastPathComponent, job.plan.way.rawValue,
                  job.plan.why.joined(separator: ", "))
            // The master playlist when the film's subtitles go beside it (its renditions), else the media playlist.
            return (source(url: server.url(host: me, token: t, name: job.entry), probed: probed, plan: job.plan),
                    picSubs(url: { server.url(host: me, token: t, name: $0) }, probed: probed, plan: job.plan))
        } catch {
            NSLog("[luch] %@: not converted: %@", path, "\(error)")
            return nil
        }
    }

    // MARK: - the job

    /// A file's conversion, made piece by piece on its own thread as the TV asks; the thread ends when the job is
    /// stopped or let go (it holds only the pieces, not the job).
    public final class Job: @unchecked Sendable {
        public let plan: Convert.Plan
        private let made: Made
        public var starts: [Double] { made.starts }

        /// Its peak rate in bits a second and its picture's size, as a master playlist says them.
        let bandwidth: Int
        let size: (Int, Int)?

        /// Its other parts when the file is a film of several sound tracks (`part`).
        private let alts: Alts?
        /// Its text subtitle tracks, offered beside it (PROTOCOL.md 4b); only the whole has them, not its parts.
        private let texts: Texts?

        /// A conversion's text subtitle tracks, each an HLS subtitle rendition of one WebVTT piece. All are read in
        /// one pass over the file, begun with the conversion (a Matroska file is read through to find them); a
        /// request waits for it.
        final class Texts: @unchecked Sendable {
            let path: String
            let subs: [Convert.SubTrack]
            let streams: [Int32]
            /// Those offered (the plan's `subs`), and the one shown first.
            let offered: [Int]
            let shown: Int?
            /// The picture tracks sent beside (the plan's `pics`): each a Matroska file of it alone, read in the same
            /// pass.
            let pics: [Int]
            let dur: Double
            /// What the last read gave (one that failed is read again when next asked for), and whether one runs.
            private var made: Result<[Int: Data], CastError>?
            private var reading = false
            private let cond = NSCondition()
            /// Set when the conversion ends: the read stops.
            private let stop = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
            init(path: String, probed: Probed, offered: [Int], pics: [Int], dur: Double) {
                (self.path, subs, streams, self.offered, self.pics) =
                    (path, probed.probe.s, probed.subStreams, offered, pics)
                shown = Convert.shownSub(probed.probe)
                self.dur = dur
                stop.initialize(to: 0)
            }
            deinit {
                // The read holds the object until it ends: nothing is left to stop by now.
                stop.deallocate()
            }
            /// Reads every offered track on a thread of its own, unless that is under way.
            func read() {
                cond.lock()
                if reading || { if case .success? = made { return true } else { return false } }() {
                    cond.unlock()
                    return
                }
                reading = true
                made = nil
                cond.unlock()
                let ks = offered + pics
                let index = ks.map { streams.indices.contains($0) ? streams[$0] : -1 }
                Thread.detachNewThread { [self] in
                    let r = Result { try Converter.vtts(path, index: index, stop: stop) }
                        .map { Dictionary(uniqueKeysWithValues: zip(ks, $0)) }
                        .mapError { ($0 as? CastError) ?? .bad("\($0)") }
                    if case .failure(let e) = r { NSLog("[luch] conversion: subtitles: %@", "\(e)") }
                    cond.lock()
                    made = r
                    reading = false
                    cond.broadcast()
                    cond.unlock()
                }
            }
            /// Ends a read under way (the conversion has ended).
            func end() { stop.pointee = 1 }
            /// Track `k`'s WebVTT, waiting up to `wait` for the read (begun again if the last one failed).
            func vtt(_ k: Int, wait: TimeInterval) -> Result<Data, CastError> {
                cond.lock()
                let failed: Bool = { if case .failure? = made { return true } else { return false } }()
                cond.unlock()
                if failed { read() }
                let until = Date(timeIntervalSinceNow: wait)
                cond.lock()
                defer { cond.unlock() }
                while true {
                    switch made {
                    case .success(let v)?: return v[k].map { .success($0) } ?? .failure(.bad("no such subtitle track"))
                    case .failure(let e)? where !reading: return .failure(e)
                    default: break
                    }
                    if !cond.wait(until: until) { return .failure(.bad("the subtitles took too long to read")) }
                }
            }
        }

        /// The playlist a Luch receiver is sent: when the film offers subtitles, `subs.m3u8`, a master playlist of the
        /// media playlist (the sound chosen in it, as without them) and the subtitle renditions; else the media
        /// playlist.
        public var entry: String { texts?.offered.isEmpty == false ? "subs.m3u8" : "index.m3u8" }

        /// A picture subtitle track's Matroska file, `name` `p<k>.mks` (k its place among the file's subtitle
        /// tracks), read when first asked for; nil when it has no such.
        func picFile(_ name: String, head: Bool) -> (status: Int, mime: String, body: Data)? {
            guard let t = texts, name.hasPrefix("p"), name.hasSuffix(".mks"),
                  let k = Int(name.dropFirst().dropLast(4)), "p\(k).mks" == name, t.pics.contains(k) else { return nil }
            let mime = "video/x-matroska"
            if head { return (200, mime, Data()) }  // asking what it is makes nothing
            switch t.vtt(k, wait: Converter.wait) {
            // A track with nothing in it (or that could not be written) is no file.
            case .success(let d) where d.isEmpty: return nil
            case .success(let d): return (200, mime, d)
            case .failure(let e):
                NSLog("[luch] conversion: %@: %@", name, "\(e)")
                return (503, "", Data())
            }
        }

        /// The subtitle renditions of the master playlist.
        var subAlts: [Convert.SubAlt] {
            guard let t = texts else { return [] }
            return t.offered.compactMap { k in
                guard t.subs.indices.contains(k) else { return nil }
                let s = t.subs[k]
                return Convert.SubAlt(name: Convert.subName(title: s.title, lang: s.lang, n: k + 1), lang: s.lang,
                                      uri: "s\(k)/index.m3u8", isDefault: t.shown == k, forced: s.forced)
            }
        }

        /// A subtitle rendition's file: `part` `s<k>`, `name` its playlist or its one WebVTT piece (made when first
        /// asked for); nil when it has no such.
        func subFile(_ part: String, _ name: String, head: Bool) -> (status: Int, mime: String, body: Data)? {
            guard let t = texts, part.hasPrefix("s"), let k = Int(part.dropFirst()), "s\(k)" == part,
                  t.offered.contains(k) else { return nil }
            switch name {
            case "index.m3u8":
                return (200, hlsMime, head ? Data() : Data(Convert.subsPlaylist(dur: t.dur).utf8))
            case "0.vtt":
                let mime = "text/vtt; charset=utf-8"
                if head { return (200, mime, Data()) }  // asking what it is makes nothing
                switch t.vtt(k, wait: Converter.wait) {
                case .success(let d): return (200, mime, d)
                case .failure(let e):
                    NSLog("[luch] conversion: %@/%@: %@", part, name, "\(e)")
                    return (503, "", Data())
                }
            default: return nil
            }
        }

        /// What a job's renditions are made from, when the file has several sound tracks: every one to choose from
        /// in the master playlist (EXT-X-MEDIA), each its own job, made when first asked for (PROTOCOL.md 4b).
        struct Alts {
            let path: String
            let probed: Probed
            let plan: Convert.Plan
            let tools: Tools
            /// Each track's sound as the plan would convert it with that track chosen.
            let sounds: [Convert.SoundOut?]
            /// The track played unless another is chosen.
            let def: Int
            let lock = NSLock()
            final class Box: @unchecked Sendable { var made: [String: Job] = [:] }
            let box = Box()
        }

        convenience init(path: String, probed: Probed, plan: Convert.Plan, track: Int, welcome: [String: JSONValue],
             tools: Tools) throws {
            try self.init(path: path, probed: probed, plan: plan, audio: track, novideo: false, tools: tools, at: nil,
                          welcome: welcome)
        }

        /// A part of it: `audio` the sound track (nil: none), `novideo` without the picture, `at` the pieces' starts
        /// and tolerance when they must be another job's (a rendition's pieces line up with the picture's).
        private init(path: String, probed: Probed, plan: Convert.Plan, audio: Int?, novideo: Bool, tools: Tools,
                     at: ([Double], Double)?, welcome: [String: JSONValue]?) throws {
            self.plan = plan
            bandwidth = Job.bandwidth(path: path, probed: probed, plan: plan)
            size = novideo ? nil : plan.video.map { ($0.w, $0.h) } ?? probed.probe.v.map { ($0.w, $0.h) }
            made = try Made(path: path, probed: probed, plan: plan, audio: audio, novideo: novideo, tools: tools, at: at)
            // A film of several sound tracks, the whole of it (not a part): each to choose from in the master playlist.
            let several = audio != nil && !novideo && probed.probe.v != nil && probed.streams.count > 1
            if let welcome, several {
                let enc = Convert.Encoders(hw: tools.hw.map(\.mime), tenBit: [])
                alts = Alts(path: path, probed: probed, plan: plan, tools: tools,
                            sounds: Convert.renditionSounds(welcome: welcome, probe: probed.probe, encoders: enc),
                            // The track the whole has (the first when the one asked for is none).
                            def: audio.flatMap { probed.streams.indices.contains($0) ? $0 : nil } ?? 0)
            } else {
                alts = nil
            }
            // The whole (not a part) offers the text subtitle tracks the plan does.
            texts = welcome != nil && !(plan.subs.isEmpty && plan.pics.isEmpty)
                ? Texts(path: path, probed: probed, offered: plan.subs, pics: plan.pics, dur: probed.probe.dur) : nil
            // Begun now: by the time the TV asks for them, a local film's are read.
            texts?.read()
        }

        /// A rendition of this job, made when first asked for: `v` the picture alone, `a<k>` sound track k alone; nil
        /// when it has none such (one sound track, or no such track).
        func part(_ name: String) -> Result<Job, CastError>? {
            guard let a = alts else { return nil }
            a.lock.lock()
            defer { a.lock.unlock() }
            if let j = a.box.made[name] { return .success(j) }
            let at = (made.starts, made.tol)
            do {
                let job: Job
                if name == "v" {
                    job = try Job(path: a.path, probed: a.probed, plan: a.plan, audio: nil, novideo: false,
                                  tools: a.tools, at: at, welcome: nil)
                } else {
                    // Only its one name ("a1", not "a01" nor "a+1"): each name is a job of its own.
                    guard name.hasPrefix("a"), let k = Int(name.dropFirst()), "a\(k)" == name,
                          a.sounds.indices.contains(k) else {
                        return nil
                    }
                    var plan = a.plan
                    plan.video = nil
                    plan.sound = a.sounds[k]
                    job = try Job(path: a.path, probed: a.probed, plan: plan, audio: k, novideo: true, tools: a.tools,
                                  at: at, welcome: nil)
                }
                a.box.made[name] = job
                return .success(job)
            } catch let e as CastError {
                return .failure(e)
            } catch {
                return .failure(.bad("\(error)"))
            }
        }

        /// What it is re-encoded at, else the file's own mean rate with room for its peaks (half as much again).
        /// luchd's conv::bandwidth.
        static func bandwidth(path: String, probed: Probed, plan: Convert.Plan) -> Int {
            let sound = max(plan.sound?.kbps ?? 192, 96) * 1000
            if let v = plan.video { return v.kbps * 1000 + sound }
            let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            let dur = probed.probe.dur
            return dur > 0 && bytes > 0 ? Int(Double(bytes) * 8 / dur * 1.5) : 8_000_000
        }

        /// The master playlist naming `index.m3u8` with its codecs (read from the init piece, made first if need be),
        /// its rate and size: what a Cast TV is given (PROTOCOL.md 4b).
        /// `muxed`: the variant is `index.m3u8` even with several sound tracks (what a Luch receiver is given,
        /// `subs.m3u8`).
        public func master(wait: TimeInterval = Converter.wait, muxed: Bool = false) -> Result<String, CastError> {
            guard let a = alts, !muxed else {
                return piece(nil, wait: wait).map {
                    Convert.masterPlaylistSubs(video: "index.m3u8", codecs: Convert.initCodecs($0),
                                               bandwidth: bandwidth, size: size, alts: [], subs: subAlts)
                }
            }
            // Several sound tracks: the picture alone (v/), each track its own rendition (a<k>/), the codecs from
            // each part's init piece (none at all when one cannot be named).
            var codecs: [String] = []
            var named = true
            func one(_ name: String) -> CastError? {
                switch part(name) {
                case nil: return .bad("no such part")
                case .failure(let e)?: return e
                case .success(let j)?:
                    switch j.piece(nil, wait: wait) {
                    case .failure(let e): return e
                    case .success(let d):
                        let c = Convert.initCodecs(d)
                        if c.isEmpty { named = false }
                        for c in c where !codecs.contains(c) { codecs.append(c) }
                        return nil
                    }
                }
            }
            if let e = one("v") { return .failure(e) }
            var list: [Convert.AudioAlt] = []
            for (k, sound) in a.probed.probe.a.enumerated() {
                // A track that will not convert is left out (the film still plays with the others); only the one
                // chosen is needed.
                if let e = one("a\(k)") {
                    if k == a.def { return .failure(e) }
                    NSLog("[luch] conversion: sound track %d left out: %@", k, "\(e)")
                    continue
                }
                let (lang, title) = k < a.probed.names.count ? a.probed.names[k] : ("", "")
                let ch = a.sounds[k].map { s in
                    s.codec == Convert.ac3 && luch_conv_has_encoder("ac3") != 0 ? s.ch : 2
                } ?? sound.ch
                list.append(.init(name: Convert.altName(title: title, lang: lang, n: k + 1), lang: lang, channels: ch,
                                  uri: "a\(k)/index.m3u8", isDefault: k == a.def))
            }
            if !named { codecs = [] }
            return .success(Convert.masterPlaylistSubs(video: "v/index.m3u8", codecs: codecs, bandwidth: bandwidth,
                                                       size: size, alts: list, subs: subAlts))
        }

        deinit {
            made.stop()
            alts.map { a in a.lock.withLock { a.box.made.values.forEach { $0.stop() } } }
            texts?.end()
        }

        public var playlist: String { Converter.playlist(starts: made.starts, dur: made.dur) }
        func stop() {
            made.stop()
            alts.map { a in a.lock.withLock { a.box.made.values.forEach { $0.stop() } } }
            texts?.end()
        }
        public func piece(_ i: Int?, wait: TimeInterval = Converter.wait) -> Result<Data, CastError> {
            made.piece(i, wait: wait)
        }

        /// The answer to a request for `path` under the playlist's token.
        func answer(_ path: String, head: Bool) -> (status: Int, mime: String, body: Data) {
            // A part of it (a film of several sound tracks: `v/` the picture alone, `a<k>/` a track): that part's job.
            if let slash = path.firstIndex(of: "/") {
                // A text subtitle track's rendition (`s<k>/`): its playlist, or its one WebVTT piece made first.
                let (p, rest) = (String(path[..<slash]), String(path[path.index(after: slash)...]))
                if p.hasPrefix("s") { return subFile(p, rest, head: head) ?? (404, "", Data()) }
                switch part(String(path[..<slash])) {
                case nil: return (404, "", Data())
                case .failure(let e)?:
                    NSLog("[luch] conversion: %@: %@", path, "\(e)")
                    return (503, "", Data())
                case .success(let j)?: return j.answer(String(path[path.index(after: slash)...]), head: head)
                }
            }
            if let f = picFile(path, head: head) { return f }
            if path == "index.m3u8" { return (200, hlsMime, Data(playlist.utf8)) }
            if path == "master.m3u8" || path == "subs.m3u8" {
                if head { return (200, hlsMime, Data()) }
                // subs.m3u8 (a Luch receiver's, entry): the sound chosen, in index.m3u8; master.m3u8: each a rendition.
                switch master(muxed: path == "subs.m3u8") {
                case .success(let m): return (200, hlsMime, Data(m.utf8))
                case .failure(let e):
                    NSLog("[luch] conversion: %@: %@", path, "\(e)")
                    return (503, "", Data())
                }
            }
            let isInit = path == "init.mp4"
            let n = path.hasSuffix(".m4s") ? Int(path.dropLast(4)) : nil
            if !isInit && !(n.map { starts.indices.contains($0) } ?? false) { return (404, "", Data()) }
            let mime = isInit ? "video/mp4" : "video/iso.segment"
            if head { return (200, mime, Data()) }  // asking what it is makes nothing
            switch piece(isInit ? nil : n) {
            case .success(let d) where d.isEmpty: return (404, "", Data())
            case .success(let d): return (200, mime, d)
            case .failure(let e):
                NSLog("[luch] conversion: %@: %@", path, "\(e)")
                return (503, "", Data())
            }
        }
    }

    /// A job's pieces and the thread making them.
    final class Made: @unchecked Sendable {
        let starts: [Double]
        let tol: Double
        let dur: Double
        private let cond = NSCondition()
        private var pieces: [Int: Data] = [:]
        private var initPiece: Data?
        private var asked: Int?
        private var failed: String?
        private var stopped = false

        init(path: String, probed: Probed, plan: Convert.Plan, audio: Int?, novideo: Bool, tools: Tools,
             at: ([Double], Double)?) throws {
            var cfg = LuchConvCfg()
            cfg.bits = 8
            cfg.ch = 2
            cfg.akbps = 192
            let streams = probed.streams
            cfg.audio = audio.map { streams.indices.contains($0) ? streams[$0] : (streams.first ?? -1) } ?? -1
            cfg.seg = pieceSeconds
            cfg.novideo = novideo ? 1 : 0
            // The picture subtitle track burnt into a picture made here (not into the sound alone).
            cfg.burn = plan.burn.flatMap { !novideo && probed.subStreams.indices.contains($0) ? probed.subStreams[$0] : nil }
                ?? -1
            if let v = plan.video, !novideo {
                guard let name = tools.name(v.codec) else { throw CastError.bad("no encoder for \(v.codec)") }
                Converter.put(&cfg.venc, name)
                cfg.w = Int32(v.w)
                cfg.h = Int32(v.h)
                cfg.bits = Int32(v.bits)
                cfg.kbps = Int32(v.kbps)
                cfg.fps = v.fps
            }
            if let s = plan.sound, audio != nil {
                let ac3 = s.codec == Convert.ac3 && luch_conv_has_encoder("ac3") != 0
                Converter.put(&cfg.aenc, ac3 ? "ac3" : "aac")
                cfg.ch = ac3 ? Int32(s.ch) : 2
                cfg.akbps = ac3 ? Int32(s.kbps) : 192
            }
            let copiedVideo = probed.probe.v != nil && plan.video == nil
            let (starts, tol) = try at
                ?? Converter.starts(dur: probed.probe.dur, keys: copiedVideo ? try Converter.keys(path) : nil)
            cfg.tol = tol
            var e = Converter.err()
            guard let c = luch_conv_open(path, &cfg, &e, e.count) else { throw CastError.bad(String(cString: e)) }
            self.starts = starts
            self.tol = tol
            self.dur = probed.probe.dur
            let conv = UnsafeSendable(c)
            let t = Thread { [weak self] in
                self?.work(conv.value)
                luch_conv_close(conv.value)
            }
            t.name = "luch-conv"
            t.start()
        }

        func stop() {
            cond.lock()
            stopped = true
            cond.broadcast()
            cond.unlock()
        }

        /// Piece `i` (or the init piece, `nil`), made if need be; waits for it up to `wait`.
        func piece(_ i: Int?, wait: TimeInterval) -> Result<Data, CastError> {
            if let i, !starts.indices.contains(i) { return .failure(.bad("no such piece")) }
            cond.lock()
            defer { cond.unlock() }
            if asked == nil || i != nil {
                asked = i ?? 0
                cond.broadcast()
            }
            let until = Date().addingTimeInterval(wait)
            while true {
                if let i, let p = pieces[i] { return .success(p) }
                if i == nil, let p = initPiece { return .success(p) }
                if let f = failed { return .failure(.bad(f)) }
                if stopped { return .failure(.bad("stopped")) }
                if !cond.wait(until: until) { return .failure(.bad("the piece took too long")) }
            }
        }

        private func work(_ c: OpaquePointer) {
            var at: Int?  // the next piece the current run makes
            var e = Converter.err()
            while true {
                cond.lock()
                var next: Int?
                while next == nil {
                    if stopped { cond.unlock(); return }
                    if let a = asked {
                        next = (a..<min(a + ahead + 1, starts.count)).first { pieces[$0] == nil }
                    }
                    if next == nil { cond.wait() }
                }
                cond.unlock()
                let want = next!
                let runOn = at.map { $0 <= want && want <= $0 + 1 } ?? false
                let i = runOn ? at! : want
                if !runOn, luch_conv_seek(c, starts[i], &e, e.count) < 0 { return fail(String(cString: e)) }
                let end = i + 1 < starts.count ? starts[i + 1] : dur + 3600
                var data: UnsafePointer<UInt8>?
                var len = 0
                let r = luch_conv_piece(c, end, &data, &len, &e, e.count)
                if r < 0 { return fail(String(cString: e)) }
                let bytes = data.map { Data(bytes: $0, count: len) } ?? Data()
                var ip: UnsafePointer<UInt8>?
                var il = 0
                luch_conv_init(c, &ip, &il)
                cond.lock()
                if initPiece == nil, il > 0, let ip { initPiece = Data(bytes: ip, count: il) }
                pieces[i] = bytes
                evict(made: i)
                cond.broadcast()
                cond.unlock()
                at = r == 0 ? i + 1 : nil
            }
        }

        /// Keeps the pieces around the one asked last, by count and by size: never the one just made nor those from
        /// the one asked to the read-ahead, and those behind it first. Under the lock.
        private func evict(made i: Int) {
            let a = asked ?? i
            var far = pieces.keys.filter { $0 != i && !(a...(a + ahead)).contains($0) }
            far.sort { ($0 > a ? 1 : 0, -abs($0 - a)) < ($1 > a ? 1 : 0, -abs($1 - a)) }
            var bytes = pieces.values.reduce(0) { $0 + $1.count }
            for k in far {
                if pieces.count <= keep && bytes <= keepBytes { break }
                bytes -= pieces.removeValue(forKey: k)?.count ?? 0
            }
        }

        private func fail(_ why: String) {
            NSLog("[luch] conversion: %@", why)
            cond.lock()
            failed = why
            cond.broadcast()
            cond.unlock()
        }
    }

    /// conv.c's tone map of one 16-bit BT.2020 RGB pixel (`trc` 16: PQ, 18: HLG) to 16-bit BT.709 SDR, for tests and
    /// the parity runner's driver (spec/convert.json's `tonemap`).
    public static func tonemap(trc: Int32, peak: Double, _ px: [UInt16]) -> [UInt16] {
        var p = px
        luch_conv_tonemap_px(trc, peak, &p)
        return p
    }

    static func put<T>(_ field: inout T, _ s: String) {
        withUnsafeMutableBytes(of: &field) { raw in
            let n = min(raw.count - 1, s.utf8.count)
            raw.copyBytes(from: s.utf8.prefix(n))
            raw[n] = 0
        }
    }
}

/// A C pointer handed to the job's own thread, used by it alone.
struct UnsafeSendable<T>: @unchecked Sendable {
    let value: T
    init(_ v: T) { value = v }
}
