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

    /// The Volume submenu's level and mute: the open session's volume when it says one, else the level the TV's row
    /// shows (from a welcome, a push, a Cast or DLNA answer), so the slider never reads 0 beside a row with 19%.
    public static func menuVolume(session: VolumePayload?, known: TVLevels?) -> (level: Int?, muted: Bool) {
        if let session, let level = session.level {
            return (percent(level), session.muted ?? false)
        }
        guard let known, let volume = known.volume else { return (nil, session?.muted ?? false) }
        return (volume, known.muted)
    }

    /// Whether nothing is known. A full battery alone is known but shows nothing: `text` is empty then.
    public var isEmpty: Bool { volume == nil && battery == nil }

    /// `🔊 35% · 🔋 80%`: the volume first (🔇 when muted), the battery after (🔌 on power, 🪫 at 20% or less), a
    /// full one (100%) not at all.
    /// The Mac always has 🪫 (U+1FAAB).
    public var text: String { text(lowGlyph: true) }

    /// The text; `lowGlyph` false where the system has no 🪫 (Android before 13, Windows 10): the low battery reads
    /// `🔋 15% !` then.
    public func text(lowGlyph: Bool) -> String {
        var parts: [String] = []
        if let volume { parts.append("\(muted ? "🔇" : "🔊") \(volume)%") }
        if let battery, battery < 100 {
            if charging {
                parts.append("🔌 \(battery)%")
            } else if battery <= 20 {
                parts.append(lowGlyph ? "🪫 \(battery)%" : "🔋 \(battery)% !")
            } else {
                parts.append("🔋 \(battery)%")
            }
        }
        return parts.joined(separator: " · ")
    }

    /// How long a failed query keeps what was heard (from the last line that told any of it).
    public static let keepFor: TimeInterval = 120
    /// A TV is not asked again sooner than this, answered or not.
    public static let askEvery: TimeInterval = 5

    /// A query of the TV failed `heardAgo` seconds after its values were last heard: they stay while younger than
    /// 2 minutes, older ones are cleared (nothing shown until it answers again).
    public mutating func queryFailed(heardAgo: TimeInterval) {
        if heardAgo >= Self.keepFor { self = TVLevels() }
    }

    /// Whom the short query asks (PROTOCOL.md 4e): a TV that speaks the probe (`tls`: its last welcome carried
    /// `tls_port`, or its mDNS TXT `tls`), that this sender is not connected or sending to, and that was not asked in
    /// the last 5 s (`askedAgo` nil: never).
    public static func shouldAsk(tls: Bool, connected: Bool, askedAgo: TimeInterval?) -> Bool {
        tls && !connected && (askedAgo.map { $0 >= askEvery } ?? true)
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
        guard let v = status["volume"] as? [String: Any] else { return }
        if let level = Self.number(v["level"]) { volume = Self.percent(level * 100) }
        if let m = Self.bool(v["muted"]) { muted = m }
    }

    /// A DLNA renderer's RenderingControl: `CurrentVolume` (0...100) of GetVolume and `CurrentMute` of GetMute.
    public mutating func apply(dlnaVolume: String?, mute: String?) {
        if let s = dlnaVolume?.trimmingCharacters(in: .whitespaces), let level = Double(s), level.isFinite {
            volume = Self.percent(level)
        }
        switch mute?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "1", "true": muted = true
        case "0", "false": muted = false
        default: break
        }
    }

    /// Each good field replaces its value, a missing or wrong-typed one changes nothing (PROTOCOL.md 4e).
    private mutating func readVolume(_ v: [String: Any]) {
        if let level = Self.number(v["level"]) { volume = Self.percent(level) }
        if let m = Self.bool(v["muted"]) { muted = m }
    }

    private mutating func readDevice(_ d: [String: Any]) {
        if let b = Self.number(d["battery"]) { battery = Self.percent(b) }
        if let c = Self.bool(d["charging"]) { charging = c }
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
