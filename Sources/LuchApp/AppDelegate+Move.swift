// "Move to ▸" in a TV's menu (PROTOCOL.md 4p): this Mac's own show on that TV, a cast video, the mirror or the sound,
// handed to another TV in one step (Mover.swift).
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchNet
import LuchProto

extension AppDelegate {
    /// What of this Mac's own shows on row `r` and may move: "media", "mirror" or "audio"; nil when nothing.
    func ownShowKind(_ r: Receiver) -> String? {
        if engine != nil, currentReceiverID == r.id { return engine?.options.soundOnly == true ? "audio" : "mirror" }
        if tvMirroring.row == r.id { return tvMirroring.soundOnly ? "audio" : "mirror" }
        return caster.ownMedia(r.id) ? "media" : nil
    }

    /// "Move to ▸" for this Mac's own show on `r`: every other TV listed, greyed out with why where it cannot take it.
    func moveItem(_ r: Receiver) -> NSMenuItem? {
        guard let kind = ownShowKind(r) else { return nil }
        let items = Mover.targets(kind: kind, on: r.id, rows: receivers, caster: caster)
        guard !items.isEmpty else { return nil }
        let parent = NSMenuItem(title: "Move to", action: nil, keyEquivalent: "")
        parent.image = NSImage(systemSymbolName: "arrow.right.square", accessibilityDescription: nil)
        let sub = NSMenu()
        for item in items {
            guard let to = receivers.first(where: { $0.id == item.id }) else { continue }
            sub.addItem(.run(item.label, enabled: item.enabled) { [weak self] in self?.move(kind, from: r, to: to) })
        }
        parent.submenu = sub
        return parent
    }

    func move(_ kind: String, from: Receiver, to: Receiver) {
        state = "Moving to \(to.name)…"
        rebuildMenu()
        let say: (String, Bool) -> Void = { [weak self] words, moved in
            DispatchQueue.main.async { self?.moveSaid(words, moved: moved) }
        }
        if kind == "media" {
            let rows = receivers
            DispatchQueue.global(qos: .userInitiated).async { [caster] in
                if case let .failure(no) = Mover.media(from: from, to: to, rows: rows, caster: caster, say: say) {
                    say("Could not move to \(to.name): \(no.words). Still on \(from.name).", false)
                }
            }
            return
        }
        // This Mac holds one mirror at a time: the old one ends as the new one starts.
        let steps = MirrorMove(app: self, to: to, soundOnly: kind == "audio", say: say)
        Move(from: from.name, to: to.name, plan: nil, steps: steps, oneSession: true).begin()
    }

    private func moveSaid(_ words: String, moved: Bool) {
        state = words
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

/// The mirror (or the sound alone) moved: the same way of showing started on the new TV, which ends the old session.
/// `@unchecked Sendable`: what it keeps is set once; the app is touched on the main thread only.
final class MirrorMove: MoveSteps, @unchecked Sendable {
    private weak var app: AppDelegate?
    private let to: Receiver
    private let soundOnly: Bool
    private let words: (String, Bool) -> Void

    init(app: AppDelegate, to: Receiver, soundOnly: Bool, say: @escaping (String, Bool) -> Void) {
        self.app = app
        self.to = to
        self.soundOnly = soundOnly
        words = say
    }

    func startNew() -> MoveStart {
        let started = DispatchSemaphore(value: 0)
        let why = Handoff<String>()
        var gone = false
        DispatchQueue.main.sync {
            guard let app else { gone = true; return }
            let window = app.engine?.options.window
            let extend = app.engine?.options.extend
            let ultra = app.engine?.options.ultra
            app.mirrorStarted = { w in
                if let w { why.set(w) }
                started.signal()
            }
            app.startMirror(to, soundOnly: soundOnly, extend: soundOnly ? nil : extend, ultra: ultra, window: window)
        }
        if gone { return .refused("Luch is quitting") }
        // A pairing code asked on the new TV is no failure: the person has a while to type it.
        guard started.wait(timeout: .now() + Handover.timeout + 90) == .success else {
            return .refused("it did not start within 30 s")
        }
        return why.value.map { .refused($0) } ?? .shows
    }

    func stopNew() { DispatchQueue.main.async { [weak app] in app?.stopMirror() } }
    /// Already ended by the new start.
    func stopOld() {}
    func track(_ cmd: MediaCmdPayload) {}
    func say(_ words: String, moved: Bool) { self.words(words, moved) }
}
