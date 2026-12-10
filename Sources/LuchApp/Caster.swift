// The local API's cast commands (luchctl, the browser extension's host): one CastSession per receiver and one file
// server for all of them. Runs on the local socket's thread: these calls wait for the receiver.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCast
import LuchConvert
import LuchEngine
import LuchNet
import LuchProto
import LuchTV

final class Caster {
    static let commands: Set<String> = ["cast", "media_cmd", "media_state", "stop_cast", "sleep", "volume", "page", "receiver_modes",
                                         "present", "annotate", "quiet", "connect",
                                         // Previous and next episode for the browser's host (LuchLocal BrowserNav.swift).
                                         "media_nav", "nav_failed"]

    private let lock = NSLock()
    private var sessions: [String: CastSession] = [:]
    /// The browser's host (its `host` id) whose cast a receiver shows: it is given the receiver's media_go, in the
    /// answer to its media_state. None for a cast from elsewhere (luchctl, the menu). Guarded by `lock`.
    private var owners: [String: String] = [:]
    /// The file server for all casts, started with the first (`files()`); a test gives its own (`useFiles`).
    private(set) var server: FileServer?
    /// Chromecasts and DLNA TVs: found, and what plays on them (Caster+TV.swift).
    let tvs = TVs()

    /// What this Mac cast to a row last: a move (PROTOCOL.md 4p, Mover.swift) sends the same again elsewhere.
    struct Sent {
        var items: [String]
        var options: [String: Any]
        /// The browser's host that cast it, if one did: the new TV's episodes go on to it.
        var host: String?
        /// The answer's kind: "media", "photo", "doc" or "app".
        var kind: String
    }
    /// Each row's last cast, and its last media_state as JSON with when it was heard (uptime). Guarded by `lock`.
    private var sent: [String: Sent] = [:]
    private var heard: [String: (state: [String: Any], at: TimeInterval)] = [:]
    /// Where this Mac's show on a row was moved to (Mover): the browser's host that cast it follows it there.
    /// Guarded by `lock`.
    private var movedTo: [String: String] = [:]
    /// Moves under way, told every media_state of every row. Guarded by `lock`.
    private var listeners: [UUID: (String, [String: Any]) -> Void] = [:]

    init() {
        tvs.onState = { [weak self] row, m in
            if case let .mediaState(s) = m { self?.heardState(row, Handover.json(s)) }
        }
    }

    /// A media_state of `row`: kept as its last, and told to the moves under way.
    private func heardState(_ row: String, _ state: [String: Any]) {
        let (told, changed) = lock.withLock { () -> ([(String, [String: Any]) -> Void], Bool) in
            let before = heard[row]?.state["state"] as? String
            heard[row] = (state, uptime())
            return (Array(listeners.values), before != state["state"] as? String)
        }
        told.forEach { $0(row, state) }
        // Playing, paused, ended: the menu and its mark follow (not every position the TV tells).
        if changed { onChange?() }
    }

    /// A media_state heard from `row`, as a TV says it (tests).
    func heardForTest(_ row: String, _ state: [String: Any]) {
        heardState(row, state)
    }

    /// What this Mac cast to `row` last; nil when nothing.
    func lastCast(_ row: String) -> Sent? {
        lock.withLock { sent[row] }
    }

    /// The last media_state of `row` since its last cast, and how long ago it was heard; nil before any.
    func lastState(_ row: String) -> (state: [String: Any], elapsed: TimeInterval)? {
        lock.withLock { heard[row].map { ($0.state, uptime() - $0.at) } }
    }

    /// Whether a state is the end of what played.
    static func over(_ state: [String: Any]) -> Bool {
        ["ended", "stopped", "error"].contains(state["state"] as? String ?? "")
    }

    /// The media this Mac cast to `row` still plays there (not ended, failed or stopped): it may move.
    func ownMedia(_ row: String) -> Bool {
        guard lastCast(row)?.kind == "media" else { return false }
        let on = existing(row)?.showing == "media" || tvs.session(row) != nil
        return on && !(lastState(row).map { Self.over($0.state) } ?? false)
    }

    /// Every media_state from now on, until `unlisten`. Called on any thread.
    func listen(_ f: @escaping (String, [String: Any]) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { listeners[id] = f }
        return id
    }

    func unlisten(_ id: UUID) {
        _ = lock.withLock { listeners.removeValue(forKey: id) }
    }

    /// A cast to `row` sent at `since` (uptime) was taken: what a move sends again. What was heard of the show
    /// before it is not this one's.
    private func remember(_ request: [String: Any], row: String, kind: String, since: TimeInterval) {
        let s = Sent(items: request["items"] as? [String] ?? [], options: request["options"] as? [String: Any] ?? [:],
                     host: request["host"] as? String, kind: kind)
        lock.withLock {
            sent[row] = s
            movedTo[row] = nil
            if let h = heard[row], h.at < since { heard[row] = nil }
        }
    }

    /// This Mac's show on `from` moved to `to`.
    func moved(from: String, to: String) {
        lock.withLock { movedTo[from] = to }
    }

    /// The row the browser's host `host` follows on `row`: where its cast moved to, when it moved and the host is the
    /// one that cast it there; nil otherwise.
    private func following(_ row: String, host: String?) -> String? {
        lock.withLock {
            guard let host, let to = movedTo[row], owners[to] == host else { return nil }
            return to
        }
    }

    /// `mirroring`: the receiver the app mirrors or plays sound to, which counts as being shown on.
    private func find(_ request: [String: Any], in receivers: [Receiver], mirroring: String?) -> Receiver? {
        let wanted = (request["id"] as? String) ?? (request["name"] as? String)
        if let wanted { return receivers.first { $0.id == wanted || $0.name == wanted } }
        if receivers.count == 1 { return receivers[0] }
        // Unnamed with several around: the one something is being shown on, when that is only one.
        lock.lock()
        let showing = receivers.filter { sessions[$0.id].map { !$0.isOver } == true || $0.id == mirroring || tvs.session($0.id) != nil }
        lock.unlock()
        return showing.count == 1 ? showing[0] : nil
    }

    /// The presenter view, the black screen and do-not-disturb (Presenter.swift).
    let presenter = Presenter()

    func session(_ r: Receiver) throws -> CastSession {
        lock.lock()
        if let s = sessions[r.id], !s.isOver {
            lock.unlock()
            return s
        }
        lock.unlock()
        let s = try runBlocking { try await CastSession.open(r) }
        onOpen?(r)
        s.onShowing = { [weak self] in self?.onChange?() }
        s.onMessage = { [weak self] m in
            self?.presenter.heard(r.id, m)
            self?.heardShow(r, m)
        }
        onShow?(r.id, .welcome(s.welcome))
        s.onState = { [weak self] st in self?.heardState(r.id, Handover.json(st)) }
        s.onWait = { [weak self] w in self?.onWait?(r, w) }
        lock.lock()
        sessions[r.id] = s
        lock.unlock()
        return s
    }

    /// A session with a receiver was opened (it is then remembered for waking). Called on any thread.
    var onOpen: ((Receiver) -> Void)?

    /// A show waits on a receiver whose screen did not come up, came up late, or nobody opened it (the menu tells the
    /// person). Called on any thread.
    var onWait: ((Receiver, ScreenWait) -> Void)?
    /// What the TV shows, as a session heard it (PROTOCOL.md 4o): its welcome, then every show_state. Any thread.
    var onShow: ((String, Message) -> Void)?
    /// This Mac's show there ended: what its session heard of the show is old. Any thread.
    var onShowEnded: ((String) -> Void)?
    /// Another paired device stopped this Mac's show there: who, in words (Plain.stopped). Any thread.
    var onStoppedElsewhere: ((Receiver, String) -> Void)?

    private func heardShow(_ r: Receiver, _ m: Message) {
        switch m {
        case .showState:
            onShow?(r.id, m)
        case let .stop(s):
            onShowEnded?(r.id)
            // Its show ended, also before it said any state (a move waits on it).
            heardState(r.id, ["state": "stopped", "reason": s.reason ?? "receiver"])
            if s.reason?.hasPrefix(TVShowing.stoppedElsewhere) == true, let words = Plain.stopped(s.reason ?? "") {
                onStoppedElsewhere?(r, words)
            }
        default:
            break
        }
    }

    /// Something shown on a receiver started, ended or changed (the menu follows it). Called on any thread.
    var onChange: (() -> Void)?

    /// The MIME types a receiver's media plays (its welcome's `media_types`), once a session has opened; nil before.
    func mediaTypes(_ id: String) -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[id]?.welcome.media_types
    }

    /// The open session with a receiver, if there is one; none is made.
    func existing(_ id: String) -> CastSession? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[id].flatMap { $0.isOver ? nil : $0 }
    }

    /// Keeps a session opened elsewhere as the one with its receiver (the tests' own, opened against a fake TV).
    func adopt(_ s: CastSession) {
        let id = s.receiver.id
        s.onState = { [weak self] st in self?.heardState(id, Handover.json(st)) }
        lock.withLock { sessions[id] = s }
    }

    /// Whether a receiver or another TV shows something of this Mac's now (a file it serves, a document, a link).
    var showing: Bool {
        lock.lock()
        let luch = sessions.values.contains { !$0.isOver && $0.showing != nil }
        lock.unlock()
        return luch || tvs.playing
    }

    /// A command for one receiver (the menu's).
    func run(_ request: [String: Any], on r: Receiver) -> [String: Any] {
        var q = request
        q["id"] = r.id
        return handle(q, receivers: [r])
    }

    /// For tests: casts use `s`, a server on a port of their own, not one started on the default port.
    func useFiles(_ s: FileServer) {
        lock.withLock { server = s }
    }

    func files() throws -> FileServer {
        lock.lock()
        defer { lock.unlock() }
        if let server { return server }
        let s = FileServer()
        // A local file a Luch receiver cannot play as it is goes converted (PROTOCOL.md 4b, LuchConvert).
        Converter.serve(on: s)
        CastSession.convert = Converter.convert
        CastSession.unconvert = { Converter.end(server: $0, client: $1, url: $2) }
        try s.start()
        server = s
        return s
    }

    /// A link for the cover of what plays (now_playing's `art`), served like any cast file to `client` only.
    func shareArt(_ file: URL, client: String, me: String) -> String? {
        guard let server = try? files(), let head = try? FileHandle(forReadingFrom: file).read(upToCount: 4) else {
            return nil
        }
        let mime = head.starts(with: [0x89, 0x50, 0x4e, 0x47]) ? "image/png" : "image/jpeg"
        let token = server.share(.file(file), client: client, mime: mime)
        return server.url(host: me, token: token, name: mime == "image/png" ? "cover.png" : "cover.jpg")
    }

    /// The refusal for a request about a receiver's episodes from anyone but the browser's host that cast to it; nil
    /// when it is that host.
    private func notOwner(_ request: [String: Any], _ r: Receiver) -> [String: Any]? {
        let owner = lock.withLock { owners[r.id] }
        guard let host = request["host"] as? String, host == owner else {
            return ["error": "\(r.name) shows another's cast: its episodes are not this browser's"]
        }
        return nil
    }

    func handle(_ request: [String: Any], receivers: [Receiver], mirroring: String? = nil) -> [String: Any] {
        if request["cmd"] as? String == "quiet" { return presenter.quiet(request["mode"] as? String) }
        guard var r = find(request, in: receivers, mirroring: mirroring) else {
            let names = receivers.map { "\"\($0.name)\"" }.joined(separator: ", ")
            if request["id"] == nil, request["name"] == nil, receivers.count > 1 {
                return ["error": "several receivers, name one with --to: \(names)"]
            }
            return ["error": receivers.isEmpty ? "no receivers found" : "receiver not found; there are \(names)"]
        }
        // The browser's host asks after the TV it cast to: once the show moved, the TV it moved to answers, and
        // says where (PROTOCOL.md 4p), so its episodes follow the show.
        var movedTo: String?
        if ["media_state", "media_nav", "nav_failed"].contains(request["cmd"] as? String ?? ""),
           let to = following(r.id, host: request["host"] as? String),
           let there = receivers.first(where: { $0.id == to }) {
            r = there
            movedTo = to
        }
        if movedTo != nil {
            var q = request
            q["id"] = r.id
            var answer = handle(q, receivers: receivers, mirroring: mirroring)
            answer["moved_to"] = movedTo
            return answer
        }
        let since = uptime()
        if let answer = tvCommand(request, row: r, receivers: receivers) {
            if request["cmd"] as? String == "cast", answer["ok"] as? Bool == true {
                remember(request, row: r.id, kind: answer["kind"] as? String ?? "media", since: since)
            }
            return answer
        }
        do {
            switch request["cmd"] as? String ?? "" {
            case "cast":
                let items = request["items"] as? [String] ?? []
                let options = try CastOptions(json: request["options"] as? [String: Any] ?? [:])
                let s = try session(r)
                let server = try files()
                let kind = try runBlocking { try await s.cast(items, options: options, server: server) }
                lock.withLock { owners[r.id] = request["host"] as? String }
                remember(request, row: r.id, kind: kind, since: since)
                // The TV's screen did not come up: the show waits there, and the person is told what to do.
                if s.waiting != nil { return ["ok": true, "kind": kind, "note": Plain.screenNotShown] }
                return ["ok": true, "kind": kind]
            case "media_cmd":
                guard let cmd = request["media"] as? [String: Any], cmd["do"] is String else { return ["error": "no media command"] }
                var payload = MediaCmdPayload(by: (cmd["by"] as? NSNumber)?.doubleValue, do: cmd["do"] as? String,
                                              id: cmd["id"] as? String, pos: (cmd["pos"] as? NSNumber)?.doubleValue,
                                              rate: (cmd["rate"] as? NSNumber)?.doubleValue)
                // `luchctl media sub off` says `"id": null`, not nothing: the receiver reads it as "no track".
                if cmd["id"] is NSNull { payload.extra["id"] = .null }
                let target = try session(r)
                try runBlocking { await target.command(payload) }
                return ["ok": true]
            case "media_state":
                let (s, owner) = lock.withLock { (sessions[r.id], owners[r.id]) }
                if let s, s.state == nil, s.isOver, let why = s.endReason, why == "screen_not_shown" {
                    // Nobody opened the show on the TV: the reason stays, so the browser's host can pass it on.
                    return ["ok": true, "state": ["state": "stopped", "reason": why]]
                }
                var answer: [String: Any] = ["ok": true, "state": s?.stateForBrowser ?? [:]]
                // The TV asked for the previous or next episode: for the browser's host that cast, with its number, in
                // each of its answers until the host acknowledges that number (go_ack) (BrowserNav.swift).
                if let host = request["host"] as? String, host == owner, let s, !s.isOver {
                    if let ack = request["go_ack"] as? NSNumber { s.ackGo(ack.uint64Value) }
                    if let go = s.offeredGo {
                        answer["go"] = go.to
                        answer["go_seq"] = go.seq
                    }
                }
                return answer
            case "stop_cast":
                lock.lock()
                let s = sessions[r.id]
                lock.unlock()
                try runBlocking { await s?.stop() }
                server?.forget(client: r.address)
                return ["ok": true]
            case "sleep":
                let target = try session(r)
                try runBlocking { try await target.sleep() }
                return ["ok": true]
            case "volume":
                let target = try session(r)
                let what = request["what"] as? String ?? ""
                let v = try runBlocking { try await target.volume(what) }
                return ["ok": true, "volume": v.dictionary.jsonObject]
            case "page":
                let target = try session(r)
                let what = request["what"] as? String ?? "next"
                return ["ok": true, "page": try runBlocking { try await target.page(what) }]
            case "present":
                return ["ok": true, "url": try presenter.present(request["file"] as? String ?? "", on: r, caster: self)]
            case "annotate":
                try presenter.annotate(request["msg"] as? [String: Any] ?? [:], on: r, session: existing(r.id))
                return ["ok": true]
            case "receiver_modes":
                return ["ok": true, "modes": try session(r).welcome.modes ?? []]
            // Previous and next episode (PROTOCOL.md 4b): only to an open session, none is opened for them (the host
            // follows media_state every second); a TV without Luch, or nothing open, is ok with nothing sent.
            // Only from the browser's host whose cast the receiver shows: another's page has no say in its episodes.
            case "media_nav":
                guard let s = existing(r.id) else { return ["ok": true] }
                if let refused = notOwner(request, r) { return refused }
                let nav = (request["nav"] as? [String: Any]).map { JSONValue.object(JSONValue.values($0)) } ?? .null
                try runBlocking { await s.nav(nav) }
                return ["ok": true]
            case "nav_failed":
                guard let s = existing(r.id) else { return ["ok": true] }
                if let refused = notOwner(request, r) { return refused }
                let detail = request["detail"] as? String ?? ""
                try runBlocking { await s.navFailed(detail) }
                return ["ok": true]
            case "connect":
                // luchctl pair: an open channel says the receiver lets this Mac in (paired, or an older one).
                let already = existing(r.id) != nil
                let s = try session(r)
                return ["ok": true, "id": r.id, "name": r.name, "already": already, "encrypted": s.isEncrypted,
                        "paired": Connector.shared.isPaired(r.id)]
            default:
                return ["error": "unknown command"]
            }
        } catch {
            // `sent`: the TV got the request and may still act on it (a move stops it, Mover.swift).
            if case CastError.unanswered = error { return ["error": error.localizedDescription, "sent": true] }
            return ["error": error.localizedDescription]
        }
    }
}
