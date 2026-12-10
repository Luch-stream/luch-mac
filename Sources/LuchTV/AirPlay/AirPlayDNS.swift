// AirPlay devices (Apple TVs, AirPlay 2 TVs, Macs that receive, HomePods and AirPlay 2 speakers) as rows of the list,
// found as `_airplay._tcp` like luchd's airplay/mod.rs finds them. What the announcement says decides the way: a
// device that pairs the HomeKit way gets Luch's own AirPlay sender (the screen, files by link, sound); one with a
// screen that pairs only the old way needs Apple's FairPlay, and is mirrored by the system's own AirPlay (SystemAirPlay
// in the app), its videos and links going by AirPlay 1's `/play`, unpaired (XGIMI's projectors); a speaker plays
// sound.
// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

/// What an AirPlay device announced: its id, its feature bits and status flags, and whether its Home lets only its
/// own people in.
public struct AirPlayInfo: Equatable, Sendable {
    /// `deviceid`, "A2:8C:C9:00:40:60": the system's mirroring knows the device by it. Empty when it announced none
    /// (an AirPlay 1 receiver such as XGIMI's): the system's mirroring finds it by its name then.
    public var deviceID: String
    public var features: UInt64
    public var flags: UInt64
    /// TXT `acl` 1: "Allow Speaker & TV Access" is "Only People Sharing This Home".
    public var homeOnly: Bool
    /// TXT `pw`: it asks for its AirPlay password.
    public var password: Bool
    /// TXT `model`: a HomePod ("AudioAccessory…") announces the screen bit but has none.
    public var model: String

    public init(deviceID: String, features: UInt64 = 0, flags: UInt64 = 0, homeOnly: Bool = false,
                password: Bool = false, model: String = "") {
        self.deviceID = deviceID
        self.model = model
        self.features = features
        self.flags = flags
        self.homeOnly = homeOnly
        self.password = password
    }

    func has(_ bit: Int) -> Bool { AirPlayDNS.has(features, bit) }

    /// It pairs the HomeKit way (TLV8, a sealed RTSP connection), the only way Luch pairs.
    public var homeKit: Bool {
        [AirPlayDNS.coreUtilsPairing, AirPlayDNS.systemPairing, AirPlayDNS.hkPairing, AirPlayDNS.transientPairing]
            .contains { has($0) }
    }

    /// It shows a screen.
    public var screen: Bool { has(AirPlayDNS.screenBit) && !model.hasPrefix("AudioAccessory") }

    /// Luch's own sender can mirror to it.
    public var mirrors: Bool { screen && homeKit }

    /// Its screen needs Apple's FairPlay, which only the system's own mirroring has.
    public var fairPlayOnly: Bool { screen && !homeKit }

    /// It plays sound sent by Luch (AirPlay 2 realtime sound).
    public var sound: Bool { homeKit && has(AirPlayDNS.audio) }

    /// It plays videos and photos by link.
    public var media: Bool {
        homeKit && !model.hasPrefix("AudioAccessory") && (has(AirPlayDNS.videoV1) || has(AirPlayDNS.videoV2))
            || oldWayVideo
    }

    /// The old way, keyed by FairPlay SAP (XGIMI's projectors, an Apple TV 3): its photos are mirrored as stills
    /// keyed by FairPlay (AirPlayStill.showOldWay, luch-win's still.rs), on the RTSP of its `_raop._tcp` port.
    public var oldWay: Bool { fairPlayOnly && has(AirPlayDNS.fairPlay) }

    /// The old way's videos and links go by AirPlay 1's `POST /play` on its `_airplay._tcp` port, unpaired (luch-win
    /// 4697b0f, shown live on a MoGo 4).
    public var oldWayVideo: Bool { oldWay && has(AirPlayDNS.videoV1) }

    /// What it does here, as `TVKind.can` words.
    public var can: [String] {
        var c: [String] = []
        if screen { c.append("mirror") }
        if oldWay {
            if oldWayVideo { c.append("media") }
            c.append("photo")
        } else if media {
            c += ["media", "photo"]
        }
        if sound { c += ["audio", "volume"] }
        return c
    }
}

public enum AirPlayDNS {
    public static let type = "_airplay._tcp"
    /// Feature bits (TXT `features`, two 32-bit words), as OwnTone, pyatv, tvpipe and luchd name them.
    static let videoV1 = 0, photo = 1, screenBit = 7, audio = 9, fairPlay = 14, thirdPartyBit = 26, legacyPairing = 27, coreUtilsPairing = 38
    static let hevc = 42, systemPairing = 43, hkPairing = 46, transientPairing = 48, videoV2 = 49, thirdPartyTV = 51

    public static func has(_ f: UInt64, _ bit: Int) -> Bool { f >> UInt64(bit) & 1 == 1 }

    /// A device of another maker than Apple (a TV's AirPlay SDK): it pairs with `X-Apple-HKP: 3` only.
    static func thirdParty(_ f: UInt64) -> Bool { has(f, thirdPartyBit) || has(f, thirdPartyTV) }

    /// "0x4A7FCFD5,0x38174FDE": the low word, then the high one.
    public static func features(_ s: String) -> UInt64 {
        let words = s.split(separator: ",").map {
            UInt64($0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "0x", with: "")
                .replacingOccurrences(of: "0X", with: ""), radix: 16) ?? 0
        }
        return (words.count > 1 ? words[1] << 32 : 0) | (words.first ?? 0)
    }

    static func hexNumber(_ s: String?) -> UInt64 {
        UInt64((s ?? "0").trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0
    }

    /// "airplay:<its MAC-like id, lowercase, no colons>".
    public static func id(_ deviceID: String) -> String? {
        let hex = deviceID.lowercased().filter(\.isHexDigit)
        return hex.count == 12 ? "airplay:" + hex : nil
    }

    /// The id of a device known by its address only: one that announced no `deviceid`.
    public static let at = "airplay:at-"

    /// A device from its announcement; nil for a device id that is no MAC, or an AirPort (AirPlay 1 only). Some
    /// AirPlay 1 receivers (XGIMI's projectors, an app on an Android TV) announce no `deviceid`: such a device goes by
    /// its address (luch-win c698674), which also puts it in one row with the TV's other ways there (`group`).
    public static func device(address: String, port: UInt16, txt: [String: String], instance: String) -> Device? {
        let deviceID = txt["deviceid"] ?? ""
        guard let id = deviceID.isEmpty ? at + address : id(deviceID) else { return nil }
        let model = txt["model"] ?? ""
        if model.hasPrefix("AirPort") { return nil }
        let info = AirPlayInfo(deviceID: deviceID, features: features(txt["features"] ?? "0"),
                               flags: hexNumber(txt["flags"]), homeOnly: txt["acl"]?.trimmingCharacters(in: .whitespaces) == "1",
                               password: txt["pw"] == "true" || txt["pw"] == "1", model: model)
        // Nothing we can show or play there (an old receiver that only takes FairPlay-encrypted sound).
        guard info.screen || info.sound else { return nil }
        return Device(id: id, kind: .airplay, name: instance, model: model, address: address, port: port,
                      control: .airplay(info))
    }

    /// Why its screen cannot be shown by Luch, in words; nil when it can.
    public static func noScreen(_ info: AirPlayInfo) -> String? {
        if !info.screen { return "it takes no screen mirroring, only sound" }
        if !info.homeKit { return fairPlayWords }
        return nil
    }

    /// The browser for the app's list; this Mac's own AirPlay Receiver is left out.
    public static func browser() -> ServiceBrowser {
        ServiceBrowser(type: type) { address, port, txt, instance in
            guard localAddress(for: address) != address else { return nil }
            return device(address: address, port: port, txt: txt, instance: instance)
        }
    }

    /// A MAC-like id from this Mac's sender id (the first six bytes of its SHA-256, a locally administered unicast
    /// address): stable, and nothing of the hardware.
    public static func macLike(_ senderID: String) -> String {
        var b = Array(SHA256.hash(data: Data(senderID.utf8)).prefix(6))
        b[0] = (b[0] | 0x02) & 0xfe
        return b.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    // MARK: - the old way's RTSP port

    public static let raopType = "_raop._tcp"

    /// What `_raop._tcp` announced at an address: the old way's RTSP is on its port (a projector's `_airplay._tcp`
    /// port is AirPlay 1's web server; XGIMI's RAOP one is 7001), and some feature bits only its `ft` says (27, the
    /// raw pairing). It adds no row of its own: the `_airplay._tcp` announcement at the address is the device.
    public struct RAOP: Equatable, Sendable {
        public var port: UInt16
        public var features: UInt64
        /// `et`: the encryption types it takes (3 FairPlay, 5 FairPlay SAPv2.5).
        public var et: [Int]
        public var password: Bool
    }

    /// By address, and the address each announcing instance was last heard at.
    static let raops = Locked<(at: [String: RAOP], instances: [String: String])>(([:], [:]))

    /// Notes a `_raop._tcp` announcement (its instance is "<MAC>@<name>"); a test notes its fake's. An instance heard
    /// at a new address is no longer at the old one, which another device may take.
    public static func noteRAOP(address: String, port: UInt16, txt: [String: String], instance: String? = nil) {
        let r = RAOP(port: port, features: features(txt["ft"] ?? "0"),
                     et: (txt["et"] ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) },
                     password: txt["pw"] == "true" || txt["pw"] == "1")
        raops.withLock { c in
            if let instance {
                if let old = c.instances[instance], old != address { c.at[old] = nil }
                c.instances[instance] = address
            }
            c.at[address] = r
        }
    }

    /// Forgets what was heard at `address` (a test's fake gone).
    public static func forgetRAOP(address: String) {
        raops.withLock { c in
            c.at[address] = nil
            c.instances = c.instances.filter { $0.value != address }
        }
    }

    /// The `_raop._tcp` announcement heard at `address`, if any.
    public static func raop(at address: String) -> RAOP? { raops.withLock { $0.at[address] } }

    /// The browser that notes `_raop._tcp` announcements (no rows of its own).
    public static func raopBrowser() -> ServiceBrowser {
        ServiceBrowser(type: raopType) { address, port, txt, instance in
            noteRAOP(address: address, port: port, txt: txt, instance: instance)
            return nil
        }
    }

    /// The old way's target: the RTSP of its `_raop._tcp` port when heard (else its own port, as an Apple TV 3 has
    /// one for both), the feature bits of both announcements.
    static func oldWayTarget(_ d: Device, info: AirPlayInfo) -> AirPlayTarget {
        var t = AirPlayTarget(d, info: info, senderID: "luch", ourName: "Luch")
        if let r = raop(at: d.address) {
            t.port = r.port
            t.features |= r.features
        }
        return t
    }

    /// What a device that mirrors only the old way is told.
    public static let fairPlayWords = "it mirrors only with Apple's FairPlay encryption (an Apple TV 3, a Roku, an "
        + "AirPlay receiver app), which Luch does not do: macOS mirrors to it instead"
}
