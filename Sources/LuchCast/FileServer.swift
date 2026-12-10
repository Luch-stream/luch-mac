// What a receiver fetches when something is cast (luch-android PROTOCOL.md 4a, 4b, 4g): local files with Range, and
// links relayed through this Mac (fetched with the page's headers, passed on unchanged; HLS playlists rewritten to
// point back here). Each thing has a random token in its path and answers only the receiver it was shared with.
// The same design as luch-linux's luchd/src/cast.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

public enum CastItem: Equatable {
    case file(URL)
    /// `through`: fetched not by this Mac but by the browser that cast it, through the extension's host on this Mac
    /// (`via: browser`, CastOptions.through): our request goes to `through` followed by the link, percent-encoded.
    case relay(url: String, headers: [String: String], through: String? = nil)
    /// A folder at the origin: our link's path after the token is fetched from under `base` (a DASH manifest's pieces).
    case relayFolder(base: String, headers: [String: String], through: String? = nil)
    /// A file made only when the receiver first asks for it, by `FileServer.provide` (a phone's photo still in iCloud,
    /// a HEIC turned into JPEG): a list of 200 photos goes at once, and each is fetched when the TV turns to it.
    case provided(key: String)
    /// This Mac's sound as it is captured (LuchTV's LiveSound), registered by `shareLive`: each fetch gets it from
    /// then on, without an end.
    case live(key: String)
    /// What `FileServer.make` makes on request, by its key and the path after the token (a converted file's
    /// playlist and pieces: `index.m3u8`, `init.mp4`, `<n>.m4s`, PROTOCOL.md 4b).
    case made(key: String)
}

/// A live stream the server hands out: what each fetch gets.
public protocol LiveFeed: AnyObject {
    /// Its Content-Type.
    var mime: String { get }
    /// `contentFeatures.dlna.org` of it.
    var dlnaFeatures: String { get }
    /// A new listener: its first bytes, then what comes from now on.
    func listen() -> LiveListener
}

/// One fetch of a live stream: a queue of pieces that keeps the newest `keep` (one that falls behind loses what it
/// missed rather than fall further behind), until closed.
public final class LiveListener: @unchecked Sendable {
    public let head: Data
    private let cond = NSCondition()
    private var pieces: [Data] = []
    private var closed = false
    private let keep: Int
    /// Called once it is closed (the feed counts its listeners).
    public var onClose: (() -> Void)?

    public init(head: Data = Data(), keep: Int = 512) {
        self.head = head
        self.keep = keep
    }

    /// Adds a piece; false once closed.
    @discardableResult
    public func put(_ d: Data) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        guard !closed else { return false }
        pieces.append(d)
        if pieces.count > keep { pieces.removeFirst(pieces.count - keep) }
        cond.signal()
        return true
    }

    /// The next piece, waiting up to `seconds`; nil when closed, or when nothing came (`timedOut`).
    public func next(within seconds: Double) -> (Data?, timedOut: Bool) {
        cond.lock()
        defer { cond.unlock() }
        let until = Date().addingTimeInterval(seconds)
        while pieces.isEmpty && !closed {
            if !cond.wait(until: until) { return (nil, true) }
        }
        if pieces.isEmpty { return (nil, false) }
        return (pieces.removeFirst(), false)
    }

    public func close() {
        cond.lock()
        let was = closed
        closed = true
        cond.broadcast()
        cond.unlock()
        if !was { onClose?() }
    }

    public var isClosed: Bool { cond.withLock { closed } }
}

public final class FileServer {
    /// The port receivers fetch from, fixed so a firewall can be opened for it (as on Linux).
    public static let defaultPort: UInt16 = 47810

    private struct Entry {
        let item: CastItem
        let client: String
        var mime: String
        /// Sent with every answer for it (a DLNA TV's `CaptionInfo.sec`).
        var headers: [(String, String)] = []
        /// A SubRip file served as WebVTT, the only text a Chromecast reads.
        var vtt = false
    }

    /// `contentFeatures.dlna.org` for what plays (DLNA 7.4.1.3.17): byte seeks work (OP=01), streaming transfer, DLNA
    /// 1.5. Many TVs will not play a link whose server does not say so when asked.
    public static let dlnaStream = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
    /// The same for a playlist converted here (PROTOCOL.md 4b): made as it is asked for, so no byte seeks; converted.
    public static let dlnaMade = "DLNA.ORG_OP=00;DLNA.ORG_CI=1;DLNA.ORG_FLAGS=01700000000000000000000000000000"
    /// The same for a picture: interactive transfer, no seeking.
    public static let dlnaPhoto = "DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=00D00000000000000000000000000000"

    public private(set) var port: UInt16 = 0
    /// Makes the file of a `.provided` item, on the thread serving the request (it may wait for a download); nil when
    /// it cannot be had. Set once before anything is shared.
    public var provide: (@Sendable (String) -> URL?)?
    /// How far a `.provided` item's answer is: its key, bytes sent and all to send, on the serving thread. Set once
    /// before anything is shared.
    public var sending: (@Sendable (String, UInt64, UInt64) -> Void)?
    /// Answers a `.made` item's request on the serving thread (it may wait for a piece to be made): its key, the path
    /// after the token, and whether it is a HEAD (which makes nothing); the status, the type and the body. Set once
    /// before anything is shared.
    public var make: (@Sendable (_ key: String, _ path: String, _ head: Bool) -> (status: Int, mime: String, body: Data))?
    /// Told the key of a `.made` item no longer served (unshared, or its receiver's session ended), outside the lock.
    public var dropped: (@Sendable (String) -> Void)?
    private var listenFD: Int32 = -1
    private var shared: [String: Entry] = [:]
    private var lives: [String: LiveFeed] = [:]
    private let lock = NSLock()
    private let session: URLSession
    /// For the browser's way: the extension's host on this Mac, never through a proxy.
    private let local: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config)
        let direct = URLSessionConfiguration.ephemeral
        direct.timeoutIntervalForRequest = 30
        direct.connectionProxyDictionary = [:]
        local = URLSession(configuration: direct)
    }

    /// Listens on `port` (any free one when it is taken) on `address` ("0.0.0.0" for every interface).
    public func start(port: UInt16 = FileServer.defaultPort, address: String = "0.0.0.0") throws {
        // Every interface: both families on one socket (a receiver reached over IPv6 fetches over IPv6, PROTOCOL.md
        // 2); one address: that one alone.
        func open(_ p: UInt16) -> (Int32, UInt16)? {
            if address == "0.0.0.0" {
                return dualStackSocket(type: SOCK_STREAM, port: p, reuse: true).map { ($0.fd, $0.port) }
            }
            guard let a = HostAddress(address) else { return nil }
            let fd = socket(a.socketFamily, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, soRecvAnyIf, &yes, socklen_t(MemoryLayout<Int32>.size))
            let ok = a.withSockaddr(port: p) { bind(fd, $0, $1) } == 0 && listen(fd, 16) == 0
            if !ok { close(fd); return nil }
            let bound = socketPort(fd)
            return (fd, bound)
        }
        guard let (fd, bound) = open(port) ?? open(0) else {
            throw NSError(domain: "luch.cast", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot listen"])
        }
        self.port = bound
        listenFD = fd
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    public func stop() {
        if listenFD >= 0 { close(listenFD) }
        listenFD = -1
    }

    /// Makes `item` fetchable by `client` (its IPv4 address); returns its token. A folder already shared with the
    /// client keeps its token (a live manifest names the same ones every few seconds).
    public func share(_ item: CastItem, client: String, mime: String) -> String {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        lock.lock()
        // A link the converter reads on the loopback keeps its token too: one per link, not per cast.
        var keeps = false
        if case .relayFolder = item { keeps = true }
        if case .relay = item, client == "127.0.0.1" { keeps = true }
        if keeps, let (old, _) = shared.first(where: { $0.value.item == item && $0.value.client == client }) {
            lock.unlock()
            return old
        }
        shared[token] = Entry(item: item, client: client, mime: mime)
        lock.unlock()
        return token
    }

    /// A host as a URL names it: an IPv6 address in brackets, without its zone (it names this Mac's interface; the
    /// receiver reaches a link-local one through the interface its control connection came on).
    public static func urlHost(_ host: String) -> String { HostAddress(host)?.urlHost ?? host }

    /// Whether a connection from `peer` is the client a share was made for: the same address, zones left out, or
    /// for a global IPv6 one the same /64 (the receiver may fetch from a temporary address of its own; the link has
    /// a random token in it all the same).
    static func sameClient(_ client: String, _ peer: String) -> Bool {
        if client == peer { return true }
        guard let a = HostAddress(client), let b = HostAddress(peer) else { return false }
        return a.samePeer(b)
    }

    public func url(host: String, token: String, name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "x"
        return "http://\(FileServer.urlHost(host)):\(port)/\(token)/\(encoded)"
    }

    /// Makes the live stream `feed` fetchable by `client`; returns its token.
    public func shareLive(_ feed: LiveFeed, client: String) -> String {
        let key = UUID().uuidString
        lock.withLock { lives[key] = feed }
        return share(.live(key: key), client: client, mime: feed.mime)
    }

    /// `token` is not served any more (a live stream that ended).
    public func unshare(_ token: String) {
        lock.lock()
        let item = shared.removeValue(forKey: token)?.item
        if case .live(let key)? = item { lives[key] = nil }
        lock.unlock()
        if case .made(let key)? = item { dropped?(key) }
    }

    /// Nothing shared with `client` is served any more (its session ended).
    /// A live stream (`shareLive`) is not: another session ending at the same address (a DLNA Stop before a new
    /// play, a Cast group at its leader's address) does not cut it; `unshare` ends it.
    public func forget(client: String) {
        lock.lock()
        var made: [String] = []
        shared = shared.filter {
            if case .live = $0.value.item { return true }
            if $0.value.client == client, case .made(let key) = $0.value.item { made.append(key) }
            return $0.value.client != client
        }
        lock.unlock()
        for key in made { dropped?(key) }
    }

    /// The token of one of our links.
    private static func token(of url: String) -> String? {
        url.components(separatedBy: "://").dropFirst().first?.split(separator: "/", omittingEmptySubsequences: false)
            .dropFirst().first.map(String.init)
    }

    /// What the shared link `url` serves, and its type.
    public func item(of url: String) -> (item: CastItem, mime: String)? {
        guard let t = Self.token(of: url) else { return nil }
        return lock.withLock { shared[t].map { ($0.item, $0.mime) } }
    }

    /// Serves the shared link `url` (a converted playlist's) under `mime` from now on: the name a DLNA TV was told in
    /// its DIDL, which some compare with the answer's Content-Type. Its playlists only; its pieces keep their own.
    public func setMime(url: String, mime: String) {
        guard let t = Self.token(of: url) else { return }
        lock.lock()
        shared[t]?.mime = mime
        lock.unlock()
    }

    /// Adds a header to every answer for the shared link `url` (one of ours).
    public func addHeader(url: String, name: String, value: String) {
        guard let t = Self.token(of: url) else { return }
        lock.lock()
        shared[t]?.headers.append((name, value))
        lock.unlock()
    }

    /// Serves the shared SubRip file `url` as WebVTT from now on; false when it is no local SubRip file of ours.
    public func asVTT(url: String) -> Bool {
        guard let t = Self.token(of: url) else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let e = shared[t], case .file(let f) = e.item, f.pathExtension.lowercased() == "srt" else { return false }
        shared[t]?.vtt = true
        shared[t]?.mime = "text/vtt"
        return true
    }

    public var sharedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return shared.count
    }

    // MARK: - serving

    private func acceptLoop() {
        while listenFD >= 0 {
            var a = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listenFD, $0, &len) }
            }
            if fd < 0 { if listenFD < 0 { return }; continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            let peer = HostAddress(storage: a)?.description ?? ""
            Thread.detachNewThread { [weak self] in
                self?.serve(fd: fd, peer: peer)
                close(fd)
            }
        }
    }

    struct Request {
        var path = ""
        var head = false
        var options = false
        var range: String?
        var close = false
        /// A DLNA TV asked `getcontentFeatures.dlna.org: 1`.
        var dlnaFeatures = false
        /// A DLNA TV's `transferMode.dlna.org`, echoed back.
        var transferMode: String?
        /// A Chromecast's page fetches with an `Origin`: the answer needs CORS headers.
        var origin = false
    }

    /// What a Chromecast's page may ask before fetching (everything here is behind a token and one client anyway).
    static let corsPreflight = [("Access-Control-Allow-Origin", "*"), ("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS"),
                                ("Access-Control-Allow-Headers", "Range, Content-Type, Origin, Accept"),
                                ("Access-Control-Max-Age", "600")]

    /// The headers an answer for `e` adds: the entry's own, DLNA's when asked, CORS for a page.
    private static func extraHeaders(_ e: Entry, _ req: Request) -> [(String, String)] {
        var h = e.headers
        if req.dlnaFeatures {
            let made: Bool
            if case .made = e.item { made = true } else { made = false }
            h.append(("contentFeatures.dlna.org", e.mime.hasPrefix("image/") ? dlnaPhoto : made ? dlnaMade : dlnaStream))
        }
        if let m = req.transferMode { h.append(("transferMode.dlna.org", m)) }
        if req.origin {
            h.append(("Access-Control-Allow-Origin", "*"))
            h.append(("Access-Control-Expose-Headers", "Content-Length, Content-Range, Accept-Ranges"))
        }
        return h
    }

    /// SubRip as WebVTT: a header, and the decimal comma of the times made a point.
    public static func srtToVTT(_ srt: String) -> String {
        var out = "WEBVTT\n\n"
        let text = srt.hasPrefix("\u{feff}") ? String(srt.dropFirst()) : srt
        text.enumerateLines { line, _ in
            out += (line.contains("-->") ? line.replacingOccurrences(of: ",", with: ".") : line) + "\n"
        }
        return out
    }

    /// Reads one request head; nil at the end of the connection.
    static func readRequest(_ fd: Int32, carry: inout Data) -> Request? {
        while carry.range(of: Data("\r\n\r\n".utf8)) == nil {
            if carry.count > 16 * 1024 { return nil }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            carry.append(contentsOf: chunk[0..<n])
        }
        let end = carry.range(of: Data("\r\n\r\n".utf8))!
        let head = String(decoding: carry[carry.startIndex..<end.lowerBound], as: UTF8.self)
        carry.removeSubrange(carry.startIndex..<end.upperBound)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        var r = Request()
        let method = first.first.map(String.init) ?? ""
        r.path = first.count > 1 ? String(first[1]) : "/"
        r.head = method == "HEAD"
        r.options = method == "OPTIONS"
        if first.count > 2 && first[2] == "HTTP/1.0" { r.close = true }
        if method != "GET" && method != "HEAD" && !r.options { r.path = "" }
        for l in lines {
            guard let colon = l.firstIndex(of: ":") else { continue }
            let k = l[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if k == "range" { r.range = v }
            if k == "connection" && v.lowercased() == "close" { r.close = true }
            if k == "getcontentfeatures.dlna.org" && v == "1" { r.dlnaFeatures = true }
            if k == "transfermode.dlna.org" { r.transferMode = v }
            if k == "origin" { r.origin = true }
        }
        return r
    }

    private func serve(fd: Int32, peer: String) {
        var carry = Data()
        while let req = FileServer.readRequest(fd, carry: &carry) {
            if req.options {
                // A Chromecast's page asks first whether it may fetch with a Range header (CORS preflight).
                if !FileServer.respond(fd, 204, headers: FileServer.corsPreflight) || req.close { return }
                continue
            }
            let token = req.path.split(separator: "/").first.map(String.init) ?? ""
            lock.lock()
            let entry = shared[token]
            lock.unlock()
            guard let entry else {
                if !FileServer.respond(fd, 404) || req.close { return }
                continue
            }
            guard FileServer.sameClient(entry.client, peer) else {
                if !FileServer.respond(fd, 403) || req.close { return }
                continue
            }
            let extra = FileServer.extraHeaders(entry, req)
            let keep: Bool
            switch entry.item {
            case .file(let url) where entry.vtt:
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                keep = FileServer.respond(fd, 200, headers: [("Content-Type", "text/vtt; charset=utf-8")] + extra,
                                          body: req.head ? Data() : Data(FileServer.srtToVTT(text).utf8))
            case .file(let url): keep = FileServer.sendFile(fd, url: url, mime: entry.mime, req: req, extra: extra)
            case .provided(let key):
                if let url = provide?(key) {
                    let told = sending.map { f in { (sent: UInt64, total: UInt64) in f(key, sent, total) } }
                    keep = FileServer.sendFile(fd, url: url, mime: entry.mime, req: req, extra: extra, progress: told)
                    // Told it is over however it ended: a receiver gone halfway must not leave it "sending".
                    sending?(key, 1, 1)
                } else {
                    keep = FileServer.respond(fd, 503, headers: extra)
                }
            case .live(let key):
                guard let feed = lock.withLock({ lives[key] }) else { return }
                FileServer.sendLive(fd, feed: feed, req: req)
                return
            case .made(let key):
                let rest = String(req.path.dropFirst(token.count + 2).split(separator: "?").first ?? "")
                if let (status, made, body) = make?(key, rest, req.head) {
                    // A playlist under the name it was told (setMime), when one was.
                    let mime = made.hasSuffix("mpegurl") && entry.mime.hasSuffix("mpegurl") ? entry.mime : made
                    keep = FileServer.respond(fd, status, headers: (status == 200 ? [("Content-Type", mime)] : []) + extra,
                                              body: req.head ? Data() : body)
                } else {
                    keep = FileServer.respond(fd, 404, headers: extra)
                }
            case .relay(let url, let headers, let through):
                keep = relay(fd, url: url, headers: headers, through: through, req: req, client: entry.client, extra: extra)
            case .relayFolder(let base, let headers, let through):
                // "/<token>/<path under the folder>?<query>"
                let rest = req.path.dropFirst(token.count + 2)
                keep = relay(fd, url: base + rest, headers: headers, through: through, req: req, client: entry.client,
                             extra: extra)
            }
            if !keep || req.close { return }
        }
    }

    static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 410: return "Gone"
        case 416: return "Range Not Satisfiable"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    /// A live stream: its type and DLNA's live headers, no length, then the sound from now on until the fetch goes
    /// away or the stream ends. A request for a later byte than the first is answered 416: nothing of it is kept.
    /// The connection ends with it.
    static func sendLive(_ fd: Int32, feed: LiveFeed, req: Request) {
        if let r = req.range?.trimmingCharacters(in: .whitespaces).lowercased(),
           !(r.hasPrefix("bytes=") && r.dropFirst(6).trimmingCharacters(in: .whitespaces).hasPrefix("0-")) {
            respond(fd, 416, headers: [("Content-Range", "bytes */*")])
            return
        }
        var head = "HTTP/1.1 200 OK\r\nContent-Type: \(feed.mime)\r\nCache-Control: no-cache, no-store\r\n"
            + "Accept-Ranges: none\r\nConnection: close\r\n"
        if req.dlnaFeatures { head += "contentFeatures.dlna.org: \(feed.dlnaFeatures)\r\n" }
        head += "transferMode.dlna.org: \(req.transferMode ?? "Streaming")\r\n"
        if req.origin { head += "Access-Control-Allow-Origin: *\r\n" }
        head += "\r\n"
        guard write(fd, Data(head.utf8)), !req.head else { return }
        // A write wakes every few seconds to see whether the stream ended: a paused speaker that stops reading keeps
        // its fetch (what it misses is dropped from its queue) until the stream ends or a minute without a byte.
        var wait = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let l = feed.listen()
        defer { l.close() }
        if !l.head.isEmpty, !liveWrite(fd, l.head, l) { return }
        while true {
            let (piece, timedOut) = l.next(within: 5)
            if l.isClosed { return }
            if let piece {
                if !liveWrite(fd, piece, l) { return }
            } else if !timedOut {
                return
            }
        }
    }

    /// How long a live fetch may take no bytes before it is let go.
    static let liveStall: Double = 60

    /// Writes all of `data` to a live fetch: through send timeouts while `l` is open, up to `liveStall` without
    /// progress; false when the fetch went away, the stream ended, or it stalled that long.
    static func liveWrite(_ fd: Int32, _ data: Data, _ l: LiveListener) -> Bool {
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> Bool in
            var off = 0
            var progress = Date()
            while off < p.count {
                let n = Darwin.send(fd, p.baseAddress!.advanced(by: off), p.count - off, 0)
                if n > 0 {
                    off += n
                    progress = Date()
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                guard n < 0, errno == EAGAIN || errno == EWOULDBLOCK, !l.isClosed,
                      Date().timeIntervalSince(progress) < liveStall else { return false }
            }
            return true
        }
    }

    @discardableResult
    static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> Bool in
            var off = 0
            while off < p.count {
                let n = Darwin.send(fd, p.baseAddress!.advanced(by: off), p.count - off, 0)
                if n <= 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
    }

    @discardableResult
    static func respond(_ fd: Int32, _ code: Int, headers: [(String, String)] = [], body: Data = Data()) -> Bool {
        var head = "HTTP/1.1 \(code) \(reason(code))\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(body.count)\r\n\r\n"
        return write(fd, Data(head.utf8)) && write(fd, body)
    }

    /// `bytes=a-b`, `bytes=a-` or `bytes=-n` of `size` bytes: the first and last byte, or nil when unsatisfiable.
    public static func parseRange(_ r: String, size: UInt64) -> (UInt64, UInt64)? {
        guard size > 0, r.hasPrefix("bytes=") else { return nil }
        let spec = r.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }
        let start: UInt64, end: UInt64
        if parts[0].isEmpty {
            guard let n = UInt64(parts[1]) else { return nil }
            start = size > n ? size - n : 0
            end = size - 1
        } else {
            guard let s = UInt64(parts[0]) else { return nil }
            start = s
            if parts[1].isEmpty { end = size - 1 } else { guard let e = UInt64(parts[1]) else { return nil }; end = min(e, size - 1) }
        }
        return start <= end && start < size ? (start, end) : nil
    }

    static func sendFile(_ fd: Int32, url: URL, mime: String, req: Request, extra: [(String, String)] = [],
                         progress: ((UInt64, UInt64) -> Void)? = nil) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value else {
            return respond(fd, 404)
        }
        defer { try? h.close() }
        var code = 200
        var (start, end): (UInt64, UInt64) = (0, size == 0 ? 0 : size - 1)
        if let r = req.range {
            guard let range = parseRange(r, size: size) else {
                return respond(fd, 416, headers: [("Content-Range", "bytes */\(size)")])
            }
            (start, end) = range
            code = 206
        }
        let length = size == 0 ? 0 : end - start + 1
        var head = "HTTP/1.1 \(code) \(reason(code))\r\nContent-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\n"
        if code == 206 { head += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        guard write(fd, Data(head.utf8)) else { return false }
        if req.head || length == 0 { return true }
        do { try h.seek(toOffset: start) } catch { return false }
        var left = length
        progress?(0, length)
        while left > 0 {
            let chunk = h.readData(ofLength: Int(min(left, 256 * 1024)))
            if chunk.isEmpty { return false }
            guard write(fd, chunk) else { return false }
            left -= UInt64(chunk.count)
            progress?(length - left, length)
        }
        return true
    }

    // MARK: - relay

    private func localAddress(_ fd: Int32) -> String { LuchProto.localAddress(of: fd) }

    /// The link the browser's way is asked for: `through` (ending in "/") and the link, percent-encoded whole.
    public static func throughURL(_ through: String, _ url: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return through + (url.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }

    private func relay(_ fd: Int32, url: String, headers: [String: String], through: String?, req: Request, client: String,
                       extra: [(String, String)]) -> Bool {
        guard let u = URL(string: through.map { FileServer.throughURL($0, url) } ?? url) else { return FileServer.respond(fd, 502) }
        var r = URLRequest(url: u)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if let range = req.range { r.setValue(range, forHTTPHeaderField: "Range") }
        let pipe = RelayPipe(fd: fd, head: req.head, extra: extra)
        let task = (through == nil ? session : local).dataTask(with: r)
        task.delegate = pipe
        task.resume()
        pipe.done.wait()
        if pipe.failed && !pipe.wroteHead { return FileServer.respond(fd, 502) }
        if let manifest = pipe.manifest {
            let me = localAddress(fd)
            let base = pipe.finalURL ?? url
            let out = Dash.rewrite(String(decoding: manifest, as: UTF8.self), base: base) { dir in
                let t = self.share(.relayFolder(base: dir, headers: headers, through: through), client: client, mime: "")
                return "http://\(FileServer.urlHost(me)):\(self.port)/\(t)/"
            }
            return FileServer.respond(fd, 200, headers: [("Content-Type", "application/dash+xml")] + extra,
                                      body: req.head ? Data() : Data(out.utf8))
        }
        if let playlist = pipe.playlist {
            let me = localAddress(fd)
            let base = pipe.finalURL ?? url
            let text = String(decoding: playlist, as: UTF8.self)
            let out = Playlist.rewrite(text, base: base) { abs in
                let t = self.share(.relay(url: abs, headers: headers, through: through), client: client, mime: "")
                return self.url(host: me, token: t, name: Playlist.lastSegment(abs))
            }
            return FileServer.respond(fd, 200, headers: [("Content-Type", "application/vnd.apple.mpegurl")] + extra,
                                      body: req.head ? Data() : Data(out.utf8))
        }
        return pipe.keepAlive && !pipe.failed
    }
}

/// Streams a URLSession response to the receiver's socket as it comes; a playlist is kept whole instead.
final class RelayPipe: NSObject, URLSessionDataDelegate {
    let fd: Int32
    let head: Bool
    let extra: [(String, String)]
    let done = DispatchSemaphore(value: 0)
    var wroteHead = false
    var failed = false
    var keepAlive = true
    var playlist: Data?
    /// A DASH manifest, kept whole like a playlist to be rewritten.
    var manifest: Data?
    var finalURL: String?

    init(fd: Int32, head: Bool, extra: [(String, String)]) {
        self.fd = fd
        self.head = head
        self.extra = extra
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 502
        // Through the browser, where the link ended up after its redirects comes as a header: our request went to the
        // extension's host, not there.
        finalURL = http?.value(forHTTPHeaderField: "X-Luch-URL") ?? response.url?.absoluteString
        let type = (http?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if status < 300 && Playlist.isPlaylist(url: finalURL ?? "", contentType: type) {
            playlist = Data()
            completionHandler(.allow)
            return
        }
        if status < 300 && Dash.isManifest(url: finalURL ?? "", contentType: type) {
            manifest = Data()
            completionHandler(.allow)
            return
        }
        var h = "HTTP/1.1 \(status) \(FileServer.reason(status))\r\n"
        // URLSession unpacks a gzipped answer by itself: the origin's length is the packed one, so none is passed on.
        let encoding = (http?.value(forHTTPHeaderField: "Content-Encoding") ?? "").lowercased()
        let packed = !encoding.isEmpty && encoding != "identity"
        for k in ["Content-Type", "Content-Length", "Content-Range", "Accept-Ranges", "Last-Modified", "ETag"]
            where !(packed && k == "Content-Length") {
            if let v = http?.value(forHTTPHeaderField: k) { h += "\(k): \(v)\r\n" }
        }
        for (k, v) in extra { h += "\(k): \(v)\r\n" }
        if packed || http?.value(forHTTPHeaderField: "Content-Length") == nil {
            h += "Connection: close\r\n"
            keepAlive = false
        }
        h += "\r\n"
        wroteHead = FileServer.write(fd, Data(h.utf8))
        if !wroteHead || head {
            completionHandler(.cancel)
            done.signal()
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if playlist != nil {
            playlist!.append(data)
            if playlist!.count > 4 * 1024 * 1024 { failed = true; dataTask.cancel() }
            return
        }
        if manifest != nil {
            manifest!.append(data)
            if manifest!.count > 4 * 1024 * 1024 { failed = true; dataTask.cancel() }
            return
        }
        if !FileServer.write(fd, data) {
            failed = true
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil && (error as NSError?)?.code != NSURLErrorCancelled { failed = true }
        if !head || !wroteHead { done.signal() }
    }
}

public enum Playlist {
    public static func isPlaylist(url: String, contentType: String) -> Bool {
        if contentType.contains("mpegurl") { return true }
        let path = url.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? url
        return path.lowercased().hasSuffix(".m3u8")
    }

    public static func lastSegment(_ url: String) -> String {
        let path = url.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? url
        let name = path.split(separator: "/").last.map(String.init) ?? ""
        return name.isEmpty ? "x" : name
    }

    /// `rel` against `base`: absolute, scheme-relative, root-relative or relative.
    public static func resolve(base: String, _ rel: String) -> String {
        if let b = URL(string: base), let r = URL(string: rel, relativeTo: b) { return r.absoluteURL.absoluteString }
        return rel
    }

    /// Every link of an HLS playlist (lines that are not tags, and `URI="..."` in tags) made absolute and mapped.
    public static func rewrite(_ text: String, base: String, map: (String) -> String) -> String {
        var out = ""
        for line in text.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { out += "\n"; continue }
            if t.hasPrefix("#") {
                var l = line
                var from = l.startIndex
                while let r = l.range(of: "URI=\"", range: from..<l.endIndex),
                      let close = l[r.upperBound...].firstIndex(of: "\"") {
                    let new = map(resolve(base: base, String(l[r.upperBound..<close])))
                    l.replaceSubrange(r.upperBound..<close, with: new)
                    from = l.index(r.upperBound, offsetBy: new.count + 1, limitedBy: l.endIndex) ?? l.endIndex
                }
                out += l + "\n"
            } else {
                out += map(resolve(base: base, t)) + "\n"
            }
        }
        return out
    }
}
