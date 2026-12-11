// The TVs found so far and what they play for us; the local API's commands for them (cast, media_cmd, media_state,
// stop_cast, volume), as luchd's D-Bus object does for its `tv::Tvs`.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCast
import LuchProto

public final class TVs {
    private let lock = NSLock()
    private var found: [String: (device: Device, seen: Double)] = [:]
    /// What plays for each row (a row's id is its best way's id, whichever way plays).
    private var sessions: [String: TVSession] = [:]
    /// "type/instance" as mDNS named it -> device id, for its removal.
    private var instances: [String: String] = [:]
    /// The DNS-SD types followed: Chromecasts, and whatever else `browse` added before `start`.
    private var browsers = [ServiceBrowser(type: CastDNS.type, make: CastDNS.device)]
    private let wake = DispatchSemaphore(value: 0)
    private var started = false

    /// The list changed, or what plays on a TV did (the menu follows it). Called on any thread.
    public var onChange: (() -> Void)?
    /// Every media_state of a row, the last one `stopped`.
    public var onState: ((_ row: String, Message) -> Void)?

    /// A device not seen again for this long is gone (SSDP has no reliable bye; mDNS tells removals itself).
    static let forgetAfter = 200.0

    public init() {}

    /// Follows one more DNS-SD type from `start` on (Miracast sinks, AirPlay receivers).
    public func browse(_ b: ServiceBrowser) {
        lock.lock()
        defer { lock.unlock() }
        if !browsers.contains(where: { $0.type == b.type }) { browsers.append(b) }
    }

    /// Starts finding Chromecasts and the other DNS-SD types (mDNS, all the time) and DLNA renderers (a search at
    /// start, every minute and on `refresh`).
    public func start(ssdp target: SSDP.Target = SSDP.Target()) {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        for browser in browsers {
            let type = browser.type
            browser.onFound = { [weak self] instance, d in
                guard let self else { return }
                self.lock.lock()
                self.instances[type + "/" + instance] = d.id
                self.lock.unlock()
                if self.saw(d) { self.onChange?() }
            }
            browser.onGone = { [weak self] instance in
                guard let self else { return }
                self.lock.lock()
                let id = self.instances.removeValue(forKey: type + "/" + instance)
                self.lock.unlock()
                if let id, self.remove(id) { self.onChange?() }
            }
            browser.start()
        }
        Thread.detachNewThread { [weak self] in
            while let self {
                self.searchOnce(target)
                _ = self.wake.wait(timeout: .now() + 60)
            }
        }
    }

    /// Looks for renderers now.
    public func refresh() {
        wake.signal()
    }

    func searchOnce(_ target: SSDP.Target) {
        var changed = false
        do {
            for a in try SSDP.search(target, wait: 2) {
                switch SSDP.describe(a.location) {
                case .success(let d?): changed = saw(d) || changed
                case .success(nil): break
                case .failure(let e): log("tv: renderer \(a.location): \(e.message)")
                }
            }
        } catch {
            log("tv: SSDP search failed: \(error.localizedDescription)")
        }
        if prune(.dlna) || changed { onChange?() }
    }

    private var ownVolumes: [String: VolumePayload] = [:]
    private var soundRows = Set<String>()

    /// Row `row` plays this Mac's sound (TVMirroring), or no longer does.
    public func playsSound(_ row: String, _ yes: Bool) {
        lock.withLock {
            if yes { soundRows.insert(row) } else { soundRows.remove(row) }
        }
    }

    /// The way a row's own volume is set with nothing cast to it: a Cast or DLNA speaker, or a Cast or DLNA TV
    /// playing this Mac's sound; nil for any other row.
    public func ownVolumeWay(_ groups: [[Entry]], row: String) -> Entry? {
        guard let g = groups.first(where: { $0.contains { $0.id == row } }) else { return nil }
        let sound = lock.withLock { soundRows.contains(row) }
        return g.first { ($0.kind == .cast || $0.kind == .dlna) && (!$0.screen || sound) }
    }

    /// The row's own volume as last set or read here (ownVolumeWay); nil until then.
    public func ownVolume(_ row: String) -> VolumePayload? { lock.withLock { ownVolumes[row] } }

    /// Notes a device; true when it is new or changed.
    @discardableResult
    public func saw(_ d: Device) -> Bool {
        var d = d
        lock.lock()
        // A renderer that did not answer GetProtocolInfo this time keeps what it said before: a speaker stays one.
        if d.kind == .dlna, d.sink.isEmpty, let old = found[d.id]?.device, !old.sink.isEmpty {
            d.sink = old.sink
            d.screen = old.screen
        }
        let new = found[d.id]?.device != d
        found[d.id] = (d, now())
        lock.unlock()
        if new { log("tv: found \(d.kind.rawValue): \(d.name) (\(d.model)) at \(d.address)") }
        return new
    }

    @discardableResult
    public func remove(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return found.removeValue(forKey: id) != nil
    }

    /// Forgets devices of `kind` not seen for a while; true when any went.
    func prune(_ kind: TVKind) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let before = found.count
        found = found.filter { $0.value.device.kind != kind || now() - $0.value.seen < Self.forgetAfter }
        return found.count != before
    }

    public func device(_ id: String) -> Device? {
        lock.lock()
        defer { lock.unlock() }
        return found[id]?.device
    }

    public var devices: [Device] {
        lock.lock()
        defer { lock.unlock() }
        return found.values.map(\.device)
    }

    /// Every TV with the ways to it, from the Luch receivers given and the TVs found.
    public func groups(luch: [Entry]) -> [[Entry]] {
        group(luch + devices.map(Entry.init))
    }

    /// The session playing for `row`, if one still runs.
    public func session(_ row: String) -> TVSession? {
        lock.lock()
        defer { lock.unlock() }
        if sessions[row]?.ended == true { sessions[row] = nil }
        return sessions[row]
    }

    /// Whether anything still plays for us on any of these TVs (an update waits for it).
    public var playing: Bool {
        lock.lock()
        defer { lock.unlock() }
        sessions = sessions.filter { !$0.value.ended }
        return !sessions.isEmpty
    }

    /// `s` plays for `row` now; one that played there before leaves the TV to it.
    func start(_ row: String, _ s: TVSession) {
        lock.lock()
        let old = sessions.updateValue(s, forKey: row)
        lock.unlock()
        _ = old?.ask(.leave)
    }

    // MARK: - the local API

    /// What `cmd` does on `row` when a TV without Luch is meant (the row is one, `transport` names one, or one plays
    /// for it); nil when it is a Luch receiver's to do. `luch` are the Luch receivers found, for the rows.
    public func handle(_ request: [String: Any], row: String, luch: [Entry],
                       files: () throws -> FileServer) -> [String: JSONValue]? {
        let cmd = request["cmd"] as? String ?? ""
        let options = request["options"] as? [String: Any] ?? [:]
        let forced: TVKind?
        switch options["transport"] as? String {
        case nil, "", "auto": forced = nil
        case let t?:
            guard let k = TVKind(rawValue: t) else {
                return ["error": .string("transport must be luch, cast, dlna, miracast or airplay, not \(t)")]
            }
            forced = k
        }
        let groups = self.groups(luch: luch)
        let way = pick(groups, id: row, forced: forced)
        if forced != nil, way == nil {
            return ["error": .string("\(row) cannot be reached that way: its ways are " +
                (groups.first { $0.contains { $0.id == row } }?.map(\.kind.rawValue).joined(separator: ", ") ?? "none"))]
        }
        let playing = session(row)
        let isTV = way.map { $0.kind != .luch } ?? (TVKind.of(row) != .luch)
        do {
            switch cmd {
            case "cast":
                guard isTV else { return nil }
                // The TV's best way that plays this (Miracast only shows the screen; an old-way AirPlay TV shows no
                // photos), else the row's for its words.
                let items = request["items"] as? [String] ?? []
                // A PDF goes as pictures of its pages.
                let need = !items.isEmpty && items.allSatisfy { [.image, .document].contains(Cast.kind($0)) }
                    ? "photo" : "media"
                let way = pickMedia(groups, id: row, forced: forced, need: need) ?? way
                guard let id = way?.id, let d = device(id) else { return ["error": .string("the TV went away")] }
                // The TV's Google Cast way wakes it for a way that needs it (an old-way AirPlay TV's stills).
                let castWay = groups.first { $0.contains { $0.id == row } }?.first { $0.kind == .cast }
                let wake = castWay.flatMap { device($0.id) }.map { c in { try CastV2.wake(c) } }
                return ["ok": .bool(true), "kind": .string(try cast(row: row, device: d, request: request,
                                                                    files: try files(), wake: wake))]
            case "media_cmd":
                guard let s = playing else {
                    return isTV ? ["error": .string("nothing plays there for us")] : nil
                }
                guard let c = request["media"] as? [String: Any], let d = c["do"] as? String else {
                    return ["error": .string("no media command")]
                }
                var cmd = MediaCmdPayload(by: (c["by"] as? NSNumber)?.doubleValue, do: d, id: c["id"] as? String,
                                          pos: (c["pos"] as? NSNumber)?.doubleValue,
                                          rate: (c["rate"] as? NSNumber)?.doubleValue)
                // An album's turn.
                if let n = c["index"] as? NSNumber { cmd.extra["index"] = .int(n.intValue) }
                _ = try s.ask(.cmd(cmd)).get()
                return ["ok": .bool(true)]
            case "media_state":
                guard let s = playing else {
                    return isTV ? ["ok": .bool(true), "state": .object([:])] : nil
                }
                return ["ok": .bool(true), "state": .object(s.state.dictionary)]
            case "stop_cast":
                guard let s = playing else { return isTV ? ["ok": .bool(true)] : nil }
                let r = s.ask(.stop)
                lock.lock()
                if sessions[row] === s { sessions[row] = nil }
                lock.unlock()
                (try? files())?.forget(client: s.device.address)
                onChange?()
                _ = try r.get()
                return ["ok": .bool(true)]
            case "volume":
                let what = request["what"] as? String ?? ""
                // A speaker, or a TV playing this Mac's sound (nothing cast to it): its own volume.
                if playing == nil, let w = ownVolumeWay(groups, row: row), let d = device(w.id) {
                    let msg = try Self.volumeMessage(what)
                    let v = d.kind == .cast ? try CastV2.setVolume(d, msg) : try DLNA.setVolume(d, msg)
                    lock.withLock { ownVolumes[row] = v }
                    onChange?()
                    return ["ok": .bool(true), "volume": .object(v.dictionary)]
                }
                guard let s = playing else {
                    return isTV ? ["error": .string("this TV's volume can be set while it plays something cast to it")] : nil
                }
                guard let v = try s.ask(.volume(try Self.volumeMessage(what))).get() else {
                    return ["error": .string("the TV said nothing about its volume")]
                }
                s.noteVolume(v)
                onChange?()
                return ["ok": .bool(true), "volume": .object(v.dictionary)]
            case "receiver_modes":
                guard isTV, let w = pickMedia(groups, id: row, forced: forced) ?? way else { return nil }
                return ["ok": .bool(true), "modes": .array(w.can.filter { $0 == "media" || $0 == "photo" }
                    .map { .string($0) })]
            case "page":
                // A PDF's pages or an album's pictures on such a TV: "next", "prev" or a page from 1.
                guard isTV else { return nil }
                guard let s = playing, case let .int(count)? = s.state.extra["photos"],
                      case let .int(at)? = s.state.extra["photo_index"] else {
                    return ["error": .string("nothing with pages plays there for us")]
                }
                let what = request["what"] as? String ?? "next"
                let to: Int
                switch what {
                case "next", "+": to = min(at + 1, count - 1)
                case "prev", "-": to = max(at - 1, 0)
                default:
                    guard let n = Int(what), (1...count).contains(n) else {
                        return ["error": .string("page 1..\(count), next or prev")]
                    }
                    to = n - 1
                }
                var c = MediaCmdPayload(do: "photo_index")
                c.extra["index"] = .int(to)
                _ = try s.ask(.cmd(c)).get()
                onChange?()
                return ["ok": .bool(true), "page": .string("\(to + 1)/\(count)")]
            case "sleep":
                guard isTV else { return nil }
                return ["error": .string("only a Luch receiver can be put to sleep from here")]
            default:
                return nil
            }
        } catch {
            return ["error": .string(error.localizedDescription)]
        }
    }

    /// A `volume` word as Luch's message: "0".."100", "+", "-", "mute", "unmute"; "" only reads it.
    static func volumeMessage(_ what: String) throws -> VolumePayload {
        switch what {
        case "": return VolumePayload(step: 0)
        case "+", "up": return VolumePayload(step: 1)
        case "-", "down": return VolumePayload(step: -1)
        case "mute": return VolumePayload(muted: true)
        case "unmute": return VolumePayload(muted: false)
        default:
            guard let n = Int(what.replacingOccurrences(of: "%", with: "")), (0...100).contains(n) else {
                throw TVError("volume: 0..100, +, -, mute or unmute")
            }
            return VolumePayload(level: Double(n))
        }
    }

    /// What a Cast, AirPlay or DLNA TV plays, as a welcome for the conversion's plan; nil for one without a screen or a
    /// Miracast sink, which take no file.
    static func welcome(_ d: Device) -> [String: JSONValue]? {
        guard d.screen else { return nil }
        switch d.kind {
        case .cast: return Convert.tvWelcome(way: "cast", model: d.model)
        case .airplay: return Convert.tvWelcome(way: "airplay", model: d.model)
        case .dlna: return Convert.tvWelcome(way: "dlna", model: d.model, sink: d.sink)
        case .luch, .miracast: return nil
        }
    }

    /// `cast` to a TV without Luch: the same message a Luch receiver would get, played through the TV's own way.
    func cast(row: String, device d: Device, request: [String: Any], files server: FileServer,
              wake: (() throws -> Void)? = nil) throws -> String {
        let items = request["items"] as? [String] ?? []
        var options = request["options"] as? [String: Any] ?? [:]
        let interval = (options["interval"] as? NSNumber)?.doubleValue
        options["interval"] = nil
        if let doc = items.first(where: { Cast.kind($0) == .document }) {
            // A TV without Luch shows one document's pages at a time: the rest are said to be left out.
            if items.count > 1 {
                log("tv: \(d.name): one document at a time: \(URL(fileURLWithPath: doc).lastPathComponent) shown, "
                    + "\(items.count - 1) other file(s) left out")
            }
            return try castPages(row: row, device: d, file: doc, options: options, files: server, wake: wake)
        }
        options["transport"] = nil
        var o = try CastOptions(json: options)
        // Such a TV cannot send a page's headers: a link that needs them goes through this Mac.
        if !o.headers.isEmpty && o.via == nil { o.via = "sender" }
        guard let me = localAddress(for: d.address) else { throw TVError("no way to \(d.address) from here") }
        var msg = try Cast.build(items, o: o, server: server, client: d.address, me: me)
        // A local file the TV cannot play as it is goes converted, planned from what such a TV plays (PROTOCOL.md 4b,
        // "Cast, AirPlay and DLNA TVs").
        var converted: String?
        // As it is, for a DLNA TV that refuses the converted playlist.
        let orig = msg
        // What can fail cheaply fails before a conversion is begun.
        _ = try Media(message: msg)
        let began = Date()
        if case var .media(media) = msg, o.sources.isEmpty,
           let path = CastSession.localMedia(items) ?? CastSession.mediaLink(media, server: server),
           let convert = CastSession.convert, let welcome = Self.welcome(d),
           // A Cast, AirPlay or DLNA TV's welcome lists no picture subtitles: none go beside, a forced one is burnt in.
           let src = convert(path, welcome, nil, server, d.address, me, { true })?.src {
            media.src = [src]
            media.via = "sender"
            if o.moved { Convert.startedLater(&media, took: Date().timeIntervalSince(began)) }
            msg = .media(media)
            converted = src.url
        }
        // What it played converted before ends: it plays this now.
        if converted == nil { CastSession.unconvert?(server, d.address, nil) }
        let kind = msg.type
        var m = try Media(message: msg)
        if kind == "photo" { m.interval = interval }
        m.fmp4 = converted != nil
        // A DLNA TV is told the playlist under the name its sink gave HLS (x-mpegurl or Apple's).
        if converted != nil, d.kind == .dlna,
           let name = DLNA.hlsName(d.sink, video: !(CastSession.localMedia(items).map { Cast.mime($0).hasPrefix("audio/") }
               ?? ({ if case let .media(o) = orig { return o.src?.first?.mime?.hasPrefix("audio/") }; return nil }() ?? false))) {
            // Served under the name it is told, which some TVs compare.
            server.setMime(url: m.url, mime: name)
            m.mime = name
        }
        switch d.kind {
        case .dlna: DLNA.prepare(server, m)
        case .cast: CastV2.prepare(server, &m)
        case .luch, .miracast, .airplay: break
        }
        do {
            return try start(row: row, device: d, m, kind: kind, files: server, wake: wake)
        } catch {
            // Not taken: its conversion goes too.
            if let converted { CastSession.unconvert?(server, d.address, converted) }
            // A DLNA TV that refuses the converted playlist gets the file as it is, once (PROTOCOL.md 4b).
            guard converted != nil, d.kind == .dlna else { throw error }
            log("tv: \(d.name) refused the converted playlist (\(error)): the file as it is")
            let m = try Media(message: orig)
            DLNA.prepare(server, m)
            return try start(row: row, device: d, m, kind: kind, files: server, wake: wake)
        }
    }

    /// A PDF to a TV without Luch: its pages drawn as pictures (PDFPages), served, and turned as an album.
    func castPages(row: String, device d: Device, file: String, options: [String: Any], files server: FileServer,
                   wake: (() throws -> Void)?) throws -> String {
        guard !Cast.isURL(file) else { throw TVError("a document has to be a file on this Mac") }
        let u = try Cast.fileURL(file)
        guard u.pathExtension.lowercased() == "pdf" else { throw TVError("\(u.lastPathComponent): not a PDF yet") }
        guard let me = localAddress(for: d.address) else { throw TVError("no way to \(d.address) from here") }
        let pages = try PDFPages(u)
        // What it played converted before ends: it shows this now.
        CastSession.unconvert?(server, d.address, nil)
        let title = (options["title"] as? String) ?? u.deletingPathExtension().lastPathComponent
        var m = Media()
        m.photo = true
        m.photos = (0..<pages.count).map { n in
            let t = server.share(.file(pages.file(n)), client: d.address, mime: "image/jpeg")
            var p = Media()
            p.url = server.url(host: me, token: t, name: pages.file(n).lastPathComponent)
            p.mime = "image/jpeg"
            p.title = "\(title) · \(n + 1)/\(pages.count)"
            p.photo = true
            p.ours = true
            return p
        }
        m.photoIndex = min(max(Int((options["start"] as? NSNumber)?.doubleValue ?? 0), 0), pages.count - 1)
        m.url = m.photos[m.photoIndex].url
        m.mime = "image/jpeg"
        m.ours = true
        // The pages are kept as long as the session may show them.
        m.prepare = Prepare { n in try pages.ready(n) }
        return try start(row: row, device: d, m, kind: "doc", files: server, wake: wake)
    }

    /// Plays `m` on `d` for `row` and keeps the session; tells its states.
    private func start(row: String, device d: Device, _ m: Media, kind: String, files server: FileServer,
                       wake: (() throws -> Void)?) throws -> String {
        // Which way, to what, with what, as every sender logs it (no names, no links): a black screen on the TV is
        // otherwise a silent log.
        log("show: \(kind) x\(max(m.photos.count, 1)) to \(d.kind.rawValue) (\(d.model)), \(m.fmp4 ? "converted" : "as it is")")
        let s = try play(d, m, wake: wake) { [weak self] s, v in
            guard let self else { return }
            // A session something newer replaced on this TV is no longer news, and its files stay for the new one.
            self.lock.lock()
            let replaced = self.sessions[row].map { $0 !== s } ?? false
            self.lock.unlock()
            if replaced { return }
            self.onState?(row, v)
            if case let .mediaState(state) = v, state.state == "stopped" {
                server.forget(client: d.address)
                self.onChange?()
            }
        }
        s.kind = kind
        log("tv: \(d.name) plays \(kind) over \(d.kind.rawValue)")
        start(row, s)
        onChange?()
        return kind
    }
}
