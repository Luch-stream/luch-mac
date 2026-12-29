// "Receive on This Mac": the Mac as a Luch receiver too, beside the sender. On, it announces itself as `_luch._tcp`
// (a TV's own Luch, another Mac, a phone or luchd can then show their screen here) and shows the sender's screen in
// a window; the choice is kept across launches. LuchReceiveUI's MacReceiver does the work, as in LuchViewer.app.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchNet
import LuchProto
import LuchReceiveUI

extension Preferences {
    /// "Receive on This Mac"; off until chosen.
    var receive: Bool {
        get { UserDefaults.standard.bool(forKey: "receiveOnThisMac") }
        set { UserDefaults.standard.set(newValue, forKey: "receiveOnThisMac") }
    }
}

// The rest of AppDelegate is not main-actor bound (the Swift 5 mode), MacReceiver is: these run on the main thread.
@MainActor
extension AppDelegate {
    /// The local API's commands for it (`luchctl receive`).
    static let receiveCommands: Set<String> = ["receive"]

    func startReceivingIfChosen() {
        receiving.onChange = { [weak self] in self?.rebuildMenu() }
        // A test instance (LUCH_HOME) is not announced unless asked to in that instance.
        if Preferences.shared.receive && !Home.isolated { setReceiving(true) }
    }

    /// On: this Mac is announced and takes a sender; off: a session it shows ends and it is no longer announced.
    @discardableResult
    func setReceiving(_ on: Bool) -> String? {
        if on {
            do {
                try receiving.start()
            } catch {
                logFailure("receive", "could not start: \(error.localizedDescription)")
                return "cannot receive: \(error.localizedDescription)"
            }
        } else {
            asking?.cancel()
            receiving.stop()
        }
        Preferences.shared.receive = on
        refreshReceivers()
        return nil
    }

    /// This Mac's own receiver is not one to mirror to: that would show the screen inside itself.
    func withoutThisMac(_ list: [Receiver]) -> [Receiver] {
        receiving.isOn ? list.filter { $0.id != receiving.id } : list
    }

    func addReceiveItems() {
        receiveMenuItems().forEach(menu.addItem)
    }

    /// The first level: the switch, and while it is on what it is doing and the window's choices.
    func receiveMenuItems() -> [NSMenuItem] {
        let toggle = NSMenuItem.run("Receive on This Mac", symbol: "display") { [weak self] in
            guard let self else { return }
            if let error = self.setReceiving(!self.receiving.isOn) { self.state = error }
        }
        toggle.state = receiving.isOn ? .on : .off
        toggle.toolTip = "Other senders (a phone, another Mac, Linux) can show their screen here, in a window"
        var items = [toggle]
        guard receiving.isOn else { return items }

        if let sender = receiving.sender {
            let showing = NSMenuItem.label("Showing \(sender)")
            showing.indentationLevel = 1
            showing.toolTip = receiving.statsLine
            items.append(showing)
            // Sound and no picture (PROTOCOL.md 4): what the window says, here too.
            if !receiving.noPictureText.isEmpty {
                let why = NSMenuItem.label(receiving.noPictureText)
                why.indentationLevel = 1
                items.append(why)
            }
            let stop = NSMenuItem.run("Stop Showing \(sender)", symbol: "stop.circle") { [weak self] in
                self?.receiving.endSession()
            }
            stop.indentationLevel = 1
            items.append(stop)
        } else {
            let waiting = NSMenuItem.label(receiving.accepting ? "Waiting for a sender as \(receiving.name)"
                                                               : "Not taking new senders")
            waiting.indentationLevel = 1
            items.append(waiting)
        }

        let window = NSMenuItem(title: "Receiver Window", action: nil, keyEquivalent: "")
        window.indentationLevel = 1
        let m = NSMenu()
        m.addItem(.run("Show Window", symbol: "macwindow") { [weak self] in self?.receiving.showWindow() })
        m.addItem(.run("Full Screen", symbol: "arrow.up.left.and.arrow.down.right") { [weak self] in
            self?.receiving.toggleFullScreen()
        })
        let top = NSMenuItem.run("Always on Top") { [weak self] in
            guard let self else { return }
            self.receiving.alwaysOnTop.toggle()
        }
        top.state = receiving.alwaysOnTop ? .on : .off
        m.addItem(top)
        let stats = NSMenuItem.run("Show Stats") { [weak self] in
            guard let self else { return }
            self.receiving.showStats.toggle()
        }
        stats.state = receiving.showStats ? .on : .off
        m.addItem(stats)
        let accept = NSMenuItem.run("Take New Senders") { [weak self] in
            guard let self else { return }
            self.receiving.accepting.toggle()
        }
        accept.state = receiving.accepting ? .on : .off
        m.addItem(accept)
        let pcm = NSMenuItem.run("Prefer PCM Sound") { [weak self] in
            guard let self else { return }
            self.receiving.preferPCM.toggle()
        }
        pcm.state = receiving.preferPCM ? .on : .off
        pcm.toolTip = "Senders send the sound uncompressed: no encoding delay, about 1.5 Mbit/s on the network"
        m.addItem(pcm)
        if receiving.canControl {
            // A Mac person's ⌘C on Linux or Windows: Ctrl+C there (PROTOCOL.md 4i keys go by position).
            let swap = NSMenuItem.run("Send ⌘ as Ctrl") { [weak self] in
                guard let self else { return }
                self.receiving.commandAsControl.toggle()
            }
            swap.state = receiving.commandAsControl ? .on : .off
            swap.toolTip = "While controlling \(receiving.sender ?? "the sender"): ⌘ goes as Ctrl and Ctrl as the Super key"
            m.addItem(swap)
        }
        // Senders pair once with the code this Mac shows; forgotten, each shows a new code the next time.
        let paired = receiving.pairedSenders
        if !paired.isEmpty {
            m.addItem(.separator())
            let forget = NSMenuItem.run("Forget Paired Senders") { [weak self] in
                self?.receiving.forgetPairedSenders()
            }
            forget.toolTip = "Paired: " + paired.joined(separator: ", ")
            m.addItem(forget)
        }
        window.submenu = m
        items.append(window)
        return items
    }

    /// `luchctl receive [on|off]`.
    func handleReceive(_ request: [String: Any]) -> [String: Any] {
        if let on = request["on"] as? Bool, on != receiving.isOn, let error = setReceiving(on) {
            return ["error": error]
        }
        var out: [String: Any] = ["ok": true, "receiving": receiving.isOn, "name": receiving.name]
        if let sender = receiving.sender { out["showing"] = sender }
        if !receiving.statsLine.isEmpty { out["stats"] = receiving.statsLine }
        if !receiving.noPictureText.isEmpty { out["no_picture"] = receiving.noPictureText }
        return out
    }
}
