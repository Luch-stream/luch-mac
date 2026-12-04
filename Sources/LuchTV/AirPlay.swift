// AirPlay receivers with a screen (Apple TV, AirPlay 2 TVs, Macs that receive) as rows of the list, found as
// `_airplay._tcp` like luchd's airplay/mod.rs finds them. From a Mac they are shown through the system's own screen
// mirroring, not a sender of ours (docs/other-tvs.md, "AirPlay from a Mac"): what is needed here is only who they are,
// whether they take a screen, and the `deviceid` the system knows them by.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum AirPlayDNS {
    public static let type = "_airplay._tcp"
    /// Feature bits (TXT `features`, two 32-bit words), as OwnTone, pyatv and luchd name them.
    static let videoV1 = 0, photo = 1, screen = 7, videoV2 = 49

    /// "0x4A7FCFD5,0x38174FDE": the low word, then the high one.
    public static func features(_ s: String) -> UInt64 {
        let words = s.split(separator: ",").map {
            UInt64($0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "0x", with: "")
                .replacingOccurrences(of: "0X", with: ""), radix: 16) ?? 0
        }
        return (words.count > 1 ? words[1] << 32 : 0) | (words.first ?? 0)
    }

    /// "airplay:<its MAC-like id, lowercase, no colons>".
    public static func id(_ deviceID: String) -> String? {
        let hex = deviceID.lowercased().filter(\.isHexDigit)
        return hex.count == 12 ? "airplay:" + hex : nil
    }

    /// A receiver from its announcement; nil for one without a screen to mirror to (a HomePod, an AirPort, a
    /// speaker) or without a device id.
    public static func device(address: String, port: UInt16, txt: [String: String], instance: String) -> Device? {
        guard let deviceID = txt["deviceid"], let id = id(deviceID) else { return nil }
        let model = txt["model"] ?? ""
        let f = features(txt["features"] ?? "0")
        if model.hasPrefix("AudioAccessory") || model.hasPrefix("AirPort") || f >> UInt64(screen) & 1 == 0 { return nil }
        return Device(id: id, kind: .airplay, name: instance, model: model, address: address, port: port,
                      control: .airplay(deviceID: deviceID))
    }

    /// The browser for the app's list; this Mac's own AirPlay Receiver is left out.
    public static func browser() -> ServiceBrowser {
        ServiceBrowser(type: type) { address, port, txt, instance in
            guard localAddress(for: address) != address else { return nil }
            return device(address: address, port: port, txt: txt, instance: instance)
        }
    }
}
