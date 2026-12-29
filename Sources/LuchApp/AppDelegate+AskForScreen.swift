// "Ask for the Screen": this Mac asks another device for its screen, to be shown here (PROTOCOL.md 4n; the request is
// LuchNet's ScreenAsker). The menu's list of devices, the window that says how the request goes, and `luchctl ask`.
// The devices are browsed for only while the list is open or the command looks.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchNet
import LuchProto

/// The devices nearby, filled in as they are found while the submenu is open (held by its item's
/// `representedObject`: a delegate is weak).
@MainActor
final class AskMenu: NSObject, NSMenuDelegate {
    private weak var app: AppDelegate?
    private weak var menu: NSMenu?
    private var discovery: Discovery?

    init(_ app: AppDelegate) { self.app = app }

    func menuWillOpen(_ menu: NSMenu) {
        self.menu = menu
        let d = Discovery(type: Proto.senderType)
        // As the receivers' browse: no peer-to-peer Wi-Fi while this Mac streams.
        d.browsePeerToPeer(app?.engine == nil)
        d.onUpdate = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.fill() } }
        }
        discovery = d
        d.start()
        fill()
    }

    func menuDidClose(_ menu: NSMenu) { discovery = nil }

    private func fill() {
        guard let menu, let discovery, let app else { return }
        menu.removeAllItems()
        let senders = ScreenAsker.listed(discovery.all(), me: senderIdentity().id)
        if senders.isEmpty { menu.addItem(.label(AskWords.nobody())) }
        let pins = app.receiving.pins
        for s in senders {
            let paired = pins[s.id] != nil
            menu.addItem(.run(oneLine(s.name), enabled: paired) { [weak app] in
                MainActor.assumeIsolated {
                    guard let error = app?.askForScreen(s, window: true) else { return }
                    Finding.alert(AskWords.menu(), error, buttons: ["OK"])
                }
            })
            guard !paired else { continue }
            let hint = NSMenuItem.label(AskWords.pairFirst())
            hint.indentationLevel = 1
            menu.addItem(hint)
        }
    }
}

/// A request under way, with its window (none for `luchctl ask`).
@MainActor
final class Asking: NSObject, NSWindowDelegate {
    private let name: String
    private let asker: ScreenAsker
    private let alert: NSAlert?
    private(set) var state = ScreenAsker.State.connecting
    private(set) var cancelled = false
    var text: String { AskWords.text(state, name) }

    init(_ asker: ScreenAsker, name: String, window: Bool) {
        self.asker = asker
        self.name = name
        alert = window ? NSAlert() : nil
        super.init()
        guard let alert else { return }
        alert.messageText = AskWords.title(name)
        let b = alert.addButton(withTitle: AskWords.cancel())
        b.target = self
        b.action = #selector(cancel)
        update(.connecting)
        alert.window.styleMask.insert(.closable)
        alert.window.delegate = self
        NSApp.activate(ignoringOtherApps: true)
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
    }

    func update(_ s: ScreenAsker.State) {
        guard !cancelled else { return }
        state = s
        guard let alert else { return }
        if s == .showing { return alert.window.orderOut(nil) }
        alert.informativeText = text
        // After a yes there is nothing to withdraw any more.
        if s == .starting || s.last { alert.buttons.first?.title = AskWords.close() }
        alert.layout()
    }

    @objc func cancel() {
        alert?.window.orderOut(nil)
        cancelled = true
        // A yes is on its way here: only its window goes.
        if state != .starting { asker.cancel() }
    }

    func windowWillClose(_ notification: Notification) { cancel() }
}

extension AppDelegate {
    @MainActor
    func askItem() -> NSMenuItem {
        let item = NSMenuItem(title: AskWords.menu(), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: nil)
        let sub = NSMenu(), list = AskMenu(self)
        sub.delegate = list
        sub.autoenablesItems = false  // a device not paired stays grey
        item.representedObject = list
        item.submenu = sub
        return item
    }

    /// Asks `s` for its screen, this Mac's receiver started first when it is off (until Luch quits: the switch's own
    /// choice stays). Why not, or nil once the request is under way.
    @MainActor
    func askForScreen(_ s: Receiver, window: Bool) -> String? {
        asking?.cancel()
        let name = oneLine(s.name)
        guard let pin = receiving.pins[s.id] else { return AskWords.pairFirst() }
        if !receiving.isOn {
            // Returns once its ports listen.
            do { try receiving.start() } catch { return "cannot receive: \(error.localizedDescription)" }
            refreshReceivers()
        }
        guard let identity = receiving.identity else { return "cannot receive: no TLS port" }
        let came = receiving.expect(pin)
        let asker = ScreenAsker(s, pin: pin, identity: identity, id: receiving.id, name: receiving.name)
        let run = Asking(asker, name: name, window: window)
        asking = run
        log("ask: asking \(name) for its screen")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            asker.run(came: came) { state in
                log("ask: \(name): \(state)")
                DispatchQueue.main.async { run.update(state) }
            }
            DispatchQueue.main.async {
                guard let self, self.asking === run else { return }
                self.receiving.expectNobody()
            }
        }
        return nil
    }

    // MARK: - luchctl ask

    static let askCommands: Set<String> = ["ask_devices", "ask", "ask_state", "ask_cancel"]

    /// On the local socket's thread: looking for the devices takes a moment.
    func handleAsk(_ request: [String: Any]) -> [String: Any] {
        switch request["cmd"] as? String ?? "" {
        case "ask_devices":
            let found = askable(for: 2) { _ in false }
            let pins = DispatchQueue.main.sync { MainActor.assumeIsolated { receiving.pins } }
            return ["devices": found.map {
                ["id": $0.id, "name": $0.name, "address": $0.address, "paired": pins[$0.id] != nil,
                 "hint": pins[$0.id] == nil ? AskWords.pairFirst() : ""] as [String: Any]
            }, "none": AskWords.nobody()]
        case "ask":
            let who = request["name"] as? String ?? ""
            let named = { (s: Receiver) in s.id == who || s.name.caseInsensitiveCompare(who) == .orderedSame }
            guard let s = askable(for: 5, until: { $0.contains(where: named) }).first(where: named) else {
                return ["error": "no device '\(who)' that can be asked (see `luchctl ask`)"]
            }
            let error = DispatchQueue.main.sync { MainActor.assumeIsolated { askForScreen(s, window: false) } }
            return error.map { ["error": $0] } ?? ["ok": true]
        case "ask_cancel":
            DispatchQueue.main.sync { MainActor.assumeIsolated { asking?.cancel() } }
            return ["ok": true]
        default:
            let now = DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    asking.map { (text: $0.text, last: $0.state.last || $0.cancelled, ok: $0.state == .showing) }
                }
            }
            guard let now else { return ["error": "nobody is asked"] }
            return ["text": now.text, "last": now.last, "ok": now.ok]
        }
    }

    /// The devices found within `seconds`, sooner when `until` is happy with them.
    private func askable(for seconds: TimeInterval, until: ([Receiver]) -> Bool) -> [Receiver] {
        let d = Discovery(type: Proto.senderType)
        d.browsePeerToPeer(DispatchQueue.main.sync { engine == nil })
        d.start()
        let end = Date() + seconds
        while true {
            let list = ScreenAsker.listed(d.all(), me: senderIdentity().id)
            if until(list) || Date() >= end { return list }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }
}
