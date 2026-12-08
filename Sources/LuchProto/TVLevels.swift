// The TV's levels next to its name in the menu (PROTOCOL.md 4e): its volume, and its battery when it has one, from a
// welcome, the pushes after it, a Cast receiver status or a DLNA renderer's answers. The text is the same on every
// sender (luch-parity spec/levels.json).
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct TVLevels: Equatable, Sendable {
    /// Percent, 0...100; nil when the TV tells no volume.
    public var volume: Int?
    public var muted = false
    /// Percent, 0...100; nil without a battery.
    public var battery: Int?
    /// On power (plugged in, or no battery).
    public var charging = false

    public init(volume: Int? = nil, muted: Bool = false, battery: Int? = nil, charging: Bool = false) {
        self.volume = volume
        self.muted = muted
        self.battery = battery
        self.charging = charging
    }

    /// Whether anything is known to show.
    public var isEmpty: Bool { volume == nil && battery == nil }

    /// `🔊 35% · 🔋 80%`: the volume first (🔇 when muted), the battery after (🔌 on power, 🪫 at 20% or less).
    public var text: String {
        var parts: [String] = []
        if let volume { parts.append("\(muted ? "🔇" : "🔊") \(volume)%") }
        if let battery {
            let icon = charging ? "🔌" : battery <= 20 ? "🪫" : "🔋"
            parts.append("\(icon) \(battery)%")
        }
        return parts.joined(separator: " · ")
    }

    /// The fields for the browser extension's popup (the native host's `levels`): those known, and the text.
    public var dictionary: [String: Any] {
        guard !isEmpty else { return [:] }
        var d: [String: Any] = ["text": text]
        if let volume {
            d["volume"] = volume
            d["muted"] = muted
        }
        if let battery {
            d["battery"] = battery
            d["charging"] = charging
        }
        return d
    }

    // MARK: - reading

    /// A whole welcome: its `volume` and `hw.device`. What it leaves out stays as it was known.
    public mutating func apply(welcome w: [String: Any]) {
        if let v = w["volume"] as? [String: Any] { readVolume(v) }
        if let device = (w["hw"] as? [String: Any])?["device"] as? [String: Any] { readDevice(device) }
    }

    /// A line the TV pushed: `volume`, `device` or `stats` (which repeats the battery when it moves).
    public mutating func apply(message m: [String: Any]) {
        switch m["t"] as? String {
        case "volume": readVolume(m)
        case "device", "stats": readDevice(m)
        default: break
        }
    }

    /// The same for a typed message, as a session reads it.
    public mutating func apply(message m: Message) {
        apply(message: m.dictionary.jsonObject)
    }

    /// A Cast `RECEIVER_STATUS`'s `status`: `volume.level` 0...1 and `volume.muted`.
    public mutating func apply(castStatus status: [String: Any]) {
        guard let v = status["volume"] as? [String: Any], let level = Self.number(v["level"]) else { return }
        volume = Self.percent(level * 100)
        muted = Self.bool(v["muted"]) ?? false
    }

    /// A DLNA renderer's RenderingControl: `CurrentVolume` (0...100) of GetVolume and `CurrentMute` of GetMute.
    public mutating func apply(dlnaVolume: String?, mute: String?) {
        guard let s = dlnaVolume?.trimmingCharacters(in: .whitespaces), let level = Double(s), level.isFinite else { return }
        volume = Self.percent(level)
        let m = mute?.trimmingCharacters(in: .whitespaces).lowercased()
        muted = m == "1" || m == "true"
    }

    private mutating func readVolume(_ v: [String: Any]) {
        guard let level = Self.number(v["level"]) else { return }
        volume = Self.percent(level)
        muted = Self.bool(v["muted"]) ?? false
    }

    private mutating func readDevice(_ d: [String: Any]) {
        if let b = Self.number(d["battery"]) { battery = Self.percent(b) }
        if d["charging"] != nil { charging = Self.bool(d["charging"]) ?? false }
    }

    /// Rounded to a whole percent, halves up, held to 0...100.
    static func percent(_ x: Double) -> Int {
        Int(min(100, max(0, (x + 0.5).rounded(.down))))
    }

    /// A JSON number, not a boolean (Foundation bridges both to NSNumber).
    static func number(_ any: Any?) -> Double? {
        switch any {
        // Swift's Int, Double and Bool all bridge to NSNumber; a boolean's is CFBoolean.
        case let n as NSNumber: return isBool(n) || !n.doubleValue.isFinite ? nil : n.doubleValue
        default: return nil
        }
    }

    static func bool(_ any: Any?) -> Bool? {
        switch any {
        case let n as NSNumber where isBool(n): return n.boolValue
        default: return nil
        }
    }

    private static func isBool(_ n: NSNumber) -> Bool {
        CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID()
    }
}
