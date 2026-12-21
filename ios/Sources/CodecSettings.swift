// The codec choices a person can make in settings. "Auto" means the hardware order; anything else
// moves that codec to the front of what this device advertises or asks for.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum VideoPreference: String, CaseIterable, Identifiable {
    case auto
    case av1
    case hevc
    case avc

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .av1: return "AV1"
        case .hevc: return "HEVC"
        case .avc: return "H.264"
        }
    }

    /// The MIME this choice asks for, or nil for the hardware order.
    var codec: String? {
        switch self {
        case .auto: return nil
        case .av1: return "video/av01"
        case .hevc: return "video/hevc"
        case .avc: return "video/avc"
        }
    }

    /// Only the codecs this device actually has.
    static var available: [VideoPreference] {
        var list: [VideoPreference] = [.auto]
        for codec in DeviceCapabilities.videoDecoders {
            switch codec {
            case "video/av01": list.append(.av1)
            case "video/hevc": list.append(.hevc)
            case "video/avc": list.append(.avc)
            default: break
            }
        }
        return list
    }
}

enum AudioPreference: String, CaseIterable, Identifiable {
    case auto
    case pcm

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .pcm: return "PCM"
        }
    }

    /// The audio codecs to advertise, best first.
    var codecs: [String] {
        switch self {
        case .auto: return DeviceCapabilities.audio
        case .pcm: return ["audio/pcm"] + DeviceCapabilities.audio.filter { $0 != "audio/pcm" }
        }
    }
}

/// Where the choices live. Read by the receiver when it starts and by the home screen's chips.
enum CodecSettings {
    private static let videoKey = "codec.video"
    private static let audioKey = "codec.audio"
    private static let divisorKey = "broadcast.divisor"

    static var video: VideoPreference {
        get { VideoPreference(rawValue: UserDefaults.standard.string(forKey: videoKey) ?? "") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: videoKey) }
    }

    static var audio: AudioPreference {
        get { AudioPreference(rawValue: UserDefaults.standard.string(forKey: audioKey) ?? "") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: audioKey) }
    }

    /// The broadcast extension's frame rate (FramePacer): 0 auto (60, then 30 or 15 while its memory is near the cap), or 1/2/4: 60, 30, 15.
    static var streamDivisor: Int {
        get {
            guard UserDefaults.standard.object(forKey: divisorKey) != nil else { return 0 }
            let value = UserDefaults.standard.integer(forKey: divisorKey)
            if value == 0 { return 0 }
            return value == 4 ? 4 : (value == 2 ? 2 : 1)
        }
        set {
            let value: Int
            switch newValue {
            case 0: value = 0
            case 4: value = 4
            case 2: value = 2
            default: value = 1
            }
            UserDefaults.standard.set(value, forKey: divisorKey)
        }
    }
}
