// SPDX-License-Identifier: GPL-3.0-or-later
// Which of Luch's symbolic icons to draw for the menu bar's states, a device's kind and a row of the list: the same
// ids every platform uses (luch-parity spec/icons.json, its cases in IconsTests). The drawings are in WaysData.
import Foundation

/// What is going on, for the menu-bar mark.
public struct TrayNow: Equatable, Sendable {
    public var showing = false
    public var receiving = false
    public var busy = false
    public var attention = false
    public var paused = false

    public init(showing: Bool = false, receiving: Bool = false, busy: Bool = false, attention: Bool = false,
                paused: Bool = false) {
        self.showing = showing
        self.receiving = receiving
        self.busy = busy
        self.attention = attention
        self.paused = paused
    }
}

/// The menu-bar mark's states: idle is Luch's way mark itself, each other the mark with a sign in its corner.
public enum TrayState: String, CaseIterable, Sendable {
    case idle, showing, receiving, busy, attention, paused

    public var icon: String { "tray-" + rawValue }
}

/// Whether a device sends (an unknown one is a computer) or receives (an unknown one is a TV).
public enum DeviceRole: Sendable {
    case sender, receiver
}

public enum Icons {
    /// The first of attention, busy, paused, showing, receiving; idle when none holds.
    public static func tray(_ now: TrayNow) -> TrayState {
        if now.attention { return .attention }
        if now.busy { return .busy }
        if now.paused { return .paused }
        if now.showing { return .showing }
        if now.receiving { return .receiving }
        return .idle
    }

    /// Words in a name or model that tell a kind, tried in this order; the short ones only as whole words.
    static let words: [(String, [String])] = [
        ("console", ["steam deck", "deck", "steamdeck"]),
        ("projector", ["projector", "проектор", "проєктор"]),
        ("phone", ["phone", "телефон", "pixel", "iphone", "ipad", "galaxy", "tablet", "планшет"]),
        ("computer", ["laptop", "macbook", "imac", "mac mini", "desktop", "linux", "windows", "thinkpad", "ноутбук",
                      "компьютер", "pc", "mac"]),
    ]
    static let wholeWords: Set<String> = ["pc", "mac", "deck"]

    /// A device's kind icon: no screen a speaker, a group a group, then by its name or model; else a TV or a computer.
    public static func kind(name: String, model: String, screen: Bool? = nil, group: Bool = false,
                            role: DeviceRole = .receiver) -> String {
        if screen == false { return "kind-speaker" }
        if group { return "kind-group" }
        let text = (name + " " + model).lowercased()
        let tokens = Set(text.split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init))
        for (kind, list) in words {
            if list.contains(where: { wholeWords.contains($0) ? tokens.contains($0) : text.contains($0) }) {
                return "kind-" + kind
            }
        }
        return role == .receiver ? "kind-tv" : "kind-computer"
    }

    /// The icon at the start of a row: its state while it shows or sleeps, a group's kind, else the way it would use.
    public static func row(way: Way?, showing: Bool = false, paused: Bool = false, asleep: Bool = false,
                           group: Bool = false) -> String {
        if showing { return paused ? "state-paused" : "state-showing" }
        if asleep { return "state-asleep" }
        if group { return "kind-group" }
        return (way ?? .luch).icon
    }
}
