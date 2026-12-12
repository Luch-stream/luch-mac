// A control channel of its own to one receiver for what is cast to it (PROTOCOL.md 4b-4g), next to a mirroring
// session's: the same hello, then media, photos, documents, YouTube, volume and sleep, and the receiver's reports.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchNet
import LuchProto

/// `@unchecked Sendable`: its state is read and written under `lock` and read from any thread (the presenter view,
/// the menu); the channel it sends on is an actor.
public final class CastSession: @unchecked Sendable {
    public let receiver: Receiver
    /// The receiver's welcome, typed.
    public let welcome: WelcomePayload
    let ctl: AsyncControlChannel
    private let lock = NSLock()
    private var lastState: MediaStatePayload?
    /// Converts a local file the receiver cannot play as it is (PROTOCOL.md 4b): its path, the receiver's welcome, the
    /// codec it said it cannot decode (a retry), the server, the receiver's address and ours, and whether the cast is
    /// still the last (checked before the conversion is shared, which ends the receiver's one before); the `src` to
    /// send via this Mac, or nil when the file goes as it is. Luch.app sets it (LuchConvert's Converter.convert); unset, nothing
    /// is converted.
    nonisolated(unsafe) public static var convert: (@Sendable (_ path: String, _ welcome: [String: JSONValue],
                                                               _ failed: String?, _ server: FileServer, _ client: String,
                                                               _ me: String, _ still: @escaping @Sendable () -> Bool)
                                                               -> Converted?)?
    /// A conversion as the receiver is sent it: its `src`, and the picture subtitle files beside it that go after the
    /// media's own `subs` (PROTOCOL.md 4b).
    public typealias Converted = (src: MediaSource, subs: [MediaSubtitle])
    /// Ends a conversion shared on a server for the receiver at an address: the one whose playlist is at `url`
    /// (only it: a newer one goes on), or with nil whichever it has. Set with `convert`.
    nonisolated(unsafe) public static var unconvert: (@Sendable (_ server: FileServer, _ client: String, _ url: String?)
                                                        -> Void)?
    /// The local file this session's media was cast from, the media as built for it, and whether it went converted
    /// already: a `cannot_decode` from the receiver has it sent once more, converted.
    private struct Retry {
        var path: String
        var media: MediaPayload
        var server: FileServer
        var tried: Bool
        var number: Int
        /// Its media went to the receiver: an error before that is the cast before's.
        var sent = false
    }
    private var retry: Retry?
    /// Casts and shows so far: one that is no longer the last neither shares a conversion nor is sent.
    private var retries = 0
    /// The server the receiver's conversion is shared on and its playlist's link, until it ends.
    private var convertedOn: (server: FileServer, url: String)?
    /// The error the first answer to the last show was.
    private var refused: ErrorPayload?
    private var docPages: (page: Int, pages: Int) = (0, 0)
    private var stopped = false
    /// The channel closed or this sender stopped: `isOver`, kept for whoever cannot wait for the actor.
    private var over = false
    /// The channel's events, one task for the session.
    private var events: Task<Void, Never>?
    /// Every media_state (and a `stopped` one at the end), for whoever follows it (luchctl, the browser).
    public var onState: ((MediaStatePayload) -> Void)?
    /// What is shown changed: something started or ended, a page turned, the video paused (the menu follows it).
    public var onShowing: (() -> Void)?
    private var shown: String?
    /// What waits on the TV for its screen (`screen_not_shown`): "media", "photo", "doc" or "app"; nil when nothing.
    private var waitingFor: String?
    /// Why the session ended ("screen_not_shown", "back", "sender"...); nil while it is on.
    private var endedWith: String?
    /// This show's ready came: a `screen_not_shown` after it (out of order) is old news.
    private var readied = false
    /// The show an `open_app` timer belongs to: a later show makes it stale.
    private var showNumber = 0
    /// `lastState` is this side's own (the wait, or "loading" after a late ready), not the receiver's.
    private var stateIsOurs = false
    /// The TV's screen did not come up for a show and it waits there (`.waiting` with its kind), the screen came up
    /// late (`.shown`), or nobody opened it in that minute (`.nobody`). Called on any thread.
    public var onWait: ((ScreenWait) -> Void)?
    private var volumeNow: VolumePayload?
    /// Every message from the receiver, and `.stop` when what it shows for us ends (the presenter view).
    public var onMessage: ((Message) -> Void)?

    // Previous and next episode (PROTOCOL.md 4b, "Episodes"). The receiver's media_go waits in `go` for whoever
    // switches (the browser's host takes it, BrowserNav.swift); without a new media or nav_failed within
    // `navTimeout` this sender answers nav_failed itself.
    /// How long the browser has to switch the episode after the receiver asked. `nonisolated(unsafe)`: only a test
    /// changes it, before any session.
    nonisolated(unsafe) public static var navTimeout: TimeInterval = 30
    /// How long a media waits for the receiver's media_ready: a slow TV opening its player takes a while, as long as a
    /// page is given to switch an episode (luch-win's READY_WAIT). Photos, documents and apps wait `firstAnswer`.
    /// `nonisolated(unsafe)`: only a test changes it, before any session.
    nonisolated(unsafe) public static var mediaReadyWait: TimeInterval = 30
    private var go: String?
    private var goTimer: DispatchWorkItem?
    /// The media_go waited for (its token), until it is answered, given up on or a newer one comes; nil when none.
    private var goWaiting: UInt64?
    private var lastToken: UInt64 = 0
    private var navKnown = true

    /// The token of the media_go waited for now; nil when none.
    var goToken: UInt64? {
        lock.withLock { goWaiting }
    }

    /// The receiver's media_go the browser's host has not acknowledged yet: "next" or "prev".
    public var pendingGo: String? {
        lock.withLock { go }
    }

    /// The receiver's media_go for the browser's host, with its number, until the host acknowledges that number
    /// (`ackGo`): an answer lost on its way to the host is given again on its next poll.
    public var offeredGo: (to: String, seq: UInt64)? {
        lock.withLock {
            guard let go, let goWaiting else { return nil }
            return (go, goWaiting)
        }
    }

    /// The host has the media_go numbered `seq`: it is not offered again. The wait for the switch goes on (its
    /// timer, the browser's media or nav_failed end it). Another number (an older go's) changes nothing.
    public func ackGo(_ seq: UInt64) {
        lock.withLock { if goWaiting == seq { go = nil } }
    }

    /// False once the receiver said it does not know media_nav (an older one): it is sent no more.
    public var takesNav: Bool {
        lock.withLock { navKnown }
    }

    /// Where the media playing sits in a series, or `.null` to take the offer of other episodes away.
    public func nav(_ nav: JSONValue) async {
        guard takesNav else { return }
        // From the page: one clean line of text each, only the schema's fields (EpisodeNav.swift).
        await ctl.send(.unknown(UnknownMessage(fields: ["t": .string("media_nav"), "nav": EpisodeNav.clean(nav)])))
    }

    /// The episode the receiver asked for cannot be switched to: it says so and goes on.
    public func navFailed(_ detail: String) async {
        lock.withLock { endGo() }
        let why = EpisodeNav.text(detail, limit: EpisodeNav.maxReason)
        await ctl.send(.error(ErrorPayload(code: "nav_failed", detail: why, for: "media_go")))
    }

    /// A media_go is over (switched, failed, ended): nothing waits for it. Under `lock`.
    private func endGo() {
        go = nil
        goWaiting = nil
        goTimer?.cancel()
        goTimer = nil
    }

    private func asked(_ to: String) {
        let token = lock.withLock { () -> UInt64 in
            endGo()
            lastToken &+= 1
            go = to
            goWaiting = lastToken
            return lastToken
        }
        let timer = DispatchWorkItem { [weak self] in self?.goTimedOut(token) }
        lock.withLock { if goWaiting == token { goTimer = timer } }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.navTimeout, execute: timer)
    }

    /// The time for the media_go `token` names is up: when it still waits, this sender answers nav_failed itself.
    /// A timer that fires late (its cancel came while it ran) finds a newer media_go, or an answer, and does nothing.
    func goTimedOut(_ token: UInt64) {
        let late = lock.withLock { () -> Bool in
            guard goWaiting == token else { return false }
            endGo()
            return true
        }
        guard late else { return }
        Task { await ctl.send(.error(ErrorPayload(code: "nav_failed", detail: "the browser did not switch the episode",
                                                  for: "media_go"))) }
    }

    /// The receiver's volume as it last said ({"level":N,"muted":B}); nil when it keeps its volume to itself.
    public var currentVolume: VolumePayload? {
        lock.withLock { volumeNow }
    }

    /// What this session shows on the receiver now: "media", "photo", "doc" or "app"; nil when nothing.
    public var showing: String? {
        lock.withLock { shown }
    }

    /// The document's page (from 0) and page count; (0, 0) without one.
    public var pages: (page: Int, pages: Int) {
        lock.withLock { docPages }
    }

    public var isOpen: Bool {
        get async { !(await ctl.isClosed) }
    }
    /// The channel closed or this sender stopped what it showed: the session is over. Read without an `await`, for the
    /// menu and the local API; `isOpen` asks the channel itself.
    public var isOver: Bool { lock.withLock { over } }
    /// TLS (v1), not the plain port of an older receiver.
    public var isEncrypted: Bool { ctl.secure }

    private init(receiver: Receiver, ctl: AsyncControlChannel, welcome: WelcomePayload) {
        self.receiver = receiver
        self.ctl = ctl
        self.welcome = welcome
    }

    public static func open(_ r: Receiver) async throws -> CastSession {
        let me = senderIdentity()
        return try await open(r, id: me.id, name: me.name, app: Proto.app)
    }

    /// `id` and `name` say who this sender is in the hello (a phone gives its own, not this Mac's).
    public static func open(_ r: Receiver, id: String, name: String, app: String,
                            connector: Connector = .shared) async throws -> CastSession {
        // TLS and pairing when the receiver offers them; fails with "asks for pairing" while a code waits. "show":
        // the TV pushes what it shows (PROTOCOL.md 4o) only to a connection that asks.
        let c = try await connector.open(r, hello: HelloPayload(app: app, id: id, name: name, v: Int(Proto.version),
                                                                want: ["media", "photo", "reports", "show"]))
        guard case let .welcome(welcome) = c.welcome else { throw CastError.bad("\(r.name): not a welcome") }
        let s = CastSession(receiver: c.receiver, ctl: c.channel, welcome: welcome)
        s.volumeNow = welcome.volume
        let stream = await c.channel.eventStream()
        s.events = Task { [weak s] in
            for await event in stream { s?.event(event) }
        }
        return s
    }

    public func can(_ mode: String) -> Bool {
        (welcome.modes ?? []).contains(mode)
    }

    private func event(_ event: ControlEvent) {
        switch event {
        case let .message(msg):
            deliver(msg)
        case .reports:
            // Taken by the connector, as they come (Reports.take).
            break
        case .closed:
            ended("closed")
        }
    }

    private func deliver(_ m: Message) {
        if m.type != MessageType.stop.rawValue { onMessage?(m) }
        switch m {
        case let .unknown(u) where u.fields["t"]?.string == "media_go":
            if let to = u.fields["to"]?.string, to == "next" || to == "prev" { asked(to) }
        case let .error(e) where e.for == "media_nav" && e.code == "unknown":
            lock.withLock { navKnown = false }
        case let .mediaState(state):
            let ignore = lock.withLock { () -> Bool in
                if !stopped {
                    lastState = state
                    stateIsOurs = false
                }
                if !stopped, state.state == "stopped", shown == "media" { shown = nil }
                return stopped
            }
            if !ignore {
                onState?(state)
                onShowing?()
            }
            // The receiver found out while playing that it cannot decode it: once more, converted, from where it was.
            if !ignore, state.state == "error", state.extra["why"]?.string == "cannot_decode",
               let number = lock.withLock({ retry.flatMap { $0.tried || !$0.sent ? nil : $0.number } }) {
                let codec = state.extra["format"]?.object?["codec"]?.string
                Task { [weak self] in
                    guard let self,
                          let again = self.takeRetry(number: number, refused: nil, pos: state.pos,
                                                     why: "cannot_decode", codec: codec) else { return }
                    _ = try? await self.present(again, number: number)
                }
            }
        case .mediaReady:
            // Taken: a cannot_decode from now on is this media's (set here, before a media_state behind it is read).
            lock.withLock {
                stopped = false
                retry?.sent = true
            }
            shownLate()
        case .photoReady, .appOpened:
            shownLate()
        case let .docReady(ready):
            lock.withLock { docPages = (0, ready.pages ?? 0) }
            shownLate()
        case let .error(e) where e.code == "screen_not_shown":
            notShown(e.for)
        case let .error(e):
            failedLate(e)
        case let .docPage(page):
            lock.withLock { docPages.page = page.page ?? 0 }
            onShowing?()
        case let .volume(volume):
            lock.withLock { volumeNow = volume }
            onShowing?()
        case let .stop(stop) where stop.reason == "stopped_elsewhere":
            // Another paired device stopped the show (PROTOCOL.md 4o): who, for its person.
            ended(TVShowing.stoppedElsewhere + OneLine.text(stop.extra["who"]?.string ?? "", limit: TVShowing.maxText))
        case let .stop(stop):
            ended(stop.reason ?? "receiver")
        default:
            break
        }
    }

    /// The kind a show's message makes ("app" for `open_app`).
    static func kind(of wire: String?) -> String {
        wire == MessageType.openApp.rawValue ? "app" : (wire ?? "media")
    }

    /// The TV's screen did not come up for `wire` (PROTOCOL.md 4, "When the screen does not come up"): no failure. The
    /// show waits on the TV for a minute; this session goes on (its files served, its commands sent) meanwhile. Said
    /// once, both by the first answer's wait and by the channel's events.
    private func notShown(_ wire: String?) {
        let kind = Self.kind(of: wire)
        let (new, state, show) = lock.withLock { () -> (Bool, MediaStatePayload?, Int) in
            guard !over, !readied, waitingFor != kind else { return (false, nil, 0) }
            waitingFor = kind
            shown = kind
            guard kind == "media", !stopped else { return (true, nil, showNumber) }
            let s = MediaStatePayload(reason: "screen_not_shown", state: "waiting")
            lastState = s
            stateIsOurs = true
            return (true, s, showNumber)
        }
        guard new else { return }
        if kind == "app" {
            // open_app has no stop (PROTOCOL.md 4): nobody opened it once the receiver's minute is over.
            DispatchQueue.global().asyncAfter(deadline: .now() + (appWaitForTests ?? Self.appWait)) { [weak self] in
                self?.nobodyOpenedApp(show)
            }
        }
        if let state { onState?(state) }
        onShowing?()
        onWait?(.waiting(kind))
    }

    /// A ready after `screen_not_shown`: someone opened Luch on the TV, the show goes on as if it had just come.
    private func shownLate() {
        let (was, state) = lock.withLock { () -> (Bool, MediaStatePayload?) in
            readied = true
            guard waitingFor != nil else { return (false, nil) }
            waitingFor = nil
            guard lastState?.state == "waiting" else { return (true, nil) }
            let s = MediaStatePayload(state: "loading")
            lastState = s
            stateIsOurs = true
            return (true, s)
        }
        guard was else { return }
        if let state { onState?(state) }
        onShowing?()
        onWait?(.shown)
    }

    /// An error for the show that waited (the TV opened it, then could not play it: media_failed, no_app...): the
    /// wait is over, said as the first answer's wait would have said it. The link stays: only this show failed.
    private func failedLate(_ e: ErrorPayload) {
        let words = Self.refusal(e)
        let (was, state) = lock.withLock { () -> (Bool, MediaStatePayload?) in
            guard let kind = waitingFor, e.for == nil || Self.kind(of: e.for) == kind else { return (false, nil) }
            waitingFor = nil
            shown = nil
            guard kind == "media" else { return (true, nil) }
            let s = MediaStatePayload(detail: words, reason: e.code, state: "error")
            lastState = s
            stateIsOurs = false
            return (true, s)
        }
        guard was else { return }
        if let state { onState?(state) }
        onShowing?()
        onWait?(.failed(words))
    }

    /// The `open_app` of show `number` still waits when the receiver's minute is over: nobody opened it.
    private func nobodyOpenedApp(_ number: Int) {
        let was = lock.withLock { () -> Bool in
            guard waitingFor == "app", showNumber == number else { return false }
            waitingFor = nil
            shown = nil
            return true
        }
        guard was else { return }
        onShowing?()
        onWait?(.nobody)
    }

    private func ended(_ reason: String) {
        let (had, was, waited) = lock.withLock { () -> (Bool, String?, Bool) in
            let waited = waitingFor != nil
            waitingFor = nil
            if !over { endedWith = reason }
            over = true
            let had = lastState != nil
            let was = shown
            lastState = nil
            shown = nil
            docPages = (0, 0)
            endGo()
            return (had, was, waited)
        }
        endConversion()
        onMessage?(.stop(StopPayload(reason: reason)))
        if was != nil { onShowing?() }
        if had { onState?(MediaStatePayload(reason: reason, state: "stopped")) }
        if reason == "screen_not_shown" { onWait?(.nobody) } else if waited { onWait?(.shown) }
    }

    public var state: MediaStatePayload? {
        lock.withLock { lastState }
    }

    /// The state as the browser's host passes it on (PROTOCOL.md 4): this side's own as just its state and reason
    /// ({"state":"waiting","reason":"screen_not_shown"}, {"state":"loading"}), the receiver's as it said it.
    public var stateForBrowser: [String: Any]? {
        lock.withLock { () -> [String: Any]? in
            guard let s = lastState else { return nil }
            guard stateIsOurs else { return Message.mediaState(s).dictionary.jsonObject as? [String: Any] }
            var d: [String: Any] = ["state": s.state ?? ""]
            if let reason = s.reason { d["reason"] = reason }
            return d
        }
    }

    /// How long a show's first answer is waited for.
    /// at least 10 s (PROTOCOL.md 4), as a TV whose screen does not come up says so at about 6.5 s; a little more for
    /// a slow network.
    public static let firstAnswer: TimeInterval = 12

    /// How long an `open_app` waits for its screen before this side gives up: the protocol has no stop for it, so the
    /// receiver's minute and a little more (as luch-win's SCREEN_WAIT).
    public static let appWait: TimeInterval = 70
    /// A shorter wait in the tests.
    var appWaitForTests: TimeInterval?

    /// What a show's error says, as the first answer's wait says it.
    public static func refusal(_ e: ErrorPayload) -> String {
        let code = e.code ?? "error"
        if code == "unknown" { return "this receiver version cannot show that yet: update it" }
        if code == "no_app" { return "the TV has no YouTube app" }
        return code + (e.detail.map { ": \($0)" } ?? "")
    }

    /// What waits on the TV for its screen to come up ("media", "photo", "doc", "app"); nil when nothing does.
    public var waiting: String? {
        lock.withLock { waitingFor }
    }

    /// Why the session ended ("screen_not_shown" when nobody opened the show on the TV); nil while it is on.
    public var endReason: String? {
        lock.withLock { endedWith }
    }

    /// Sends what `items` make, and waits for the receiver to take it. Returns "media", "photo", "doc" or "app".
    public func cast(_ items: [String], options: CastOptions, server: FileServer) async throws -> String {
        var items = items
        #if os(macOS)
        for (i, s) in items.enumerated() where Cast.kind(s) == .document && Cast.ext(s) != "pdf" {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("luch-doc", isDirectory: true)
            items[i] = try Cast.toPDF(try Cast.fileURL(s), outDir: out).path
        }
        #endif
        var msg = try Cast.build(items, o: options, server: server, client: receiver.address, me: ctl.localAddress)
        let local = Self.localMedia(items)
        guard case var .media(m) = msg, options.sources.isEmpty,
              let path = local ?? Self.mediaLink(m, server: server), let convert = Self.convert else {
            lock.withLock {
                retries += 1
                retry = nil
            }
            endConversion()
            return try await present(msg)
        }
        let base = m
        let number = lock.withLock { () -> Int in
            retries += 1
            retry = nil
            return retries
        }
        let began = Date()
        // A link of a type the receiver plays goes as it is; a cannot_decode converts it then (Retry).
        let asIs = local == nil && Self.playsAsIs(m, welcome: welcomeJSON)
        let made = asIs ? nil : convert(path, welcomeJSON, nil, server, receiver.address, ctl.localAddress) { [weak self] in
            self?.lock.withLock { self?.retries == number } ?? false
        }
        let src = made?.src
        // Another cast or show came while this one was converted: it is not sent (nor ends the newer conversion).
        let current = lock.withLock { () -> Bool in
            guard retries == number else { return false }
            retry = Retry(path: path, media: base, server: server, tried: src != nil, number: number)
            if let url = src?.url { convertedOn = (server, url) }
            return true
        }
        guard current else {
            // Shared before the newer cast came: that conversion alone ends.
            if let url = src?.url { Self.unconvert?(server, receiver.address, url) }
            throw CastError.bad("another cast came first")
        }
        if let src {
            m.src = [src]
            m.via = "sender"
            Self.addSubs(&m, made?.subs ?? [])
            if options.moved { Convert.startedLater(&m, took: Date().timeIntervalSince(began)) }
            msg = .media(m)
        } else {
            endConversion()
        }
        do {
            return try await present(msg, number: number)
        } catch {
            // The receiver said at once that it cannot decode it: the same file once more, converted to fit.
            guard let again = takeRetry(number: number, refused: lock.withLock({ refused }), pos: nil) else { throw error }
            return try await present(again, number: number)
        }
    }

    deinit {
        // A session let go ends its receiver's conversion too.
        if let c = convertedOn { Self.unconvert?(c.server, receiver.address, c.url) }
    }

    /// Ends the receiver's conversion, if it has one (outside the lock).
    private func endConversion() {
        if let c = lock.withLock({ () -> (server: FileServer, url: String)? in
            defer { convertedOn = nil }
            return convertedOn
        }) { Self.unconvert?(c.server, receiver.address, c.url) }
    }

    /// The local file among a cast's items that goes as media.
    /// A file `m` (built by Cast.build) has the Mac relay to the TV (a link via the sender, not a playlist): the
    /// converter's path to it, read through the same relay on the loopback (its headers, cookies and browser gateway
    /// kept; Converter's link reader). luchd's media_link.
    public static func mediaLink(_ m: MediaPayload, server: FileServer) -> String? {
        guard m.via == "sender", let src = m.src?.first, let url = src.url,
              let (item, mime) = server.item(of: url), case let .relay(origin, _, _) = item else { return nil }
        let named = (origin.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? "").lowercased()
        if ["mpegurl", "dash+xml"].contains(where: { (src.mime ?? mime).contains($0) })
            || [".m3u8", ".m3u", ".mpd"].contains(where: { named.hasSuffix($0) }) { return nil }
        let t = server.share(item, client: "127.0.0.1", mime: mime)
        return Cast.linkPath(server.url(host: "127.0.0.1", token: t, name: "media"))
    }

    /// Whether a Luch receiver is sent the link `m` names as it is, unread here first: its type is one the receiver
    /// says it plays. One that then finds it cannot decode it gets it converted; reading every link first would ask
    /// its origin once more, with the page's cookies, for each cast. luchd's plays_as_is.
    public static func playsAsIs(_ m: MediaPayload, welcome: [String: JSONValue]) -> Bool {
        guard let mime = m.src?.first?.mime, !mime.isEmpty, case let .array(types)? = welcome["media_types"] else {
            return false
        }
        return types.contains(.string(mime))
    }

    public static func localMedia(_ items: [String]) -> String? {
        guard let first = items.first(where: { Cast.kind($0) == .media || (Cast.isURL($0) && Cast.kind($0) == .unknown) }),
              !Cast.isURL(first) else { return nil }
        return try? Cast.fileURL(first).path
    }

    /// The receiver's welcome as JSON, as the conversion's plan reads it.
    var welcomeJSON: [String: JSONValue] {
        guard let d = try? JSONEncoder().encode(welcome) else { return [:] }
        return (try? JSONDecoder().decode([String: JSONValue].self, from: d)) ?? [:]
    }

    /// The media converted after the receiver said it cannot decode it (`why: cannot_decode`), once per cast and only
    /// while that cast (`number`) is still this session's; from `pos` when it was playing.
    private func takeRetry(number: Int, refused: ErrorPayload?, pos: Double?, why: String? = nil,
                           codec: String? = nil) -> Message? {
        let why = why ?? refused?.why
        guard why == "cannot_decode", let convert = Self.convert else { return nil }
        guard let r = lock.withLock({ () -> Retry? in
            guard var r = retry, r.number == number, !r.tried else { return nil }
            r.tried = true
            retry = r
            return r
        }) else { return nil }
        let failed = codec ?? refused?.format?.codec ?? ""
        guard let made = convert(r.path, welcomeJSON, failed, r.server, receiver.address, ctl.localAddress, { [weak self] in
            self?.lock.withLock { self?.retry?.number == number } ?? false
        }) else { return nil }
        let src = made.src
        // Still the last after sharing too; else this conversion alone ends and a newer cast's own goes on.
        guard let url = src.url, lock.withLock({ () -> Bool in
            guard retry?.number == number else { return false }
            convertedOn = (r.server, url)
            return true
        }) else {
            Self.unconvert?(r.server, receiver.address, src.url)
            return nil
        }
        var m = r.media
        m.src = [src]
        m.via = "sender"
        Self.addSubs(&m, made.subs)
        if let pos, pos > 0 { m.start = pos }
        return .media(m)
    }

    /// A conversion's picture subtitle files after the media's own `subs` (PROTOCOL.md 4b).
    static func addSubs(_ m: inout MediaPayload, _ subs: [MediaSubtitle]) {
        if !subs.isEmpty { m.subs = (m.subs ?? []) + subs }
    }

    /// This side's address as the receiver sees it: what links to this sender's file server carry.
    public var localAddress: String { ctl.localAddress }

    /// Sends a `photo`, `media`, `doc` or `open_app` made by the caller (its links already shared), and waits for the
    /// receiver to take it. Returns "media", "photo", "doc" or "app".
    public func show(_ msg: Message) async throws -> String {
        // Something else shown: a cannot_decode no longer concerns the file cast before, nor its conversion.
        lock.withLock {
            retries += 1
            retry = nil
        }
        endConversion()
        return try await present(msg)
    }

    /// Sends `msg` and waits for its answer; `number` is the media cast it is, whose cannot_decode while playing then
    /// counts (one coming before it was taken is the media's before).
    private func present(_ msg: Message, number: Int? = nil) async throws -> String {
        lock.withLock { refused = nil }
        let t = msg.type
        // A new episode is the answer to the receiver's media_go.
        if t == MessageType.media.rawValue { lock.withLock { endGo() } }
        await ctl.drain()
        // A show still waiting for the TV's screen is replaced: its wait (and the waiting state said for it) ends.
        let endedWait = lock.withLock { () -> Bool in
            let ended = waitingFor != nil
            if ended, stateIsOurs, lastState?.state == "waiting" { lastState = nil }
            stopped = false
            waitingFor = nil
            readied = false
            showNumber += 1
            return ended
        }
        if endedWait { onWait?(.shown) }
        await ctl.send(msg)
        guard let r = await answer(["media_ready", "photo_ready", "doc_ready", "app_opened"], to: t,
                                   timeout: t == MessageType.media.rawValue ? Self.mediaReadyWait : Self.firstAnswer) else {
            // Sent, so it may still start there late: whoever asked stops it (CastError.unanswered).
            throw CastError.unanswered("\(receiver.name) did not answer")
        }
        let kind = Self.kind(of: t)
        var taken = true
        if case let .error(e) = r, e.code != "screen_not_shown" { taken = false }
        if let number, taken {
            lock.withLock { if retry?.number == number { retry?.sent = true } }
        }
        if case let .error(e) = r, e.code == "screen_not_shown" {
            // Not a failure: the show waits on the TV until someone opens Luch there, or a minute.
            notShown(e.for ?? t)
            return kind
        }
        if case let .error(e) = r {
            lock.withLock { refused = e }
            throw CastError.bad(Self.refusal(e))
        }
        lock.withLock { shown = kind }
        onShowing?()
        return kind
    }

    /// The answer to the request `own` sent: one of `types`, or an error for it. An error for something else (a
    /// media_cmd refused, PROTOCOL.md 4o) is not taken for it.
    private func answer(_ types: Set<String>, to own: String, timeout: TimeInterval) async -> Message? {
        let until = Date().addingTimeInterval(timeout)
        while let m = await ctl.waitFor(types.union(["error"]), timeout: max(0, until.timeIntervalSinceNow)) {
            if case let .error(e) = m, let about = e.for, about != own { continue }
            return m
        }
        return nil
    }

    /// Pointer, ink, blank and page turns (PROTOCOL.md 4h): on this channel, as only the sender of what is shown may
    /// draw on it.
    public func send(_ m: Message) async {
        await ctl.send(m)
    }

    /// A `media_cmd` built from `cmd`'s own fields.
    public func command(_ cmd: MediaCmdPayload) async {
        await ctl.send(.mediaCmd(cmd))
    }

    public func stop() async {
        lock.withLock { stopped = true }
        await ctl.send(.stop(StopPayload()))
        ended("sender")
    }

    public func sleep() async throws {
        await ctl.drain()
        await ctl.send(.sleep(SleepPayload()))
        guard let r = await answer(["sleeping"], to: "sleep", timeout: 5) else { return } // the TV went with its network
        if case let .error(e) = r {
            switch e.sleep {
            case "off": throw CastError.bad("sleep is off on the receiver: turn on \"Luch\" in its accessibility settings")
            case "no": throw CastError.bad("the receiver's Android is too old to be put to sleep (9 or newer)")
            default: throw CastError.bad("this receiver version cannot sleep yet: update it")
            }
        }
    }

    /// "0".."100", "+", "-", "mute", "unmute"; the receiver's volume after it. "" only reads it.
    public func volume(_ what: String) async throws -> VolumePayload {
        var m = VolumePayload()
        switch what {
        case "":
            guard let v = currentVolume else { throw CastError.bad("the TV keeps its volume to itself") }
            return v
        case "+", "up": m.step = 1
        case "-", "down": m.step = -1
        case "mute": m.muted = true
        case "unmute": m.muted = false
        default:
            guard let n = Int(what.replacingOccurrences(of: "%", with: "")), (0...100).contains(n) else {
                throw CastError.bad("volume: 0..100, +, -, mute or unmute")
            }
            m.level = Double(n)
        }
        await ctl.drain()
        await ctl.send(.volume(m))
        guard let r = await answer(["volume"], to: "volume", timeout: 3) else { throw CastError.bad("no answer") }
        if case .error = r { throw CastError.bad("the TV keeps its volume to itself") }
        guard case let .volume(v) = r else { throw CastError.bad("no answer") }
        return v
    }

    /// "next", "prev" or a page from 1; returns "page/pages".
    public func page(_ what: String) async throws -> String {
        let (page, pages) = lock.withLock { docPages }
        guard pages > 0 else { throw CastError.bad("no document on that receiver") }
        let to: Int
        switch what {
        case "next", "+": to = min(page + 1, pages - 1)
        case "prev", "-": to = max(page - 1, 0)
        default:
            guard let n = Int(what), (1...pages).contains(n) else { throw CastError.bad("page 1..\(pages), next or prev") }
            to = n - 1
        }
        await ctl.send(.docPage(DocPagePayload(page: to)))
        return "\(to + 1)/\(pages)"
    }

    public func close() async {
        endConversion()
        await ctl.bye()
    }
}

/// A show whose screen the TV could not bring up (PROTOCOL.md 4, "When the screen does not come up").
public enum ScreenWait: Equatable, Sendable {
    /// It waits on the TV: "media", "photo", "doc" or "app".
    case waiting(String)
    /// The screen came up late, or the show ended otherwise: the wait is over.
    case shown
    /// Nobody opened Luch on the TV in that minute: the TV stopped it.
    case nobody
    /// The TV opened it and then could not show it: what the first answer would have said.
    case failed(String)
}
