// The local API's cast commands (luchctl, the browser extension's host): one CastSession per receiver and one file
// server for all of them. Runs on the local socket's thread: these calls wait for the receiver.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCast
import LuchEngine
import LuchNet
import LuchProto
import LuchTV

final class Caster {
    static let commands: Set<String> = ["cast", "media_cmd", "media_state", "stop_cast", "sleep", "volume", "page", "receiver_modes",
                                         "present", "annotate", "quiet", "connect"]

    private let lock = NSLock()
    private var sessions: [String: CastSession] = [:]
    private var server: FileServer?
    /// Chromecasts and DLNA TVs: found, and what plays on them (Caster+TV.swift).
    let tvs = TVs()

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
        s.onMessage = { [weak self] m in self?.presenter.heard(r.id, m) }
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

    /// Something shown on a receiver started, ended or changed (the menu follows it). Called on any thread.
    var onChange: (() -> Void)?

    /// The MIME types a receiver's media plays (its welcome's `media_types`), once a session has opened; nil before.
    func mediaTypes(_ id: String) -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[id]?.welcome.extra["media_types"]?.array?.compactMap(\.string)
    }

    /// The open session with a receiver, if there is one; none is made.
    func existing(_ id: String) -> CastSession? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[id].flatMap { $0.isOver ? nil : $0 }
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

    func files() throws -> FileServer {
        lock.lock()
        defer { lock.unlock() }
        if let server { return server }
        let s = FileServer()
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

    func handle(_ request: [String: Any], receivers: [Receiver], mirroring: String? = nil) -> [String: Any] {
        if request["cmd"] as? String == "quiet" { return presenter.quiet(request["mode"] as? String) }
        guard let r = find(request, in: receivers, mirroring: mirroring) else {
            let names = receivers.map { "\"\($0.name)\"" }.joined(separator: ", ")
            if request["id"] == nil, request["name"] == nil, receivers.count > 1 {
                return ["error": "several receivers, name one with --to: \(names)"]
            }
            return ["error": receivers.isEmpty ? "no receivers found" : "receiver not found; there are \(names)"]
        }
        if let answer = tvCommand(request, row: r, receivers: receivers) { return answer }
        do {
            switch request["cmd"] as? String ?? "" {
            case "cast":
                let items = request["items"] as? [String] ?? []
                let options = try CastOptions(json: request["options"] as? [String: Any] ?? [:])
                let s = try session(r)
                let server = try files()
                let kind = try runBlocking { try await s.cast(items, options: options, server: server) }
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
                lock.lock()
                let s = sessions[r.id]
                lock.unlock()
                if let s, s.state == nil, s.isOver, let why = s.endReason, why == "screen_not_shown" {
                    // Nobody opened the show on the TV: the reason stays, so the browser's host can pass it on.
                    return ["ok": true, "state": ["state": "stopped", "reason": why]]
                }
                return ["ok": true, "state": s?.state.map { Message.mediaState($0).dictionary.jsonObject } ?? [:]]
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
            return ["error": error.localizedDescription]
        }
    }
}
