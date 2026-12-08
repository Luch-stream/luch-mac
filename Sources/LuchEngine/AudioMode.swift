// The sound of a session to one receiver (PROTOCOL.md 4, "Audio modes"), and what this Mac keeps per receiver for
// playing in step: the sound mode, the sound's format, each output route's correction and the route last reported. As
// luchd's `audio`, `audio format`, `sync-offsets` and `sync-routes` choices, kept here in the app's defaults.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum AudioMode: String, CaseIterable {
    /// The picture held back to match where the receiver cannot make its sound short (Android 5 and 6), else as it
    /// comes.
    case auto
    /// As it comes: the sound trails the picture by the receiver's `audio_after_video_ms` (stats).
    case on
    /// Picture only, the lowest latency.
    case off
    /// Always held to match.
    case sync

    public var label: String {
        switch self {
        case .auto: return "Auto"
        case .on: return "On"
        case .off: return "Off (lowest latency)"
        case .sync: return "In Sync with the Picture"
        }
    }

    /// The `audio` part of `start`, or nil to send the picture only.
    public func startBlock(limits: [String], frameMs: Int, codec: String = "audio/opus") -> StartAudioPayload? {
        let sync: Bool
        switch self {
        case .off: return nil
        case .sync: sync = true
        case .on: sync = false
        case .auto: sync = limits.contains("audio_lag")
        }
        return StartAudioPayload(codec: codec, rate: 48_000, channels: 2, frame_ms: Double(frameMs), sync: sync ? true : nil)
    }
}

/// The sound's format on the wire (PROTOCOL.md 4): Opus, or raw 16-bit PCM in 5 ms frames. The person may choose;
/// Auto takes the receiver's own order (`hw.audio`, best first). As luchd's `luchctl audio format`.
public enum SoundFormat: String, CaseIterable, Sendable {
    case auto
    case opus
    case pcm

    /// The formats this Mac sends.
    public static let sent = ["audio/opus", "audio/pcm"]

    public var label: String {
        switch self {
        case .auto: return "Auto (the Receiver's Choice)"
        case .opus: return "Opus"
        case .pcm: return "PCM (Uncompressed)"
        }
    }

    /// The MIME type chosen, nil for Auto.
    public var codec: String? {
        switch self {
        case .auto: return nil
        case .opus: return "audio/opus"
        case .pcm: return "audio/pcm"
        }
    }

    /// The format for a receiver that plays `plays` (best first): the chosen one when it plays it, else its own best
    /// of what this Mac sends; nil when it plays none of them.
    public func pick(_ plays: [String]) -> String? {
        if let codec, plays.contains(codec) { return codec }
        return plays.first(where: Self.sent.contains)
    }

    /// One format for a group's sound, for receivers that play `lists` (the first one's order decides, as luchd's
    /// `agree`): the chosen one when all play it, else the first of the first one's that all play, else its best (the
    /// others then go without sound). One that plays nothing this Mac sends has no say; nil when none plays any.
    public func agree(_ lists: [[String]]) -> String? {
        guard let first = lists.first(where: { $0.contains(where: Self.sent.contains) }) else { return nil }
        let all = { (c: String) in lists.allSatisfy { $0.contains(c) } }
        if let codec, all(codec) { return codec }
        let mine = first.filter(Self.sent.contains)
        return mine.first(where: all) ?? pick(first)
    }
}

/// `@unchecked Sendable`: the only stored property is `UserDefaults`, documented thread-safe.
public final class SyncStore: @unchecked Sendable {
    public static let shared = SyncStore()
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The sound mode chosen for a receiver ("auto" when none).
    public func audioMode(_ id: String) -> AudioMode {
        defaults.string(forKey: "audio." + id).flatMap(AudioMode.init(rawValue:)) ?? .auto
    }

    public func setAudioMode(_ mode: AudioMode, for id: String) {
        defaults.set(mode.rawValue, forKey: "audio." + id)
    }

    /// The sound format chosen for a receiver, nil when it follows the default.
    public func soundFormat(_ id: String) -> SoundFormat? {
        defaults.string(forKey: "soundFormat." + id).flatMap(SoundFormat.init(rawValue:))
    }

    /// nil: the receiver follows the default again.
    public func setSoundFormat(_ format: SoundFormat?, for id: String) {
        defaults.set(format?.rawValue, forKey: "soundFormat." + id)
    }

    /// The sound format for receivers without their own ("auto" when none).
    public var defaultSoundFormat: SoundFormat {
        get { defaults.string(forKey: "soundFormat").flatMap(SoundFormat.init(rawValue:)) ?? .auto }
        set { defaults.set(newValue.rawValue, forKey: "soundFormat") }
    }

    /// What a receiver's sound goes in: its own choice, else the default.
    public func effectiveSoundFormat(_ id: String) -> SoundFormat { soundFormat(id) ?? defaultSoundFormat }

    /// A receiver's correction for one output route (Sync.offsetKey), nil when none was set.
    public func offset(_ key: String) -> Double? {
        (defaults.object(forKey: "syncOffset." + key) as? NSNumber)?.doubleValue
    }

    public func setOffset(_ ms: Double, key: String) {
        defaults.set(ms, forKey: "syncOffset." + key)
    }

    /// The output route a receiver last reported ("unknown" before it ever did).
    public func route(_ id: String) -> String {
        defaults.string(forKey: "syncRoute." + id) ?? "unknown"
    }

    public func rememberRoute(_ route: String, for id: String) {
        defaults.set(route, forKey: "syncRoute." + id)
    }

    /// The correction for the route the receiver uses now: what a group starts it with.
    public func currentOffset(_ id: String) -> Double {
        offset(Sync.offsetKey(id, route: route(id))) ?? 0
    }
}
