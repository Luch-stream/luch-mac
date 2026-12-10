// "When the TV Is Hot" in Settings, under Watch the TV's Heat: Only Say So unless chosen otherwise
// (HeatPolicy in LuchEngine). The session starts again with the lower settings once, when the watched TV gets hot,
// and once more when it has cooled if Back When It Cools is on.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import LuchEngine
import LuchNet
import LuchProto

extension Preferences {
    var hotAction: HotAction {
        get { UserDefaults.standard.string(forKey: "hotAction").flatMap(HotAction.init(rawValue:)) ?? .warn }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "hotAction") }
    }

    var restoreWhenCool: Bool {
        get { UserDefaults.standard.bool(forKey: "restoreWhenCool") }
        set { UserDefaults.standard.set(newValue, forKey: "restoreWhenCool") }
    }
}

/// The policy of the session now, and the receiver it is for (a new one starts from the person's settings).
/// `nonisolated(unsafe)`: the main thread only — set in `beginMirror`, read each second from the stats that arrive on
/// the main queue, and reset from the menu's Stop.
nonisolated(unsafe) private var heat = HeatPolicy()
nonisolated(unsafe) private var heatReceiver: String?

extension AppDelegate {
    /// The person's options, lowered while the policy is applied to this receiver.
    func applyHeat(_ options: inout MirrorOptions, for receiverID: String) {
        if heatReceiver != receiverID {
            heatReceiver = receiverID
            heat.reset()
        }
        heat.action = Preferences.shared.hotAction
        heat.restoreWhenCool = Preferences.shared.restoreWhenCool
        heat.adjust(&options)
        if heat.applied { log("app: the TV is hot, \(heat.action.rawValue) applied") }
    }

    /// Each second's stats while mirroring: a watched TV crossing the line starts the session again.
    func checkHeat(_ stats: SessionStats, receiver: Receiver?) {
        guard let receiver, let engine, engine.options.watchDevice, !engine.options.soundOnly,
              heatReceiver == receiver.id else { return }
        heat.action = Preferences.shared.hotAction
        heat.restoreWhenCool = Preferences.shared.restoreWhenCool
        let wasApplied = heat.applied
        guard heat.update(headroom: stats.thermalHeadroom, thermal: stats.thermal) else { return }
        log("app: the TV is \(wasApplied ? "cool again, back to the chosen settings" : "hot, \(heat.action.label)")")
        state = wasApplied ? "\(receiver.name) is cool again: back to your settings"
            : "\(receiver.name) is hot: \(heat.action.label.lowercased())"
        if let window = engine.options.window { startMirror(receiver, extend: false, window: window, asked: askedBy) }
        else { startMirror(receiver, asked: askedBy) }
    }

    /// The person stopped or chose again: the next session starts from their settings.
    func forgetHeat() {
        heat.reset()
    }

    func hotMenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "When the TV Is Hot", action: nil, keyEquivalent: "")
        parent.indentationLevel = 1
        parent.isEnabled = Preferences.shared.watchDevice
        parent.toolTip = "Only while the TV's heat is watched. Nothing changes unless chosen here"
        let m = NSMenu()
        for a in HotAction.allCases {
            let item = NSMenuItem.run(a.label) { [weak self] in
                Preferences.shared.hotAction = a
                log("app: menu when hot -> \(a.rawValue)")
                self?.rebuildMenu()
            }
            item.state = Preferences.shared.hotAction == a ? .on : .off
            m.addItem(item)
        }
        m.addItem(.separator())
        let back = NSMenuItem.run("Back When It Cools") { [weak self] in
            Preferences.shared.restoreWhenCool.toggle()
            self?.rebuildMenu()
        }
        back.state = Preferences.shared.restoreWhenCool ? .on : .off
        m.addItem(back)
        parent.submenu = m
        return parent
    }
}
