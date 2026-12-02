// Luch Viewer — the Mac as a receiver on its own: a window with the incoming picture and a menu bar item. Luch.app
// does the same from "Receive on This Mac"; both use LuchReceiveUI's MacReceiver.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchProto
import LuchReceiveUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let receiver = MacReceiver()
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.menu = menu
        receiver.onChange = { [weak self] in self?.rebuild() }
        do {
            try receiver.start()
        } catch {
            present(error: "Could not start receiving: \(error.localizedDescription)")
        }
        receiver.showWindow()
        rebuild()
    }

    @objc private func toggleCommand() {
        receiver.commandAsControl.toggle()
        rebuild()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        receiver.stop()
    }

    private func rebuild() {
        statusItem.button?.title = receiver.sender == nil ? "Luch" : "Luch ●"
        menu.removeAllItems()
        let status = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        if receiver.sender != nil {
            menu.addItem(item("Stop Showing", #selector(endSession)))
        }
        menu.addItem(item("Accept Senders", #selector(toggleAccept), on: receiver.accepting))
        if receiver.canControl {
            menu.addItem(item("Send ⌘ as Ctrl", #selector(toggleCommand), on: receiver.commandAsControl))
        }
        menu.addItem(item("Show Window", #selector(showWindow)))
        menu.addItem(item("Always on Top", #selector(toggleTop), key: "t", on: receiver.alwaysOnTop))
        menu.addItem(item("Show Stats", #selector(toggleStats), key: "s", on: receiver.showStats))
        menu.addItem(item("Toggle Full Screen", #selector(toggleFullScreen), key: "f"))
        menu.addItem(.separator())
        menu.addItem(
            NSMenuItem(
                title: "Quit Luch Viewer", action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q"))
    }

    private var statusTitle: String {
        if let sender = receiver.sender { return "Showing \(sender)" }
        if !receiver.isOn { return "Not receiving" }
        return receiver.accepting ? "Waiting for a sender" : "Not accepting"
    }

    private func item(_ title: String, _ action: Selector, key: String = "", on: Bool? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        if let on { item.state = on ? .on : .off }
        return item
    }

    @objc private func endSession() { receiver.endSession() }
    @objc private func toggleAccept() { receiver.accepting.toggle() }
    @objc private func showWindow() { receiver.showWindow() }
    @objc private func toggleTop() { receiver.alwaysOnTop.toggle() }
    @objc private func toggleStats() { receiver.showStats.toggle() }
    @objc private func toggleFullScreen() { receiver.toggleFullScreen() }

    private func present(error: String) {
        let alert = NSAlert()
        alert.messageText = "Luch Viewer"
        alert.informativeText = error
        alert.runModal()
    }
}

// Its own file beside the app's (two processes would interleave one).
try? FileManager.default.createDirectory(at: Home.logs, withIntermediateDirectories: true)
setLogFile(Home.logs.appendingPathComponent("viewer.log").path)
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
