// "Move to ▸" in a TV's menu (PROTOCOL.md 4p): this Mac's own show on that TV, a cast video, the mirror or the sound,
// handed to another TV in one step (Mover.swift).
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchNet
import LuchCast
import LuchEngine
import LuchProto

extension AppDelegate {
    /// What of this Mac's own shows on row `r` and may move: "media", "mirror" or "audio"; nil when nothing (a mirror
    /// still connecting does not move yet).
    func ownShowKind(_ r: Receiver) -> String? {
        if let engine, engine.streaming, currentReceiverID == r.id { return engine.options.soundOnly ? "audio" : "mirror" }
        if tvMirroring.row == r.id, tvMirroring.session != nil { return tvMirroring.soundOnly ? "audio" : "mirror" }
        return caster.ownMedia(r.id) ? "media" : nil
    }

    /// "Move to ▸" for this Mac's own show on `r`: every other TV listed, greyed out with why where it cannot take it;
    /// greyed out itself while a move of this TV is under way.
    func moveItem(_ r: Receiver) -> NSMenuItem? {
        guard let kind = ownShowKind(r) else { return nil }
        if Mover.rows.isMoving(r.id) { return .run("Moving…", enabled: false, symbol: "arrow.right.square") {} }
        let items = Mover.targets(kind: kind, on: r.id, rows: receivers, caster: caster)
        guard !items.isEmpty else { return nil }
        let parent = NSMenuItem(title: "Move to", action: nil, keyEquivalent: "")
        parent.image = NSImage(systemSymbolName: "arrow.right.square", accessibilityDescription: nil)
        let sub = NSMenu()
        for item in items {
            guard let to = receivers.first(where: { $0.id == item.id }) else { continue }
            let free = !Mover.rows.isMoving(to.id)
            sub.addItem(.run(item.label, enabled: item.enabled && free) { [weak self] in self?.move(kind, from: r, to: to) })
        }
        parent.submenu = sub
        return parent
    }

    func move(_ kind: String, from: Receiver, to: Receiver) {
        let mirror = kind != "media"
        let say: (String, Bool) -> Void = { [weak self] words, moved in
            DispatchQueue.main.async { self?.moveSaid(words, moved: moved, mirror: mirror) }
        }
        let pairing: (String, @escaping () -> Void) -> Void = { [weak self] id, then in
            // Called once, on the main thread.
            nonisolated(unsafe) let then = then
            DispatchQueue.main.async { self?.pairPrompt.after(id, then) }
        }
        if !mirror {
            state = "Moving to \(to.name)…"
            rebuildMenu()
            let rows = receivers
            DispatchQueue.global(qos: .userInitiated).async { [caster] in
                if case let .failure(no) = Mover.media(from: from, to: to, rows: rows, caster: caster,
                                                       pairing: pairing, say: say) {
                    DispatchQueue.main.async { [weak self] in self?.moveSaid(no.words, moved: false, mirror: false) }
                }
            }
            return
        }
        guard Mover.rows.claim([from.id, to.id]) else { return }
        state = "Moving to \(to.name)…"
        rebuildMenu()
        let steps = MirrorMove(hooks: mirrorHooks(kind, from: from, to: to, pairing: pairing), say: say)
        let move = Move(from: from.name, to: to.name, plan: nil, steps: steps)
        move.done = { _, _ in Mover.rows.release([from.id, to.id]) }
        move.begin()
    }

    /// What a move of the mirror does here. Called on the move's queue, never the main thread.
    private func mirrorHooks(_ kind: String, from: Receiver, to: Receiver,
                             pairing: @escaping (String, @escaping () -> Void) -> Void) -> MirrorMove.Hooks {
        let soundOnly = kind == "audio"
        let need = soundOnly ? "audio" : "mirror"
        return MirrorMove.Hooks(
            probe: { [weak self] in
                guard let self else { return "Luch is quitting" }
                // A TV without Luch (or one picked to be reached another way): it must still be there.
                let way = DispatchQueue.main.sync { self.tvMirrorWay(to) }
                if let way { return self.caster.tvs.device(way.id) == nil ? "it went away" : nil }
                // A Luch receiver: reachable and paired (a code typed meanwhile is waited for), and it shows a screen.
                let open = { () -> Result<CastSession, Error> in Result { try self.caster.session(to) } }
                var opened = open()
                if case let .failure(e) = opened, Self.asksForPairing(e) {
                    let paired = DispatchSemaphore(value: 0)
                    pairing(to.id) { paired.signal() }
                    guard paired.wait(timeout: .now() + 120) == .success else { return "it was not paired" }
                    opened = open()
                }
                let session: CastSession
                switch opened {
                case let .success(s): session = s
                case let .failure(e): return Plain.problem(e.localizedDescription) ?? e.localizedDescription
                }
                let modes = session.welcome.modes ?? []
                return modes.isEmpty || modes.contains(need) ? nil
                    : soundOnly ? Handover.noSound : Handover.noScreen
            },
            start: { [weak self] told in
                // Called once, on the main thread.
                nonisolated(unsafe) let told = told
                DispatchQueue.main.async {
                    guard let self else { return told("Luch is quitting") }
                    let options = self.engine?.options
                    let token = self.mirrorWaiters.wait(row: to.id, told)
                    self.startMirror(to, soundOnly: soundOnly, extend: soundOnly ? nil : options?.extend,
                                     ultra: soundOnly ? nil : options?.ultra, window: soundOnly ? nil : options?.window,
                                     attempt: token)
                }
            },
            oldGone: { [weak self] in
                DispatchQueue.main.sync {
                    guard let self else { return true }
                    return !(self.engine != nil && self.currentReceiverID == from.id) && self.tvMirroring.row != from.id
                }
            },
            stopNew: { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.mirrorWaiters.result(row: to.id, "stopped")
                    if self.currentReceiverID == to.id || self.tvMirroring.row == to.id { self.stopMirror() }
                }
            })
    }

    /// Whether opening a receiver failed only for its pairing code.
    static func asksForPairing(_ e: Error) -> Bool {
        if case ConnectError.pairingNeeded = e { return true }
        return e.localizedDescription.contains("asks for pairing")
    }

    private func moveSaid(_ words: String, moved: Bool, mirror: Bool) {
        // A moved mirror's line is its own ("Mirroring to B · codec"), set as it started.
        if !(moved && mirror) { state = words }
        rebuildMenu()
        guard !moved else { return }
        MainActor.assumeIsolated {
            let alert = NSAlert()
            alert.messageText = "Move"
            alert.informativeText = words
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}
