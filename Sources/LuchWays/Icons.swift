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

    /// Words in a name or model that tell a kind, tried in this order (a computer before a phone: a Pixelbook, a
    /// Galaxy Book); the whole words only as tokens.
    static let words: [(String, [String])] = [
        ("console", ["steam deck", "steamdeck", "deck"]),
        ("projector", ["projector", "проектор", "проєктор", "xgimi", "mogo"]),
        ("computer", ["laptop", "macbook", "imac", "mac mini", "macmini", "mac studio", "macstudio", "chromebook",
                      "pixelbook", "galaxy book", "desktop", "linux", "windows", "thinkpad", "ноутбук", "компьютер",
                      "комп’ютер", "комп'ютер", "pc", "mac"]),
        ("phone", ["phone", "smartphone", "телефон", "pixel", "iphone", "ipad", "galaxy", "tablet", "планшет"]),
    ]
    static let wholeWords: Set<String> = ["pc", "mac", "deck", "phone"]

    /// A token is a run of 0-9, a-z, _ and the Cyrillic letters; anything else separates ("home-pc" holds pc,
    /// "my_pc" and "PC2" do not).
    static func tokens(_ text: String) -> Set<String> {
        let letters = Set("0123456789abcdefghijklmnopqrstuvwxyz_абвгдеёжзийклмнопрстуфхцчшщъыьэюяіїєґ")
        return Set(text.split { !letters.contains($0) }.map(String.init))
    }

    /// A device's kind icon: no screen a speaker, a group a group, then by its name or model; else a TV or a computer.
    public static func kind(name: String, model: String, screen: Bool? = nil, group: Bool = false,
                            role: DeviceRole = .receiver) -> String {
        if screen == false { return "kind-speaker" }
        if group { return "kind-group" }
        // lowercased() is the same everywhere: it takes no locale.
        let text = (name + " " + model).lowercased()
        let found = tokens(text)
        for (kind, list) in words {
            if list.contains(where: { wholeWords.contains($0) ? found.contains($0) : text.contains($0) }) {
                return "kind-" + kind
            }
        }
        return role == .receiver ? "kind-tv" : "kind-computer"
    }

    /// The icon at the start of a row: its state while it shows or sleeps, a group's kind, the way it would use, or
    /// in a list that shows no way the device's kind.
    public static func row(way: Way?, showing: Bool = false, paused: Bool = false, asleep: Bool = false,
                           group: Bool = false, name: String = "", model: String = "", screen: Bool? = nil) -> String {
        if showing { return paused ? "state-paused" : "state-showing" }
        if asleep { return "state-asleep" }
        if group { return "kind-group" }
        if let way { return way.icon }
        return kind(name: name, model: model, screen: screen, role: .receiver)
    }
}
