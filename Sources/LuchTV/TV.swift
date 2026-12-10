// TVs without the Luch app (luch-linux docs/other-tvs.md): DLNA/UPnP renderers and Chromecasts play what `cast` is
// given, fetching it over HTTP from the FileServer like a Luch receiver does. They are found next to the Luch
// receivers (SSDP, mDNS `_googlecast._tcp`), shown in the same list, one row per TV, and driven by the same local
// commands: cast, media_cmd, media_state, stop_cast, volume. What they report is told as Luch's `media_state`.
// The same design as luchd/src/tv/mod.rs.
// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import LuchProto

/// How a TV is talked to, best first for media: Luch (its own receiver: mirroring, the lowest latency, everything),
/// then Google Cast (state pushed to us, subtitles, speed, about 2 s to start; the screen through Cast Streaming),
/// then DLNA (state polled once a second, subtitles only on some TVs, one speed). Miracast (over MS-MICE) and AirPlay
/// show the screen only: from a Mac, AirPlay is the system's own mirroring (docs/other-tvs.md says why).
public enum TVKind: String, CaseIterable, Comparable, Sendable {
    case luch, cast, dlna, miracast, airplay

    /// From a row's id: TVs without Luch have "cast:", "dlna:", "miracast:" or "airplay:" ids, as luchctl's kind_of
    /// on Linux.
    public static func of(_ id: String) -> TVKind {
        for k in allCases where k != .luch && id.hasPrefix(k.rawValue + ":") { return k }
        return .luch
    }

    var rank: Int { TVKind.allCases.firstIndex(of: self)! }
    public static func < (a: TVKind, b: TVKind) -> Bool { a.rank < b.rank }

    /// The order for showing this screen (luchd's `tv::RANKING`): Luch (15-40 ms), Cast Streaming (~130-250 ms),
    /// Miracast (~100-250 ms, few sinks on the network), AirPlay (the system's, 75-170 ms lead); DLNA never.
    public static let mirrorOrder: [TVKind] = [.luch, .cast, .miracast, .airplay]

    /// What can be done over it.
    public var can: [String] {
        switch self {
        case .luch: return ["mirror", "media", "photo", "doc", "apps", "volume", "subs", "rate", "audio"]
        case .cast: return ["mirror", "media", "photo", "volume", "subs", "rate", "audio"]
        case .dlna: return ["media", "photo", "volume", "subs", "audio"]
        case .miracast: return ["mirror"]
        case .airplay: return ["mirror", "media", "photo", "audio", "volume"]
        }
    }

    /// The way it is shown as (LuchWays): this Mac reaches Miracast over the network only, which is MS-MICE.
    public var way: String { self == .miracast ? "mice" : rawValue }

    /// The kind of a way's name (LuchWays), the inverse of `way`.
    public init?(way: String) {
        self.init(rawValue: way == "mice" ? "miracast" : way)
    }

    /// About how long a press takes to show on the TV (ms), measured on real devices of each kind.
    public var controlMs: Int {
        switch self {
        case .luch: return 30
        case .cast, .airplay: return 150
        case .dlna: return 600
        case .miracast: return 0
        }
    }
}

public struct TVError: Error, LocalizedError, Equatable {
    public let message: String
    /// What the TV said, where code depends on it: a Cast LAUNCH_ERROR's reason ("NOT_FOUND"), "NO_SOUND" when Cast
    /// Streaming took none of the sound offered.
    public var code: String?
    public init(_ message: String, code: String? = nil) {
        self.message = message
        self.code = code
    }
    public var errorDescription: String? { message }
}

/// A TV found on the network that is not (only) a Luch receiver.
public struct Device: Equatable, Sendable {
    /// "dlna:<UDN>", "cast:<id>", "miracast:<container id>" or "airplay:<device id>": stable across restarts, never
    /// a Luch id.
    public var id: String
    public var kind: TVKind
    public var name: String
    public var model: String
    public var address: String
    public var port: UInt16
    public var control: Control
    /// The network interface it was found on (0: any): what reaches it is sent from there, past a VPN.
    public var interface: UInt32 = 0
    /// False for a device with nothing to look at: a Cast speaker or speaker group, a DLNA renderer of sound alone.
    public var screen = true
    /// What a DLNA renderer says it plays (ConnectionManager's GetProtocolInfo Sink); empty when it said nothing.
    public var sink: [String] = []

    /// A Google Cast speaker group (its own `_googlecast` entry at its leader's address).
    public var castGroup: Bool { kind == .cast && model == LiveSound.castGroupModel }

    public enum Control: Equatable, Sendable {
        /// AVTransport's control URL and service type as announced (SOAP actions are named with it), and
        /// RenderingControl's when there is one.
        case dlna(avTransport: String, avType: String, rendering: (url: String, type: String)?)
        case cast
        /// A Miracast sink on the network (MS-MICE): invited on this TCP port (7250).
        case mice
        /// An AirPlay device: what it announced (AirPlayDNS).
        case airplay(AirPlayInfo)

        public static func == (a: Control, b: Control) -> Bool {
            switch (a, b) {
            case (.cast, .cast), (.mice, .mice): return true
            case let (.airplay(x), .airplay(y)): return x == y
            case let (.dlna(u1, t1, r1), .dlna(u2, t2, r2)):
                return u1 == u2 && t1 == t2 && r1?.url == r2?.url && r1?.type == r2?.type
            default: return false
            }
        }
    }

    /// What it does here: its kind's, or less for an AirPlay device (a speaker, a screen that needs FairPlay).
    public var can: [String] {
        if case .airplay(let info) = control { return info.can }
        // A speaker: this Mac's sound (a DLNA one also plays music files).
        if !screen { return kind == .dlna ? ["media", "volume", "audio"] : ["audio", "volume"] }
        return kind.can
    }

    public init(id: String, kind: TVKind, name: String, model: String, address: String, port: UInt16, control: Control,
                interface: UInt32 = 0) {
        self.interface = interface
        self.id = id
        self.kind = kind
        self.name = name
        self.model = model
        self.address = address
        self.port = port
        self.control = control
    }
}

// MARK: - one list

/// One way to reach a TV, as the list is built from: Luch receivers and devices alike.
public struct Entry: Equatable {
    public var kind: TVKind
    public var id: String
    public var name: String
    public var model: String
    public var address: String
    public var port: UInt16
    /// What this way does for this TV (its kind's, unless the device says less).
    public var can: [String]
    /// Its files and links go after every other way's (an old-way AirPlay TV: its `/play` tells nothing of what plays
    /// or when it ends), as luchd's `media_last`.
    public var mediaLast = false
    /// False for a speaker (nothing to look at).
    public var screen = true

    public init(kind: TVKind, id: String, name: String, model: String, address: String, port: UInt16,
                can: [String]? = nil, screen: Bool = true) {
        self.screen = screen
        self.kind = kind
        self.id = id
        self.name = name
        self.model = model
        self.address = address
        self.port = port
        self.can = can ?? kind.can
    }

    public init(_ d: Device) {
        self.init(kind: d.kind, id: d.id, name: d.name, model: d.model, address: d.address, port: d.port, can: d.can,
                  screen: d.screen && !(d.kind == .airplay && !d.can.contains("mirror") && !d.can.contains("media")))
        if case .airplay(let info) = d.control { mediaLast = info.oldWay }
    }

    /// Its place for files and links (luchd's and luch-win's order): Luch, Cast, AirPlay paired the HomeKit way (its
    /// play queue tells what plays), DLNA, then a way that goes last (the old way's AirPlay).
    var mediaRank: Int {
        if mediaLast { return 5 }
        switch kind {
        case .luch: return 0
        case .cast: return 1
        case .airplay: return 2
        case .dlna: return 3
        case .miracast: return 4
        }
    }

    /// A Google Cast speaker group: always a row of its own.
    public var castGroup: Bool { kind == .cast && model == LiveSound.castGroupModel }

    /// About how far behind this Mac its sound alone plays (ms), where that is seconds or close: a Cast speaker through
    /// Cast Streaming, a Cast group or a DLNA renderer through a live HTTP stream (LiveSound). Nil for the rest.
    public var soundMs: Int? {
        guard can.contains("audio") else { return nil }
        switch kind {
        case .cast where castGroup: return LiveSound.castHTTPMs
        case .cast where !screen: return LiveSound.fellBack(id) ? LiveSound.castHTTPMs : LiveSound.castStreamMs
        case .dlna: return LiveSound.dlnaMs
        default: return nil
        }
    }
}

/// Puts the ways that lead to one TV together: the same address, each kind once (two Chromecasts at one address are
/// a TV and a speaker group, two rows; a speaker group is never a way to the device it is announced from). Every
/// group's ways go best first; groups come in a stable order, by name.
public func group(_ entries: [Entry]) -> [[Entry]] {
    let all = entries.sorted { ($0.kind, $0.id) < ($1.kind, $1.id) }
    var groups: [[Entry]] = []
    for e in all {
        if !e.castGroup, let i = groups.firstIndex(where: {
            !$0[0].castGroup && $0[0].address == e.address && $0.allSatisfy { $0.kind != e.kind }
        }) {
            groups[i].append(e)
        } else {
            groups.append([e])
        }
    }
    return groups.sorted { ($0[0].name, $0[0].id) < ($1[0].name, $1[0].id) }
}

/// The way to use for a row id: the best, or the one of kind `forced`. Nil when the id names no row, or the TV has
/// no such way.
public func pick(_ groups: [[Entry]], id: String, forced: TVKind?) -> Entry? {
    guard let g = groups.first(where: { $0.contains { $0.id == id } }) else { return nil }
    guard let forced else { return g.first }
    return g.first { $0.kind == forced }
}

/// The way to play a link, a file or photos on a row: the one of kind `forced`, else the TV's best way that plays it
/// (`need` "media" or "photo"; nil: either) in the order of `Entry.mediaRank`: Luch, Cast, a paired AirPlay, DLNA, an
/// old-way AirPlay (which says nothing of what it plays). A way that shows the screen only (Miracast) is passed by,
/// and so is one that does not do the `need` (an AirPlay speaker). Nil when it has none that does, or not the one
/// forced.
public func pickMedia(_ groups: [[Entry]], id: String, forced: TVKind?, need: String? = nil) -> Entry? {
    guard let g = groups.first(where: { $0.contains { $0.id == id } }) else { return nil }
    let plays = { (e: Entry) in need.map { e.can.contains($0) } ?? (e.can.contains("media") || e.can.contains("photo")) }
    if let forced { return g.first { $0.kind == forced && plays($0) } }
    return g.filter(plays).min { $0.mediaRank < $1.mediaRank }
}

/// The way to show this screen on a row: the one of kind `forced`, else the first of `TVKind.mirrorOrder` the TV has.
/// Nil when it has none (a DLNA renderer) or not the one forced.
public func pickMirror(_ groups: [[Entry]], id: String, forced: TVKind?) -> Entry? {
    guard let g = groups.first(where: { $0.contains { $0.id == id } }) else { return nil }
    let mirrors = { (e: Entry) in e.can.contains("mirror") }
    if let forced { return g.first { $0.kind == forced && TVKind.mirrorOrder.contains(forced) && mirrors($0) } }
    return TVKind.mirrorOrder.lazy.compactMap { k in g.first { $0.kind == k && mirrors($0) } }.first
}

/// The way this Mac's sound alone goes to row `id` when it has no way that mirrors: a speaker (Cast, Cast group,
/// AirPlay, DLNA) or a DLNA TV; nil when none plays it.
public func pickSound(_ groups: [[Entry]], id: String) -> Entry? {
    guard let g = groups.first(where: { $0.contains { $0.id == id } }) else { return nil }
    let order: [TVKind] = [.cast, .airplay, .dlna]
    return order.lazy.compactMap { k in
        g.first { $0.kind == k && $0.can.contains("audio") && !$0.can.contains("mirror") }
    }.first
}

/// Whether row `id` is a speaker: nothing to look at on any of its ways.
public func isSpeaker(_ groups: [[Entry]], id: String) -> Bool {
    guard let g = groups.first(where: { $0.contains { $0.id == id } }) else { return false }
    return g.allSatisfy { !$0.screen }
}

/// The menu's words for playing this Mac's sound the way `e` goes, with how late it is where that is noticeable.
public func soundWords(_ e: Entry) -> String {
    guard let ms = e.soundMs, ms >= 1000 else { return "Play This Computer's Sound" }
    return "Play This Computer's Sound (about \(ms / 1000) s behind)"
}

// MARK: - what to play

public struct Sub: Equatable {
    public var url: String
    public var mime: String
    public var lang: String

    public init(url: String, mime: String, lang: String) {
        self.url = url
        self.mime = mime
        self.lang = lang
    }
}

/// One thing for a TV to play or show, from the message `Cast.build` makes for a Luch receiver.
public struct Media: Equatable {
    public var url = ""
    public var mime = ""
    public var title = ""
    public var start = 0.0
    public var paused = false
    public var poster: String?
    public var subs: [Sub] = []
    /// A picture rather than something that plays.
    public var photo = false
    /// All the pictures of a `photo` message (an album) or a PDF's pages, `url` the one at `photoIndex`: every way
    /// turns through them (Album.swift).
    public var photos: [Media] = []
    public var photoIndex = 0
    /// A slideshow: the album turns by itself every so many seconds.
    public var interval: Double?
    /// Makes picture `n` ready to be fetched before it is shown (a PDF's page drawn when first needed).
    public var prepare: Prepare?
    /// Served by this Mac (a local file or relayed), so byte ranges work; otherwise the TV fetches a site itself.
    public var ours = false
    /// An HLS playlist of fMP4 pieces (a conversion, LuchConvert): Cast's receiver is told so, it assumes MPEG-TS.
    public var fmp4 = false

    public init() {}

    /// The first (best) source of a `media` message, or the first picture of a `photo` one. Documents and the TV's
    /// apps are Luch's alone.
    public init(message m: Message) throws {
        switch m {
        case let .media(media):
            let src = (media.src ?? []).first
            url = src?.url ?? ""
            mime = src?.mime ?? ""
            title = media.title ?? ""
            start = media.start ?? 0
            paused = media.paused ?? false
            poster = media.poster
            subs = (media.subs ?? []).map { Sub(url: $0.url ?? "", mime: $0.mime ?? "", lang: $0.lang ?? "") }
            ours = media.via == "sender"
        case let .photo(photos):
            let items = (photos.items ?? []).map { p -> Media in
                var i = Media()
                i.url = p.url ?? ""
                i.mime = p.mime ?? ""
                i.title = p.name ?? ""
                i.photo = true
                i.ours = true
                return i
            }
            let at = min(max(photos.index ?? 0, 0), max(items.count - 1, 0))
            let p = items.indices.contains(at) ? items[at] : Media()
            url = p.url
            mime = p.mime
            title = p.title
            photo = true
            self.photos = items
            photoIndex = at
            ours = true
        case .doc: throw TVError("this TV cannot show documents: only a Luch receiver can")
        case .openApp: throw TVError("this TV cannot open YouTube from here: only a Luch receiver can")
        default: throw TVError("nothing this TV can play")
        }
    }

    /// The MIME type to announce: the known one, else what most TVs take.
    var mimeOrDefault: String {
        mime.isEmpty ? (photo ? "image/jpeg" : "video/mp4") : mime
    }
}

// MARK: - a session

/// What a session is asked: a `media_cmd` (without "t"), a Luch `volume` message, to end (the TV stops), or to leave
/// (something newer plays there now: the TV is left alone).
public enum Ask {
    case cmd(MediaCmdPayload)
    case volume(VolumePayload)
    case stop
    case leave
}

/// A monotonic clock in seconds.
func now() -> Double { ProcessInfo.processInfo.systemUptime }

/// Makes picture `n` of an album ready to be fetched (Media.prepare); equal only to itself.
public final class Prepare: Equatable, @unchecked Sendable {
    let ready: (Int) throws -> Void

    public init(_ ready: @escaping (Int) throws -> Void) { self.ready = ready }

    public static func == (a: Prepare, b: Prepare) -> Bool { a === b }
}

/// The answer to one ask, waited for by whoever asked: the TV's volume after a `volume` ask, nothing after a command.
final class Reply {
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: Result<VolumePayload?, TVError>?

    func send(_ r: Result<VolumePayload?, TVError>) {
        lock.lock()
        let first = result == nil
        if first { result = r }
        lock.unlock()
        if first { done.signal() }
    }

    func wait(_ seconds: Double) -> Result<VolumePayload?, TVError>? {
        guard done.wait(timeout: .now() + seconds) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

/// A queue one thread waits on, with a deadline.
final class Mailbox<T> {
    private let cond = NSCondition()
    private var items: [T] = []
    private(set) var closed = false

    /// False when closed: nobody takes it any more.
    @discardableResult
    func put(_ x: T) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        guard !closed else { return false }
        items.append(x)
        cond.signal()
        return true
    }

    /// The next item, or nil once `until` (a `now()` time) has passed.
    func take(until: Double) -> T? {
        cond.lock()
        defer { cond.unlock() }
        while items.isEmpty {
            let left = until - now()
            if left <= 0 { return nil }
            _ = cond.wait(until: Date().addingTimeInterval(left))
        }
        return items.removeFirst()
    }

    /// Nothing more goes in; what is left is handed back.
    func close() -> [T] {
        cond.lock()
        closed = true
        let left = items
        items = []
        cond.unlock()
        return left
    }
}

/// A TV playing something for us. Its thread tells `media_state`s and ends with a `stopped` one.
public final class TVSession {
    let asks = Mailbox<(Ask, Reply)>()
    let tell = Teller()
    public let device: Device
    /// What it shows, as `cast` answered: "media", "photo" or "doc" (a PDF's pages as pictures).
    public internal(set) var kind = "media"

    init(device: Device, onState: StateSink?) {
        self.device = device
        tell.onState = { [weak self] v in
            if let self { onState?(self, v) }
        }
    }

    /// Asks the session; waits up to 10 s for the TV.
    public func ask(_ a: Ask) -> Result<VolumePayload?, TVError> {
        let r = Reply()
        guard asks.put((a, r)) else { return .failure(TVError("the TV is no longer playing")) }
        return r.wait(10) ?? .failure(TVError("the TV did not answer"))
    }

    /// What the TV last said it plays, as Luch's `media_state`.
    public var state: MediaStatePayload { tell.last }
    public var ended: Bool { asks.closed }

    private let volumeLock = NSLock()
    private var volumeNow: VolumePayload?

    /// The TV's volume as it last said; nil until it has.
    public var volume: VolumePayload? {
        volumeLock.lock()
        defer { volumeLock.unlock() }
        return volumeNow
    }

    func noteVolume(_ v: VolumePayload) {
        volumeLock.lock()
        volumeNow = v
        volumeLock.unlock()
    }

    /// The session's thread is done: asks still waiting are told so.
    func finish(_ why: String) {
        for (_, r) in asks.close() { r.send(.failure(TVError("the TV is no longer playing"))) }
        tell.stopped(why)
    }
}

/// Tells states as Luch receivers do (PROTOCOL.md 4b): on every change of state or rate, on a jump of the position
/// (a seek), and every 5 s while playing; `by` says whether our ask or the TV's own remote caused it.
final class Teller {
    private let lock = NSLock()
    private var lastValue = MediaStatePayload()
    private var lastSent: Double?
    private var askedAt: Double?
    private var force = false
    /// Told with every state from now on (an album's `photos`, `photo_index`, `interval`); a change is told.
    private var extras: [String: JSONValue] = [:]
    var onState: ((Message) -> Void)?

    /// `key` told with every state from now on; nil leaves it out.
    func with(_ key: String, _ v: JSONValue?) {
        lock.lock()
        extras[key] = v
        lock.unlock()
    }

    var last: MediaStatePayload {
        lock.lock()
        defer { lock.unlock() }
        return lastValue
    }

    /// We just asked the TV something: the next state is told even if it looks the same (a short seek, "do":
    /// "state"), and what follows is "by" the sender.
    func asked() {
        lock.lock()
        askedAt = now()
        force = true
        lock.unlock()
    }

    /// The TV's state now: "loading", "playing", "paused", "ended" or "error", where it is and how long it is.
    func tell(_ state: String, pos: Double, dur: Double?, rate: Double) {
        let pos = (pos * 10).rounded() / 10
        lock.lock()
        let since = lastSent.map { now() - $0 }
        let was = lastValue.state ?? ""
        let lastPos = lastValue.pos ?? 0
        let lastRate = lastValue.rate
        let expected = was == "playing" && since != nil ? lastPos + since! * (lastRate ?? 1) : lastPos
        let changed = was != state || lastRate != rate || abs(pos - expected) > 2.5 || lastValue.dur != dur
            || lastValue.extra != extras
        let due = force || (state == "playing" && (since ?? 5) >= 5)
        let by = askedAt.map { now() - $0 < 3 } == true ? "sender" : "receiver"
        let ex = extras
        lock.unlock()
        guard changed || due else { return }
        var v = MediaStatePayload(by: by, dur: dur, live: dur == nil && state != "loading" && state != "error",
                                  pos: pos, rate: rate, state: state)
        v.extra = ex
        send(v)
    }

    /// The end: `reason` "ended" (played to the end), "sender" (stop_cast), "receiver" (stopped on the TV), "replaced"
    /// (something else plays there now) or "gone" (the TV went away).
    func stopped(_ reason: String) {
        send(MediaStatePayload(reason: reason, state: "stopped"))
    }

    func error(_ detail: String) {
        send(MediaStatePayload(detail: detail, state: "error"))
    }

    private func send(_ v: MediaStatePayload) {
        lock.lock()
        force = false
        lastValue = v
        lastSent = now()
        let f = onState
        lock.unlock()
        f?(.mediaState(v))
    }
}

/// Every media_state of a session, the last one `stopped`; called on the session's thread, from the first one on.
public typealias StateSink = (TVSession, Message) -> Void

/// Starts playing `m` on `d`; returns once the TV has taken it. `wake` wakes the TV another way (its Google Cast way)
/// where a way needs it: an AirPlay TV of the old way, whose screensaver ends a picture at once.
public func play(_ d: Device, _ m: Media, wake: (() throws -> Void)? = nil, onState: StateSink? = nil) throws -> TVSession {
    switch d.control {
    case .dlna: return Album.wanted(m) ? try DLNA.showAlbum(d, m, onState: onState) : try DLNA.play(d, m, onState: onState)
    case .cast: return try CastV2.play(d, m, onState: onState)
    case .airplay(let info):
        guard m.photo ? info.can.contains("photo") || info.mirrors : info.media else {
            throw TVError("\(d.name) \(info.screen ? "shows this screen only" : "plays sound only"): it plays no videos or photos from here")
        }
        if m.photo && info.oldWay {
            // Stills keyed by FairPlay, the album with them.
            return try AirPlayStill.showOldWay(d, info: info, album: m, wake: wake, onState: onState)
        }
        return try AirPlayPlay.play(d, m, info: info, onState: onState)
    case .mice: throw TVError("\(d.name) shows this screen only: it plays no videos or photos from here")
    }
}

/// The address of this machine the TV reaches: the source the routing table picks for it (no packet leaves).
public func localAddress(for tv: String) -> String? {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = UInt16(9).bigEndian
    guard inet_pton(AF_INET, tv, &a.sin_addr) == 1 else { return nil }
    let ok = withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    } == 0
    guard ok else { return nil }
    var me = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &me) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &len) } }
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &me.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
    return String(cString: buf)
}

/// "H:MM:SS", the time format of AVTransport.
public func hms(_ t: Double) -> String {
    let t = Int(max(0, t))
    return String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
}

/// "H+:MM:SS[.F+]" (also "MM:SS", fractions as decimals or "F0/F1") in seconds; nil for "NOT_IMPLEMENTED" or "".
public func parseHMS(_ s: String) -> Double? {
    let s = s.trimmingCharacters(in: .whitespaces)
    let parts = s.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
    let whole = parts[0], frac = parts.count > 1 ? parts[1] : ""
    var t = 0.0
    for p in whole.split(separator: ":", omittingEmptySubsequences: false) {
        guard let n = UInt64(p) else { return nil }
        t = t * 60 + Double(n)
    }
    var f = 0.0
    if let slash = frac.firstIndex(of: "/") {
        guard let a = Double(frac[..<slash]), let b = Double(frac[frac.index(after: slash)...]), b > 0 else { return nil }
        f = a / b
    } else if !frac.isEmpty {
        guard frac.allSatisfy(\.isNumber), let x = Double("0.\(frac)") else { return nil }
        f = x
    }
    return t + f
}

/// A JSON object as text, for the wire.
func json(_ v: [String: Any]) -> String {
    let d = (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    return String(decoding: d, as: UTF8.self)
}
